//! 连接规格（Connection Spec）：把「数据库类型 + 主机 + 端口 + 库名 + 账号 + 密码」这类
//! **表单参数**在连接串与结构体之间互转，并提供可选数据库类型清单与轻量探活。
//!
//! 为什么放在公共库：切库/连接管理面板每个项目都要一份（本项目之前写在
//! `HlktechFenLiu/zig/src/controllers/db_config.zig` 里），属于「同一逻辑第二份」→ 下沉。
//!
//! 与 [`parseConnectionString`] 对称：那个负责「串 → 字段」，这里负责「字段 → 串」。
//! 口径对齐 C# `DH.NCode`：`Provider=MySQL;Server=..;Port=..;Database=..;Uid=..;Pwd=..`；
//! SQLite 走 `Data Source=<路径>;Provider=SQLite`。

const std = @import("std");
const dal = @import("dal.zig");
const dialect = @import("dialect.zig");

const DatabaseKind = dialect.DatabaseKind;

/// 一条连接的**表单字段**（页面直接按这个填）。
pub const Fields = struct {
    /// `Provider=` 的文本（大小写不敏感，见 [`Providers`]）
    provider: []const u8 = "SQLite",
    server: []const u8 = "",
    port: u16 = 0,
    database: []const u8 = "",
    user: []const u8 = "",
    password: []const u8 = "",
    /// SQLite 文件路径（相对路径由调用方按自己的站点根转绝对）
    data_source: []const u8 = "",
};

/// 可选数据库类型（面板下拉框直接用它，避免每个项目自己抄一份）。
pub const ProviderInfo = struct {
    /// 界面显示名
    label: []const u8,
    /// 写进连接串 `Provider=` 的值
    provider: []const u8,
    default_port: u16,
    /// `false` = 嵌入式（SQLite），只有文件路径没有主机/账号
    server_based: bool,
};

/// 常用数据库类型（顺序＝下拉框顺序）。新增方言时**加在这里**，不用改各项目。
pub const providers = [_]ProviderInfo{
    .{ .label = "SQLite（本地文件，默认）", .provider = "SQLite", .default_port = 0, .server_based = false },
    .{ .label = "MySQL / MariaDB", .provider = "MySQL", .default_port = 3306, .server_based = true },
    // WodenBase：MySQL 协议族（方言/驱动复用 MySQL；版本串带 wodenbase 时自动开 RETURNING 等扩展）
    .{ .label = "WodenBase（MySQL 协议）", .provider = "WodenBase", .default_port = 8738, .server_based = true },
    .{ .label = "PostgreSQL", .provider = "PostgreSQL", .default_port = 5432, .server_based = true },
    .{ .label = "人大金仓 KingBase", .provider = "Kingbase", .default_port = 54321, .server_based = true },
    .{ .label = "瀚高 HighGo", .provider = "HighGo", .default_port = 5866, .server_based = true },
    .{ .label = "海量 VastBase", .provider = "VastBase", .default_port = 5432, .server_based = true },
    .{ .label = "达梦 Dameng", .provider = "Dameng", .default_port = 5236, .server_based = true },
    .{ .label = "SQL Server", .provider = "SqlServer", .default_port = 1433, .server_based = true },
    .{ .label = "Oracle", .provider = "Oracle", .default_port = 1521, .server_based = true },
    .{ .label = "DB2", .provider = "DB2", .default_port = 50000, .server_based = true },
    .{ .label = "SurrealDB（WebSocket /rpc）", .provider = "SurrealDB", .default_port = 8000, .server_based = true },
};

/// 按 `Provider=` 文本查信息（大小写不敏感）；未知类型返回一个「按服务器型」的兜底项。
pub fn providerInfo(name: []const u8) ProviderInfo {
    for (providers) |p| {
        if (std.ascii.eqlIgnoreCase(p.provider, name)) return p;
    }
    return .{ .label = name, .provider = name, .default_port = 0, .server_based = !std.ascii.eqlIgnoreCase(name, "SQLite") };
}

