//! 数据库备份（对应 DH.NCode `DAL_Backup` / Rust `Pek.RCode/src/backup.rs`）。
//!
//! 两种形态，用途不同：
//!
//! 1. **原生快照**（`vacuumInto`，仅 SQLite）：`VACUUM INTO '<文件>'` 产出**完整可用**的库文件，
//!    可直接 `Data Source=<文件>` 打开；速度快、体积小、事务一致。
//! 2. **SQL 脚本**（`dumpSqlAlloc` / `dumpToFile`，SQLite + MySQL）：按模型生成
//!    「建表 DDL + INSERT」，可跨库/跨版本搬运、可人工审阅、可进版本库。
//!    文本可读但要逐行执行，只适合中小数据量（大表请用原生快照或数据库自带工具）。
//!
//! ## 语义细节（容易踩的地方）
//!
//! - **只导出模型里声明的表**（跳过视图与外部表）：备份是「给这个 ORM 用」的，
//!   把库里的杂物一起导出会带来无关依赖。
//! - **DDL 用方言生成器产出**（与 `syncSchema` 建表同源），所以「备份 → 恢复」后结构一致。
//! - **值一律转字面量**：数值/布尔原样；字符串单引号包裹并把 `'` 写成 `''`；二进制用 `X'..'`；
//!   时间用 `'YYYY-MM-DD HH:MM:SS'`；`NULL` 直接写 `NULL`。
//! - **不导出自增列的显式值**需要保留（否则恢复后 ID 会变），所以自增列也照常写值。
//! - **不自动 `DROP TABLE`**：默认在文件头写注释说明，恢复脚本里 `drop_existing` 为 true 时才输出
//!   `DROP TABLE IF EXISTS`（SQLite/MySQL 均支持）——默认 true，便于「覆盖恢复」。
//!
//! ## 明确不支持（显式报错，不静默降级）
//!
//! - MySQL 的原生快照（`mysqldump` 是外部工具）；需要请用 SQL 脚本形态。
//! - 增量备份 / binlog 位点：属于运维层，不在 ORM 范围。

const std = @import("std");
const model = @import("model.zig");
const TableMeta = model.TableMeta;
const dialect = @import("dialect.zig");
const DatabaseKind = dialect.DatabaseKind;
const session_mod = @import("session.zig");
const Session = session_mod.Session;
const Value = @import("zzig").db.Value;

pub const Options = struct {
    /// 是否导出数据（false = 只导结构）
    include_data: bool = true,
    /// 只导出这些表（空 = 模型里全部表）；按实体名或物理表名匹配，忽略大小写
    only: []const []const u8 = &.{},
    /// 是否输出 `DROP TABLE IF EXISTS`（覆盖恢复）
    drop_existing: bool = true,
};

pub const Report = struct {
    /// 导出的表数
    tables: usize = 0,
    /// 导出的数据行数
    rows: usize = 0,
    /// 写出的字节数（SQL 脚本形态）
    bytes: usize = 0,
    /// SQLite 原生快照产出的文件大小
    snapshot_bytes: u64 = 0,

    pub fn describeAlloc(self: Report, gpa: std.mem.Allocator) ![]u8 {
        if (self.snapshot_bytes > 0) {
            return std.fmt.allocPrint(gpa, "原生快照：{d} 字节", .{self.snapshot_bytes});
        }
        return std.fmt.allocPrint(gpa, "SQL 脚本：{d} 表 / {d} 行 / {d} 字节", .{ self.tables, self.rows, self.bytes });
    }
};

/// SQLite 原生快照：`VACUUM INTO`，产出的文件可直接当库打开。
///
/// 仅 SQLite 支持（MySQL 请用 `dumpToFile`）；`kind` 不是 SQLite 时返回 `error.Unsupported`。
pub fn vacuumInto(s: *Session, kind: DatabaseKind, path: []const u8) !u64 {
    if (kind != .sqlite) {
        std.debug.print("[zcode] 备份：原生快照只支持 SQLite（当前 {s}），请改用 SQL 脚本形态\n", .{@tagName(kind)});
        return error.Unsupported;
    }

    // 目标文件必须不存在（SQLite 要求），已存在时先删掉，避免「备份到旧文件」的假成功
    @import("zzig").File.DeleteQuiet(path);

    const sql = blk: {
        const quoted_path = try sqlQuoteAlloc(s.gpa, path);
        defer s.gpa.free(quoted_path);
        break :blk try std.fmt.allocPrint(s.gpa, "VACUUM INTO '{s}'", .{quoted_path});
    };
    defer s.gpa.free(sql);
    _ = try s.execute(sql, &.{});

    // 校验：文件真的存在且非空，否则报错（不返回「成功但 0 字节」）
    const content = @import("zzig").File.ReadAllAlloc(s.gpa, path, 1 << 30) catch |e| {
        std.debug.print("[zcode] 备份：快照文件未生成或不可读（{s}）：{s}\n", .{ path, @errorName(e) });
        return e;
    };
    const size = content.len;
    s.gpa.free(content);
    if (size == 0) {
        std.debug.print("[zcode] 备份：快照文件为 0 字节（{s}）\n", .{path});
        return error.BackupEmpty;
    }
    return size;
}

