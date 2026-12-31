//! wodenbase 真库用例：`Provider=WodenBase` 接入、版本串识别与 DML `RETURNING`。
//!
//! wodenbase 走 MySQL 协议族（方言/驱动复用 MySQL），本文件只守三件 wodenbase 特有的事：
//! 1. `Provider=WodenBase`（及别名 `woden` / `wb`）解析为 `.mysql`；
//! 2. `SELECT VERSION()` 返回 `8.0.46-wodenbase-…` 时自动识别 flavor，打开 `wodenbase_returning`；
//! 3. `insertReturning` / `updateReturning` / `deleteReturning` 同一次往返拿回写后 / 被删的行。
//!
//! 运行：`zig build integration -Dmysql-conn="Provider=MySQL;Server=127.0.0.1;Port=8738;Database=zcode_test;UserID=root;Password=root"`
//! （没给 `-Dmysql-conn` 时打印 SKIP；连到普通 MySQL（非 wodenbase）时也打印 SKIP，不静默通过。）

const std = @import("std");
const zcode = @import("zcode");
const build_options = @import("build_options");

const model_xml =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<EntityModel><Tables>
    \\  <Table Name="WbItem" TableName="zcode_wb_item">
    \\    <Columns>
    \\      <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
    \\      <Column Name="Code" DataType="String" Length="50" />
    \\      <Column Name="Amount" DataType="Decimal" Precision="18" Scale="4" Nullable="True" />
    \\    </Columns>
    \\  </Table>
    \\</Tables></EntityModel>
;

/// 把基础连接串的 `Provider=` 换成 `WodenBase`（追加在末尾，后写的键生效）。
fn wodenbaseConn(alloc: std.mem.Allocator, base: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "{s};Provider=WodenBase", .{std.mem.trimEnd(u8, base, ";")});
}

test "wodenbase：Provider=WodenBase 接入、版本识别与 RETURNING" {
    const base = build_options.mysql_conn;
    if (base.len == 0) {
        std.debug.print("[SKIP] 未提供 -Dmysql-conn，跳过 wodenbase 用例\n", .{});
        return;
    }

    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    const conn = try wodenbaseConn(aa, base);
    const m = try zcode.EntityModel.parse(a, model_xml);
    var dal = zcode.Dal.initWithModel(a, conn, m) catch |e| {
        std.debug.print("[FAIL] 以 Provider=WodenBase 连接失败：{s}\n", .{@errorName(e)});
        return e;
    };
    defer dal.deinit();

    var s = try dal.openSession();
    defer s.deinit();

    // Provider=WodenBase 归并到 MySQL 协议族
    try std.testing.expectEqual(zcode.DatabaseKind.mysql, dal.opts.provider);

    const ver = dal.serverVersion() orelse {
        std.debug.print("[FAIL] 服务端版本未探测到（wodenbase 用例需要 SELECT VERSION() 可用）\n", .{});
        return error.MissingServerVersion;
    };
    if (ver.flavor != .wodenbase) {
        std.debug.print(
            "[SKIP] 连接的服务端不是 wodenbase（flavor={s}），跳过 wodenbase 特性用例\n",
            .{@tagName(ver.flavor)},
        );
        return;
    }

    // 版本串识别出 wodenbase → 自动打开 RETURNING（行别名也随 8.0.46 打开）
    const features = dal.features();
    try std.testing.expect(features.wodenbase_returning);
    try std.testing.expect(features.mysql_row_alias);

    _ = s.execute("DROP TABLE IF EXISTS `zcode_wb_item`", &.{}) catch {};
    const report = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 1), report.tables_created);

    const t = try dal.table("WbItem");

    // 1) INSERT ... RETURNING：一次往返拿回自增主键与写后的列
    const inserted = try t.insertReturning(&s, &.{
        .{ .name = "Code", .value = .{ .text = "WB-0001" } },
    }, &.{ "Id", "Code" });
    try std.testing.expectEqual(@as(usize, 1), inserted.len);
    const id = inserted[0].get("Id") orelse return error.MissingColumn;
    const id_num = id.asI64() orelse 0;
    try std.testing.expect(id_num > 0);
    try std.testing.expectEqualStrings("WB-0001", inserted[0].get("Code").?.asText().?);

    // 空列集 = RETURNING *：应带齐模型列（含自增主键 Id）
    const all = try t.insertReturning(&s, &.{
        .{ .name = "Code", .value = .{ .text = "WB-0002" } },
    }, &.{});
    try std.testing.expectEqual(@as(usize, 1), all.len);
    try std.testing.expect(all[0].get("Id") != null);

    // 2) UPDATE ... WHERE ... RETURNING：拿回被改后的值
    var w_upd = zcode.Where.init(a);
    defer w_upd.deinit();
    _ = try w_upd.eq("Id", .{ .int = id_num });
    const updated = try t.updateReturning(&s, &.{
        .{ .name = "Amount", .value = .{ .text = "99.9900" } },
    }, &w_upd, &.{ "Id", "Amount" });
    try std.testing.expectEqual(@as(usize, 1), updated.len);
    // Amount 按模型列类型归一成 decimal（不是 text），要转文本再比
    const amount_text = try updated[0].get("Amount").?.toTextAlloc(aa);
    try std.testing.expectEqualStrings("99.9900", amount_text);

    // 3) DELETE ... WHERE ... RETURNING：拿回被删掉的行
    var w_del = zcode.Where.init(a);
    defer w_del.deinit();
    _ = try w_del.eq("Code", .{ .text = "WB-0002" });
    const deleted = try t.deleteReturning(&s, &w_del, &.{"Code"});
    try std.testing.expectEqual(@as(usize, 1), deleted.len);
    try std.testing.expectEqualStrings("WB-0002", deleted[0].get("Code").?.asText().?);

    // 删完只剩最初那一条
    try std.testing.expectEqual(@as(i64, 1), try t.count(&s, null));

    // 4) 普通 MySQL 语法的 insert 仍走 OK 包回写自增主键（不依赖 RETURNING）
    const id2 = try t.insert(&s, &.{
        .{ .name = "Code", .value = .{ .text = "WB-0003" } },
    });
    try std.testing.expect(id2 > 0);

    _ = s.execute("DROP TABLE IF EXISTS `zcode_wb_item`", &.{}) catch {};
}