/// 是否嵌入式（SQLite）。
pub fn isEmbedded(f: Fields) bool {
    return !providerInfo(f.provider).server_based;
}

/// 连接串字段里**不允许出现 `;`**：连接串按 `;` 分段且无转义语法，
/// 用户可控字段会注入额外参数（典型 `;AllowLoadLocalInfile=true`）。
/// 口令含分号在企业库上合法，但这里只能明确拒绝（比默默拼进去行为诡异安全）。
pub const UnsafeField = struct { name: []const u8, value: []const u8 };

pub fn unsafeField(f: Fields) ?UnsafeField {
    const items = [_]UnsafeField{
        .{ .name = "主机", .value = f.server },
        .{ .name = "数据库名", .value = f.database },
        .{ .name = "账号", .value = f.user },
        .{ .name = "密码", .value = f.password },
        .{ .name = "数据库文件", .value = f.data_source },
    };
    for (items) |item| {
        if (std.mem.indexOfScalar(u8, item.value, ';') != null) return item;
    }
    return null;
}

/// 字段 → 连接串。`port == 0` 用该类型的默认端口。
/// 嵌入式（SQLite）且路径为空 → 返回 `""`（= 调用方走默认库文件，与配置层语义一致）。
pub fn formatConnectionString(alloc: std.mem.Allocator, f: Fields) ![]const u8 {
    if (isEmbedded(f)) {
        const path = if (f.data_source.len > 0) f.data_source else f.database;
        if (path.len == 0) return "";
        return std.fmt.allocPrint(alloc, "Data Source={s};Provider=SQLite", .{path});
    }
    const info = providerInfo(f.provider);
    const port: u16 = if (f.port > 0) f.port else info.default_port;
    return std.fmt.allocPrint(
        alloc,
        "Provider={s};Server={s};Port={d};Database={s};Uid={s};Pwd={s}",
        .{ info.provider, f.server, port, f.database, f.user, f.password },
    );
}

/// 校验字段是否足够建串（返回可读原因，`null` = 通过）。嵌入式只允许留空。
pub fn validate(f: Fields) ?[]const u8 {
    if (isEmbedded(f)) return null;
    if (f.server.len == 0) return "请填写数据库主机（IP 或域名）";
    if (f.database.len == 0) return "请填写数据库名";
    if (f.user.len == 0) return "请填写数据库账号";
    return null;
}

/// 轻量探活：连一下 + `select 1` + 取版本号（不需要业务模型，用空模型建 Dal）。
/// 返回版本文本（arena 分配）；失败返回错误，由调用方转成自己的文案。
pub fn ping(alloc: std.mem.Allocator, conn_str: []const u8) ![]const u8 {
    var model = try @import("model.zig").EntityModel.parse(alloc, "<EntityModel><Tables/></EntityModel>");
    errdefer model.deinit();
    var d = try dal.Dal.initWithModel(alloc, conn_str, model);
    defer d.deinit();

    var session = try d.openSession();
    defer session.deinit();

    // SurrealDB 是 SurrealQL（没有 `select 1` / `select version()`）：
    // 探活用 `RETURN true`，版本走 HTTP `GET /version`。
    if (d.opts.provider == .surreal) {
        _ = try session.queryScalar("RETURN true", &.{});
        const conn = switch (session.driver) {
            .surreal => |*c| c,
            else => unreachable,
        };
        const raw = try conn.serverVersionAlloc(alloc);
        if (raw.len > 0) return raw;
        alloc.free(raw);
        return alloc.dupe(u8, "(已连通，未取到版本号)");
    }

    _ = try session.queryScalar("select 1", &.{});
    const version_sql = switch (d.opts.provider) {
        .sqlite => "select sqlite_version()",
        else => "select version()",
    };
    if (try session.queryScalar(version_sql, &.{})) |value| {
        if (value.asText()) |text| return alloc.dupe(u8, text);
    }
    return alloc.dupe(u8, "(已连通，未取到版本号)");
}