/// 生成 SQL 脚本（结构 + 数据），返回由调用方释放的文本。
pub fn dumpSqlAlloc(gpa: std.mem.Allocator, s: *Session, m: *const model.EntityModel, kind: DatabaseKind, opts: Options) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var report = Report{};

    const w = struct {
        fn line(list: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) !void {
            try list.appendSlice(a, text);
            try list.append(a, '\n');
        }
    };

    try w.line(&out, gpa, "-- Pek.ZCode 备份脚本");
    try w.line(&out, gpa, "-- 由 zcode.backup 生成：建表 DDL 来自方言生成器，结构与 sync_schema 一致");

    for (m.tables) |*t| {
        if (t.is_view) continue;
        if (!isSelected(t, opts.only)) continue;

        if (opts.drop_existing) {
            const quoted_table = try kind.quoteAlloc(gpa, t.effectiveTableName());
            defer gpa.free(quoted_table);
            const drop = try std.fmt.allocPrint(gpa, "DROP TABLE IF EXISTS {s};", .{quoted_table});
            defer gpa.free(drop);
            try w.line(&out, gpa, drop);
        }

        // 结构：与 syncSchema 同源
        const stmts = try kind.createTableAlloc(gpa, t);
        defer {
            for (stmts) |stmt| gpa.free(stmt);
            gpa.free(stmts);
        }
        for (stmts) |stmt| {
            try out.appendSlice(gpa, stmt);
            try out.append(gpa, ';');
            try out.append(gpa, '\n');
        }
        report.tables += 1;

        if (!opts.include_data) continue;

        // 数据
        const quoted_select_table = try kind.quoteAlloc(gpa, t.effectiveTableName());
        defer gpa.free(quoted_select_table);
        const sql = try std.fmt.allocPrint(gpa, "SELECT * FROM {s}", .{quoted_select_table});
        defer gpa.free(sql);
        const rows = try s.queryRows(sql, &.{});
        for (rows) |row| {
            try appendInsert(&out, gpa, t, kind, row.names, row.values);
            report.rows += 1;
        }
    }

    report.bytes = out.items.len;
    return out.toOwnedSlice(gpa);
}

/// 生成 SQL 脚本并写文件（返回报告，含字节数）。
pub fn dumpToFile(gpa: std.mem.Allocator, s: *Session, m: *const model.EntityModel, kind: DatabaseKind, path: []const u8, opts: Options) !Report {
    const text = try dumpSqlAlloc(gpa, s, m, kind, opts);
    defer gpa.free(text);

    try @import("zzig").File.WriteAll(path, text);

    // 统计口径以实际写出的字节为准（避免「以为写了」）
    var report = Report{ .bytes = text.len };
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "INSERT INTO")) report.rows += 1;
        if (std.mem.startsWith(u8, line, "CREATE TABLE")) report.tables += 1;
    }
    return report;
}

fn isSelected(t: *const TableMeta, only: []const []const u8) bool {
    if (only.len == 0) return true;
    for (only) |name| {
        if (std.ascii.eqlIgnoreCase(name, t.name) or std.ascii.eqlIgnoreCase(name, t.effectiveTableName())) return true;
    }
    return false;
}

