//! SurrealDB 真库用例：`Provider=SurrealDB` 接入、SurrealQL DDL/CRUD、向量 + 全文索引、反向工程。
//!
//! SurrealDB 走**原生 SurrealQL**（HTTP `POST /sql`），与 MySQL 协议族完全不同：
//! 1. `Provider=SurrealDB`（别名 `surreal` / `sdb`）解析为 `.surreal`，默认端口 8000；
//! 2. 建表是 `DEFINE TABLE … SCHEMAFULL` + `DEFINE FIELD … TYPE …`（可空列 `option<T>`）；
//! 3. 分页是 `START n LIMIT m`，字符串字面量是**反斜杠转义**，浮点要带 `f` 后缀；
//! 4. 向量索引是 `HNSW DIMENSION n DIST COSINE`，全文索引是 `FULLTEXT ANALYZER ascii`；
//! 5. 反向工程走 `INFO FOR DB` / `INFO FOR TABLE`（不是 `information_schema`）。
//!
//! 运行：`zig build integration -Dsurreal-conn="Provider=SurrealDB;Server=127.0.0.1;Port=8000;Database=zcode_test;UserID=root;Password=root"`
//! （没给 `-Dsurreal-conn` 时打印 SKIP，不静默通过。）

const std = @import("std");
const zcode = @import("zcode");
const build_options = @import("build_options");

const model_xml =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<EntityModel><Tables>
    \\  <Table Name="SrItem" TableName="zcode_sr_item">
    \\    <Columns>
    \\      <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
    \\      <Column Name="Code" DataType="String" Length="50" />
    \\      <Column Name="Amount" DataType="Decimal" Precision="18" Scale="4" Nullable="True" />
    \\      <Column Name="CreateTime" DataType="DateTime" Nullable="True" />
    \\      <Column Name="Flag" DataType="Boolean" />
    \\    </Columns>
    \\    <Indexes>
    \\      <Index Name="ix_sr_item_code" Columns="Code" Unique="True" />
    \\    </Indexes>
    \\  </Table>
    \\</Tables></EntityModel>
;

const vector_model_xml =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<EntityModel><Tables>
    \\  <Table Name="SrDoc" TableName="zcode_sr_doc">
    \\    <Columns>
    \\      <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
    \\      <Column Name="Body" DataType="String" Length="200" Nullable="True" />
    \\      <Column Name="Emb" DataType="Vector" Length="4" VectorType="FLOAT16" Nullable="True" />
    \\    </Columns>
    \\    <Indexes>
    \\      <Index Name="ix_sr_doc_body_ft" Columns="Body" Type="FullText" />
    \\      <Index Name="ix_sr_doc_emb_hnsw" Columns="Emb" Type="HNSW" Metric="Cosine" M="8" EfConstruction="64" />
    \\    </Indexes>
    \\  </Table>
    \\</Tables></EntityModel>
;

fn requireConn() ?[]const u8 {
    const conn = build_options.surreal_conn;
    if (conn.len == 0) {
        std.debug.print("[SKIP] 未提供 -Dsurreal-conn，跳过 SurrealDB 用例\n", .{});
        return null;
    }
    return conn;
}