/// wodenbase 扩展特性模型：向量列 + 全文 / HNSW / 部分索引（与 Rust `Pek.RCode::EXT_MODEL` 同口径）。
const vector_model_xml =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<EntityModel><Tables>
    \\  <Table Name="WbDoc" TableName="zcode_wb_doc">
    \\    <Columns>
    \\      <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
    \\      <Column Name="Title" DataType="String" Length="100" />
    \\      <Column Name="Body" DataType="Text" />
    \\      <Column Name="Active" DataType="Int32" />
    \\      <Column Name="Emb" DataType="Vector" Length="4" VectorType="FLOAT16" />
    \\    </Columns>
    \\    <Indexes>
    \\      <Index Name="ix_wb_doc_body_ft" Columns="Body" Type="FullText" />
    \\      <Index Name="ix_wb_doc_emb_hnsw" Columns="Emb" Type="HNSW" Metric="Cosine" M="8" EfConstruction="64" Quantization="sq8" />
    \\      <Index Name="ix_wb_doc_active" Columns="Active" Where="Active = 1" />
    \\    </Indexes>
    \\  </Table>
    \\</Tables></EntityModel>
;

test "wodenbase：向量列 + FULLTEXT / HNSW / 部分索引（建表 → 值往返 → 反向工程）" {
    const base = build_options.mysql_conn;
    if (base.len == 0) {
        std.debug.print("[SKIP] 未提供 -Dmysql-conn，跳过 wodenbase 扩展特性用例\n", .{});
        return;
    }

    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const aa = arena_state.allocator();

    const conn = try wodenbaseConn(aa, base);
    const m = try zcode.EntityModel.parse(a, vector_model_xml);
    var dal = zcode.Dal.initWithModel(a, conn, m) catch |e| {
        std.debug.print("[FAIL] 以 Provider=WodenBase 连接失败：{s}\n", .{@errorName(e)});
        return e;
    };
    defer dal.deinit();

    var s = try dal.openSession();
    defer s.deinit();

    const ver = dal.serverVersion() orelse {
        std.debug.print("[FAIL] 服务端版本未探测到\n", .{});
        return error.MissingServerVersion;
    };
    if (ver.flavor != .wodenbase) {
        std.debug.print("[SKIP] 连接的服务端不是 wodenbase（flavor={s}），跳过\n", .{@tagName(ver.flavor)});
        return;
    }

    _ = s.execute("DROP TABLE IF EXISTS `zcode_wb_doc`", &.{}) catch {};
    const report = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 1), report.tables_created);

    // 二次同步幂等：扩展索引建表时就已建好，不应再补
    const again = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 0), again.indexes_created);
    try std.testing.expectEqual(@as(usize, 0), again.tables_created);

    // information_schema：索引方法读得回来
    const rows = try s.queryRows(
        "SELECT index_name, index_type FROM information_schema.statistics " ++
            "WHERE table_schema = DATABASE() AND table_name = 'zcode_wb_doc' AND index_name <> 'PRIMARY' " ++
            "ORDER BY index_name",
        &.{},
    );
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("ix_wb_doc_active", rows[0].values[0].asText().?);
    try std.testing.expectEqualStrings("BTREE", rows[0].values[1].asText().?);
    try std.testing.expectEqualStrings("ix_wb_doc_body_ft", rows[1].values[0].asText().?);
    try std.testing.expectEqualStrings("FULLTEXT", rows[1].values[1].asText().?);
    try std.testing.expectEqualStrings("ix_wb_doc_emb_hnsw", rows[2].values[0].asText().?);
    try std.testing.expectEqualStrings("HNSW", rows[2].values[1].asText().?);

    // 写入向量列（文本 `[x,y,z]`）并读回：驱动把原生 VECTOR 线格式解成同一文本形态
    const t = try dal.table("WbDoc");
    const id = try t.insert(&s, &.{
        .{ .name = "Title", .value = .{ .text = "向量" } },
        .{ .name = "Body", .value = .{ .text = "hello wodenbase fulltext" } },
        .{ .name = "Active", .value = .{ .int = 1 } },
        .{ .name = "Emb", .value = .{ .text = "[1,2,3,4]" } },
    });
    try std.testing.expect(id > 0);

    const read = (try t.findByPk(&s, &.{.{ .int = id }})) orelse return error.MissingRow;
    const emb_text = read.get("Emb") orelse return error.MissingColumn;
    try std.testing.expectEqualStrings("[1,2,3,4]", emb_text.asText() orelse "");

    // 服务端自己也算得出同一份坐标
    const via_fn = try s.queryRows(
        "SELECT VECTOR_TO_STRING(Emb) AS s FROM zcode_wb_doc WHERE Id = ?",
        &.{.{ .int = id }},
    );
    try std.testing.expectEqualStrings("[1,2,3,4]", via_fn[0].values[0].asText().?);

    // 反向工程：向量列（维度 / 元素类型）与索引（方法 / 谓词 / 向量参数）都读得回
    const tables = try zcode.reverse.readTables(aa, &s, .{});
    var found: ?zcode.reverse.Table = null;
    for (tables) |tb| {
        if (std.ascii.eqlIgnoreCase(tb.name, "zcode_wb_doc")) found = tb;
    }
    const tb = found orelse return error.MissingReverseTable;

    var emb_col: ?zcode.reverse.Column = null;
    for (tb.columns) |c| {
        if (std.ascii.eqlIgnoreCase(c.name, "Emb")) emb_col = c;
    }
    const ec = emb_col orelse return error.MissingReverseColumn;
    try std.testing.expectEqual(zcode.DataType.vector, ec.data_type);
    try std.testing.expectEqual(@as(i32, 4), ec.length);
    try std.testing.expectEqualStrings("FLOAT16", ec.vector_type);

    var hnsw: ?zcode.reverse.Index = null;
    var ft: ?zcode.reverse.Index = null;
    var partial: ?zcode.reverse.Index = null;
    for (tb.indexes) |ix| {
        if (std.ascii.eqlIgnoreCase(ix.name, "ix_wb_doc_emb_hnsw")) hnsw = ix;
        if (std.ascii.eqlIgnoreCase(ix.name, "ix_wb_doc_body_ft")) ft = ix;
        if (std.ascii.eqlIgnoreCase(ix.name, "ix_wb_doc_active")) partial = ix;
    }

    const h = hnsw orelse return error.MissingHnsw;
    try std.testing.expectEqual(zcode.model.IndexMethod.hnsw, h.method);
    try std.testing.expectEqualStrings("COSINE", h.metric);
    try std.testing.expectEqual(@as(?i32, 8), h.m);
    try std.testing.expectEqual(@as(?i32, 64), h.ef_construction);
    try std.testing.expectEqualStrings("sq8", h.quantization);

    const f = ft orelse return error.MissingFulltext;
    try std.testing.expectEqual(zcode.model.IndexMethod.fulltext, f.method);

    const ptx = partial orelse return error.MissingPartial;
    try std.testing.expectEqual(zcode.model.IndexMethod.btree, ptx.method);
    try std.testing.expect(std.mem.indexOf(u8, ptx.where_clause, "Active") != null);

    _ = s.execute("DROP TABLE IF EXISTS `zcode_wb_doc`", &.{}) catch {};
}