test "formatConnectionString：官方类型与默认端口" {
    const a = std.testing.allocator;

    const sqlite = try formatConnectionString(a, .{ .provider = "SQLite", .data_source = "G:/x/dh.db" });
    defer a.free(sqlite);
    try std.testing.expectEqualStrings("Data Source=G:/x/dh.db;Provider=SQLite", sqlite);

    const empty = try formatConnectionString(a, .{ .provider = "sqlite" });
    try std.testing.expectEqualStrings("", empty);

    const mysql = try formatConnectionString(a, .{
        .provider = "mysql",
        .server = "10.0.0.5",
        .database = "hlk",
        .user = "root",
        .password = "p",
    });
    defer a.free(mysql);
    try std.testing.expectEqualStrings("Provider=MySQL;Server=10.0.0.5;Port=3306;Database=hlk;Uid=root;Pwd=p", mysql);

    const kingbase = try formatConnectionString(a, .{
        .provider = "Kingbase",
        .server = "10.0.0.6",
        .database = "hlk",
        .user = "u",
        .password = "p",
    });
    defer a.free(kingbase);
    try std.testing.expect(std.mem.indexOf(u8, kingbase, "Port=54321") != null);

    // 生成的串必须能被解析回来（对称性）
    var opts = try dal.parseConnectionString(a, kingbase);
    defer opts.deinit(a);
    try std.testing.expectEqual(DatabaseKind.kingbase, opts.provider);
}

test "unsafeField：分号注入被拦" {
    try std.testing.expect(unsafeField(.{ .provider = "MySQL", .server = "h", .database = "d", .user = "u", .password = "a;AllowLoadLocalInfile=true" }) != null);
    try std.testing.expect(unsafeField(.{ .provider = "MySQL", .server = "h", .database = "d", .user = "u", .password = "ok" }) == null);
}

/// 连接串脱敏：把账号/口令的值替换成 `***`（日志、面板展示用，**不改变键名与其它段**）。
/// 各项目原先各写一份 → 下沉到这里。
pub fn sanitizeConnectionString(alloc: std.mem.Allocator, conn_str: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var rest = conn_str;
    while (rest.len > 0) {
        const end = std.mem.indexOfScalar(u8, rest, ';') orelse rest.len;
        const pair = rest[0..end];
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
            const key = std.mem.trim(u8, pair[0..eq], " \t");
            if (isSecretKey(key)) {
                try out.appendSlice(alloc, pair[0..eq]);
                try out.appendSlice(alloc, "=***");
            } else {
                try out.appendSlice(alloc, pair);
            }
        } else {
            try out.appendSlice(alloc, pair);
        }
        if (end < rest.len) try out.append(alloc, ';');
        rest = if (end < rest.len) rest[end + 1 ..] else "";
    }
    return out.toOwnedSlice(alloc);
}

/// 该键的值是否属于敏感信息（口令 / 账号）。
fn isSecretKey(key: []const u8) bool {
    const secrets = [_][]const u8{ "Pwd", "Password", "Uid", "User", "UserID", "User Id", "UserId", "Username", "Token" };
    for (secrets) |s| {
        if (std.ascii.eqlIgnoreCase(key, s)) return true;
    }
    return false;
}

test "sanitizeConnectionString：口令与账号被脱敏，其余保留" {
    const a = std.testing.allocator;
    const raw = "Provider=MySQL;Server=10.0.0.5;Port=3306;Database=hlk;Uid=root;Pwd=secret";
    const masked = try sanitizeConnectionString(a, raw);
    defer a.free(masked);
    try std.testing.expect(std.mem.indexOf(u8, masked, "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, masked, "Uid=***") != null);
    try std.testing.expect(std.mem.indexOf(u8, masked, "Pwd=***") != null);
    try std.testing.expect(std.mem.indexOf(u8, masked, "Server=10.0.0.5") != null);
}