fn appendInsert(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    t: *const TableMeta,
    kind: DatabaseKind,
    names: []const []const u8,
    values: []const Value,
) !void {
    const table_name = try kind.quoteAlloc(gpa, t.effectiveTableName());
    defer gpa.free(table_name);

    try out.appendSlice(gpa, "INSERT INTO ");
    try out.appendSlice(gpa, table_name);
    try out.appendSlice(gpa, " (");

    for (names, 0..) |name, i| {
        if (i > 0) try out.appendSlice(gpa, ", ");
        const q = try kind.quoteAlloc(gpa, name);
        defer gpa.free(q);
        try out.appendSlice(gpa, q);
    }
    try out.appendSlice(gpa, ") VALUES (");

    for (values, 0..) |v, i| {
        if (i > 0) try out.appendSlice(gpa, ", ");
        try appendLiteral(out, gpa, v);
    }
    try out.appendSlice(gpa, ");\n");
}

fn appendLiteral(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v: Value) !void {
    switch (v) {
        .null => try out.appendSlice(gpa, "NULL"),
        .boolean => |b| try out.appendSlice(gpa, if (b) "1" else "0"),
        .int => |n| {
            var num_buf: [32]u8 = undefined;
            try out.appendSlice(gpa, std.fmt.bufPrint(&num_buf, "{d}", .{n}) catch return error.Model);
        },
        .float => |f| {
            var num_buf: [64]u8 = undefined;
            try out.appendSlice(gpa, std.fmt.bufPrint(&num_buf, "{d}", .{f}) catch return error.Model);
        },
        .decimal => |d| {
            const text = try d.formatAlloc(gpa);
            defer gpa.free(text);
            try out.appendSlice(gpa, text);
        },
        .datetime => |dt| {
            const text = try dt.formatAlloc(gpa);
            defer gpa.free(text);
            try out.appendSlice(gpa, "'");
            try out.appendSlice(gpa, text);
            try out.appendSlice(gpa, "'");
        },
        .text => |text| {
            try out.appendSlice(gpa, "'");
            const quoted = try sqlQuoteAlloc(gpa, text);
            defer gpa.free(quoted);
            try out.appendSlice(gpa, quoted);
            try out.appendSlice(gpa, "'");
        },
        .blob => |bytes| {
            // 二进制用 X'..'（SQLite / MySQL 都认）
            try out.appendSlice(gpa, "X'");
            for (bytes) |b| {
                const hex = "0123456789ABCDEF";
                try out.append(gpa, hex[b >> 4]);
                try out.append(gpa, hex[b & 0x0F]);
            }
            try out.appendSlice(gpa, "'");
        },
    }
}

/// 把字符串里的 `'` 双写（SQL 字面量安全），返回新分配文本。
pub fn sqlQuoteAlloc(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (text) |c| {
        if (c == '\'') try out.append(gpa, '\'');
        try out.append(gpa, c);
    }
    return out.toOwnedSlice(gpa);
}

/// SQLite 库文件头魔数（16 字节，末尾是 NUL）。
const sqlite_magic = "SQLite format 3\x00";

/// 备份校验结论（[`verifyFile`] 产出）。
pub const VerifyReport = struct {
    /// `PRAGMA integrity_check` 的结论（正常为 `ok`；异常时是首条错误描述）
    integrity: []const u8 = "",
    /// 用户表数量（不含 `sqlite_` 内部表）
    tables: usize = 0,

    /// 完整性结论是否通过。
    pub fn ok(self: VerifyReport) bool {
        return std.ascii.eqlIgnoreCase(self.integrity, "ok");
    }

    /// 可读文案：通过 = 「完整性校验通过（N 张表）」；失败 = 附 `integrity_check` 原文。
    pub fn describeAlloc(self: VerifyReport, gpa: std.mem.Allocator) ![]u8 {
        if (self.ok()) return std.fmt.allocPrint(gpa, "完整性校验通过（{d} 张表）", .{self.tables});
        return std.fmt.allocPrint(gpa, "完整性校验失败：{s}", .{self.integrity});
    }
};