test "SurrealDB：Provider 别名、DDL/CRUD 与反向工程" {
    const conn = requireConn() orelse return;

    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    // Provider 别名归并
    try std.testing.expectEqual(zcode.DatabaseKind.surreal, zcode.DatabaseKind.fromProvider("SurrealDB").?);
    try std.testing.expectEqual(zcode.DatabaseKind.surreal, zcode.DatabaseKind.fromProvider("surreal").?);
    try std.testing.expectEqual(zcode.DatabaseKind.surreal, zcode.DatabaseKind.fromProvider("sdb").?);

    const m = try zcode.EntityModel.parse(a, model_xml);
    var dal = zcode.Dal.initWithModel(a, conn, m) catch |e| {
        std.debug.print("[FAIL] 以 Provider=SurrealDB 连接失败：{s}\n", .{@errorName(e)});
        return e;
    };
    defer dal.deinit();
    try std.testing.expectEqual(zcode.DatabaseKind.surreal, dal.opts.provider);

    var s = try dal.openSession();
    defer s.deinit();

    // 清干净再建（幂等）
    dropTable(&s, "zcode_sr_item");
    const report = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 1), report.tables_created);
    // 再同步一次必须幂等（DEFINE … IF NOT EXISTS）
    const report2 = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 0), report2.tables_created);

    const t = try dal.table("SrItem");

    // 插入：自增列走 `DEFINE SEQUENCE` + `sequence::nextval`，回来要能读到 Id
    const id = try t.insert(&s, &.{
        .{ .name = "Code", .value = .{ .text = "SR-0001" } },
        // SurrealDB 是 SCHEMAFULL 强类型：decimal 列必须传 decimal（传 text 会报类型不符）
        .{ .name = "Amount", .value = .{ .decimal = try zzig_decimal("12.3400") } },
        .{ .name = "Flag", .value = .{ .boolean = true } },
    });
    try std.testing.expect(id > 0);

    const row = (try t.findByPk(&s, &.{.{ .int = id }})) orelse {
        std.debug.print("[FAIL] findByPk 没查到刚插入的行（Id={d}）\n", .{id});
        return error.RowMissing;
    };
    try std.testing.expectEqualStrings("SR-0001", row.get("Code").?.asText().?);
    try std.testing.expect(try t.count(&s, null) == 1);

    // 唯一索引：同 Code 再插必须失败（不能静默成功）
    const dup = t.insert(&s, &.{.{ .name = "Code", .value = .{ .text = "SR-0001" } }});
    try std.testing.expect(dup == error.Server or dup == error.HttpFailed or dup == error.Protocol or dup == error.DefinedFieldTypeMismatch);

    // 更新 / 删除
    var w = zcode.Where.init(a);
    defer w.deinit();
    _ = try w.eq("Code", .{ .text = "SR-0001" });
    try std.testing.expectEqual(@as(usize, 1), try t.update(&s, &.{
        .{ .name = "Code", .value = .{ .text = "SR-0002" } },
    }, &w));

    var w2 = zcode.Where.init(a);
    defer w2.deinit();
    _ = try w2.eq("Code", .{ .text = "SR-0002" });
    try std.testing.expectEqual(@as(usize, 1), try t.delete(&s, &w2));
    try std.testing.expect(try t.count(&s, null) == 0);

    // 反向工程：INFO FOR DB / INFO FOR TABLE → 表与列（含 datetime / decimal / bool）
    // （readTables 的结果分配在传入的分配器上 → 传 arena，避免泄漏）
    const tables = try zcode.reverse.readTables(aa, &s, .{});
    var found = false;
    for (tables) |tb| {
        if (std.mem.eql(u8, tb.name, "zcode_sr_item")) {
            found = true;
            var has_code = false;
            for (tb.columns) |col| {
                if (std.mem.eql(u8, col.name, "Code")) has_code = true;
            }
            try std.testing.expect(has_code);
        }
    }
    try std.testing.expect(found);

    dropTable(&s, "zcode_sr_item");
}

test "SurrealDB：向量列 + HNSW / FULLTEXT 索引" {
    const conn = requireConn() orelse return;

    const a = std.testing.allocator;
    const m = try zcode.EntityModel.parse(a, vector_model_xml);
    var dal = zcode.Dal.initWithModel(a, conn, m) catch |e| {
        std.debug.print("[FAIL] 以 Provider=SurrealDB 连接失败：{s}\n", .{@errorName(e)});
        return e;
    };
    defer dal.deinit();

    var s = try dal.openSession();
    defer s.deinit();

    dropTable(&s, "zcode_sr_doc");
    const report = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 1), report.tables_created);

    // DDL 形态：字段类型是 `array<float, 4>`，索引带 HNSW DIMENSION / FULLTEXT ANALYZER
    // （INFO FOR TABLE 回一条记录：`fields` / `indexes` 两个字段的值是 DEFINE 文本）
    const info_rows = try s.queryRows("INFO FOR TABLE `zcode_sr_doc`", &.{});
    try std.testing.expect(info_rows.len > 0);
    const indexes_text = if (info_rows[0].get("indexes")) |v| v.asText() orelse "" else "";
    try std.testing.expect(std.mem.indexOf(u8, indexes_text, "HNSW") != null);
    try std.testing.expect(std.mem.indexOf(u8, indexes_text, "FULLTEXT") != null);

    const t = try dal.table("SrDoc");
    _ = try t.insert(&s, &.{
        .{ .name = "Body", .value = .{ .text = "hello surreal vector" } },
        .{ .name = "Emb", .value = .{ .text = "[1, 0, 0, 0]" } },
    });
    try std.testing.expect(try t.count(&s, null) == 1);

    // KNN 检索：SurrealQL 的 `<|1, COSINE|>` 运算符
    const rows = try s.queryRows(
        "SELECT * FROM `zcode_sr_doc` WHERE Emb <|1, COSINE|> [1, 0, 0, 0]",
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 1), rows.len);

    dropTable(&s, "zcode_sr_doc");
}