/// 校验一个 SQLite 备份文件是否**可当库使用**：先看 16 字节文件头，再跑 `PRAGMA integrity_check`。
///
/// 为什么不能连上就跑 `PRAGMA`：SQLite 打开**不存在**的文件会新建空库，空库的
/// `integrity_check` 也返回 `ok` —— 那样「校验通过」是假的。所以先开文件读文件头：
/// 不存在 → `error.FileNotFound`；不是库的垃圾文件 → `error.NotSqliteFile`。
/// 仅 SQLite 支持（`kind` 非 SQLite 返回 `error.Unsupported`）。
/// 返回的 `VerifyReport.integrity` 由 `gpa` 分配（调用方释放 / arena 下免管）。
pub fn verifyFile(gpa: std.mem.Allocator, kind: DatabaseKind, path: []const u8) !VerifyReport {
    if (kind != .sqlite) {
        std.debug.print("[zcode] 备份校验：只支持 SQLite（当前 {s}）\n", .{@tagName(kind)});
        return error.Unsupported;
    }
    try checkSqliteHeader(path);

    // 空模型建 Dal（同 connspec.ping）：只借连接跑 PRAGMA，不涉及任何表 / 迁移
    const m = try model.EntityModel.parse(gpa, "<EntityModel><Tables/></EntityModel>");
    const conn = try std.fmt.allocPrint(gpa, "Data Source={s};Provider=SQLite", .{path});
    defer gpa.free(conn);
    var d = try @import("dal.zig").Dal.initWithModel(gpa, conn, m);
    defer d.deinit();
    var s = try d.openSession();
    defer s.deinit();

    var report = VerifyReport{};
    report.integrity = blk: {
        const v = s.queryScalar("PRAGMA integrity_check", &.{}) catch |e| {
            std.debug.print("[zcode] 备份校验：`PRAGMA integrity_check` 执行失败（{s}）：{s}（{s}）\n", .{ path, @errorName(e), s.lastError() });
            return e;
        };
        if (v) |value| {
            if (value.asText()) |text| break :blk try gpa.dupe(u8, text);
        }
        break :blk try gpa.dupe(u8, "(未取到结论)");
    };
    // 表数只是展示信息，取不到不影响结论
    const counted = s.queryScalar("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'", &.{}) catch null;
    if (counted) |v| {
        if (v.asI64()) |n| report.tables = if (n > 0) @intCast(n) else 0;
    }
    return report;
}

/// 读前 16 字节确认是 SQLite 库文件（同时充当「文件存在且可读」的检查）。
fn checkSqliteHeader(path: []const u8) !void {
    const dir = @import("zzig").compat.fs.cwd();
    var f = dir.openFile(path, .{}) catch |e| {
        std.debug.print("[zcode] 备份校验：打不开备份文件（{s}）：{s}\n", .{ path, @errorName(e) });
        return e;
    };
    defer f.close();
    var buf: [sqlite_magic.len]u8 = undefined;
    const n = f.readAll(&buf) catch |e| {
        std.debug.print("[zcode] 备份校验：读取备份文件头失败（{s}）：{s}\n", .{ path, @errorName(e) });
        return e;
    };
    if (n < sqlite_magic.len or !std.mem.eql(u8, buf[0..], sqlite_magic)) {
        std.debug.print("[zcode] 备份校验：不是 SQLite 库文件（{s}，只读到 {d} 字节头）\n", .{ path, n });
        return error.NotSqliteFile;
    }
}

/// 还原结论（[`restoreFromSnapshot`] 产出）。
pub const RestoreReport = struct {
    /// 实际「清空 + 回填」的表数
    tables: usize = 0,
    /// 回填的总行数（按快照里各表的行数累计）
    rows: u64 = 0,
    /// 被跳过的表名（只在一侧，或两侧列集合不一致）；由调用方 allocator 分配
    skipped: []const []const u8 = &.{},

    /// 可读文案（`gpa` 分配，调用方释放 / arena 下免管）。
    pub fn describeAlloc(self: RestoreReport, gpa: std.mem.Allocator) ![]u8 {
        if (self.skipped.len == 0) return std.fmt.allocPrint(gpa, "已还原 {d} 张表 / {d} 行", .{ self.tables, self.rows });
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        const head = try std.fmt.allocPrint(gpa, "已还原 {d} 张表 / {d} 行；跳过 {d} 张表（只在一侧或列不一致，未动）：", .{ self.tables, self.rows, self.skipped.len });
        defer gpa.free(head);
        try out.appendSlice(gpa, head);
        for (self.skipped, 0..) |name, i| {
            if (i > 0) try out.appendSlice(gpa, "、");
            try out.appendSlice(gpa, name);
        }
        return out.toOwnedSlice(gpa);
    }
};

/// 把一个 SQLite 原生快照的内容**就地回写到当前连接**（表级「清空 + 回填」，全程一个事务）。
///
/// 为什么不是「停服替换库文件」：进程里所有连接都握着文件句柄（Windows 上换不掉），
/// 也不能在并发请求中重建 `Dal`。这里用 `ATTACH` 把快照挂成 `bk`，再逐表
/// `DELETE FROM main.t` + `INSERT INTO main.t SELECT * FROM bk.t`，单事务完成、失败整体回滚
/// （`Session.Scoped` 未提交即回滚；`ATTACH` 必须在事务外，故先挂后开事务）。
///
/// 规则：
/// - 快照先过 [`verifyFile`]（文件头 + `integrity_check`），坏文件直接 `error.BackupCorrupt`；
/// - 只处理**两侧都存在且列集合一致**的表；其余（只在快照里 / 只在当前库 / 列不一致）
///   一律跳过并记入 `skipped`（不擅自 `DROP` / `CREATE` —— 那会把「还原」变成结构迁移）；
/// - 当前库独有的表**保留**（不删），同样在 `skipped` 里提示；
/// - 跳过 `sqlite_%` 内部表；要求调用方不在事务中（`error.InTransaction`）；
/// - 仅 SQLite（其它 `error.Unsupported`）。
pub fn restoreFromSnapshot(gpa: std.mem.Allocator, s: *Session, kind: DatabaseKind, path: []const u8) !RestoreReport {
    if (kind != .sqlite) {
        std.debug.print("[zcode] 备份还原：只支持 SQLite（当前 {s}）\n", .{@tagName(kind)});
        return error.Unsupported;
    }
    if (s.inTransaction()) return error.InTransaction;

    const verified = try verifyFile(gpa, kind, path);
    defer gpa.free(verified.integrity);
    if (!verified.ok()) {
        std.debug.print("[zcode] 备份还原：快照完整性校验未通过（{s}）：{s}\n", .{ path, verified.integrity });
        return error.BackupCorrupt;
    }

    // ATTACH 必须在事务外
    const quoted_path = try sqlQuoteAlloc(gpa, path);
    defer gpa.free(quoted_path);
    const attach_sql = try std.fmt.allocPrint(gpa, "ATTACH DATABASE '{s}' AS bk", .{quoted_path});
    defer gpa.free(attach_sql);
    _ = try s.execute(attach_sql, &.{});
    defer _ = s.execute("DETACH DATABASE bk", &.{}) catch {};

    const live_tables = try listUserTables(gpa, s, "main");
    defer freeNames(gpa, live_tables);
    const snap_tables = try listUserTables(gpa, s, "bk");
    defer freeNames(gpa, snap_tables);

    var report = RestoreReport{};
    var skipped: std.ArrayList([]const u8) = .empty;
    defer skipped.deinit(gpa);

    var sc = try Session.Scoped.begin(s);
    defer sc.deinit(); // 未提交即整体回滚

    for (snap_tables) |name| {
        if (!containsName(live_tables, name)) {
            try skipped.append(gpa, try gpa.dupe(u8, name));
            continue;
        }
        const live_cols = try tableColumns(gpa, s, "main", name);
        defer freeNames(gpa, live_cols);
        const snap_cols = try tableColumns(gpa, s, "bk", name);
        defer freeNames(gpa, snap_cols);
        if (live_cols.len == 0 or !sameColumns(live_cols, snap_cols)) {
            try skipped.append(gpa, try gpa.dupe(u8, name));
            continue;
        }

        const qname = try quoteIdentAlloc(gpa, name);
        defer gpa.free(qname);

        // 快照行数（先数，用于汇报；也顺带确认快照表可读）
        const count_sql = try std.fmt.allocPrint(gpa, "SELECT COUNT(*) FROM bk.{s}", .{qname});
        defer gpa.free(count_sql);
        const snap_rows: u64 = blk: {
            if (try s.queryScalar(count_sql, &.{})) |v| {
                if (v.asI64()) |n| break :blk if (n > 0) @intCast(n) else 0;
            }
            break :blk 0;
        };

        const del_sql = try std.fmt.allocPrint(gpa, "DELETE FROM main.{s}", .{qname});
        defer gpa.free(del_sql);
        _ = try s.execute(del_sql, &.{});

        // 列清单（两侧同名，取当前库的列顺序）
        var cols_buf: std.ArrayList(u8) = .empty;
        defer cols_buf.deinit(gpa);
        for (live_cols, 0..) |col, i| {
            if (i > 0) try cols_buf.appendSlice(gpa, ", ");
            const qcol = try quoteIdentAlloc(gpa, col);
            defer gpa.free(qcol);
            try cols_buf.appendSlice(gpa, qcol);
        }
        const ins_sql = try std.fmt.allocPrint(gpa, "INSERT INTO main.{s} ({s}) SELECT {s} FROM bk.{s}", .{ qname, cols_buf.items, cols_buf.items, qname });
        defer gpa.free(ins_sql);
        _ = try s.execute(ins_sql, &.{});

        report.tables += 1;
        report.rows += snap_rows;
    }

    // 当前库独有的表：保留不动，只在 skipped 里提示
    for (live_tables) |name| {
        if (!containsName(snap_tables, name)) try skipped.append(gpa, try gpa.dupe(u8, name));
    }

    try sc.commit();
    report.skipped = try skipped.toOwnedSlice(gpa);
    return report;
}