test "SurrealDB：原生批量插入（WS insert RPC，1200 行）" {
    const conn = requireConn() orelse return;

    const a = std.testing.allocator;
    const m = try zcode.EntityModel.parse(a, model_xml);
    var dal = zcode.Dal.initWithModel(a, conn, m) catch |e| {
        std.debug.print("[FAIL] 以 Provider=SurrealDB 连接失败：{s}\n", .{@errorName(e)});
        return e;
    };
    defer dal.deinit();

    var s = try dal.openSession();
    defer s.deinit();

    dropTable(&s, "zcode_sr_item");
    _ = try dal.syncSchema(&s);

    const t = try dal.table("SrItem");
    const Field = zcode.sqlbuild.Field;

    // 1200 行（默认 5000 一批，这里正好 1 批）→ 走原生 WS `insert`（JSON 对象数组）
    var rows: std.ArrayListUnmanaged([]const Field) = .empty;
    defer rows.deinit(a);
    try rows.ensureTotalCapacity(a, 1200);
    var codes: [1200][12]u8 = undefined;
    for (0..1200) |i| {
        const code = try std.fmt.bufPrint(&codes[i], "SR-BI-{d:0>4}", .{i});
        const row = try a.alloc(Field, 4);
        row[0] = .{ .name = "Code", .value = .{ .text = code } };
        row[1] = .{ .name = "Amount", .value = .{ .decimal = try zzig_decimal("12.5") } };
        row[2] = .{ .name = "CreateTime", .value = .{ .datetime = zcode.DateTime.fromUnixSeconds(1_767_225_600) } };
        row[3] = .{ .name = "Flag", .value = .{ .boolean = (i % 2 == 0) } };
        rows.appendAssumeCapacity(row);
    }
    defer for (rows.items) |row| a.free(row);

    const affected = try t.insertBatch(&s, rows.items);
    try std.testing.expectEqual(@as(usize, 1200), affected);

    const rows_now = try s.queryRows("SELECT count() FROM `zcode_sr_item` GROUP ALL", &.{});
    try std.testing.expectEqual(@as(usize, 1), rows_now.len);
    try std.testing.expectEqual(@as(i64, 1200), rows_now[0].get("count").?.asI64().?);

    // 值要原样读回（decimal 精度 / datetime / bool）
    const one = try s.queryRows("SELECT * FROM `zcode_sr_item` WHERE Code = 'SR-BI-0007'", &.{});
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqualStrings("12.5", one[0].get("Amount").?.asText().?);
    // 7 为奇数 → Flag=false（值类型按 bool 读回；容错：也可能是 0）
    const flag = one[0].get("Flag").?;
    try std.testing.expect(flag == .boolean and flag.boolean == false);
    try std.testing.expect(std.mem.indexOf(u8, one[0].get("CreateTime").?.asText().?, "2026-01-01") != null);

    dropTable(&s, "zcode_sr_item");
}

fn zzig_decimal(text: []const u8) !zcode.Decimal {
    return zcode.Decimal.parse(text) catch return error.InvalidDecimal;
}

fn dropTable(s: *zcode.Session, name: []const u8) void {
    var buf: [160]u8 = undefined;
    const sql = std.fmt.bufPrint(&buf, "REMOVE TABLE IF EXISTS `{s}`", .{name}) catch return;
    _ = s.execute(sql, &.{}) catch {};
}