/// SQL 标识符加双引号（内部 `"` 双写）。
fn quoteIdentAlloc(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, '"');
    for (name) |ch| {
        if (ch == '"') try out.append(gpa, '"');
        try out.append(gpa, ch);
    }
    try out.append(gpa, '"');
    return out.toOwnedSlice(gpa);
}

/// 某个 schema 下的用户表名（跳过 `sqlite_%` 内部表，按名排序）。
fn listUserTables(gpa: std.mem.Allocator, s: *Session, schema: []const u8) ![][]const u8 {
    const sql = try std.fmt.allocPrint(gpa, "SELECT name FROM {s}.sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name", .{schema});
    defer gpa.free(sql);
    const rows = try s.queryRows(sql, &.{});
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |n| gpa.free(n);
        out.deinit(gpa);
    }
    for (rows) |row| {
        const name = if (row.at(0)) |v| v.asText() orelse "" else "";
        if (name.len == 0) continue;
        try out.append(gpa, try gpa.dupe(u8, name));
    }
    return out.toOwnedSlice(gpa);
}

/// 表/视图的列名（按定义顺序）。
fn tableColumns(gpa: std.mem.Allocator, s: *Session, schema: []const u8, table: []const u8) ![][]const u8 {
    const qtable = try quoteIdentAlloc(gpa, table);
    defer gpa.free(qtable);
    const sql = try std.fmt.allocPrint(gpa, "PRAGMA {s}.table_info({s})", .{ schema, qtable });
    defer gpa.free(sql);
    const rows = try s.queryRows(sql, &.{});
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |n| gpa.free(n);
        out.deinit(gpa);
    }
    for (rows) |row| {
        const col = if (row.get("name")) |v| v.asText() orelse "" else "";
        if (col.len == 0) continue;
        try out.append(gpa, try gpa.dupe(u8, col));
    }
    return out.toOwnedSlice(gpa);
}

fn freeNames(gpa: std.mem.Allocator, names: []const []const u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

fn containsName(names: []const []const u8, target: []const u8) bool {
    for (names) |n| {
        if (std.ascii.eqlIgnoreCase(n, target)) return true;
    }
    return false;
}

fn sameColumns(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.ascii.eqlIgnoreCase(x, y)) return false;
    }
    return true;
}

// ───────────────────────────── 测试 ─────────────────────────────

test "SQL 字面量转义：单引号双写" {
    const a = std.testing.allocator;
    const q = try sqlQuoteAlloc(a, "O'Brien");
    defer a.free(q);
    try std.testing.expectEqualStrings("O''Brien", q);
}

test "SQLite：原生快照可重新打开且数据完整" {
    const a = std.testing.allocator;
    const sqlite = @import("zzig").sqlite;

    var dal = blk: {
        const xml =
            \\<EntityModel><Tables><Table Name="Bk" TableName="Bk_Item">
            \\  <Columns>
            \\    <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
            \\    <Column Name="Name" DataType="String" Length="50" />
            \\  </Columns>
            \\</Table></Tables></EntityModel>
        ;
        const m = try model.EntityModel.parse(a, xml);
        break :blk try @import("dal.zig").Dal.initWithModel(a, "Data Source=:memory:;Provider=SQLite", m);
    };
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();
    _ = try dal.syncSchema(&s);

    const t = try dal.table("Bk");
    _ = try t.insert(&s, &.{.{ .name = "Name", .value = .{ .text = "a'b" } }});

    const path = try @import("zzig").File.UniqueTempName(a, "bkvac", ".db");
    defer a.free(path);
    defer @import("zzig").File.DeleteQuiet(path);

    const size = try vacuumInto(&s, .sqlite, path);
    try std.testing.expect(size > 0);

    // 快照能被独立打开并读到数据
    var lib = try sqlite.Lib.load(a);
    defer lib.deinit();
    const db2 = try sqlite.Db.open(&lib, path);
    var s2 = session_mod.Session.init(a, .sqlite, db2);
    defer s2.deinit();
    const rows = try s2.queryRows("SELECT Name FROM Bk_Item", &.{});
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("a'b", rows[0].values[0].asText().?);
}

test "SQL 脚本：结构 + 数据，字面量安全" {
    const a = std.testing.allocator;
    const xml =
        \\<EntityModel><Tables><Table Name="Dump" TableName="Dump_Item">
        \\  <Columns>
        \\    <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
        \\    <Column Name="Name" DataType="String" Length="50" />
        \\    <Column Name="Flag" DataType="Boolean" />
        \\  </Columns>
        \\</Table></Tables></EntityModel>
    ;
    const m = try model.EntityModel.parse(a, xml);
    var dal = try @import("dal.zig").Dal.initWithModel(a, "Data Source=:memory:;Provider=SQLite", m);
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();
    _ = try dal.syncSchema(&s);

    const t = try dal.table("Dump");
    _ = try t.insert(&s, &.{
        .{ .name = "Name", .value = .{ .text = "O'Brien" } },
        .{ .name = "Flag", .value = .{ .boolean = true } },
    });
    _ = try t.insert(&s, &.{
        .{ .name = "Name", .value = .{ .text = "plain" } },
        .{ .name = "Flag", .value = .{ .boolean = false } },
    });

    const sql = try dumpSqlAlloc(a, &s, &dal.model, .sqlite, .{});
    defer a.free(sql);

    try std.testing.expect(std.mem.indexOf(u8, sql, "CREATE TABLE") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "DROP TABLE IF EXISTS") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "O''Brien") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "INSERT INTO") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql, "Dump_Item") != null);

    // 结构-only：不应出现 INSERT
    const ddl = try dumpSqlAlloc(a, &s, &dal.model, .sqlite, .{ .include_data = false });
    defer a.free(ddl);
    try std.testing.expect(std.mem.indexOf(u8, ddl, "INSERT INTO") == null);

    // only 过滤：不匹配的表一个都不导
    const empty = try dumpSqlAlloc(a, &s, &dal.model, .sqlite, .{ .only = &.{"NoSuchTable"} });
    defer a.free(empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "CREATE TABLE") == null);
}

test "非 SQLite 不支持原生快照（显式报错）" {
    const a = std.testing.allocator;
    const xml =
        \\<EntityModel><Tables><Table Name="X"><Columns><Column Name="Id" DataType="Int32" PrimaryKey="True" /></Columns></Table></Tables></EntityModel>
    ;
    const m = try model.EntityModel.parse(a, xml);
    var dal = try @import("dal.zig").Dal.initWithModel(a, "Data Source=:memory:;Provider=SQLite", m);
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();

    try std.testing.expectError(error.Unsupported, vacuumInto(&s, .mysql, "x.db"));

    // 备份校验同样只支持 SQLite
    try std.testing.expectError(error.Unsupported, verifyFile(a, .mysql, "x.db"));
}

test "备份校验：完好快照通过，垃圾文件与缺失文件都不放过" {
    const a = std.testing.allocator;
    const xml =
        \\<EntityModel><Tables><Table Name="Vk" TableName="Vk_Item"><Columns>
        \\  <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
        \\  <Column Name="Name" DataType="String" Length="50" />
        \\</Columns></Table></Tables></EntityModel>
    ;
    const m = try model.EntityModel.parse(a, xml);
    var dal = try @import("dal.zig").Dal.initWithModel(a, "Data Source=:memory:;Provider=SQLite", m);
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();
    _ = try dal.syncSchema(&s);
    const t = try dal.table("Vk");
    _ = try t.insert(&s, &.{.{ .name = "Name", .value = .{ .text = "x" } }});

    const snap = try @import("zzig").File.UniqueTempName(a, "bkver", ".db");
    defer a.free(snap);
    defer @import("zzig").File.DeleteQuiet(snap);
    _ = try vacuumInto(&s, .sqlite, snap);

    // 完好快照：结论 ok，且能数出用户表
    const good = try verifyFile(a, .sqlite, snap);
    defer a.free(good.integrity);
    try std.testing.expect(good.ok());
    try std.testing.expectEqual(@as(usize, 1), good.tables);
    const text = try good.describeAlloc(a);
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "完整性校验通过") != null);

    // 垃圾文件：文件头不对 → NotSqliteFile（不能让 SQLite 当空库「通过」）
    const junk = try @import("zzig").File.UniqueTempName(a, "bkjunk", ".db");
    defer a.free(junk);
    defer @import("zzig").File.DeleteQuiet(junk);
    try @import("zzig").File.WriteAll(junk, "this is not a sqlite database file");
    try std.testing.expectError(error.NotSqliteFile, verifyFile(a, .sqlite, junk));

    // 缺失文件：必须报 FileNotFound（不能被「打开即新建空库」骗成 ok）
    const absent = try std.fmt.allocPrint(a, "{s}.absent", .{junk});
    defer a.free(absent);
    try std.testing.expectError(error.FileNotFound, verifyFile(a, .sqlite, absent));
}

test "备份还原：快照内容回写当前库（跳过快照独有/当前库独有/列不一致的表）" {
    const a = std.testing.allocator;
    const sqlite = @import("zzig").sqlite;

    var lib = try sqlite.Lib.load(a);
    defer lib.deinit();
    const db = try sqlite.Db.open(&lib, ":memory:");
    var s = session_mod.Session.init(a, .sqlite, db);
    defer s.deinit();

    _ = try s.execute("CREATE TABLE Main_T (Id INTEGER PRIMARY KEY, Name TEXT)", &.{});
    _ = try s.execute("INSERT INTO Main_T (Id, Name) VALUES (1, 'kept'), (2, 'kept2')", &.{});
    _ = try s.execute("CREATE TABLE Only_Snap (X TEXT)", &.{});
    _ = try s.execute("INSERT INTO Only_Snap (X) VALUES ('s')", &.{});
    _ = try s.execute("CREATE TABLE Diff_Cols (A TEXT)", &.{});
    _ = try s.execute("INSERT INTO Diff_Cols (A) VALUES ('x')", &.{});

    const snap = try @import("zzig").File.UniqueTempName(a, "bkrest", ".db");
    defer a.free(snap);
    defer @import("zzig").File.DeleteQuiet(snap);
    _ = try vacuumInto(&s, .sqlite, snap);

    // 快照之后：改数据 + 加行 + 删一张快照有的表 + 改一张表的列 + 加一张快照没有的表
    _ = try s.execute("UPDATE Main_T SET Name = 'changed' WHERE Id = 1", &.{});
    _ = try s.execute("INSERT INTO Main_T (Id, Name) VALUES (3, 'added')", &.{});
    _ = try s.execute("DROP TABLE Only_Snap", &.{});
    _ = try s.execute("ALTER TABLE Diff_Cols ADD COLUMN B TEXT", &.{});
    _ = try s.execute("CREATE TABLE Only_Live (Y TEXT)", &.{});

    const report = try restoreFromSnapshot(a, &s, .sqlite, snap);
    defer {
        for (report.skipped) |n| a.free(n);
        a.free(report.skipped);
    }
    // 只有 Main_T 两侧列一致 → 回填 2 行
    try std.testing.expectEqual(@as(usize, 1), report.tables);
    try std.testing.expectEqual(@as(u64, 2), report.rows);
    // 跳过：Only_Snap（快照独有）+ Diff_Cols（列不一致）+ Only_Live（当前库独有）
    try std.testing.expectEqual(@as(usize, 3), report.skipped.len);

    // 数据回到快照那一刻：'changed'/'added' 都不在
    const rows = try s.queryRows("SELECT Id, Name FROM Main_T ORDER BY Id", &.{});
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("kept", rows[0].get("Name").?.asText().?);
    try std.testing.expectEqualStrings("kept2", rows[1].get("Name").?.asText().?);

    // 坏快照 / 非 SQLite / 事务中调用 都明确拒绝
    const junk2 = try @import("zzig").File.UniqueTempName(a, "bkjunk2", ".db");
    defer a.free(junk2);
    defer @import("zzig").File.DeleteQuiet(junk2);
    try @import("zzig").File.WriteAll(junk2, "this is not a sqlite database file");
    try std.testing.expectError(error.NotSqliteFile, restoreFromSnapshot(a, &s, .sqlite, junk2));
    try std.testing.expectError(error.Unsupported, restoreFromSnapshot(a, &s, .mysql, snap));

    _ = try s.beginTransaction(.default);
    try std.testing.expectError(error.InTransaction, restoreFromSnapshot(a, &s, .sqlite, snap));
    _ = try s.rollback(true);
}
