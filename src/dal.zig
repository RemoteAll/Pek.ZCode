//! 连接与结构迁移（对应 DH.NCode `DAL` / Rust `Pek.RCode/src/dal.rs` 的第一轮子集）。
//!
//! - 连接串与 XCode 一致：`Data Source=..\Data\DG.db;Provider=SQLite;ShowSql=false;Migration=On`
//! - `syncSchema` 只做**增量安全**动作：缺表建表、缺列补列、缺索引建索引；
//!   **不删列、不改列类型、不删索引**（C# 的 `Full` 档删除/改列本轮未实现，显式报告）
//! - 迁移档位：`Off` 不做任何 DDL、`ReadOnly` 只生成不执行、`On`/`Full` 执行增量

const std = @import("std");
const model = @import("model.zig");
const EntityModel = model.EntityModel;
const Migration = model.Migration;
const dialect = @import("dialect.zig");
const DatabaseKind = dialect.DatabaseKind;
const sqlite = @import("zzig").sqlite;
const mysql = @import("zzig").mysql;
const postgres = @import("zzig").postgres;
const tds = @import("zzig").tds;
const tdengine = @import("zzig").tdengine;
const influxdb = @import("zzig").influxdb;
const clickhouse = @import("zzig").clickhouse;
const surreal = @import("zzig").surreal;
const mongodb = @import("zzig").mongodb;
const session_mod = @import("session.zig");
const Session = session_mod.Session;
const dbtable = @import("dbtable.zig");
const TableRef = dbtable.TableRef;
const readwrite = @import("readwrite.zig");
const shards = @import("shards.zig");
const interceptor = @import("interceptor.zig");
const pool = @import("pool.zig");
const sqlbuild = @import("sqlbuild.zig");
const Value = @import("zzig").db.Value;

pub const ConnectionOptions = struct {
    provider: DatabaseKind = .sqlite,
    data_source: []const u8 = "",
    migration: ?Migration = null,
    /// 连接串 `ShowSQL=True/False`：`null` = 未指定，跟随全局 `Setting.show_sql`
    show_sql: ?bool = null,
    read_only: bool = false,
    pooling: ?bool = null,
    /// MySQL 专属（`Provider=MySQL` 时才用）：服务器 / 端口 / 账号 / 库名
    server: []const u8 = "",
    port: u16 = 3306,
    user: []const u8 = "",
    password: []const u8 = "",
    database: []const u8 = "",
    /// SQL Server 命名管道路径（`\\.\pipe\...`）。非空时忽略 server/port——LocalDB 只能走管道。
    pipe_name: []const u8 = "",
    /// MySQL TLS 档位（`SslMode`）：缺省 `preferred`（服务端支持就加密）
    ssl_mode: mysql.SslMode = .preferred,
    /// 根证书文件（`SslCa`/`CertificateFile`），`verify_ca`/`verify_full` 用；空 = 系统根证书
    ssl_ca: []const u8 = "",
    /// 压缩协议（`Compression=True`）：缺省关闭（与 MySqlConnector 的 `UseCompression` 缺省一致）
    compress: bool = false,
    // ── SQLite 并发设置（对应 PRAGMA；MySQL/PG 忽略）────────
    /// `JournalMode=WAL|DELETE|MEMORY|OFF`：默认就是 **`WAL`**（最快档位，调用方不需要再配）。
    ///
    /// 文件库实测（2026-11-19，`zig build bench`，ReleaseFast）：
    /// 单次写 WAL+NORMAL **94.76 µs** / DELETE+FULL **3086.89 µs** / DELETE+NORMAL **4731.96 µs**；
    /// 写事务期间并发读：WAL 通 **3047** 次（3.92 µs/次），DELETE 只通 **25** 次且单次 **36 ms**。
    ///
    /// ⚠ **纠正旧注释**：这里曾写「实测…单行一事务下 WAL 反而慢 2×」并据此把 WAL 排除在默认之外。
    /// 该结论作废 —— 旧记录未标明文件库/内存库（内存库上 `journal_mode` 无意义，SQLite 直接忽略），
    /// 而今日在明确标注**文件库 + 三档对比**下反复测到 WAL 快 32 倍。以文件库实测为准。
    ///
    /// 网络盘（SMB/NFS 不支持共享内存文件）请显式传 `JournalMode=DELETE`；
    /// WAL 设置失败时只留痕不中断，SQLite 保持原生行为。
    journal_mode: ?[]const u8 = null,
    /// `Synchronous=Normal|Full|Off`（也认 0/1/2）：`null` = 未指定（实际生效值见 `effectiveSynchronous`）
    synchronous: ?[]const u8 = null,
    /// `CacheSize=-64000`：`null` = 用库默认（负数=KB，正数=页数）
    cache_size: ?i32 = null,
    // ── InfluxDB 专属（`Provider=InfluxDB` 时才用）───────────
    /// v2 令牌（`Token=`；也可写 `Password=`）
    token: []const u8 = "",
    /// v2 组织（`Org=` / `Organization=`）
    org: []const u8 = "",
    /// v2 桶（`Bucket=`）。配了 bucket 就走 v2，否则走 v1 的 `Database`
    bucket: []const u8 = "",
    /// MongoDB 鉴权库（`AuthSource=`；空 = 用 `Database`，惯例是 `admin`）
    auth_source: []const u8 = "",
    /// HTTP 驱动（TDengine / InfluxDB）的请求超时（毫秒；0 = 不限）
    timeout_ms: u64 = 30_000,
    /// `MapTo=<连接名>`：本连接是另一个连接的**别名**（C# `DH.NCode` 的多库写法，
    /// 例 `DH = "MapTo=Pek"` 表示两者指向同一个库）。非空时其它字段无意义，
    /// 由 `Dal.attachConnection` 解析（支持链式，最多 8 跳，检测循环）。
    map_to: ?[]const u8 = null,
    /// 未识别的键值（原样保留，便于诊断/向前兼容）
    extra: []model.KeyValue = &.{},

    /// 释放自持内存（`data_source` / MySQL 字段 / `extra`）。
    pub fn deinit(self: *ConnectionOptions, gpa: std.mem.Allocator) void {
        if (self.data_source.len > 0) gpa.free(self.data_source);
        if (self.server.len > 0) gpa.free(self.server);
        // 命名管道名是 `parseConnectionString` 里 dupe 出来的（`Server=np:\\.\pipe\...`）
        if (self.pipe_name.len > 0) gpa.free(self.pipe_name);
        if (self.user.len > 0) gpa.free(self.user);
        if (self.password.len > 0) gpa.free(self.password);
        if (self.database.len > 0) gpa.free(self.database);
        if (self.ssl_ca.len > 0) gpa.free(self.ssl_ca);
        if (self.token.len > 0) gpa.free(self.token);
        if (self.org.len > 0) gpa.free(self.org);
        if (self.bucket.len > 0) gpa.free(self.bucket);
        if (self.auth_source.len > 0) gpa.free(self.auth_source);
        if (self.map_to) |v| gpa.free(v);
        self.map_to = null;
        if (self.extra.len > 0) gpa.free(self.extra);
        if (self.journal_mode) |v| gpa.free(v);
        if (self.synchronous) |v| gpa.free(v);
        self.journal_mode = null;
        self.synchronous = null;
        self.data_source = "";
        self.server = "";
        self.user = "";
        self.password = "";
        self.database = "";
        self.ssl_ca = "";
        self.pipe_name = "";
        self.token = "";
        self.org = "";
        self.bucket = "";
        self.auth_source = "";
        self.extra = &.{};
    }

    /// 实际生效的 `journal_mode`：**未显式指定时取最快的 `WAL`**（调用方不需要再配）。
    ///
    /// 为什么不把字段默认值直接写成 `"WAL"`：`deinit` 会对非 null 的字段 `gpa.free`，
    /// 而字面量是静态字符串 —— free 它会直接崩溃（本轮真的这样把一批单测搞挂了）。
    /// 所以字段保持 `null` = 「调用方没指定」，默认档位在这里映射。
    pub fn effectiveJournalMode(self: ConnectionOptions) []const u8 {
        return self.journal_mode orelse "WAL";
    }

    /// 实际生效的 `synchronous`：未显式指定时取与 WAL 配套的 `NORMAL`
    pub fn effectiveSynchronous(self: ConnectionOptions) []const u8 {
        return self.synchronous orelse "NORMAL";
    }
};

/// 按连接名生成默认 SQLite 连接串（**未配置连接串时的回退**）。
///
/// 对齐 C# `DH.NCode/DataAccessLayer/DAL.cs:108-129` 的既有行为：
///
/// ```csharp
/// if (!css.ContainsKey(connName)) {
///     // 连接名只允许字母数字与 "-_."
///     if (connName.Any(c => !Char.IsLetterOrDigit(c) && !_symbols.Contains(c)))
///         throw new XCodeException($"非法连接名[{connName}]");
///     var connstr = "Data Source=" + cfg.DataPath.CombinePath(connName + ".db");
///     if (set.Migration <= Migration.On) connstr += ";Migration=On";
///     AddConnStr(connName, connstr, null, "SQLite");
/// }
/// ```
///
/// 即：**任何连接名只要配置里没有，就自动落到 `{data_dir}/{connName}.db` 的 SQLite**；
/// 只有「配了但值为空串」才报错（本函数在那种情况下由调用方判断，因为 Zig 侧没有配置中心）。
///
/// - 连接名只允许字母 / 数字 / `-` / `_` / `.`（与 C# `_symbols = "-_."` 一致），否则 `InvalidConnName`；
/// - `data_dir` 对应 C# 的 `Setting.DataPath`（默认 `Data`）；
/// - **不创建目录**（`Dal` 无 `io`）：调用方负责 `Dir.createDirPath`，否则 SQLite 打开会失败。
pub fn defaultSqliteConnStr(
    allocator: std.mem.Allocator,
    conn_name: []const u8,
    data_dir: []const u8,
) error{ InvalidConnName, OutOfMemory }![]u8 {
    const name = std.mem.trim(u8, conn_name, " \t\r\n");
    if (name.len == 0) return error.InvalidConnName;
    for (name) |c| {
        const ok = std.ascii.isAlphabetic(c) or std.ascii.isDigit(c) or c == '-' or c == '_' or c == '.';
        if (!ok) return error.InvalidConnName;
    }

    const dir = std.mem.trim(u8, data_dir, " \t\r\n");
    if (dir.len == 0) {
        return std.fmt.allocPrint(allocator, "Data Source={s}.db;Provider=SQLite;Migration=On", .{name});
    }
    return std.fmt.allocPrint(allocator, "Data Source={s}/{s}.db;Provider=SQLite;Migration=On", .{ dir, name });
}

/// 解析连接串（键名忽略大小写，值保留原样）。
///
/// 认得的键：`Provider` / `Data Source`（别名 `DataSource`/`Filename`）/
/// `Migration` / `ShowSql` / `Readonly` / `Pooling`；其余键进 `extra`。
/// 从连接串里取 `MapTo=<连接名>`（键名大小写不敏感；C# `DH.NCode` 的多库别名写法）。
/// 不需要分配：返回值指向 `conn_str` 内部，调用方保证 `conn_str` 存活即可。
pub fn mapToOf(conn_str: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, conn_str, ';');
    while (it.next()) |segment_raw| {
        const segment = std.mem.trim(u8, segment_raw, " \t\r\n");
        const eq = std.mem.indexOfScalar(u8, segment, '=') orelse continue;
        const key = std.mem.trim(u8, segment[0..eq], " \t\r\n");
        if (!std.ascii.eqlIgnoreCase(key, "MapTo") and !std.ascii.eqlIgnoreCase(key, "Map To")) continue;
        const val = std.mem.trim(u8, segment[eq + 1 ..], " \t\r\n");
        return if (val.len > 0) val else null;
    }
    return null;
}

pub fn parseConnectionString(gpa: std.mem.Allocator, conn_str: []const u8) !ConnectionOptions {
    var opts = ConnectionOptions{};
    // 任何中途失败都要把已复制的字段还回去（`deinit` 对空字段是安全的）
    errdefer opts.deinit(gpa);
    var extra: std.ArrayList(model.KeyValue) = .empty;
    errdefer extra.deinit(gpa);

    var it = std.mem.splitScalar(u8, conn_str, ';');
    while (it.next()) |segment_raw| {
        const segment = std.mem.trim(u8, segment_raw, " \t\r\n");
        if (segment.len == 0) continue;
        const eq_pos = std.mem.indexOfScalar(u8, segment, '=') orelse continue;
        const key = std.mem.trim(u8, segment[0..eq_pos], " \t\r\n");
        const value = std.mem.trim(u8, segment[eq_pos + 1 ..], " \t\r\n");
        if (std.ascii.eqlIgnoreCase(key, "Provider")) {
            opts.provider = DatabaseKind.fromProvider(value) orelse return error.Unsupported;
        } else if (std.ascii.eqlIgnoreCase(key, "MapTo") or std.ascii.eqlIgnoreCase(key, "Map To")) {
            // 别名连接：值是**另一个连接名**（不是连接串），语义在 attachConnection 里解析
            opts.map_to = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Data Source") or
            std.ascii.eqlIgnoreCase(key, "DataSource") or
            std.ascii.eqlIgnoreCase(key, "Filename") or
            std.ascii.eqlIgnoreCase(key, "DataBase"))
        {
            // **必须复制**：连接串通常来自临时缓冲，Dal 生命周期远长于它
            opts.data_source = try gpa.dupe(u8, value);
            if (std.ascii.eqlIgnoreCase(key, "DataBase")) {
                opts.database = try gpa.dupe(u8, value);
            }
        } else if (std.ascii.eqlIgnoreCase(key, "Server") or std.ascii.eqlIgnoreCase(key, "Host")) {
            // ADO.NET 习惯：`Server=np:\\.\pipe\...` 表示走命名管道（LocalDB 专用）
            if (std.ascii.startsWithIgnoreCase(value, "np:") or std.ascii.startsWithIgnoreCase(value, "\\\\.\\pipe\\")) {
                opts.pipe_name = try gpa.dupe(u8, value);
                opts.server = try gpa.dupe(u8, "(pipe)");
            } else {
                opts.server = try gpa.dupe(u8, value);
            }
        } else if (std.ascii.eqlIgnoreCase(key, "Pipe") or std.ascii.eqlIgnoreCase(key, "PipeName")) {
            opts.pipe_name = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Port")) {
            opts.port = std.fmt.parseInt(u16, value, 10) catch 3306;
        } else if (std.ascii.eqlIgnoreCase(key, "Uid") or std.ascii.eqlIgnoreCase(key, "User") or
            std.ascii.eqlIgnoreCase(key, "User Id") or std.ascii.eqlIgnoreCase(key, "UserId") or
            std.ascii.eqlIgnoreCase(key, "UserID") or std.ascii.eqlIgnoreCase(key, "Username"))
        {
            opts.user = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Pwd") or std.ascii.eqlIgnoreCase(key, "Password")) {
            opts.password = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "SslMode") or std.ascii.eqlIgnoreCase(key, "Ssl Mode") or
            std.ascii.eqlIgnoreCase(key, "SSLMode"))
        {
            // 认不出的取值不能静默当成缺省：那是「以为加密实际明文」的根源
            opts.ssl_mode = mysql.SslMode.parse(value) orelse {
                std.debug.print(
                    "[zcode] 连接串 SslMode={s} 无法识别（可用：None/Disabled/Preferred/Required/VerifyCA/VerifyFull）\n",
                    .{value},
                );
                return error.InvalidSslMode;
            };
        } else if (std.ascii.eqlIgnoreCase(key, "SslCa") or std.ascii.eqlIgnoreCase(key, "Ssl CA") or
            std.ascii.eqlIgnoreCase(key, "CertificateFile") or std.ascii.eqlIgnoreCase(key, "SslCert"))
        {
            opts.ssl_ca = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Compression") or std.ascii.eqlIgnoreCase(key, "Compress") or
            std.ascii.eqlIgnoreCase(key, "UseCompression"))
        {
            opts.compress = parseBool(value);
        } else if (std.ascii.eqlIgnoreCase(key, "Migration")) {
            opts.migration = Migration.parse(value);
        } else if (std.ascii.eqlIgnoreCase(key, "ShowSql")) {
            opts.show_sql = parseBool(value);
        } else if (std.ascii.eqlIgnoreCase(key, "Readonly") or std.ascii.eqlIgnoreCase(key, "ReadOnly")) {
            opts.read_only = parseBool(value);
        } else if (std.ascii.eqlIgnoreCase(key, "Pooling")) {
            opts.pooling = parseBool(value);
        } else if (std.ascii.eqlIgnoreCase(key, "JournalMode")) {
            opts.journal_mode = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Synchronous")) {
            // 允许 0/1/2 数字写法（SQLite 原生约定）与 OFF/NORMAL/FULL 文本
            opts.synchronous = try gpa.dupe(u8, if (std.mem.eql(u8, value, "0"))
                "OFF"
            else if (std.mem.eql(u8, value, "1"))
                "NORMAL"
            else if (std.mem.eql(u8, value, "2"))
                "FULL"
            else
                value);
        } else if (std.ascii.eqlIgnoreCase(key, "CacheSize")) {
            opts.cache_size = std.fmt.parseInt(i32, value, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(key, "Token")) {
            // InfluxDB v2 令牌（`Authorization: Token xxx`）
            opts.token = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Org") or std.ascii.eqlIgnoreCase(key, "Organization")) {
            opts.org = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Bucket")) {
            opts.bucket = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "AuthSource")) {
            // MongoDB 鉴权库（缺省用 Database，惯例 admin）
            opts.auth_source = try gpa.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(key, "Timeout") or std.ascii.eqlIgnoreCase(key, "TimeoutMs")) {
            // HTTP 驱动（TDengine / InfluxDB）的请求超时（毫秒）
            opts.timeout_ms = std.fmt.parseInt(u64, value, 10) catch opts.timeout_ms;
        } else {
            try extra.append(gpa, .{ .key = key, .value = value });
        }
    }
    opts.extra = try extra.toOwnedSlice(gpa);
    return opts;
}

fn parseBool(v: []const u8) bool {
    return std.ascii.eqlIgnoreCase(v, "true") or std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "yes");
}

/// 测试用：在临时目录下生成一个唯一库文件路径（调用方负责 free + 删文件）。
fn tempDbPath(a: std.mem.Allocator, tag: []const u8) ![]u8 {
    return @import("zzig").File.UniqueTempName(a, tag, ".db");
}

pub const SchemaReport = struct {
    tables_created: usize = 0,
    columns_added: usize = 0,
    indexes_created: usize = 0,
    tables_skipped: usize = 0,
    /// 仅 `Migration=Full`：删除模型里已不存在的列
    columns_dropped: usize = 0,
    /// 仅 `Migration=Full`：删除模型里已不存在的索引
    indexes_dropped: usize = 0,
    /// 仅 `Migration=Full`：改了类型/长度的列（SQLite 走整表重建）
    columns_altered: usize = 0,
    /// 生成但未执行（`Migration=ReadOnly`）
    executed: bool = true,

    pub fn describeAlloc(self: SchemaReport, gpa: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(
            gpa,
            "结构同步：建表 {d} / 补列 {d} / 改列 {d} / 建索引 {d} / 删列 {d} / 删索引 {d} / 跳过 {d}{s}",
            .{
                self.tables_created,  self.columns_added,   self.columns_altered,
                self.indexes_created, self.columns_dropped, self.indexes_dropped,
                self.tables_skipped,
                if (self.executed) "" else "（只读：未执行）",
            },
        );
    }
};

// ── 服务端版本探测的打包编码（供 `Dal.probe_code` 用）──────────────────────

const probe_unset: u64 = 0;
const probe_failed: u64 = 1;

/// `[flavor:8][major:16][minor:16][patch:16]` + 1（让 0 永远留给「未探测」）。
fn packServerVersion(v: dialect.ServerVersion) u64 {
    const flavor: u64 = @backingInt(v.flavor) & 0xFF;
    return 1 + (flavor << 48) + (@as(u64, v.major) << 32) + (@as(u64, v.minor) << 16) + @as(u64, v.patch);
}

fn unpackServerVersion(code: u64) ?dialect.ServerVersion {
    if (code < 2) return null;
    const raw = code - 1;
    return .{
        .major = @intCast((raw >> 32) & 0xFFFF),
        .minor = @intCast((raw >> 16) & 0xFFFF),
        .patch = @intCast(raw & 0xFFFF),
        .flavor = @fromBackingInt(@intCast(@as(u8, @intCast((raw >> 48) & 0xFF)))),
    };
}

pub const Dal = struct {
    gpa: std.mem.Allocator,
    model: EntityModel,
    opts: ConnectionOptions,
    /// SQLite 动态库句柄（`Provider=MySQL` 时为 null，MySQL 走纯协议不需外部库）
    lib: ?sqlite.Lib = null,
    /// DuckDB 动态库句柄（`Provider=DuckDB` 时用；生命周期与 Dal 一致）
    duck_lib: ?@import("zzig").duckdb.Lib = null,
    /// Oracle OCI 动态库句柄（`Provider=Oracle` 时用；生命周期与 Dal 一致）
    oracle_lib: ?@import("zzig").oracle.Lib = null,
    /// ODBC 驱动管理器句柄（Access / SqlCe / DB2 / HANA / Firebird / 达梦 / IRIS）
    odbc_lib: ?@import("zzig").odbc.Lib = null,
    /// 整表实体缓存注册表（写操作后按表名使缓存失效）
    cache_hooks: std.ArrayListUnmanaged(CacheHook) = .empty,
    /// 读写分离策略（忽略表 / 全局切主库）
    strategy: readwrite.Strategy,
    /// 只读副本（从库）连接参数；为空时读操作走主库
    replicas: std.ArrayListUnmanaged(ConnectionOptions) = .empty,
    /// 副本轮询下标
    rr_index: usize = 0,
    /// 分表策略注册表（按模型表名）
    shard_routes: std.ArrayListUnmanaged(ShardRoute) = .empty,
    /// 额外挂载的命名连接（跨库分片 / 多库共存用）
    connections: std.ArrayListUnmanaged(NamedConn) = .empty,
    /// 主连接的**名字**（`MapTo=` 别名可以指向它；C# 惯例叫 `DH`）
    main_name: []const u8 = "DH",
    /// 写入拦截器链（不拥有，由调用方创建与销毁）
    chain: ?*interceptor.Chain = null,
    /// 跨进程缓存版本协调器（可选，类型擦除——避免 `dal` ← `dbcache` 循环依赖）
    remote_cache: ?RemoteCache = null,
    /// 服务端版本探测缓存（**整套 Dal 只探一次**，之后纯内存读，零往返）。
    ///
    /// `0` = 未探测；`1` = 探测过但失败（走保守档）；`≥2` = `1 + 打包(major,minor,patch,flavor)`。
    /// 用**单个** atomic 而不是「version + flavor 两个字段」：多线程同时读时才不会读到
    /// 「版本是新的、flavor 还是旧的」这种撕裂组合。
    probe_code: std.atomic.Value(u64) = std.atomic.Value(u64).init(probe_unset),
    /// 「版本未知 → 保守档」只告警一次，避免高频路径刷日志
    probe_warned: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// 跨进程缓存版本协调器（`dbcache.CacheInvalidator` 的注入面）。
    ///
    /// 多系统共用同一张表时，本地缓存必须能感知**别的进程**的写入：
    /// - 写方：本 Dal 任何写操作 → `bump`（递增分布式版本号）
    /// - 读方：`Cache` / `SingleCache` 定时 `poll` 后比对 `localVersion`，变了就过期本地缓存
    ///
    /// 注意：`bump` 实现**不得**回调 `Dal.invalidateCaches`（本地已由本 Dal 失效，会无限递归）。
    pub const RemoteCache = struct {
        ctx: *anyopaque,
        bump: *const fn (ctx: *anyopaque, table_name: []const u8) void,
        /// 本地已知版本（**纯内存**，不得有网络开销）
        local_version: *const fn (ctx: *anyopaque, table_name: []const u8) i64,
        /// 拉一次远端版本；返回变更表数
        poll: *const fn (ctx: *anyopaque) usize,
        /// 登记表：首次读时记下当前版本，避免第一轮误判为「变化」
        attach: *const fn (ctx: *anyopaque, table_name: []const u8) void,
    };

    /// 一条分表路由：表名 + 策略（表名/模板字符串由 Dal 持有）
    pub const ShardRoute = struct {
        table_name: []const u8,
        policy: shards.TimePolicy,
    };

    /// 额外挂载的命名连接（对应 `ConnPolicy` 指向的另一个库）
    pub const NamedConn = struct {
        name: []const u8,
        opts: ConnectionOptions,
    };

    /// 缓存注册项：类型擦除的回调（连接名 + 表名 + 失效函数）。
    ///
    /// - `invalidate`：**整体**失效（整表缓存只能整体失效；不知道影响哪几行时也是它）
    /// - `invalidate_key`：**精确**失效单行（单对象缓存；`null` = 该缓存不支持精确失效）
    /// - `conn_name`：连接名（空 = 主连接），与表名一起构成缓存作用域 ——
    ///   分库场景下不同库可能存在**同名表**，只按表名匹配会串缓存
    pub const CacheHook = struct {
        table_name: []const u8,
        ctx: *anyopaque,
        invalidate: *const fn (ctx: *anyopaque) void,
        invalidate_key: ?*const fn (ctx: *anyopaque, key: i64) void = null,
        conn_name: []const u8 = "",
    };

    /// 从 `Model.xml` 文件打开。
    pub fn open(gpa: std.mem.Allocator, conn_str: []const u8, model_path: []const u8) !Dal {
        const m = try EntityModel.load(gpa, model_path);
        // **所有权交给 `initWithModel`**：它内部已有 errdefer 在失败时 deinit 模型。
        // 这里若再加 `errdefer m.deinit()` 就是**双重释放** —— 2026-11-18 实测：
        // 任何初始化失败（如 SQLite 动态库不可用）都会变成段错误，
        // 真实错误被吞掉，只留一个莫名其妙的 segfault 调用栈。
        return initWithModel(gpa, conn_str, m);
    }

    /// 用已解析的模型打开（模型所有权转移给 Dal；**失败时由本函数释放**）。
    pub fn initWithModel(gpa: std.mem.Allocator, conn_str: []const u8, m_in: EntityModel) !Dal {
        var opts_owned = try parseConnectionString(gpa, conn_str);
        errdefer freeOptions(gpa, &opts_owned);

        // 校验失败时模型必须释放：调用方已把所有权交出来，不能再指望它 deinit
        const m = m_in;
        errdefer {
            var owned = m;
            owned.deinit();
        }

        switch (opts_owned.provider) {
            .sqlite => {
                if (opts_owned.data_source.len == 0) return error.NoConnection;
                const lib = try sqlite.Lib.load(gpa);
                return Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .lib = lib,
                    .strategy = readwrite.Strategy.init(gpa),
                };
            },
            .mysql, .nova => {
                // MySQL 连接串的 "host" 可能写在 Server / Data Source 任一键里
                if (opts_owned.server.len == 0 and opts_owned.data_source.len > 0) {
                    opts_owned.server = try gpa.dupe(u8, opts_owned.data_source);
                }
                if (opts_owned.server.len == 0) return error.NoConnection;
                if (opts_owned.database.len == 0) return error.NoDatabase;
                return Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
            },
            .postgresql, .kingbase, .highgo, .vastbase => {
                if (opts_owned.server.len == 0 and opts_owned.data_source.len > 0) {
                    opts_owned.server = try gpa.dupe(u8, opts_owned.data_source);
                }
                if (opts_owned.server.len == 0) return error.NoConnection;
                if (opts_owned.database.len == 0) return error.NoDatabase;
                // 端口缺省以方言为准（PG 5432），不能沿用 MySQL 的 3306
                // 金仓 / 瀚高 / 海量都是 PG 协议分支，端口同 5432
                if (opts_owned.port == 3306) opts_owned.port = postgres.default_port;
                return Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
            },
            .sqlserver => {
                if (opts_owned.server.len == 0 and opts_owned.data_source.len > 0) {
                    opts_owned.server = try gpa.dupe(u8, opts_owned.data_source);
                }
                // 命名管道（LocalDB）不需要 server
                if (opts_owned.server.len == 0 and opts_owned.pipe_name.len == 0) return error.NoConnection;
                if (opts_owned.database.len == 0) return error.NoDatabase;
                // 端口缺省以方言为准（SQL Server 1433）
                if (opts_owned.port == 3306) opts_owned.port = tds.default_port;
                return Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
            },
            .tdengine => {
                if (opts_owned.server.len == 0 and opts_owned.data_source.len > 0) {
                    opts_owned.server = try gpa.dupe(u8, opts_owned.data_source);
                }
                if (opts_owned.server.len == 0) return error.NoConnection;
                // 端口缺省以方言为准（TDengine REST 6041）
                if (opts_owned.port == 3306) opts_owned.port = tdengine.default_port;
                return Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
            },
            .influxdb => {
                if (opts_owned.server.len == 0 and opts_owned.data_source.len > 0) {
                    opts_owned.server = try gpa.dupe(u8, opts_owned.data_source);
                }
                if (opts_owned.server.len == 0) return error.NoConnection;
                // v2 用 bucket / v1 用 database：两者都没配就无法定位数据
                if (opts_owned.bucket.len == 0 and opts_owned.database.len == 0) return error.NoDatabase;
                if (opts_owned.port == 3306) opts_owned.port = influxdb.default_port;
                return Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
            },
            .clickhouse => {
                if (opts_owned.server.len == 0 and opts_owned.data_source.len > 0) {
                    opts_owned.server = try gpa.dupe(u8, opts_owned.data_source);
                }
                if (opts_owned.server.len == 0) return error.NoConnection;
                // 端口缺省以方言为准（ClickHouse HTTP 8123）
                if (opts_owned.port == 3306) opts_owned.port = clickhouse.default_port;
                return Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
            },
            .surreal => {
                if (opts_owned.server.len == 0 and opts_owned.data_source.len > 0) {
                    opts_owned.server = try gpa.dupe(u8, opts_owned.data_source);
                }
                if (opts_owned.server.len == 0) return error.NoConnection;
                // 端口缺省以方言为准（SurrealDB HTTP 8000）
                if (opts_owned.port == 3306) opts_owned.port = surreal.default_port;
                return Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
            },
            .mongodb => {
                if (opts_owned.server.len == 0 and opts_owned.data_source.len > 0) {
                    opts_owned.server = try gpa.dupe(u8, opts_owned.data_source);
                }
                if (opts_owned.server.len == 0) return error.NoConnection;
                // 端口缺省以方言为准（MongoDB 27017）
                if (opts_owned.port == 3306) opts_owned.port = mongodb.default_port;
                return Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
            },
            .duckdb => {
                if (opts_owned.data_source.len == 0) return error.NoConnection;
                // 嵌入式：先把库找好（缺库就立即报，不拖到第一次查询）
                var d = Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
                d.duck_lib = @import("zzig").duckdb.Lib.load(gpa) catch |e| {
                    std.debug.print("[zcode] DuckDB 不可用（{s}）：请把 duckdb.dll 放到 exe 同目录或 PATH\n", .{@errorName(e)});
                    return e;
                };
                return d;
            },
            .oracle => {
                if (opts_owned.server.len == 0 and opts_owned.data_source.len > 0) {
                    opts_owned.server = try gpa.dupe(u8, opts_owned.data_source);
                }
                if (opts_owned.server.len == 0) return error.NoConnection;
                // service name 就是库名（连接串里的 Database）；端口缺省以方言为准（Oracle 1521）
                if (opts_owned.port == 3306) opts_owned.port = @import("zzig").oracle.default_port;
                if (opts_owned.database.len == 0) return error.NoDatabase;
                var d = Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
                d.oracle_lib = @import("zzig").oracle.Lib.load(gpa) catch |e| {
                    std.debug.print(
                        "[zcode] Oracle 不可用（{s}）：需要 Oracle Instant Client（Basic 包），" ++
                            "把 oci.dll / libclntsh.so 放到 exe 同目录或 PATH\n",
                        .{@errorName(e)},
                    );
                    return e;
                };
                return d;
            },
            // ODBC 家族：一个驱动盖 7 个方言（C# 侧这些也是走 OLE DB / ODBC 桥）
            .hana, .firebird, .db2, .dameng, .iris, .access, .sqlce => {
                if (opts_owned.database.len == 0 and opts_owned.data_source.len == 0) return error.NoConnection;
                var d = Dal{
                    .gpa = gpa,
                    .model = m,
                    .opts = opts_owned,
                    .strategy = readwrite.Strategy.init(gpa),
                };
                d.odbc_lib = @import("zzig").odbc.Lib.load(gpa) catch |e| {
                    std.debug.print(
                        "[zcode] ODBC 不可用（{s}）：Windows 自带 odbc32.dll；" ++
                            "Linux 请装 unixODBC 并在 /etc/odbcinst.ini 配驱动\n",
                        .{@errorName(e)},
                    );
                    return e;
                };
                return d;
            },
        }
    }

    pub fn deinit(self: *Dal) void {
        self.cache_hooks.deinit(self.gpa);
        self.strategy.deinit();
        for (self.replicas.items) |*o| o.deinit(self.gpa);
        self.replicas.deinit(self.gpa);
        for (self.shard_routes.items) |*route| {
            self.gpa.free(route.table_name);
            if (route.policy.field.len > 0) self.gpa.free(route.policy.field);
            if (route.policy.base_conn.len > 0) self.gpa.free(route.policy.base_conn);
            if (route.policy.base_table.len > 0) self.gpa.free(route.policy.base_table);
            if (route.policy.conn_policy) |tpl| self.gpa.free(tpl);
            if (route.policy.table_policy) |tpl| self.gpa.free(tpl);
        }
        self.shard_routes.deinit(self.gpa);
        for (self.connections.items) |*c| {
            self.gpa.free(c.name);
            c.opts.deinit(self.gpa);
        }
        self.connections.deinit(self.gpa);
        if (self.lib) |*lib| lib.deinit();
        if (self.duck_lib) |*lib| lib.module.close(self.gpa);
        if (self.oracle_lib) |*lib| lib.module.close(self.gpa);
        if (self.odbc_lib) |*lib| lib.module.close(self.gpa);
        self.opts.deinit(self.gpa);
        self.model.deinit();
    }

    /// 注册整表缓存（由 `cache.Cache(T).init` 调用）。
    pub fn registerCache(self: *Dal, hook: CacheHook) !void {
        try self.cache_hooks.append(self.gpa, hook);
    }

    /// 注销整表缓存（按 ctx 指针匹配；同一缓存若误注册多次也会一次清干净）。
    pub fn unregisterCache(self: *Dal, ctx: *anyopaque) void {
        var i: usize = 0;
        while (i < self.cache_hooks.items.len) {
            if (self.cache_hooks.items[i].ctx == ctx) {
                _ = self.cache_hooks.swapRemove(i);
                continue; // 不前进：swapRemove 把末尾元素换到了 i
            }
            i += 1;
        }
    }

    /// 写后失效：只通知与该表匹配的缓存（不带连接/主键，等价于整体失效）。
    pub fn invalidateCaches(self: *Dal, table_name: []const u8) void {
        self.invalidateCachesOn(table_name, null, null);
    }

    /// 写后失效（带连接名与主键）。
    ///
    /// - `conn_name == null`：不知道连接，按表名匹配所有作用域（兼容旧调用）
    /// - `key != null`：优先走缓存的**精确失效**（单对象缓存只删那一条，不清整表）；
    ///   不支持精确失效的缓存（整表缓存）退回整体失效
    pub fn invalidateCachesOn(self: *Dal, table_name: []const u8, conn_name: ?[]const u8, key: ?i64) void {
        // 早退：没有任何缓存、也没挂跨进程版本协调器时零开销
        if (self.cache_hooks.items.len == 0 and self.remote_cache == null) return;

        // 调用方给的可能是**实体名**（`Small`）也可能是**物理表名**（`BH_Small`），
        // 而 `TableRef` 的写通知一律用物理名 —— 这里归一后两种都比一次，
        // 否则「实体名 ≠ 物理名」的表在写完之后缓存永远不失效（实测踩过）。
        const phys = if (self.model.table(table_name)) |t| t.effectiveTableName() else table_name;
        for (self.cache_hooks.items) |hook| {
            if (!std.ascii.eqlIgnoreCase(hook.table_name, phys) and
                !std.ascii.eqlIgnoreCase(hook.table_name, table_name)) continue;

            if (conn_name) |cn| {
                // 钩子未声明连接名（空）= 通配，兼容不关心分库的缓存（字段缓存等）；
                // 声明了就必须一致，否则「分库同名表」会互相串缓存。
                if (hook.conn_name.len > 0 and !std.ascii.eqlIgnoreCase(hook.conn_name, cn)) continue;
            }

            if (key) |k| {
                if (hook.invalidate_key) |f| {
                    f(hook.ctx, k);
                    continue;
                }
            }
            hook.invalidate(hook.ctx);
        }

        // 多系统共用表：把「这张表变了」广播给其它进程（本地已失效，这里只递增版本号）
        if (self.remote_cache) |rc| rc.bump(rc.ctx, phys);
    }

    // ── 行数：恒定成本判定 / 大表统计估算 ──────────────────────

    /// 「至多 `limit` 行」的计数：`min(实际行数, limit)`，**成本与表大小无关**。
    ///
    /// 用来判定「这张表是否超过某阈值」（如整表缓存上限），不要在大表上直接 `COUNT(*)`。
    pub fn countUpTo(self: *Dal, s: *Session, table_name: []const u8, limit: u64) !i64 {
        const sql = try sqlbuild.countUpTo(self.gpa, self.opts.provider, self.physicalName(table_name), limit);
        defer sql.deinit(self.gpa);
        const v = try s.queryScalar(sql.text, sql.params);
        if (v) |value| return value.asI64() orelse 0;
        return 0;
    }

    /// 精确 `COUNT(*)`（大表上很慢，业务侧优先用 `countTotal`）。
    pub fn countRows(self: *Dal, s: *Session, table_name: []const u8) !i64 {
        var ref = try self.table(table_name);
        return ref.count(s, null);
    }

    /// 表总行数：小表精确、大表走统计估算（消费 `Setting.full_count_floor`）。
    ///
    /// 1. 先用 `countUpTo(floor+1)`：`<= floor` 说明是小表，**直接就是精确值**（成本 ≤ floor 行）；
    /// 2. 超过 floor → 读数据库统计（`sqlite_stat1` / `information_schema` / `pg_class` / …）；
    /// 3. 统计拿不到 → 打警告退回精确 `COUNT(*)`（此时慢是可预期的，提示去 ANALYZE）。
    pub fn countTotal(self: *Dal, s: *Session, table_name: []const u8) !i64 {
        const floor = @import("setting.zig").current().full_count_floor;
        const phys = self.physicalName(table_name);
        if (floor > 0) {
            const up = try self.countUpTo(s, table_name, @as(u64, @intCast(floor)) + 1);
            if (up <= floor) return up;
            if (try self.countApprox(s, phys)) |est| {
                if (est > 0) return est;
            }
            std.debug.print(
                "[zcode] 大表 {s} 缺少统计信息（SQLite 先 ANALYZE / MySQL 开 innodb_stats_on_metadata 或 ANALYZE TABLE），" ++
                    "退回精确 COUNT(*)，可能很慢\n",
                .{phys},
            );
        }
        return self.countRows(s, table_name);
    }

    /// 从数据库统计信息取近似行数；拿不到返回 `null`（不同方言实现不同）。
    pub fn countApprox(self: *Dal, s: *Session, table_name: []const u8) !?i64 {
        // 占位符必须按方言生成（PG 是 `$1`、SQL Server 是 `@p0`），不能硬写 `?`。
        // 前缀走运行期切片，占位符用 `pushPlaceholder` 追加（`allocPrint` 要求格式串 comptime 已知）。
        const prefix: ?[]const u8 = switch (self.opts.provider) {
            // stat 形如 "1234 5 3"，取第一段；多索引多行 → 取 MAX 避免重复累加
            .sqlite => "SELECT MAX(CAST(substr(stat, 1, instr(stat || ' ', ' ') - 1) AS INTEGER)) FROM sqlite_stat1 WHERE tbl = ",
            .mysql => "SELECT TABLE_ROWS FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ",
            .postgresql => "SELECT reltuples::bigint FROM pg_class WHERE relname = ",
            .sqlserver => "SELECT SUM(p.rows) FROM sys.partitions p JOIN sys.objects o ON p.object_id = o.object_id WHERE o.name = ",
            .oracle => "SELECT NUM_ROWS FROM USER_TABLES WHERE TABLE_NAME = ",
            else => null,
        };
        const pre = prefix orelse return null;

        const Buf = @import("zzig").Buf;
        var b = Buf.init(self.gpa);
        defer b.deinit();
        try b.add(pre);
        try self.opts.provider.pushPlaceholder(&b, 0);
        if (self.opts.provider == .postgresql) try b.add(" AND relkind IN ('r', 'p') ORDER BY reltuples DESC LIMIT 1");
        if (self.opts.provider == .sqlserver) try b.add(" AND p.index_id IN (0, 1)");
        const text = try b.toOwnedSlice();
        defer self.gpa.free(text);

        var params: [1]Value = .{.{ .text = table_name }};
        const v = s.queryScalar(text, &params) catch |e| {
            // 统计表不存在 / 无权限（SQLite 没跑过 ANALYZE 等）属正常情况，不当错误抛出
            std.debug.print("[zcode] 读取 {s} 的统计信息失败（{s}），按「无统计」处理\n", .{ table_name, @errorName(e) });
            return null;
        };
        if (v) |value| {
            if (value.asI64()) |n| {
                if (n >= 0) return n;
            }
        }
        return null;
    }

    /// 实体名 → 物理表名（未知表原样返回）。
    pub fn physicalName(self: *const Dal, name: []const u8) []const u8 {
        if (self.model.table(name)) |t| return t.effectiveTableName();
        return name;
    }

    // ── 读写分离 ────────────────────────────────────────────────

    /// 读写分离策略（可直接改忽略表 / 全局切主库）。
    pub fn readStrategy(self: *Dal) *readwrite.Strategy {
        return &self.strategy;
    }

    /// 挂载只读副本（从库）连接串；解析失败或方言不一致时整体失败，不半途生效。
    pub fn attachReplicas(self: *Dal, conn_strs: []const []const u8) !void {
        var staged: std.ArrayListUnmanaged(ConnectionOptions) = .empty;
        errdefer {
            for (staged.items) |*o| o.deinit(self.gpa);
            staged.deinit(self.gpa);
        }

        for (conn_strs) |cs| {
            var o = try parseConnectionString(self.gpa, cs);
            if (o.provider != self.opts.provider) {
                std.debug.print(
                    "[zcode] 读写分离：从库方言 {s} 与主库 {s} 不一致，拒绝挂载（{s}）\n",
                    .{ @tagName(o.provider), @tagName(self.opts.provider), cs },
                );
                o.deinit(self.gpa);
                return error.Unsupported;
            }
            try staged.append(self.gpa, o);
        }

        for (self.replicas.items) |*o| o.deinit(self.gpa);
        self.replicas.deinit(self.gpa);
        self.replicas = staged;
        self.rr_index = 0;
    }

    pub fn replicaCount(self: *const Dal) usize {
        return self.replicas.items.len;
    }

    /// 临时全量切主库（对应 C# `SuspendReadOnly` / `ResumeReadOnly` 的场景）。
    pub fn setPrimaryOnly(self: *Dal, value: bool) void {
        self.strategy.setPrimaryOnly(value);
    }

    pub fn isPrimaryOnly(self: *const Dal) bool {
        return self.strategy.isPrimaryOnly();
    }

    /// 取只读会话：有从库且策略允许时轮询从库，否则回落到主库。
    pub fn readSession(self: *Dal) !Session {
        return self.readSessionFor("");
    }

    /// 按表取只读会话（忽略表 / 全局切主库走主库）。
    ///
    /// 语义：**从库会话强制只读**（连接串没写 `Readonly=true` 也一样）；
    /// 回落到主库时返回**普通会话**（可写）——与 C# `DAL.Reads` “没有从库就降级主库” 一致。
    pub fn readSessionFor(self: *Dal, table_name: []const u8) !Session {
        const use_replica = self.replicas.items.len > 0 and
            (table_name.len == 0 or self.strategy.allowsReplica(table_name));
        if (!use_replica) return self.openSession();

        const idx = self.rr_index % self.replicas.items.len;
        self.rr_index = (self.rr_index + 1) % self.replicas.items.len;
        var s = try self.openSessionWith(&self.replicas.items[idx]);
        // 从库会话一律只读：连接串没写 `Readonly=true` 也不能往从库写
        s.read_only = true;
        return s;
    }

    /// 用指定连接参数打开会话（内部使用；对外请用 `openSession` / `readSessionFor`）。
    pub fn openSessionWith(self: *Dal, opts: *const ConnectionOptions) !Session {
        var s = try self.openDriverSession(opts);
        s.read_only = opts.read_only;
        s.show_sql = opts.show_sql;
        // 方言能力探测：整套 Dal **只探一次**（已探测时这里只是两个 atomic 读）
        self.probeVersionOnce(opts);
        return s;
    }

    /// 真正建连接并按方言分派（不做 read_only / show_sql / 版本探测等公共处理）。
    fn openDriverSession(self: *Dal, opts: *const ConnectionOptions) !Session {
        switch (opts.provider) {
            .sqlite => {
                const lib_ptr = if (self.lib) |*l| l else return error.Unsupported;
                // 并发相关 PRAGMA 随连接串走：多线程/多进程共用同一个库时，WAL 是读写不互斥的前提。
                // **未显式指定时取 effectiveXxx（默认 WAL + NORMAL）** —— 默认就是最快档，
                // 不需要每个业务自己去配；要关掉就在连接串写 `JournalMode=DELETE`。
                const db = try sqlite.Db.openWithOptions(lib_ptr, opts.data_source, .{
                    .journal_mode = opts.effectiveJournalMode(),
                    .synchronous = opts.effectiveSynchronous(),
                    .cache_size = opts.cache_size,
                    .read_only = opts.read_only,
                });
                return Session.init(self.gpa, .sqlite, db);
            },
            .mysql, .nova => {
                const conn = try mysql.Conn.open(self.gpa, .{
                    .host = opts.server,
                    .port = opts.port,
                    .user = opts.user,
                    .password = opts.password,
                    .database = opts.database,
                    .ssl_mode = opts.ssl_mode,
                    .ssl_ca = opts.ssl_ca,
                    .compress = opts.compress,
                });
                return Session.initWithDriver(self.gpa, opts.provider, .{ .mysql = conn });
            },
            .postgresql, .kingbase, .highgo, .vastbase => {
                const conn = try postgres.Conn.open(self.gpa, .{
                    .host = opts.server,
                    .port = opts.port,
                    .user = opts.user,
                    .password = opts.password,
                    .database = opts.database,
                });
                return Session.initWithDriver(self.gpa, opts.provider, .{ .postgres = conn });
            },
            .sqlserver => {
                const conn = try tds.Conn.open(self.gpa, .{
                    .host = opts.server,
                    .port = opts.port,
                    .user = opts.user,
                    .password = opts.password,
                    .database = opts.database,
                    .pipe_name = opts.pipe_name,
                });
                return Session.initWithDriver(self.gpa, .sqlserver, .{ .sqlserver = conn });
            },
            .tdengine => {
                const conn = try tdengine.Conn.open(self.gpa, .{
                    .host = opts.server,
                    .port = opts.port,
                    .user = if (opts.user.len > 0) opts.user else "root",
                    .password = opts.password,
                    .database = opts.database,
                    .base_url = if (std.ascii.startsWithIgnoreCase(opts.server, "http")) opts.server else "",
                    .timeout_ms = opts.timeout_ms,
                });
                return Session.initWithDriver(self.gpa, .tdengine, .{ .tdengine = conn });
            },
            .influxdb => {
                const use_url = std.ascii.startsWithIgnoreCase(opts.server, "http");
                const conn = try influxdb.Conn.open(self.gpa, .{
                    .url = if (use_url) opts.server else "",
                    .host = if (use_url) "127.0.0.1" else opts.server,
                    .port = opts.port,
                    .tls = std.ascii.startsWithIgnoreCase(opts.server, "https"),
                    .token = if (opts.token.len > 0) opts.token else opts.password,
                    .org = opts.org,
                    .bucket = opts.bucket,
                    .database = opts.database,
                    .timeout_ms = opts.timeout_ms,
                });
                return Session.initWithDriver(self.gpa, .influxdb, .{ .influxdb = conn });
            },
            .clickhouse => {
                const use_url = std.ascii.startsWithIgnoreCase(opts.server, "http");
                const conn = try clickhouse.Conn.open(self.gpa, .{
                    .base_url = if (use_url) opts.server else "",
                    .host = if (use_url) "127.0.0.1" else opts.server,
                    .port = opts.port,
                    .tls = std.ascii.startsWithIgnoreCase(opts.server, "https"),
                    .user = if (opts.user.len > 0) opts.user else "default",
                    .password = opts.password,
                    .database = opts.database,
                    .timeout_ms = opts.timeout_ms,
                });
                return Session.initWithDriver(self.gpa, .clickhouse, .{ .clickhouse = conn });
            },
            .surreal => {
                // SurrealDB：默认 WebSocket `/rpc`（实测比 HTTP `/sql` 快 15.8×，见 zzig net/websocket.zig）；
                // 连接串写 `Transport=http` 强制只走 HTTP `/sql`；`Server` 也可直接给 `http(s)://host:port`
                const use_url = std.ascii.startsWithIgnoreCase(opts.server, "http");
                var transport: surreal.Transport = .ws;
                for (opts.extra) |kv| {
                    if (std.ascii.eqlIgnoreCase(kv.key, "transport") and std.ascii.eqlIgnoreCase(kv.value, "http")) transport = .http;
                }
                const conn = try surreal.Conn.open(self.gpa, .{
                    .base_url = if (use_url) opts.server else "",
                    .host = if (use_url) "127.0.0.1" else opts.server,
                    .port = opts.port,
                    .tls = std.ascii.startsWithIgnoreCase(opts.server, "https"),
                    .user = if (opts.user.len > 0) opts.user else "root",
                    .password = if (opts.password.len > 0) opts.password else "root",
                    // 连接串的 `Bucket` / `Database` 分别当名字空间 / 库；没配名字空间就用库名
                    .namespace = if (opts.bucket.len > 0) opts.bucket else opts.database,
                    .database = if (opts.database.len > 0) opts.database else "test",
                    .timeout_ms = opts.timeout_ms,
                    .transport = transport,
                });
                return Session.initWithDriver(self.gpa, .surreal, .{ .surreal = conn });
            },
            .mongodb => {
                // 连接串可写 `mongodb://host:port/db`（Server 键直接给 URL）或分散键
                const conn = try mongodb.Conn.open(self.gpa, .{
                    .host = opts.server,
                    .port = opts.port,
                    .user = opts.user,
                    .password = opts.password,
                    .database = if (opts.database.len > 0) opts.database else "test",
                    .auth_source = opts.auth_source,
                });
                return Session.initWithDriver(self.gpa, .mongodb, .{ .mongodb = conn });
            },
            .duckdb => {
                const lib = if (self.duck_lib) |*l| l else return error.Unsupported;
                const db = try @import("zzig").duckdb.Db.open(self.gpa, lib, .{ .path = opts.data_source });
                return Session.initWithDriver(self.gpa, .duckdb, .{ .duckdb = db });
            },
            .oracle => {
                const lib = if (self.oracle_lib) |*l| l else return error.Unsupported;
                // 两种写法都支持：
                // 1) Server=host + Database=SERVICE_NAME（常规）
                // 2) Server 直接给完整 DSN（`//host:1521/svc` 或 `(DESCRIPTION=(...))`）
                const looks_like_dsn = std.mem.indexOf(u8, opts.server, "//") != null or
                    std.mem.indexOf(u8, opts.server, "(") != null;
                const conn = try @import("zzig").oracle.Conn.open(self.gpa, lib, .{
                    .host = if (looks_like_dsn) "127.0.0.1" else opts.server,
                    .port = opts.port,
                    .user = opts.user,
                    .password = opts.password,
                    .service = if (looks_like_dsn) "" else opts.database,
                    .dsn = if (looks_like_dsn) opts.server else "",
                });
                return Session.initWithDriver(self.gpa, .oracle, .{ .oracle = conn });
            },
            .hana, .firebird, .db2, .dameng, .iris, .access, .sqlce => {
                const lib = if (self.odbc_lib) |*l| l else return error.Unsupported;
                // 连接串三种写法：
                // 1) `Database=` 里给完整 ODBC 串（带 `=` 和 `;`）→ 原样用
                // 2) Access：给 `.mdb`/`.accdb` 文件路径 → 拼 DRIVER{...};DBQ=...
                // 3) 其它：给 DSN 名 → `DSN=x;UID=..;PWD=..`
                const src = if (opts.database.len > 0) opts.database else opts.data_source;
                const conn_str = if (opts.provider == .access)
                    try @import("zzig").odbc.accessConnStrAlloc(self.gpa, if (opts.data_source.len > 0) opts.data_source else src, true)
                else
                    try @import("zzig").odbc.buildConnStrAlloc(self.gpa, src, opts.user, opts.password);
                defer self.gpa.free(conn_str);
                const conn = try @import("zzig").odbc.Conn.open(self.gpa, lib, .{ .conn_str = conn_str });
                return Session.initWithDriver(self.gpa, opts.provider, .{ .odbc = conn });
            },
        }
    }

    // ── 连接池 ──────────────────────────────────────────────────

    /// 建一个绑定本 Dal 的连接池（连接参数与 `openSession` 一致）。
    ///
    /// 注意：`:memory:`（SQLite 内存库）**不要用池**——每个连接是独立数据库，
    /// 复用会让不同调用方看到不同的库。用 `supportsPooling()` 判断。
    pub fn makePool(self: *Dal, opts: pool.Options) pool.SessionPool {
        return pool.SessionPool.init(self.gpa, .{ .ctx = @ptrCast(self), .open = poolFactoryOpen }, opts);
    }

    fn poolFactoryOpen(ctx: *anyopaque) anyerror!Session {
        const self: *Dal = @ptrCast(@alignCast(ctx));
        return self.openSession();
    }

    /// 是否适合池化：SQLite 内存库不适合（每个连接一个独立库）。
    pub fn supportsPooling(self: *const Dal) bool {
        return switch (self.opts.provider) {
            .sqlite => !std.mem.eql(u8, self.opts.data_source, ":memory:"),
            .mysql, .postgresql, .sqlserver, .tdengine, .influxdb, .clickhouse, .mongodb, .nova, .kingbase, .highgo, .vastbase => true,
            // SurrealDB：HTTP 无状态，池化安全（每次请求自带 ns/db 头）
            .surreal => true,
            .oracle => true,
            .hana, .firebird, .db2, .dameng, .iris, .access, .sqlce => true,
            else => false,
        };
    }

    // ── 分表 / 分库 ─────────────────────────────────────────────

    /// 注册分表策略（按模型表名；同名覆盖）。`policy` 里的字符串会**复制**一份。
    pub fn addShardPolicy(self: *Dal, table_name: []const u8, policy: shards.TimePolicy) !void {
        const owned = shards.TimePolicy{
            .gpa = self.gpa,
            .field = try self.gpa.dupe(u8, policy.field),
            .base_conn = try self.gpa.dupe(u8, policy.base_conn),
            .base_table = try self.gpa.dupe(u8, policy.base_table),
            .conn_policy = if (policy.conn_policy) |tpl| try self.gpa.dupe(u8, tpl) else null,
            .table_policy = if (policy.table_policy) |tpl| try self.gpa.dupe(u8, tpl) else null,
            .step_ms = policy.step_ms,
            .level = policy.level,
        };

        for (self.shard_routes.items) |*route| {
            if (std.ascii.eqlIgnoreCase(route.table_name, table_name)) {
                // 覆盖：先释放旧的
                self.gpa.free(route.table_name);
                self.gpa.free(route.policy.field);
                self.gpa.free(route.policy.base_conn);
                self.gpa.free(route.policy.base_table);
                if (route.policy.conn_policy) |tpl| self.gpa.free(tpl);
                if (route.policy.table_policy) |tpl| self.gpa.free(tpl);
                route.* = .{ .table_name = try self.gpa.dupe(u8, table_name), .policy = owned };
                return;
            }
        }
        try self.shard_routes.append(self.gpa, .{
            .table_name = try self.gpa.dupe(u8, table_name),
            .policy = owned,
        });
    }

    pub fn shardPolicyFor(self: *Dal, table_name: []const u8) ?*shards.TimePolicy {
        // 注册时可能用**实体名**（`Log`）也可能用**物理表名**（`DH_Log`），
        // 查找时两者都认（与 `EntityModel.table` 同口径），否则调用方传哪个都会有一半查不到。
        const meta = self.model.table(table_name);
        for (self.shard_routes.items) |*route| {
            if (std.ascii.eqlIgnoreCase(route.table_name, table_name)) return &route.policy;
            if (meta) |t| {
                if (std.ascii.eqlIgnoreCase(route.table_name, t.name)) return &route.policy;
                if (std.ascii.eqlIgnoreCase(route.table_name, t.effectiveTableName())) return &route.policy;
            }
        }
        return null;
    }

    /// 按字段值定位分片表句柄。返回的 `ShardModel` 由调用方释放。
    ///
    /// 跨库分片（`ConnPolicy` 指向别的连接）需先用 `attachConnection` 挂上该连接，
    /// 并用 `sessionForConn(model.conn_name)` 取会话；**没挂就报错**，不会静默写到主库。
    pub fn tableShard(self: *Dal, table_name: []const u8, value: @import("zzig").db.Value) !struct { table: TableRef, model: shards.ShardModel } {
        const sm = try self.shardOfTable(table_name, value);
        return .{ .table = try self.tableShardOn(table_name, sm), .model = sm };
    }

    /// 只算分片（不开会话、不建表）：返回的 `ShardModel` 由调用方释放。
    pub fn shardOfTable(self: *Dal, table_name: []const u8, value: @import("zzig").db.Value) !shards.ShardModel {
        const policy = self.shardPolicyFor(table_name) orelse return error.NoShardPolicy;
        return (try policy.shardOf(value)) orelse error.NoShardPolicy;
    }

    /// 按分片模型取表句柄（表名已替换；连接由调用方用 `sessionForConn` 选择）。
    pub fn tableShardOn(self: *Dal, base_table: []const u8, shard_model: shards.ShardModel) !TableRef {
        const is_main = std.ascii.eqlIgnoreCase(shard_model.conn_name, self.connName());
        if (!is_main and self.connectionIndex(shard_model.conn_name) == null) {
            std.debug.print(
                "[zcode] 分表：连接 {s} 未挂载（表 {s}）。跨库分片需先 attachConnection(名称, 连接串)\n",
                .{ shard_model.conn_name, shard_model.table_name },
            );
            return error.UnknownConnection;
        }
        const t = self.model.table(base_table) orelse return error.TableNotFound;
        var ref = TableRef.init(self.gpa, self.opts.provider, t);
        ref.table_name = shard_model.table_name;
        // 分库分片：表名已按分片替换，连接名也必须是**该分片所在库**，否则缓存作用域会串
        ref.conn_name = shard_model.conn_name;
        ref.features = self.featuresFor(self.opts.provider);
        ref.setWriteNotifier(@ptrCast(self), onTableWrite);
        ref.setInterceptorChain(self.chain);
        return ref;
    }

    /// 挂载一个命名连接（用于跨库分片 / 多库共存）。同名覆盖，幂等。
    /// 挂载命名连接。
    ///
    /// 若 `conn_str` 是 **`MapTo=<连接名>`**（C# `DH.NCode` 的多库别名写法，见
    /// Rust `Pek.RCode::DatabaseFile::map_to_chain`），则直接复制目标连接的参数：
    /// 支持链式（最多 8 跳）、循环检测，目标可以是已挂载连接，也可以是主库（`main_name`）。
    pub fn attachConnection(self: *Dal, name: []const u8, conn_str: []const u8) !void {
        var opts = try parseConnectionString(self.gpa, conn_str);
        errdefer opts.deinit(self.gpa);

        if (opts.map_to) |first_target| {
            // ★ 必须先把目标名拷出来：下面 `opts.deinit` 会释放 `map_to` 指向的缓冲，
            //   直接用 `first_target` 就是 use-after-free（2026-11-29 单测直接暴露成 MapToUnknownTarget）。
            const target_owned = try self.gpa.dupe(u8, std.mem.trim(u8, first_target, " \t\r\n"));
            defer self.gpa.free(target_owned);
            opts.deinit(self.gpa);
            var cur: []const u8 = target_owned;
            var visited: [8][]const u8 = undefined;
            var visited_count: usize = 0;
            var hop: usize = 0;
            while (true) {
                hop += 1;
                if (hop > 8) return error.MapToTooDeep;
                for (visited[0..visited_count]) |v| {
                    if (std.ascii.eqlIgnoreCase(v, cur)) return error.MapToCycle;
                }
                if (visited_count < visited.len) {
                    visited[visited_count] = cur;
                    visited_count += 1;
                }

                // 指向主库：直接复制主连接参数
                if (std.ascii.eqlIgnoreCase(cur, self.main_name)) {
                    var cloned = try cloneOptions(self.gpa, &self.opts);
                    errdefer cloned.deinit(self.gpa);
                    try self.putConnection(name, cloned);
                    return;
                }

                var found = false;
                for (self.connections.items) |c| {
                    if (!std.ascii.eqlIgnoreCase(c.name, cur)) continue;
                    found = true;
                    // 命中另一个别名 → 继续跟随（链式）
                    if (c.opts.map_to) |next| {
                        cur = std.mem.trim(u8, next, " \t\r\n");
                        break;
                    }
                    var cloned = try cloneOptions(self.gpa, &c.opts);
                    errdefer cloned.deinit(self.gpa);
                    try self.putConnection(name, cloned);
                    return;
                }
                if (!found) return error.MapToUnknownTarget;
            }
        }

        if (opts.provider != self.opts.provider) {
            // 一个 Dal 只按一种方言生成 SQL，跨方言会写出语法错误的语句 —— 明确拒绝，
            // 并给出两条可执行处置（比「静默连上、报语法错」安全）。
            std.log.warn(
                "[zcode] 拒绝挂载连接 {s}：方言 {s} 与主库 {s} 不一致。" ++
                    "一个 Dal 只能单方言；跨库不同方言请分开部署/分进程，或让该连接用 MapTo=<同方言连接名> 指过去",
                .{ name, @tagName(opts.provider), @tagName(self.opts.provider) },
            );
            opts.deinit(self.gpa);
            return error.DialectMismatch;
        }

        try self.putConnection(name, opts);
    }

    /// 写入/替换命名连接（`opts` 所有权转移给 Dal）。
    fn putConnection(self: *Dal, name: []const u8, opts: ConnectionOptions) !void {
        const owned = opts;
        for (self.connections.items) |*c| {
            if (std.ascii.eqlIgnoreCase(c.name, name)) {
                c.opts.deinit(self.gpa);
                c.opts = owned;
                return;
            }
        }
        errdefer {
            var tmp = owned;
            tmp.deinit(self.gpa);
        }
        try self.connections.append(self.gpa, .{ .name = try self.gpa.dupe(u8, name), .opts = owned });
    }

    /// 深拷贝连接参数（别名连接需要独立一份，避免与目标共享内存后重复释放）。
    fn cloneOptions(gpa: std.mem.Allocator, src: *const ConnectionOptions) !ConnectionOptions {
        var out = src.*;
        out.data_source = try gpa.dupe(u8, src.data_source);
        out.server = try gpa.dupe(u8, src.server);
        out.pipe_name = try gpa.dupe(u8, src.pipe_name);
        out.user = try gpa.dupe(u8, src.user);
        out.password = try gpa.dupe(u8, src.password);
        out.database = try gpa.dupe(u8, src.database);
        out.ssl_ca = try gpa.dupe(u8, src.ssl_ca);
        out.token = try gpa.dupe(u8, src.token);
        out.org = try gpa.dupe(u8, src.org);
        out.bucket = try gpa.dupe(u8, src.bucket);
        out.auth_source = try gpa.dupe(u8, src.auth_source);
        out.map_to = null;
        if (src.journal_mode) |v| out.journal_mode = try gpa.dupe(u8, v);
        if (src.synchronous) |v| out.synchronous = try gpa.dupe(u8, v);
        if (src.extra.len > 0) {
            const extra = try gpa.alloc(model.KeyValue, src.extra.len);
            for (src.extra, 0..) |kv, i| {
                extra[i] = .{ .key = try gpa.dupe(u8, kv.key), .value = try gpa.dupe(u8, kv.value) };
            }
            out.extra = extra;
        } else {
            out.extra = &.{};
        }
        return out;
    }

    /// 该连接下的**模型表名**（`conn_name` 为空/等于主连接名 = 主连接；大小写不敏感）。
    /// 备份 / 迁移 / 连接面板都要「按连接取表」，原先各项目各写一份 → 下沉到这里。
    /// 只做**模型层过滤**、不碰连接：调用方需要读写时自己 `dal.table(name)` 取引用。
    pub fn tableNamesOfConn(self: *Dal, alloc: std.mem.Allocator, conn_name: []const u8) ![][]const u8 {
        var list: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer list.deinit(alloc);

        const want = std.mem.trim(u8, conn_name, " \t\r\n");
        const main_name = self.main_name;
        const want_main = want.len == 0 or std.ascii.eqlIgnoreCase(want, main_name) or std.ascii.eqlIgnoreCase(want, "main");

        for (self.model.tables) |tb| {
            const conn = if (tb.conn_name) |v| std.mem.trim(u8, v, " \t\r\n") else "";
            const is_main_table = conn.len == 0 or std.ascii.eqlIgnoreCase(conn, main_name);
            if (want_main) {
                if (!is_main_table) continue;
            } else if (!std.ascii.eqlIgnoreCase(conn, want)) continue;
            try list.append(alloc, tb.name);
        }
        return list.toOwnedSlice(alloc);
    }

    test "tableNamesOfConn：按连接过滤（主连接 / 指定连接 / 大小写不敏感）" {
        const a = std.testing.allocator;
        const xml =
            \\<EntityModel>
            \\  <Tables>
            \\    <Table Name="A" TableName="A"><Columns><Column Name="Id" DataType="Int32" Identity="true" PrimaryKey="true"/></Columns></Table>
            \\    <Table Name="B" TableName="B" ConnName="Membership"><Columns><Column Name="Id" DataType="Int32" Identity="true" PrimaryKey="true"/></Columns></Table>
            \\  </Tables>
            \\</EntityModel>
        ;
        const m = try EntityModel.parse(a, xml);
        var d = try Dal.initWithModel(a, "Data Source=:memory:;Provider=SQLite", m);
        defer d.deinit();

        const mains = try d.tableNamesOfConn(a, "");
        defer a.free(mains);
        try std.testing.expectEqual(@as(usize, 1), mains.len);
        try std.testing.expectEqualStrings("A", mains[0]);

        const members = try d.tableNamesOfConn(a, " membership ");
        defer a.free(members);
        try std.testing.expectEqual(@as(usize, 1), members.len);
        try std.testing.expectEqualStrings("B", members[0]);

        // 主库名（默认 DH）等价于「不指定连接」
        const by_main = try d.tableNamesOfConn(a, "DH");
        defer a.free(by_main);
        try std.testing.expectEqual(@as(usize, 1), by_main.len);
    }

    pub fn connectionCount(self: *const Dal) usize {
        return self.connections.items.len;
    }

    /// 该命名连接是否已挂载（主连接名恒为「已挂载」；同名比较忽略大小写）。
    ///
    /// 给上层做「缺就补」用：表级 `ConnName`（如 `Log`）在模型里声明了、但没人 `attachConnection`
    /// 时，`syncSchema` 会以 `error.UnknownConnection` 失败。上层可以先问一句再决定补不补。
    pub fn hasConnection(self: *const Dal, name: []const u8) bool {
        if (name.len == 0 or std.ascii.eqlIgnoreCase(name, self.connName())) return true;
        for (self.connections.items) |c| {
            if (std.ascii.eqlIgnoreCase(c.name, name)) return true;
        }
        return false;
    }

    fn connectionIndex(self: *const Dal, name: []const u8) ?usize {
        if (name.len == 0 or std.ascii.eqlIgnoreCase(name, self.connName())) return null;
        for (self.connections.items, 0..) |c, i| {
            if (std.ascii.eqlIgnoreCase(c.name, name)) return i;
        }
        return null;
    }

    /// 取指定连接名对应的会话：主连接（名称为空或等于模型 `ConnName`）走 `openSession`，
    /// 其余必须已 `attachConnection`。
    pub fn sessionForConn(self: *Dal, name: []const u8) !Session {
        if (name.len == 0 or std.ascii.eqlIgnoreCase(name, self.connName())) return self.openSession();
        const idx = self.connectionIndex(name) orelse {
            std.debug.print("[zcode] 连接 {s} 未挂载，无法开会话\n", .{name});
            return error.UnknownConnection;
        };
        var s = try self.openSessionWith(&self.connections.items[idx].opts);
        s.conn_name = self.connections.items[idx].name;
        return s;
    }

    /// 索引名在该方言里是否是 schema 级全局命名（同 schema 下不能重名）。
    fn kindNeedsGlobalIndexNames(self: *const Dal) bool {
        return switch (self.opts.provider) {
            .sqlite, .postgresql, .kingbase, .highgo, .vastbase, .duckdb => true,
            else => false,
        };
    }

    /// 分片表自动建表：表不存在时按基础表结构建表（含索引）。
    /// 返回 1 = 已新建，0 = 已存在。
    pub fn ensureShardTable(self: *Dal, base_table: []const u8, shard_model: shards.ShardModel) !usize {
        const base = self.model.table(base_table) orelse return error.TableNotFound;
        const exists = blk: {
            var s = try self.sessionForConn(shard_model.conn_name);
            defer s.deinit();
            break :blk try tableExists(&s, self.opts.provider, shard_model.table_name);
        };
        if (exists) return 0;

        var s = try self.sessionForConn(shard_model.conn_name);
        defer s.deinit();

        // 用基础表结构 + 分片表名建表（索引名会随表名变化，避免与基础表撞名）
        var meta = base.*;
        const owned_name = shard_model.table_name;
        meta.table_name = owned_name;

        // 显式命名的索引（`<Index Name="...">`）不会随表名变化：在 SQLite / PostgreSQL 系里
        // 索引名是 schema 级全局的，第二个分片建同名索引会报「already exists」（基础表已占用名称）。
        // 对这类方言给显式索引名追加分片表名后缀；MySQL / SQL Server 索引名是表级作用域，无需处理。
        var renamed_indexes: std.ArrayList(model.IndexMeta) = .empty;
        defer renamed_indexes.deinit(self.gpa);
        var owned_index_names: std.ArrayList([]u8) = .empty;
        defer {
            for (owned_index_names.items) |n| self.gpa.free(n);
            owned_index_names.deinit(self.gpa);
        }
        if (base.indexes.len > 0 and self.kindNeedsGlobalIndexNames()) {
            try renamed_indexes.ensureTotalCapacity(self.gpa, base.indexes.len);
            for (base.indexes) |idx| {
                var ni = idx;
                if (idx.name) |n| {
                    const suffixed = try std.fmt.allocPrint(self.gpa, "{s}_{s}", .{ n, owned_name });
                    try owned_index_names.append(self.gpa, suffixed);
                    ni.name = suffixed;
                }
                renamed_indexes.appendAssumeCapacity(ni);
            }
            meta.indexes = renamed_indexes.items;
        }

        const stmts = try self.opts.provider.createTableAlloc(self.gpa, &meta);
        defer {
            for (stmts) |stmt| self.gpa.free(stmt);
            self.gpa.free(stmts);
        }
        for (stmts) |stmt| {
            self.execIndexDdl(&s, stmt, null) catch |e| {
                std.debug.print(
                    "[zcode] 分片建表失败：{s}#{s}\n  SQL: {s}\n  错误: {s}\n",
                    .{ shard_model.conn_name, shard_model.table_name, stmt, s.lastError() },
                );
                return e;
            };
        }
        return 1;
    }

    /// 当前连接名（模型 `<Option><ConnName>`，缺省空串）。
    pub fn connName(self: *const Dal) []const u8 {
        return self.model.options.connName() orelse "";
    }

    /// 某张表**实际归属**的连接名：表级 `ConnName` 优先、模型级兜底。
    ///
    /// 两级都没配时返回主连接名（`connName()`，可能为空串）。
    /// 这是业务代码唯一可以问“这张表在哪个库”的入口——**不要在调用方另拼连接名**。
    pub fn tableConnName(self: *const Dal, table_name: []const u8) ![]const u8 {
        const t = self.model.table(table_name) orelse return error.TableNotFound;
        return self.model.tableConn(t) orelse self.connName();
    }

    /// 按表归属的连接开会话（`Log` 表在 `Log` 库、其余在 `Membership` 库这种场景）。
    ///
    /// 跨库表要求先用 `attachConnection` 挂上该连接；没挂会报 `error.UnknownConnection`，
    /// **不会**静默回到主库。
    pub fn openSessionForTable(self: *Dal, table_name: []const u8) !Session {
        const conn = try self.tableConnName(table_name);
        return self.sessionForConn(conn);
    }

    // ── 直接执行 SQL（对应 C# `DAL.Execute(sql)` 的直执行入口）──────────────
    //
    // 口径：**SQL 里一律用 `?` 写占位符**，本层按连接方言自动改写
    // （PG `$1`、SQL Server `@p0`、Oracle/达梦 `:1`，SQLite/MySQL 保持不变），
    // 字符串/标识符/注释里的 `?` 不会被误改。参数一律走绑定，不做字符串拼接。

    /// 直接执行一条 SQL（主连接），返回影响行数。
    pub fn exec(self: *Dal, sql: []const u8, params: []const @import("zzig").db.Value) !usize {
        var s = try self.openSession();
        defer s.deinit();
        const rewritten = try self.opts.provider.rewritePlaceholdersAlloc(self.gpa, sql);
        defer self.gpa.free(rewritten);
        return s.execute(rewritten, params);
    }

    /// 直接查询（主连接）。返回的行集指向会话内存，**本函数返回副本**，调用方用 `gpa` 释放。
    pub fn queryAlloc(self: *Dal, gpa: std.mem.Allocator, sql: []const u8, params: []const @import("zzig").db.Value) ![]@import("session.zig").Row {
        var s = try self.openSession();
        defer s.deinit();
        const rewritten = try self.opts.provider.rewritePlaceholdersAlloc(self.gpa, sql);
        defer self.gpa.free(rewritten);
        const rows = try s.queryRows(rewritten, params);
        // 行指向会话内存，必须**深拷贝**后再返回（只 dupe(Row) 会留悬垂字符串）
        return @import("session.zig").dupRowsAlloc(gpa, rows);
    }

    /// 按**表归属的连接**直接执行（分库时指向该表所在的库；对应 C# 里按 `Meta.Session` 走）。
    pub fn execOnTable(self: *Dal, table_name: []const u8, sql: []const u8, params: []const @import("zzig").db.Value) !usize {
        var s = try self.openSessionForTable(table_name);
        defer s.deinit();
        const rewritten = try self.opts.provider.rewritePlaceholdersAlloc(self.gpa, sql);
        defer self.gpa.free(rewritten);
        return s.execute(rewritten, params);
    }

    /// 按**表归属的连接**直接查询（返回副本，调用方释放）。
    pub fn queryOnTableAlloc(self: *Dal, gpa: std.mem.Allocator, table_name: []const u8, sql: []const u8, params: []const @import("zzig").db.Value) ![]@import("session.zig").Row {
        var s = try self.openSessionForTable(table_name);
        defer s.deinit();
        const rewritten = try self.opts.provider.rewritePlaceholdersAlloc(self.gpa, sql);
        defer self.gpa.free(rewritten);
        const rows = try s.queryRows(rewritten, params);
        return @import("session.zig").dupRowsAlloc(gpa, rows);
    }

    /// 在**已有会话**上直接执行 SQL（方言改写 + 绑定）。
    ///
    /// 事务内必须用这个：`exec` / `execOnTable` 会**新开会话**，那等于另一个连接/事务，
    /// 写进去的数据不会随调用方的事务回滚。
    pub fn execIn(self: *Dal, s: *Session, sql: []const u8, params: []const @import("zzig").db.Value) !usize {
        const rewritten = try self.opts.provider.rewritePlaceholdersAlloc(self.gpa, sql);
        defer self.gpa.free(rewritten);
        return s.execute(rewritten, params);
    }

    // ── 多表事务 ────────────────────────────────────────────────
    //
    // 口径：**一个事务只能落在一个连接上**。同库多表完全没问题（同一会话、同一事务），
    // 跨库多表**没有分布式事务**——这里选择「明确报错」而不是：
    //   - 静默拆成两个独立事务（一半成功一半失败，最难查）；
    //   - 假装"自动分库"（两阶段提交需要协调者，本库没有，也不该偷偷做）。

    /// 校验一组表是否同属一个连接；不同则打印可定位的诊断并返回 `error.CrossDatabaseTransaction`。
    ///
    /// 返回归属的连接名（表都没配 `ConnName` 时返回主连接名，可能是空串）。
    pub fn connectionOfTables(self: *Dal, table_names: []const []const u8) ![]const u8 {
        if (table_names.len == 0) return self.connName();

        var first: []const u8 = "";
        var first_table: []const u8 = "";
        for (table_names, 0..) |tn, i| {
            const conn = try self.tableConnName(tn);
            if (i == 0) {
                first = conn;
                first_table = tn;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(conn, first)) continue;
            std.debug.print(
                "[zcode] 跨库事务被拒绝：表 {s} 归属连接 {s}，表 {s} 归属连接 {s}。\n" ++
                    "  一个事务只能在一个连接上执行；跨库写入需要业务补偿（Outbox / 两阶段），本库不做隐式拆分。\n",
                .{ first_table, first, tn, conn },
            );
            return error.CrossDatabaseTransaction;
        }
        return first;
    }

    /// 为「一组表」在**已有会话**上开启事务（同库多表）。
    ///
    /// - 表分属不同连接 → `error.CrossDatabaseTransaction`（附诊断，不静默拆库）；
    /// - 调用方必须保证 `s` 就是该连接的会话（先用 `sessionForConn(conn)` 开）。
    ///
    /// 用法：
    /// ```zig
    /// var s = try dal.beginForTables("User", "Role");  // 见下方便捷函数
    /// ```
    /// 注意：**不要**把 `Session` 按值返回给调用方——它内含 arena，复制会导致
    /// 两个副本共享同一份缓冲链，`deinit` 时崩溃。所以这里只接受 `*Session`。
    pub fn beginTransactionForTables(self: *Dal, s: *Session, table_names: []const []const u8) !void {
        _ = try self.connectionOfTables(table_names);
        _ = try s.beginTransaction(.default);
    }

    // ── 写入拦截器 ──────────────────────────────────────────────

    /// 挂上写入拦截器链（不接管所有权）。此后 `table()` 取到的表句柄都会应用它。
    pub fn setInterceptorChain(self: *Dal, chain: ?*interceptor.Chain) void {
        self.chain = chain;
    }

    // ── 服务端版本与方言能力 ────────────────────────────────────
    //
    // 目的只有一个：**让新语法默认被用起来，同时不把老库写炸**。
    // MySQL 8.0.19+ 的行别名、PG 的 `RETURNING` 都属此类（详见 `dialect.Features`）。
    //
    // 探测纪律：
    // - **每条 Dal 只探一次**（`probe_code` 是 atomic，探过就不再发 SQL）；
    // - 探测失败（无权限 / 中间件挡住 `SELECT VERSION()`）→ 记 `probe_failed` 走保守档，
    //   **不影响连接可用性**，只告警一次；
    // - SQL Server 不探：`@@VERSION` 返回的是 "Microsoft SQL Server 2022 (RTM) - 16.0..."，
    //   首个数字是发布年份，解析会错；它也不用这两个能力，保守档即可。

    /// 探测服务端版本（幂等；已探测过直接返回）。
    ///
    /// **用独立临时会话探测，绝不碰即将返回给调用方的那个会话**：
    /// `Session` 的 SQLite 语句缓存里，`Stmt` 持有 `*Db` 指针，而 `Session` 是**按值返回**
    /// 的（返回时地址会变）。若在 `openSessionWith` 里用主会话 prepare 一次再 `return s`，
    /// 缓存里的 `Stmt` 就指向失效地址，`deinit` 时 `finalize` 段错误（2026-11-13 实测踩到）。
    ///
    /// 代价：**整套 Dal 只多开一次连接**（不是每次开会话），SQLite 是本地微秒级，
    /// MySQL/PG 多一次握手——只在第一次发生，换来「新语法自动生效 + 老库自动降级」。
    fn probeVersionOnce(self: *Dal, opts: *const ConnectionOptions) void {
        if (self.probe_code.load(.acquire) != probe_unset) return;

        // SurrealDB：版本在 HTTP 头 `GET /version`（不是 SQL），单独探一次；
        // 版本串形如 `surrealdb-4.1.0-nightly-2026-…`，解析出 `4.1.0` 即可。
        if (opts.provider == .surreal) {
            var tmp = self.openDriverSession(opts) catch |e| {
                self.probe_code.store(probe_failed, .release);
                std.debug.print("[zcode] SurrealDB 版本探测失败（建临时会话）：{s}\n", .{@errorName(e)});
                return;
            };
            defer tmp.deinit();
            const conn = switch (tmp.driver) {
                .surreal => |*c| c,
                else => unreachable,
            };
            const raw = conn.serverVersionAlloc(self.gpa) catch {
                self.probe_code.store(probe_failed, .release);
                return;
            };
            defer self.gpa.free(raw);
            const parsed = dialect.ServerVersion.parse(raw) orelse {
                self.probe_code.store(probe_failed, .release);
                std.debug.print("[zcode] SurrealDB 版本串无法解析：{s}\n", .{raw});
                return;
            };
            var resolved = parsed;
            resolved.flavor = .surreal;
            self.probe_code.store(packServerVersion(resolved), .release);
            return;
        }

        const sql = switch (opts.provider) {
            .sqlite => "SELECT sqlite_version()",
            .mysql => "SELECT VERSION()",
            .nova => "SELECT VERSION()",
            .postgresql, .kingbase, .highgo, .vastbase => "SHOW server_version",
            // TDengine 有服务器版本函数；ClickHouse 有 `version()`；InfluxDB 没有 SQL（本类不探）
            .tdengine => "SELECT SERVER_VERSION()",
            .clickhouse => "SELECT version()",
            .duckdb => "SELECT version()",
            // SQL Server：`SERVERPROPERTY('ProductVersion')` 返回 `17.0.4025.3` 这种干净的
            // major.minor.build（**必须 CAST**：它的静态类型是 `sql_variant`，不 CAST 取不出文本）。
            // 不能用 `@@VERSION` —— 那串里的首数字是**发布年份**，解析必错。
            .sqlserver => "SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128))",
            // 其余（Access / SqlCe / Oracle / ODBC / MongoDB / InfluxDB）：没有统一的版本函数，
            // 或本类根本不用版本相关能力，直接保守档
            else => {
                self.probe_code.store(probe_failed, .release);
                return;
            },
        };

        if (opts.provider == .sqlserver) std.debug.print("[probe] SqlServer：开临时会话…\n", .{});
        var tmp = self.openDriverSession(opts) catch |e| {
            self.probe_code.store(probe_failed, .release);
            std.debug.print(
                "[zcode] 服务端版本探测失败（{s} 建临时会话）：{s}\n" ++
                    "  后续按保守档生成 SQL（不用 MySQL 行别名 / PG RETURNING），功能正常但少数优化不生效。\n",
                .{ opts.provider.name(), @errorName(e) },
            );
            return;
        };
        defer tmp.deinit();
        if (opts.provider == .sqlserver) std.debug.print("[probe] SqlServer：临时会话已建，查版本…\n", .{});

        const value = tmp.queryScalar(sql, &.{}) catch |e| {
            self.probe_code.store(probe_failed, .release);
            std.debug.print(
                "[zcode] 服务端版本探测失败（{s}）：{s}；{s}\n" ++
                    "  后续按保守档生成 SQL（不用 MySQL 行别名 / PG RETURNING），功能正常但少数优化不生效。\n",
                .{ sql, @errorName(e), tmp.lastError() },
            );
            return;
        };
        if (opts.provider == .sqlserver) std.debug.print("[probe] SqlServer：版本查询已返回\n", .{});
        const raw = if (value) |v| v.asText() else null;
        const text = raw orelse {
            self.probe_code.store(probe_failed, .release);
            std.debug.print("[zcode] 服务端版本探测失败（{s}）返回空值，按保守档处理\n", .{sql});
            return;
        };
        const parsed = dialect.ServerVersion.parse(text) orelse {
            self.probe_code.store(probe_failed, .release);
            std.debug.print(
                "[zcode] 服务端版本串无法解析：{s}（来自 {s}），按保守档处理\n",
                .{ text, sql },
            );
            return;
        };
        // 版本串多半只有数字（`8.0.29` / `3.54.1` / `16.2 (Debian ...)`），产品分支要靠**连接串声明的
        // provider** 补齐；但串里已经写明 `MariaDB` / `Percona` 时以串为准（那决定了行别名能不能用）。
        var resolved = parsed;
        if (resolved.flavor == .unknown) {
            resolved.flavor = switch (opts.provider) {
                .sqlite => .sqlite,
                .mysql, .nova => .mysql,
                .postgresql, .kingbase, .highgo, .vastbase => .postgresql,
                .tdengine => .tdengine,
                else => .unknown,
            };
        }
        self.probe_code.store(packServerVersion(resolved), .release);
    }

    /// 已探测到的服务端版本（未探测或探测失败返回 `null`）。
    pub fn serverVersion(self: *const Dal) ?dialect.ServerVersion {
        return unpackServerVersion(self.probe_code.load(.acquire));
    }

    /// 当前主连接生效的方言能力（探测失败 → 保守档 + 一次性告警）。
    pub fn features(self: *Dal) dialect.Features {
        return self.featuresFor(self.opts.provider);
    }

    /// 指定方言的生效能力。**只有探测到的版本与请求的方言同源时才采信**：
    /// 否则（还没连过库 / 探测失败）一律保守档。
    pub fn featuresFor(self: *Dal, kind: DatabaseKind) dialect.Features {
        if (kind != self.opts.provider) return dialect.Features.unknownVersion(kind);
        const code = self.probe_code.load(.acquire);
        if (unpackServerVersion(code)) |v| return dialect.Features.forVersion(kind, v);
        if (code == probe_failed and !self.probe_warned.swap(true, .acquire)) {
            // `describeAlloc` 返回的是**堆上的串**，打印完必须释放：早先直接把它塞进
            // `std.debug.print` 的参数里，每次 `table()` 都漏一块（实测 53 字节/次，
            // 2026-11-15 由集成测试的 SafeAllocator 抓到）。SQL Server 不探版本，
            // 所以它**每次**都走这条保守档分支。
            if (dialect.Features.conservative.describeAlloc(self.gpa)) |desc| {
                defer self.gpa.free(desc);
                std.debug.print(
                    "[zcode] {s}：服务端版本未知，方言能力按保守档（{s}）\n",
                    .{ kind.name(), desc },
                );
            } else |_| {
                std.debug.print(
                    "[zcode] {s}：服务端版本未知，方言能力按保守档（行别名=关 / RETURNING=关）\n",
                    .{kind.name()},
                );
            }
        }
        return dialect.Features.unknownVersion(kind);
    }

    /// 一行诊断：`MySQL 8.0.29 MySQL（行别名=开 / RETURNING=关）`。
    /// 运维第一眼要看的就是「到底连的哪个版本、开了哪些能力」。
    pub fn describeServerAlloc(self: *Dal) ![]u8 {
        const f = self.features();
        const feats = try f.describeAlloc(self.gpa);
        defer self.gpa.free(feats);
        if (self.serverVersion()) |v| {
            const ver = try v.describeAlloc(self.gpa);
            defer self.gpa.free(ver);
            return std.fmt.allocPrint(self.gpa, "{s}（{s}）", .{ ver, feats });
        }
        return std.fmt.allocPrint(self.gpa, "版本未知（{s}）", .{feats});
    }

    fn freeOptions(gpa: std.mem.Allocator, opts: *ConnectionOptions) void {
        opts.deinit(gpa);
    }

    /// 打开一个写会话；`Readonly=true` 时打开只读会话（写入在调用点报错）。
    ///
    /// 会话会带上 SQL 日志配置：连接名（日志前缀）+ 连接串 `ShowSQL`（`null` 则跟随全局设置）。
    pub fn openSession(self: *Dal) !Session {
        var s = try self.openSessionRaw();
        s.show_sql = self.opts.show_sql;
        s.conn_name = self.connName();
        return s;
    }

    fn openSessionRaw(self: *Dal) !Session {
        // **不要**另写一套打开逻辑：`openSessionRaw` 早先直接调 `sqlite.Db.open`（不带 PRAGMA），
        // 导致连接串里的 `JournalMode` / `Synchronous` / `CacheSize` 只在从库 / 命名连接上生效，
        // 主连接反而被忽略。统一收敛到 `openSessionWith`（全 null 时与 `Db.open` 完全等价）。
        return self.openSessionWith(&self.opts);
    }

    /// 取表句柄（按实体名或物理表名）。
    pub fn table(self: *Dal, name: []const u8) !TableRef {
        const t = self.model.table(name) orelse return error.TableNotFound;
        var ref = TableRef.init(self.gpa, self.opts.provider, t);
        ref.conn_name = self.tableConnName(t.name) catch self.connName();
        ref.features = self.featuresFor(self.opts.provider);
        ref.setWriteNotifier(@ptrCast(self), onTableWrite);
        ref.setInterceptorChain(self.chain);
        return ref;
    }

    /// 删除一张表（`DROP TABLE IF EXISTS`，标识符按方言加引号）。
    ///
    /// **切库「重建目标库」专用**：删掉后由 [`syncSchema`] 按模型重新建，
    /// 主键 / 自增起点 / 唯一索引一并重置——避免残留行与旧自增序列导致「Id 等唯一值对不上」。
    /// 普通业务代码不要用（`syncSchema` 是非破坏增量同步，能不清表就不清表）。
    pub fn dropTable(self: *Dal, s: *Session, table_name: []const u8) !void {
        const quoted = try self.opts.provider.quoteAlloc(self.gpa, table_name);
        defer self.gpa.free(quoted);
        const sql = try std.fmt.allocPrint(self.gpa, "DROP TABLE IF EXISTS {s}", .{quoted});
        defer self.gpa.free(sql);
        _ = try s.execute(sql, &.{});
        self.invalidateCachesOn(table_name, self.tableConnName(table_name) catch self.connName(), null);
    }

    fn onTableWrite(ctx: *anyopaque, table_name: []const u8, conn_name: []const u8, key: ?i64) void {
        const self: *Dal = @ptrCast(@alignCast(ctx));
        self.invalidateCachesOn(table_name, conn_name, key);
    }

    /// 实际生效的迁移档位（连接串优先，其次模型 `<Option><Migration>`，缺省 `On`）。
    pub fn effectiveMigration(self: *const Dal) Migration {
        if (self.opts.migration) |m| return m;
        if (self.model.options.migration()) |m| return m;
        return .on;
    }

    /// 结构同步（增量、非破坏）。SQLite 实现：
    /// 1. 表不存在 → 建表（含索引）
    /// 2. 表存在 → `PRAGMA table_info` 对比，缺列则 `ALTER TABLE ... ADD COLUMN`
    /// 3. 索引不存在 → `CREATE INDEX`
    ///
    /// 处理**模型里的全部表**：表级 `ConnName` 优先、模型级兜底，跨库表自动用对应连接执行。
    /// 只想处理某一个连接的表请用 [`syncSchemaFor`] / [`syncSchemaForAny`]。
    pub fn syncSchema(self: *Dal, s_main: *Session) !SchemaReport {
        return self.syncSchemaInner(s_main, null);
    }

    /// 连接过滤（`null` = 不按连接过滤，即 `syncSchema` 的行为）。
    pub const ConnFilter = struct {
        /// 目标连接名列表：表级 `ConnName` 命中**任一个**即算本连接的表（大小写不敏感）。
        /// 空列表 = 不按连接过滤。
        conn_names: []const []const u8,
        /// 是否处理「表级 `ConnName` 为空」的表（它们归属模型级 `ConnName`）。
        include_model_level: bool,
    };

    /// 同 [`syncSchema`]，但**只处理属于指定连接的表**（对齐 Rust `Pek.RCode::sync_schema_for`）。
    ///
    /// - `conn_name = null` → 不按连接过滤（等价 `syncSchema`）；
    /// - `include_model_level`：是否处理「没有表级 `ConnName`」的表（它们归属模型级连接）。
    pub fn syncSchemaFor(
        self: *Dal,
        s_main: *Session,
        conn_name: ?[]const u8,
        include_model_level: bool,
    ) !SchemaReport {
        const name = conn_name orelse return self.syncSchemaInner(s_main, null);
        const names = [_][]const u8{name};
        return self.syncSchemaInner(s_main, .{
            .conn_names = &names,
            .include_model_level = include_model_level,
        });
    }

    /// 同 [`syncSchemaFor`]，但允许「同一物理库上的多个连接别名」（对齐 Rust
    /// `Pek.RCode::sync_schema_for_any`）：表级 `ConnName` 命中任一个即算本连接的表。
    /// `conn_names` 为空 = 不按连接过滤。
    pub fn syncSchemaForAny(
        self: *Dal,
        s_main: *Session,
        conn_names: []const []const u8,
        include_model_level: bool,
    ) !SchemaReport {
        if (conn_names.len == 0) return self.syncSchemaInner(s_main, null);
        return self.syncSchemaInner(s_main, .{
            .conn_names = conn_names,
            .include_model_level = include_model_level,
        });
    }

    /// 一次性字段升级：把库里**大文本**的 `String` 列缩窄成模型生效长度（`varchar(n)`）。
    ///
    /// 场景：旧版把「模型没写 Length」的 String 建成 `longtext`，而 C# XCode 建的是 `varchar(50)`。
    /// 模型语义已对齐（`effectiveLength`），但**存量库**仍是 longtext。本函数负责安全升级：
    /// 1. `MAX(CHAR_LENGTH(col))` 预检：数据超过目标长度的列**不缩**（不截断、不报错）；
    /// 2. 缩窄前删掉该列上的索引（前缀索引 `col(191)` 会让 MODIFY 报 1089），改完按**原定义**重建；
    /// 3. 逐列返回结果；**不删列、不动可空性、不动无关索引**（区别于 `syncSchema(Full)`）。
    ///
    /// 方言：SQLite 无长度语义，直接返回空；其余按 `fieldTypeAlloc` + `alterColumnAlloc` 执行。
    ///
    /// 建议通过 [`applySchemaMigrations`] 作为一条带版本号的迁移调用（见 `SchemaMigration`），
    /// 这样同一次升级只会执行一次，后续版本可继续叠加。
    pub fn upgradeStringColumns(self: *Dal, s: *Session, alloc: std.mem.Allocator) ![]ColumnUpgrade {
        var out: std.ArrayListUnmanaged(ColumnUpgrade) = .empty;
        errdefer {
            for (out.items) |u| freeColumnUpgrade(alloc, u);
            out.deinit(alloc);
        }
        if (self.opts.provider == .sqlite) return try out.toOwnedSlice(alloc);

        for (self.model.tables) |*t| {
            if (t.is_view) continue;
            // 只处理归属当前会话连接的表（跨库表请对相应连接单独调用）
            const conn = self.model.tableConn(t);
            const on_main = conn == null or std.ascii.eqlIgnoreCase(conn.?, self.connName());
            if (!on_main) continue;

            const infos = existingColumnInfos(s, self.gpa, self.opts.provider, t.effectiveTableName()) catch continue;
            defer freeExistingColumns(self.gpa, infos);

            for (t.columns) |col| {
                if (col.data_type != .string) continue;
                const target = col.effectiveLength();
                if (target <= 0) continue; // 显式 Text：保持不限长
                const col_name = t.effectiveColumnName(@constCast(&col));
                const db_col = findExistingColumn(infos, col_name) orelse continue;
                if (!isTextualDbType(db_col.type_text)) continue; // 已经是 varchar(n)

                const model_type = try self.opts.provider.fieldTypeAlloc(self.gpa, col);
                defer self.gpa.free(model_type);
                var max_len: ?i64 = null;
                if (maxCharLengthAlloc(s, self.gpa, self.opts.provider, t.effectiveTableName(), col_name)) |m| {
                    max_len = m;
                } else |e| {
                    try out.append(alloc, try makeUpgrade(alloc, t.name, col_name, db_col.type_text, model_type, null, .failed, @errorName(e)));
                    continue;
                }
                if (max_len) |m| {
                    if (m > target) {
                        try out.append(alloc, try makeUpgrade(alloc, t.name, col_name, db_col.type_text, model_type, m, .skipped_too_long, ""));
                        continue;
                    }
                }

                // 1) 先挪走该列上的索引（前缀索引会让 MODIFY 报 1089），记录定义以便重建
                var dropped: std.ArrayListUnmanaged(ExistingIndex) = .empty;
                defer self.freeDroppedIndexes(&dropped);
                try self.dropIndexesForColumn(s, t, col_name, &dropped);

                // 2) 改列；失败也要把索引按原定义补回去
                var ok = true;
                var fail_msg: []const u8 = "";
                if (try self.opts.provider.alterColumnAlloc(self.gpa, t, col)) |alter_sql| {
                    defer self.gpa.free(alter_sql);
                    _ = s.execute(alter_sql, &.{}) catch |err| {
                        ok = false;
                        fail_msg = @errorName(err);
                        std.debug.print("[upgrade] 缩窄失败：{s}.{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, col_name, alter_sql, s.lastError() });
                    };
                } else {
                    ok = false;
                    fail_msg = "方言不支持改列";
                }

                // 3) 重建索引（按原定义；`createIndexAlloc` 按当前列类型生成整列索引）
                self.rebuildIndexesForColumn(s, t, dropped.items);

                try out.append(alloc, try makeUpgrade(alloc, t.name, col_name, db_col.type_text, model_type, max_len, if (ok) .upgraded else .failed, fail_msg));
            }
        }
        return try out.toOwnedSlice(alloc);
    }

    /// 一次性「放宽」迁移：把模型**不限长**（`DataType="Text"` / `RawType="text"` / `Length="0"`）
    /// 但库里仍是有限长字符型的列改回不限长（MySQL `longtext`）。
    ///
    /// # 为什么需要
    /// 更早的模型解析只认 `DataType="Text"`，漏识别本仓库常用的
    /// `DataType="String" RawType="text" Length="0"`，把 `SysMenu.Auth` 建成了 `varchar(50)`；
    /// 插入 215 字符的权限 JSON 时 MySQL 直接 **1406 Data too long**（2026-12-08 线上）。
    /// 解析已修（新库不再建窄），但**已经建错的库**必须靠这条迁移改回来 ——
    /// [`upgradeStringColumns`] 只「缩窄」，不会「放宽」。
    ///
    /// 与 `upgradeStringColumns` 同款安全措施：先删该列索引 → 改列 → 按原定义重建；
    /// SQLite 无长度语义，直接返回空。
    pub fn widenTextColumns(self: *Dal, s: *Session, alloc: std.mem.Allocator) ![]ColumnUpgrade {
        var out: std.ArrayListUnmanaged(ColumnUpgrade) = .empty;
        errdefer {
            for (out.items) |u| freeColumnUpgrade(alloc, u);
            out.deinit(alloc);
        }
        if (self.opts.provider == .sqlite) return try out.toOwnedSlice(alloc);

        for (self.model.tables) |*t| {
            if (t.is_view) continue;
            const conn = self.model.tableConn(t);
            const on_main = conn == null or std.ascii.eqlIgnoreCase(conn.?, self.connName());
            if (!on_main) continue;

            const infos = existingColumnInfos(s, self.gpa, self.opts.provider, t.effectiveTableName()) catch continue;
            defer freeExistingColumns(self.gpa, infos);

            for (t.columns) |col| {
                if (col.data_type != .string) continue;
                if (col.effectiveLength() > 0) continue; // 明确长度：不归本函数
                const col_name = t.effectiveColumnName(@constCast(&col));
                const db_col = findExistingColumn(infos, col_name) orelse continue;
                if (isTextualDbType(db_col.type_text)) continue; // 已经是不限长

                const model_type = try self.opts.provider.fieldTypeAlloc(self.gpa, col);
                defer self.gpa.free(model_type);

                var dropped: std.ArrayListUnmanaged(ExistingIndex) = .empty;
                defer self.freeDroppedIndexes(&dropped);
                try self.dropIndexesForColumn(s, t, col_name, &dropped);

                var ok = true;
                var fail_msg: []const u8 = "";
                if (try self.opts.provider.alterColumnAlloc(self.gpa, t, col)) |alter_sql| {
                    defer self.gpa.free(alter_sql);
                    _ = s.execute(alter_sql, &.{}) catch |err| {
                        ok = false;
                        fail_msg = @errorName(err);
                        std.debug.print("[upgrade] 放宽失败：{s}.{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, col_name, alter_sql, s.lastError() });
                    };
                } else {
                    ok = false;
                    fail_msg = "方言不支持改列";
                }

                self.rebuildIndexesForColumn(s, t, dropped.items);

                try out.append(alloc, try makeUpgrade(alloc, t.name, col_name, db_col.type_text, model_type, null, if (ok) .upgraded else .failed, fail_msg));
            }
        }
        return try out.toOwnedSlice(alloc);
    }

    /// 改列前把该列上的索引挪走（前缀索引 / text 列整列索引会让 MySQL `MODIFY` 报 1089/1170），
    /// 记下定义以便改完重建。删除失败只告警、继续（重建时按当前列类型重新生成）。
    fn dropIndexesForColumn(
        self: *Dal,
        s: *Session,
        t: *const model.TableMeta,
        col_name: []const u8,
        dropped: *std.ArrayListUnmanaged(ExistingIndex),
    ) !void {
        const specs = (try existingIndexSpecs(s, self.gpa, self.opts.provider, t.effectiveTableName())) orelse return;
        defer freeIndexSpecs(self.gpa, specs);
        for (specs) |e| {
            if (e.columns.len == 0) continue;
            if (!indexHasColumn(e.columns, col_name)) continue;
            // 扩展索引（FULLTEXT / HNSW / IVF / 部分索引）：这里只能记下「列 + 唯一性」，
            // 重建会丢掉方法与向量参数 → 干脆不挪走（改列若因此失败，错误照实抛给调用方）。
            if (e.method != .btree or e.where_clause) {
                std.debug.print("[upgrade] 索引 {s}.{s} 是扩展索引（{s}），改列前不自动删除（重建会丢方法/参数）\n", .{ t.name, e.name, e.method.name() });
                continue;
            }
            var rep = SchemaReport{};
            self.dropIndexByName(s, t, e.name, true, &rep) catch |err| {
                std.debug.print("[upgrade] 删索引失败：{s}.{s}（{s}）\n", .{ t.name, e.name, @errorName(err) });
                continue;
            };
            const cols_copy = try self.gpa.alloc([]const u8, e.columns.len);
            for (e.columns, 0..) |c, i| cols_copy[i] = try self.gpa.dupe(u8, c);
            try dropped.append(self.gpa, .{
                .name = try self.gpa.dupe(u8, e.name),
                .unique = e.unique,
                .columns = cols_copy,
            });
        }
    }

    /// 按原定义重建索引（`createIndexAlloc` 会按**当前**列类型生成整列索引或前缀索引）。
    fn rebuildIndexesForColumn(self: *Dal, s: *Session, t: *const model.TableMeta, dropped: []const ExistingIndex) void {
        for (dropped) |d| {
            const idx = model.IndexMeta{ .name = d.name, .columns = d.columns, .unique = d.unique };
            if (self.opts.provider.createIndexAlloc(self.gpa, t, idx)) |maybe_sql| {
                const sql = maybe_sql orelse continue;
                defer self.gpa.free(sql);
                self.execIndexDdl(s, sql, t.effectiveTableName()) catch |err| {
                    std.debug.print("[upgrade] 重建索引失败：{s}.{s}（{s}）\n  SQL: {s}\n  错误: {s}\n", .{ t.name, d.name, @errorName(err), sql, s.lastError() });
                };
            } else |_| {}
        }
    }

    /// 释放 [`Dal::dropIndexesForColumn`] 收集的索引定义。
    fn freeDroppedIndexes(self: *Dal, dropped: *std.ArrayListUnmanaged(ExistingIndex)) void {
        for (dropped.items) |d| {
            self.gpa.free(d.name);
            for (d.columns) |c| self.gpa.free(c);
            self.gpa.free(d.columns);
        }
        dropped.deinit(self.gpa);
    }

    /// 结构版本表名（固定放在业务库里；不存在时自动创建）。
    pub const schema_history_table = "__ZCodeSchemaHistory";

    /// 执行「带版本号的结构迁移」：只跑 `version > 当前记录` 的步骤，跑完记一行历史。
    ///
    /// 用法（消费方固定这样写，**不要**再写一次性升级代码）：
    /// ```zig
    /// const steps = [_]zcode.dal.SchemaMigration{
    ///     .{ .version = 1, .name = "String 长文本列缩窄", .apply = v1.apply },
    /// };
    /// const applied = try dal.applySchemaMigrations(&s, alloc, &steps);
    /// ```
    ///
    /// 语义：
    /// - **幂等**：已记录的版本不再执行；步骤内部仍要尽量幂等（DDL 用 IF NOT EXISTS / 幂等错误判定）；
    /// - **失败即停**：某一步失败 → 抛错、不记录该版本，下次启动会重试；
    /// - **并发安全**：历史表 `Version` 是主键，两个实例同时跑到同一步时，后到者插入冲突 → 视为已完成；
    /// - **可累积**：以后加结构变更只需追加 `version` 更大的步骤，老库会从当前版本逐级补上。
    pub fn applySchemaMigrations(
        self: *Dal,
        s: *Session,
        alloc: std.mem.Allocator,
        steps: []const SchemaMigration,
    ) ![]AppliedMigration {
        try self.ensureSchemaHistory(s);
        const current = try self.currentSchemaVersion(s, alloc);

        var applied: std.ArrayListUnmanaged(AppliedMigration) = .empty;
        errdefer applied.deinit(alloc);

        for (steps) |step| {
            if (step.version <= current) continue;
            try step.apply(self, s, alloc);
            self.recordSchemaVersion(s, step) catch |e| {
                // 并发：另一个实例已写入同一版本 → 目标已达成
                if (isIdempotentInsertError(s.lastError())) {
                    std.debug.print("[migration] v{d} 已由其它实例记录，跳过\n", .{step.version});
                } else {
                    std.debug.print("[migration] 记录 v{d}（{s}）失败：{s}\n  错误: {s}\n", .{ step.version, step.name, @errorName(e), s.lastError() });
                    return e;
                }
            };
            try applied.append(alloc, .{ .version = step.version, .name = step.name });
        }
        return try applied.toOwnedSlice(alloc);
    }

    /// 当前结构版本（历史表不存在 / 无记录 = 0）。
    pub fn schemaVersion(self: *Dal) !i32 {
        var s = try self.openSession();
        defer s.deinit();
        try self.ensureSchemaHistory(&s);
        return self.currentSchemaVersion(&s, self.gpa);
    }

    fn ensureSchemaHistory(self: *Dal, s: *Session) !void {
        if (try tableExists(s, self.opts.provider, schema_history_table)) return;
        const q = try self.opts.provider.quoteAlloc(self.gpa, schema_history_table);
        defer self.gpa.free(q);
        const q_ver = try self.opts.provider.quoteAlloc(self.gpa, "Version");
        defer self.gpa.free(q_ver);
        const q_name = try self.opts.provider.quoteAlloc(self.gpa, "Name");
        defer self.gpa.free(q_name);
        const q_time = try self.opts.provider.quoteAlloc(self.gpa, "ApplyTime");
        defer self.gpa.free(q_time);
        const sql = try std.fmt.allocPrint(
            self.gpa,
            "CREATE TABLE {s} ({s} INT NOT NULL PRIMARY KEY, {s} VARCHAR(200), {s} VARCHAR(30))",
            .{ q, q_ver, q_name, q_time },
        );
        defer self.gpa.free(sql);
        _ = s.execute(sql, &.{}) catch |e| {
            if (isIdempotentDdlError(s.lastError())) return;
            std.debug.print("[migration] 创建结构版本表失败：{s}\n  错误: {s}\n", .{ sql, s.lastError() });
            return e;
        };
    }

    fn currentSchemaVersion(self: *Dal, s: *Session, alloc: std.mem.Allocator) !i32 {
        const q = try self.opts.provider.quoteAlloc(self.gpa, schema_history_table);
        defer self.gpa.free(q);
        const q_ver = try self.opts.provider.quoteAlloc(self.gpa, "Version");
        defer self.gpa.free(q_ver);
        const sql = try std.fmt.allocPrint(self.gpa, "SELECT MAX({s}) AS v FROM {s}", .{ q_ver, q });
        defer self.gpa.free(sql);
        _ = alloc;
        const rows = try s.queryRows(sql, &.{});
        if (rows.len == 0 or rows[0].values.len == 0) return 0;
        return @intCast(rows[0].values[0].asI64() orelse 0);
    }

    fn recordSchemaVersion(self: *Dal, s: *Session, step: SchemaMigration) !void {
        const q = try self.opts.provider.quoteAlloc(self.gpa, schema_history_table);
        defer self.gpa.free(q);
        const q_ver = try self.opts.provider.quoteAlloc(self.gpa, "Version");
        defer self.gpa.free(q_ver);
        const q_name = try self.opts.provider.quoteAlloc(self.gpa, "Name");
        defer self.gpa.free(q_name);
        const q_time = try self.opts.provider.quoteAlloc(self.gpa, "ApplyTime");
        defer self.gpa.free(q_time);
        const sql = try std.fmt.allocPrint(
            self.gpa,
            "INSERT INTO {s} ({s}, {s}, {s}) VALUES (?, ?, ?)",
            .{ q, q_ver, q_name, q_time },
        );
        defer self.gpa.free(sql);
        var stamp_buf: [24]u8 = undefined;
        const stamp = std.fmt.bufPrint(
            &stamp_buf,
            "{d}",
            .{@divTrunc(@import("zzig").compat.nanoTimestamp(), @as(i128, std.time.ns_per_s))},
        ) catch "";
        _ = try s.execute(sql, &.{
            .{ .int = @intCast(step.version) },
            .{ .text = step.name },
            .{ .text = stamp },
        });
    }

    /// 表是否通过连接过滤（规则与 Rust `sync_schema_inner` 一致）。
    fn tablePassesFilter(t: *const model.TableMeta, f: ConnFilter) bool {
        const own = t.conn_name orelse return f.include_model_level;
        const trimmed = std.mem.trim(u8, own, " \t\r\n");
        if (trimmed.len == 0) return f.include_model_level;
        if (f.conn_names.len == 0) return true; // 空列表 = 不按连接过滤

        for (f.conn_names) |cn| {
            const target = std.mem.trim(u8, cn, " \t\r\n");
            if (target.len > 0 and std.ascii.eqlIgnoreCase(trimmed, target)) return true;
        }
        return false;
    }

    fn syncSchemaInner(self: *Dal, s_main: *Session, filter: ?ConnFilter) !SchemaReport {
        var report = SchemaReport{};

        // 跨库表的会话由本函数按 Model.xml 的连接规则自行打开并关闭（不借用调用方的会话）。
        var owned: ?Session = null;
        defer if (owned) |*o| o.deinit();

        const global = self.effectiveMigration();
        if (global == .off) {
            report.tables_skipped = self.model.tables.len;
            report.executed = false;
            return report;
        }
        report.executed = global.canExecute();

        for (self.model.tables) |*t| {
            // ── 连接过滤（仅 `syncSchemaFor*` 启用）：表级 ConnName 命中任一目标连接、
            // 或无表级 ConnName 且 include_model_level 才继续；否则跳过。
            if (filter) |f| {
                if (!tablePassesFilter(t, f)) {
                    report.tables_skipped += 1;
                    continue;
                }
            }

            // ── 连接路由：**表级 `ConnName` 优先、模型级兜底**（唯一规则在 `EntityModel.tableConn`）——
            // 不在这里重新拼连接名，也不允许“没挂连接就建到主库”这种静默降级。
            const conn = self.model.tableConn(t);
            const on_main = conn == null or std.ascii.eqlIgnoreCase(conn.?, self.connName());

            if (owned) |*o| {
                o.deinit();
                owned = null;
            }
            var cur: *Session = s_main;
            if (!on_main) {
                const cs = self.sessionForConn(conn.?) catch |e| {
                    std.debug.print(
                        "[sync_schema] 表 {s} 归属连接 {s}，但该连接未挂载（拒绝静默建到主库）。\n" ++
                            "  请先用 attachConnection(\"{s}\", 连接串) 挂上，或确认 Model.xml 的表级 ConnName 是否正确。\n",
                        .{ t.name, conn.?, conn.? },
                    );
                    return e;
                };
                owned = cs;
                cur = &owned.?;
            }
            // 循环体内沿用原变量名：后续所有 DDL 都作用在“本表自己的连接”上
            const s = cur;

            // 表级档位只能更保守（C# `ResolveMigration` 的 min 语义）
            const migration = global.tighten(t.migration);
            if (migration == .off) {
                report.tables_skipped += 1;
                continue;
            }
            if (t.is_view) {
                report.tables_skipped += 1;
                continue;
            }
            const execute_ddl = migration.canExecute();
            const exists = tableExists(s, self.opts.provider, t.effectiveTableName()) catch |e| {
                std.debug.print("[sync_schema] 查询表是否存在失败：{s}（{s}）错误：{s}\n", .{ t.name, @errorName(e), s.lastError() });
                return e;
            };
            if (!exists) {
                const stmts = self.opts.provider.createTableAlloc(self.gpa, t) catch |e| {
                    std.debug.print("[sync_schema] 生成建表语句失败：{s}（{s}）\n", .{ t.name, @errorName(e) });
                    return e;
                };
                defer {
                    for (stmts) |stmt| self.gpa.free(stmt);
                    self.gpa.free(stmts);
                }
                if (execute_ddl) {
                    for (stmts) |stmt| {
                        self.execIndexDdl(s, stmt, null) catch |e| {
                            std.debug.print("[sync_schema] 建表失败：{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, stmt, s.lastError() });
                            return e;
                        };
                    }
                }
                report.tables_created += 1;
                // 建表语句里已含索引，口径与「表已存在」分支保持一致
                for (t.indexes) |idx| {
                    if (try self.opts.provider.createIndexAlloc(self.gpa, t, idx)) |idx_sql| {
                        self.gpa.free(idx_sql);
                        report.indexes_created += 1;
                    }
                }
                continue;
            }

            // 已存在：补列
            const existing = try existingColumns(s, self.gpa, self.opts.provider, t.effectiveTableName());
            defer freeColumnNames(self.gpa, existing);

            for (t.columns) |col| {
                if (containsIgnoreCase(existing, t.effectiveColumnName(@constCast(&col)))) continue;
                const sql = try self.opts.provider.addColumnAlloc(self.gpa, t, col);
                defer self.gpa.free(sql);
                if (execute_ddl) {
                    _ = s.execute(sql, &.{}) catch |e| {
                        std.debug.print("[sync_schema] 补列失败：{s}.{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, col.name, sql, s.lastError() });
                        return e;
                    };
                }
                report.columns_added += 1;
            }

            // 索引：按**列组合**幂等比对（对齐 Rust `Pek.RCode::sync_table_indexes`）。
            // 库里的索引名未必等于 Zig 生成名（C# `BindIndex` 名如 `IU_DH_Project_AccessId`），
            // 只按名字判「不存在」会再建一条同列索引。
            const specs = try existingIndexSpecs(s, self.gpa, self.opts.provider, t.effectiveTableName());
            defer if (specs) |x| freeIndexSpecs(self.gpa, x);

            for (t.indexes) |idx| {
                const idx_sql_opt = try self.opts.provider.createIndexAlloc(self.gpa, t, idx);
                if (idx_sql_opt == null) continue;
                const idx_sql = idx_sql_opt.?;
                defer self.gpa.free(idx_sql);

                const idx_name = try self.opts.provider.indexNameAlloc(self.gpa, t, idx);
                defer self.gpa.free(idx_name);

                // wodenbase 扩展索引（全文 / 向量 / 部分索引）：语义不止「同列」，按**名字 + 方法**判存在；
                // 同名但方法（或是否有部分谓词）不同 → 先删再建（对齐 Rust `Pek.RCode::sync_table_indexes`）。
                if (idx.method != .btree or idx.where_clause != null) {
                    var satisfied = false;
                    var stale_name: ?[]const u8 = null;
                    if (specs) |list| {
                        for (list) |e| {
                            if (!std.ascii.eqlIgnoreCase(e.name, idx_name)) continue;
                            if (e.method == idx.method and e.where_clause == (idx.where_clause != null)) {
                                satisfied = true;
                            } else {
                                stale_name = e.name;
                            }
                            break;
                        }
                    } else if (try indexExists(s, self.opts.provider, idx_name)) {
                        satisfied = true; // 读不到方法/谓词的方言：回退按名字
                    }
                    if (satisfied) continue;
                    if (stale_name) |old_name| {
                        try self.dropIndexByName(s, t, old_name, execute_ddl, &report);
                    }
                    if (execute_ddl) {
                        self.execIndexDdl(s, idx_sql, t.effectiveTableName()) catch |e| {
                            std.debug.print("[sync_schema] 建索引失败：{s}.{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, idx_name, idx_sql, s.lastError() });
                            return e;
                        };
                    }
                    report.indexes_created += 1;
                    continue;
                }

                // 表达式索引读不回列（information_schema 里为 NULL）→ 只能按名字判存在
                if (idx.expression != null) {
                    if (try indexExists(s, self.opts.provider, idx_name)) continue;
                } else if (specs) |list| {
                    if (indexSatisfiedBy(list, idx.columns, idx.unique)) continue;
                } else if (try indexExists(s, self.opts.provider, idx_name)) {
                    // 方言读不到列级信息 → 回退按名字（保守）
                    continue;
                }

                if (execute_ddl) {
                    self.execIndexDdl(s, idx_sql, t.effectiveTableName()) catch |e| {
                        std.debug.print("[sync_schema] 建索引失败：{s}.{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, idx_name, idx_sql, s.lastError() });
                        return e;
                    };
                }
                report.indexes_created += 1;
            }

            // 顺序：**先删索引再删列** —— 引用该列的索引会让 DROP COLUMN 报
            //「error in index ... after drop column: no such column」。
            //
            // 档位口径（对齐 Rust `Pek.RCode::sync_table_indexes` 的原话：
            // 「索引增删不改数据，**宽度档位（`On`）即执行**，只读档收集到 `pending_sql`」）：
            // - **补索引 / 普通→唯一升级 / 删多余索引** → `On` 档就执行（`ReadOnly` 只收集）；
            // - **列放宽**（长度/精度变大）→ `On` 档（Rust 同口径；Zig 暂时保守归入 Full）；
            // - **列缩窄 / 类型变更 / 删列** → 只有 `Full`。
            try self.dropExtraIndexes(s, t, execute_ddl, &report);
            try self.alterChangedColumns(s, t, migration, execute_ddl, &report);
            if (!migration.onlyCreate()) {
                try self.dropExtraColumns(s, t, existing, execute_ddl, &report);
            }
        }
        return report;
    }

    /// 执行一条 DDL；**MySQL 1089 降级**：去掉索引 DDL 里的 `(191)` 前缀重试一次。
    ///
    /// 成因（与 Rust `Pek.RCode::exec_ddl` 同口径）：模型里 `String` 列**没声明 Length**
    /// 时按 longtext 生成索引 DDL，带 `(191)` 前缀；但目标库的表是 C# 建的
    /// （XCode `String` 未声明长度默认短 varchar，如 `varchar(50)`），
    /// `syncSchema` **不改列类型**，于是前缀比列还长 → `ERROR 1089 Incorrect prefix key`。
    /// 降级去掉前缀：短列整列建索引能成功；真是 TEXT/BLOB 时原 DDL 本就不会报 1089
    /// （那种情况去前缀会报 1170，属真错误，照常抛出）。
    fn execIndexDdl(self: *Dal, s: *Session, sql: []const u8, table_name: ?[]const u8) !void {
        _ = s.execute(sql, &.{}) catch |e| {
            if (self.opts.provider != .mysql) return e;
            if (isPrefixKeyTooLong(s.lastError())) {
                // 只对「索引 DDL」做降级：建表语句里也可能出现 `varchar(191)`，那不是前缀，不能动。
                if (indexOfIgnoreCase(sql, " index ") == null) return e;
                const fallback = (stripMysqlIndexPrefixAlloc(self.gpa, sql) catch |strip_err| {
                    std.debug.print("[sync_schema] 去掉索引前缀失败（{s}）：{s}\n", .{ sql, @errorName(strip_err) });
                    return e;
                }) orelse return e;
                defer self.gpa.free(fallback);
                std.debug.print(
                    "[sync_schema] 索引前缀超长（MySQL 1089，模型未声明长度而库里是短列），已去掉 ({d}) 重试：{s}\n",
                    .{ dialect.mysql_index_prefix_chars, sql },
                );
                _ = try s.execute(fallback, &.{});
                return;
            }

            if (isKeyLengthExceeded(s.lastError())) {
                const tname = table_name orelse return e;
                if (!self.relaxRowFormat(s, tname)) return e;
                _ = try s.execute(sql, &.{});
                return;
            }
            return e;
        };
    }
    /// 把表行格式改成 `DYNAMIC`（仅 MySQL），突破 `COMPACT`/`REDUNDANT` 的 767 字节索引键上限。
    ///
    /// `ALTER TABLE ... ROW_FORMAT=DYNAMIC` **不改数据、不改列语义**，只让索引键上限从 767
    /// 提升到 3072 字节（还需服务端 `innodb_large_prefix=ON`，MySQL 5.7+/8 默认开启）。
    /// 失败（MyISAM / 5.6 Antelope / 无 ALTER 权限）返回 `false`，由调用方按原错误交人工；
    /// 具体原因打日志（不吞）。
    fn relaxRowFormat(self: *Dal, s: *Session, table_name: []const u8) bool {
        const quoted = self.opts.provider.quoteAlloc(self.gpa, table_name) catch |e| {
            std.debug.print("[sync_schema] 行格式调整跳过（引用表名失败 {s}）：{s}\n", .{ table_name, @errorName(e) });
            return false;
        };
        defer self.gpa.free(quoted);
        const sql = std.fmt.allocPrint(self.gpa, "ALTER TABLE {s} ROW_FORMAT=DYNAMIC", .{quoted}) catch |e| {
            std.debug.print("[sync_schema] 行格式调整跳过（拼 SQL 失败 {s}）：{s}\n", .{ table_name, @errorName(e) });
            return false;
        };
        defer self.gpa.free(sql);
        _ = s.execute(sql, &.{}) catch {
            std.debug.print(
                "[sync_schema] 行格式调整失败（{s}），按原错误交人工：{s}\n  SQL: {s}\n",
                .{ table_name, s.lastError(), sql },
            );
            return false;
        };
        std.debug.print(
            "[sync_schema] 表 {s} 行格式已改为 DYNAMIC（原 COMPACT/REDUNDANT 的 767 字节索引键上限不够用），已重试建索引\n",
            .{table_name},
        );
        return true;
    }

    /// 删除「库里有、模型里没有」的列（`Migration=Full`）。
    fn dropExtraColumns(
        self: *Dal,
        s: *Session,
        t: *const model.TableMeta,
        existing: []const []const u8,
        execute_ddl: bool,
        report: *SchemaReport,
    ) !void {
        const quoted_table = try self.opts.provider.quoteAlloc(self.gpa, t.effectiveTableName());
        defer self.gpa.free(quoted_table);

        for (existing) |col_name| {
            if (modelHasColumn(t, col_name)) continue;

            const quoted_col = try self.opts.provider.quoteAlloc(self.gpa, col_name);
            defer self.gpa.free(quoted_col);
            const sql = try std.fmt.allocPrint(self.gpa, "ALTER TABLE {s} DROP COLUMN {s}", .{ quoted_table, quoted_col });
            defer self.gpa.free(sql);

            if (execute_ddl) {
                _ = s.execute(sql, &.{}) catch |e| {
                    std.debug.print(
                        "[sync_schema] 删列失败：{s}.{s}\n  SQL: {s}\n  错误: {s}\n  （SQLite 需 3.35+，且不能删主键/被索引列）\n",
                        .{ t.name, col_name, sql, s.lastError() },
                    );
                    return e;
                };
            }
            report.columns_dropped += 1;
        }
    }

    /// 删除「库里有、模型里没有」的索引（对齐 Rust `Pek.RCode::sync_table_indexes` 的清理段）。
    ///
    /// 判定口径：**按列组合**（不是按索引名）——
    /// - 模型里有同列组合的索引 → 保留（哪怕名字与 Zig 生成名不同，例如 C# 的 `BindIndex` 名）；
    /// - 同列组合已有唯一索引，残留的普通索引 → 冗余，删；
    /// - 表达式索引读不回列 → 保守不删；
    /// - 读不到列级信息的方言 → 回退按名字（与原来行为一致）。
    fn dropExtraIndexes(
        self: *Dal,
        s: *Session,
        t: *const model.TableMeta,
        execute_ddl: bool,
        report: *SchemaReport,
    ) !void {
        if (try existingIndexSpecs(s, self.gpa, self.opts.provider, t.effectiveTableName())) |list| {
            defer freeIndexSpecs(self.gpa, list);
            for (list) |e| {
                if (e.columns.len == 0) continue; // 表达式索引读不回列 → 不判断

                const in_model = blk: {
                    for (t.indexes) |idx| {
                        if (idx.expression != null) continue;
                        // 方法必须一致：模型里的 HNSW 索引不代表库里同列的 BTree 索引「在模型里」，
                        // 反之亦然（否则会把迁移/重建的索引误删）。
                        if (idx.method != e.method) continue;
                        if (idx.method != .btree and (idx.where_clause != null) != e.where_clause) continue;
                        if (sameIndexColumns(idx.columns, e.columns)) break :blk true;
                    }
                    break :blk false;
                };
                var redundant = false;
                if (!e.unique and e.method == .btree and !e.where_clause) {
                    for (list) |o| {
                        if (o.method != .btree or o.where_clause) continue;
                        if (o.unique and o.columns.len > 0 and sameIndexColumns(o.columns, e.columns)) {
                            redundant = true;
                            break;
                        }
                    }
                }
                if (in_model and !redundant) continue;
                try self.dropIndexByName(s, t, e.name, execute_ddl, report);
            }
            return;
        }

        // 回退：方言读不到列级信息 → 按名字判定（保守，与原行为一致）
        const existing = try existingIndexes(s, self.gpa, self.opts.provider, t.effectiveTableName());
        defer freeColumnNames(self.gpa, existing);

        for (existing) |idx_name| {
            // SQLite 的隐式索引（sqlite_autoindex_*）不能删
            if (std.ascii.startsWithIgnoreCase(idx_name, "sqlite_autoindex")) continue;
            if (try self.modelHasIndex(t, idx_name)) continue;
            try self.dropIndexByName(s, t, idx_name, execute_ddl, report);
        }
    }

    /// 按名字删一条索引（各方言语句不同；`execute_ddl=false` 只计数）。
    fn dropIndexByName(
        self: *Dal,
        s: *Session,
        t: *const model.TableMeta,
        idx_name: []const u8,
        execute_ddl: bool,
        report: *SchemaReport,
    ) !void {
        const sql = switch (self.opts.provider) {
            .sqlite => blk: {
                const quoted = try self.opts.provider.quoteAlloc(self.gpa, idx_name);
                defer self.gpa.free(quoted);
                break :blk try std.fmt.allocPrint(self.gpa, "DROP INDEX {s}", .{quoted});
            },
            .mysql => blk: {
                const quoted_table = try self.opts.provider.quoteAlloc(self.gpa, t.effectiveTableName());
                defer self.gpa.free(quoted_table);
                const quoted_idx = try self.opts.provider.quoteAlloc(self.gpa, idx_name);
                defer self.gpa.free(quoted_idx);
                break :blk try std.fmt.allocPrint(self.gpa, "ALTER TABLE {s} DROP INDEX {s}", .{ quoted_table, quoted_idx });
            },
            .sqlserver => blk: {
                const quoted_table = try self.opts.provider.quoteAlloc(self.gpa, t.effectiveTableName());
                defer self.gpa.free(quoted_table);
                const quoted_idx = try self.opts.provider.quoteAlloc(self.gpa, idx_name);
                defer self.gpa.free(quoted_idx);
                break :blk try std.fmt.allocPrint(self.gpa, "DROP INDEX {s} ON {s}", .{ quoted_idx, quoted_table });
            },
            else => return error.Unsupported,
        };
        defer self.gpa.free(sql);

        if (execute_ddl) {
            _ = s.execute(sql, &.{}) catch |e| {
                std.debug.print("[sync_schema] 删索引失败：{s}.{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, idx_name, sql, s.lastError() });
                return e;
            };
        }
        report.indexes_dropped += 1;
    }

    /// 列结构对齐：类型 / 字符串长度 / 精度小数位。
    ///
    /// - MySQL / SQL Server / Oracle / PostgreSQL 系：`ALTER TABLE ... MODIFY/ALTER COLUMN`
    /// - SQLite：没有 `ALTER COLUMN`，只能**整表重建**（见 `rebuildSqliteTable`）
    /// - **可空性不自动改**（存量 NULL 会让约束失败），只打日志提醒
    ///
    /// 档位（对齐 Rust `Pek.RCode::apply_column_changes`）：
    /// - **放宽**（长度/精度变大、或变成无限制的 Text）→ `On` 档即执行（不丢数据）；
    /// - **缩窄 / 基础类型变更** → 仅 `Full`；
    /// - SQLite 的整表重建风险高（重命名会带走视图/触发器指向），**只在 `Full` 做**，`On` 只打提示。
    fn alterChangedColumns(
        self: *Dal,
        s: *Session,
        t: *const model.TableMeta,
        migration: model.Migration,
        execute_ddl: bool,
        report: *SchemaReport,
    ) !void {
        const infos = existingColumnInfos(s, self.gpa, self.opts.provider, t.effectiveTableName()) catch |e| {
            std.debug.print(
                "[sync_schema] 读取 {s} 的现有列类型失败（{s}），本轮跳过改列比对\n",
                .{ t.name, @errorName(e) },
            );
            return;
        };
        defer freeExistingColumns(self.gpa, infos);

        var sqlite_needs_rebuild = false;
        var changed: usize = 0;

        for (t.columns) |col| {
            const col_name = t.effectiveColumnName(@constCast(&col));
            const db_col = findExistingColumn(infos, col_name) orelse continue;
            // 自增列的类型由数据库自己维护（如 SQLite 的 integer PRIMARY KEY），不强改
            if (col.identity) continue;

            const model_type = try self.opts.provider.fieldTypeAlloc(self.gpa, col);
            defer self.gpa.free(model_type);
            // SQLite 的类型名只是「亲和性声明」：`TEXT` / `nvarchar(50)` / `varchar(200)` / `clob`
            // 同属 TEXT 亲和性，存储与比较行为完全一致。旧库由更早版本按 `text` 建表，
            // 新版按 XCode 语义生成 `nvarchar(50)`，按字面比较会判「类型不一致」→ 满屏
            // 「SQLite 需整表重建，属 Full 档，本次未执行」的假阳性，且永远无法收敛
            // （SQLite 无长度语义，改列只能重建整表）。故 SQLite 一律按亲和性判等价。
            const equivalent = typesEquivalent(model_type, db_col.type_text) or
                (self.opts.provider == .sqlite and sqliteAffinityEquiv(model_type, db_col.type_text));
            if (equivalent) {
                if (!col.nullable and db_col.nullable) {
                    std.debug.print(
                        "[sync_schema] 注意：{s}.{s} 模型要求 NOT NULL，库里可空（驱动 {s}，现有类型 {s}）；" ++
                            "可空性不自动改（存量 NULL 会让约束失败）\n",
                        .{ t.name, col_name, @tagName(self.opts.provider), db_col.type_text },
                    );
                }
                continue;
            }

            if (self.opts.provider == .sqlite) {
                // 整表重建（RENAME → CREATE → INSERT SELECT → DROP）：只在 Full 做。
                // `On` 档只提示，避免「只想补列却把表重建成不带视图/触发器的新表」。
                if (migration.onlyCreate()) {
                    std.debug.print(
                        "[sync_schema] {s}.{s} 类型不一致（模型 {s} / 库 {s}）：SQLite 需整表重建，属 Full 档，本次未执行\n",
                        .{ t.name, col_name, model_type, db_col.type_text },
                    );
                    continue;
                }
                sqlite_needs_rebuild = true;
                changed += 1;
                continue;
            }

            // 非重建类方言：放宽在 `On` 档就执行，缩窄/类型变更留给 `Full`
            if (migration.onlyCreate() and !isWideningColumn(model_type, db_col.type_text)) {
                std.debug.print(
                    "[sync_schema] {s}.{s} 需要缩窄/改类型（模型 {s} / 库 {s}）：属 Full 档，本次未执行\n",
                    .{ t.name, col_name, model_type, db_col.type_text },
                );
                continue;
            }

            const alter_sql = (try self.opts.provider.alterColumnAlloc(self.gpa, t, col)) orelse continue;
            defer self.gpa.free(alter_sql);
            if (execute_ddl) {
                _ = s.execute(alter_sql, &.{}) catch |e| {
                    // 幂等：多实例同时启动时先到者已完成同一动作 → 目标状态已达成，不算失败
                    if (isIdempotentDdlError(s.lastError())) {
                        std.debug.print("[sync_schema] 跳过（目标状态已达成）：{s}\n", .{alter_sql});
                        continue;
                    }
                    std.debug.print("[sync_schema] 改列失败：{s}.{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, col_name, alter_sql, s.lastError() });
                    return e;
                };
            }
            changed += 1;
        }

        if (sqlite_needs_rebuild) {
            if (execute_ddl) {
                try self.rebuildSqliteTable(s, t);
            } else {
                std.debug.print(
                    "[sync_schema] 只读档：{s} 有 {d} 列需要改类型（SQLite 需整表重建），未执行\n",
                    .{ t.name, changed },
                );
            }
        }
        report.columns_altered += changed;
    }

    /// SQLite 改列 = 整表重建（SQLite 没有 `ALTER COLUMN`）。
    ///
    /// 在事务内：`ALTER TABLE t RENAME TO t_zcode_old` → 按模型 `CREATE TABLE t`（含索引）
    /// → `INSERT INTO t (共同列) SELECT (共同列) FROM t_zcode_old` → `DROP TABLE t_zcode_old`。
    ///
    /// 约定：只复制**两边都有的列**（Full 档允许丢列）；自增主键值原样搬过去。
    /// **仅在 `Migration=Full` 时才会走到这里**——库里若有视图/触发器引用该表，
    /// SQLite 重命名会把它们改指向临时表，重建后需要人工复查。
    fn rebuildSqliteTable(self: *Dal, s: *Session, t: *const model.TableMeta) !void {
        const table_name = t.effectiveTableName();
        const quoted_table = try self.opts.provider.quoteAlloc(self.gpa, table_name);
        defer self.gpa.free(quoted_table);

        const old_name = try std.fmt.allocPrint(self.gpa, "{s}_zcode_old", .{table_name});
        defer self.gpa.free(old_name);
        const quoted_old = try self.opts.provider.quoteAlloc(self.gpa, old_name);
        defer self.gpa.free(quoted_old);

        std.debug.print("[sync_schema] SQLite 改列：整表重建 {s}（临时表 {s}）\n", .{ table_name, old_name });

        // 上一次重建残留的临时表先清掉，否则 RENAME 会撞名
        if (try tableExists(s, .sqlite, old_name)) {
            const drop_leftover = try std.fmt.allocPrint(self.gpa, "DROP TABLE {s}", .{quoted_old});
            defer self.gpa.free(drop_leftover);
            std.debug.print("[sync_schema] 发现遗留临时表 {s}，先删除\n", .{old_name});
            _ = try s.execute(drop_leftover, &.{});
        }

        const infos = try existingColumnInfos(s, self.gpa, .sqlite, table_name);
        defer freeExistingColumns(self.gpa, infos);

        // 共同列（按模型列顺序拼，两边都有的才复制）
        var cols: std.ArrayList(u8) = .empty;
        defer cols.deinit(self.gpa);
        for (t.columns) |col| {
            const col_name = t.effectiveColumnName(@constCast(&col));
            if (findExistingColumn(infos, col_name) == null) continue;
            const quoted_col = try self.opts.provider.quoteAlloc(self.gpa, col_name);
            defer self.gpa.free(quoted_col);
            if (cols.items.len > 0) try cols.appendSlice(self.gpa, ", ");
            try cols.appendSlice(self.gpa, quoted_col);
        }

        const began = !s.inTransaction();
        if (began) _ = try s.beginTransaction(.default);
        errdefer if (began) {
            _ = s.rollback(true) catch 0;
        };

        const rename_sql = try std.fmt.allocPrint(self.gpa, "ALTER TABLE {s} RENAME TO {s}", .{ quoted_table, quoted_old });
        defer self.gpa.free(rename_sql);
        _ = s.execute(rename_sql, &.{}) catch |e| {
            std.debug.print("[sync_schema] 重建重命名失败：{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, rename_sql, s.lastError() });
            return e;
        };

        const stmts = try self.opts.provider.createTableAlloc(self.gpa, t);
        defer {
            for (stmts) |stmt| self.gpa.free(stmt);
            self.gpa.free(stmts);
        }

        // 顺序很关键：**先只建表**，把数据搬过去、删掉旧表（索引随旧表一起消失），再建索引。
        // SQLite 的索引名是「库内全局唯一」的：旧表还在时建同名索引会
        // 直接报 `index ix_xxx already exists`（本轮实测）。
        _ = s.execute(stmts[0], &.{}) catch |e| {
            std.debug.print("[sync_schema] 重建建表失败：{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, stmts[0], s.lastError() });
            return e;
        };

        if (cols.items.len > 0) {
            const copy_sql = try std.fmt.allocPrint(
                self.gpa,
                "INSERT INTO {s} ({s}) SELECT {s} FROM {s}",
                .{ quoted_table, cols.items, cols.items, quoted_old },
            );
            defer self.gpa.free(copy_sql);
            _ = s.execute(copy_sql, &.{}) catch |e| {
                std.debug.print("[sync_schema] 重建复制数据失败：{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, copy_sql, s.lastError() });
                return e;
            };
        }

        const drop_sql = try std.fmt.allocPrint(self.gpa, "DROP TABLE {s}", .{quoted_old});
        defer self.gpa.free(drop_sql);
        _ = try s.execute(drop_sql, &.{});

        // 旧表已删（连同它的索引），现在才能建同名索引
        for (stmts[1..]) |stmt| {
            _ = s.execute(stmt, &.{}) catch |e| {
                std.debug.print("[sync_schema] 重建建索引失败：{s}\n  SQL: {s}\n  错误: {s}\n", .{ t.name, stmt, s.lastError() });
                return e;
            };
        }

        if (began) _ = try s.commit();
    }

    /// 该表在模型里是否声明了同名索引（按生成后的索引名比对）。
    fn modelHasIndex(self: *Dal, t: *const model.TableMeta, idx_name: []const u8) !bool {
        for (t.indexes) |idx| {
            const name = try self.opts.provider.indexNameAlloc(self.gpa, t, idx);
            defer self.gpa.free(name);
            if (std.ascii.eqlIgnoreCase(name, idx_name)) return true;
        }
        return false;
    }
};

/// 模型里是否存在该列（按物理列名忽略大小写）。
fn modelHasColumn(t: *const model.TableMeta, name: []const u8) bool {
    for (t.columns) |*c| {
        if (std.ascii.eqlIgnoreCase(t.effectiveColumnName(c), name)) return true;
    }
    return false;
}

/// 读取现有索引名（SQLite：`PRAGMA index_list`；MySQL：`information_schema.statistics`）。
/// 一条「结构迁移」步骤（带版本号）。
///
/// 消费方只在启动时声明一个**有序、只追加**的步骤数组交给
/// [`Dal.applySchemaMigrations`]；库负责记录已执行版本、只跑增量。
/// 绝不删改历史步骤的 `version`（否则老库会跳过或重跑）。
pub const SchemaMigration = struct {
    /// 版本号（从 1 开始，严格递增）
    version: i32,
    /// 说明（写进历史表，便于运维核对）
    name: []const u8,
    /// 执行体：拿到 Dal/Session/allocator；**必须尽量幂等**（可能因上次失败而重跑）
    apply: *const fn (dal: *Dal, s: *Session, alloc: std.mem.Allocator) anyerror!void,
};

/// 本次实际执行的迁移（供日志/接口返回）。
pub const AppliedMigration = struct {
    version: i32,
    name: []const u8,
};

/// 字段升级的逐列结果（[`Dal.upgradeStringColumns`] 返回）。
pub const ColumnUpgradeStatus = enum {
    /// 已由大文本缩窄成 `varchar(n)`
    upgraded,
    /// 数据里有超过目标长度的值 → 不缩（避免截断），需先清理数据
    skipped_too_long,
    /// 执行失败（DDL 报错；索引已按原定义恢复）
    failed,
};

pub const ColumnUpgrade = struct {
    table: []const u8,
    column: []const u8,
    from_type: []const u8,
    to_type: []const u8,
    /// 升级前该列的最大字符长度（无行/读不到时为 null）
    max_len: ?i64 = null,
    status: ColumnUpgradeStatus,
    /// 失败原因（成功/跳过时为空）
    message: []const u8 = "",
};

fn makeUpgrade(
    alloc: std.mem.Allocator,
    table: []const u8,
    column: []const u8,
    from_type: []const u8,
    to_type: []const u8,
    max_len: ?i64,
    status: ColumnUpgradeStatus,
    message: []const u8,
) !ColumnUpgrade {
    return .{
        .table = try alloc.dupe(u8, table),
        .column = try alloc.dupe(u8, column),
        .from_type = try alloc.dupe(u8, from_type),
        .to_type = try alloc.dupe(u8, to_type),
        .max_len = max_len,
        .status = status,
        .message = try alloc.dupe(u8, message),
    };
}

fn freeColumnUpgrade(alloc: std.mem.Allocator, u: ColumnUpgrade) void {
    alloc.free(u.table);
    alloc.free(u.column);
    alloc.free(u.from_type);
    alloc.free(u.to_type);
    alloc.free(u.message);
}

/// 释放 [`Dal.upgradeStringColumns`] 的结果（用同一个 alloc）。
pub fn freeColumnUpgrades(alloc: std.mem.Allocator, list: []ColumnUpgrade) void {
    for (list) |u| freeColumnUpgrade(alloc, u);
    alloc.free(list);
}

/// INSERT 撞唯一键（并发实例同时记录同一版本）→ 视为「目标状态已达成」。
fn isIdempotentInsertError(msg: []const u8) bool {
    const needles = [_][]const u8{
        "unique constraint failed",
        "duplicate entry",
        "duplicate key",
        "违反唯一约束",
    };
    for (needles) |needle| {
        if (indexOfIgnoreCase(msg, needle) != null) return true;
    }
    return false;
}

/// 库里的类型是否「大文本」（需要缩窄成 varchar 的那种）。
///
/// 覆盖：`text`/`tinytext`/`mediumtext`/`longtext`/`ntext`、`clob`/`nclob`、
/// `nvarchar(max)`/`varchar(max)`。`varchar(n)`/`nvarchar(n)` 返回 false。
fn isTextualDbType(type_text: []const u8) bool {
    var buf: [96]u8 = undefined;
    if (type_text.len > buf.len) return false;
    const s = std.ascii.lowerString(buf[0..type_text.len], type_text);
    if (std.mem.indexOf(u8, s, "text") != null) return true;
    if (std.mem.indexOf(u8, s, "clob") != null) return true;
    if (std.mem.startsWith(u8, s, "nvarchar(max)")) return true;
    if (std.mem.startsWith(u8, s, "varchar(max)")) return true;
    return false;
}

fn indexHasColumn(cols: []const []const u8, name: []const u8) bool {
    for (cols) |c| {
        if (std.ascii.eqlIgnoreCase(c, name)) return true;
    }
    return false;
}

/// 读某列当前数据的最大字符长度（`MAX(CHAR_LENGTH(col))`；无行时为 null）。
fn maxCharLengthAlloc(
    s: *Session,
    gpa: std.mem.Allocator,
    kind: dialect.DatabaseKind,
    table_name: []const u8,
    column_name: []const u8,
) !?i64 {
    const q_tbl = try kind.quoteAlloc(gpa, table_name);
    defer gpa.free(q_tbl);
    const q_col = try kind.quoteAlloc(gpa, column_name);
    defer gpa.free(q_col);
    const len_fn: []const u8 = switch (kind) {
        .sqlserver => "LEN",
        .oracle, .dameng, .db2 => "LENGTH",
        else => "CHAR_LENGTH",
    };
    const sql = try std.fmt.allocPrint(gpa, "SELECT MAX({s}({s})) AS m FROM {s}", .{ len_fn, q_col, q_tbl });
    defer gpa.free(sql);
    const rows = try s.queryRows(sql, &.{});
    if (rows.len == 0 or rows[0].values.len == 0) return null;
    return rows[0].values[0].asI64();
}

/// 现有索引的完整描述：**按列组合**判定等价（对齐 Rust `Pek.RCode::catalog::read_indexes`）。
///
/// 为什么要读列而不是只看名字：C# / 历史版本建的索引名不一定等于 Zig 生成的
/// `ix_{表}_{列}`（C# 的 `BindIndex` 名如 `IU_DH_Project_AccessId`）。按名字判「模型里没有」
/// 会把**同列的等价索引**当成多余删掉再按 Zig 名重建（对生产库是无谓 DDL）；
/// 按列组合判就能识别「同列不同名 = 已满足」。
const ExistingIndex = struct {
    name: []const u8,
    unique: bool,
    /// 列名（按索引内顺序）。空 = 读不到列（表达式索引），调用方必须保守跳过。
    columns: []const []const u8,
    /// 索引方法（wodenbase 扩展：FULLTEXT / HNSW / IVF；其余库恒 `.btree`）
    method: model.IndexMethod = .btree,
    /// 是否有部分索引谓词（wodenbase `WB_INDEXES.PREDICATE_SQL` 非空）
    where_clause: bool = false,
};

fn freeIndexSpecs(gpa: std.mem.Allocator, specs: []ExistingIndex) void {
    for (specs) |e| {
        gpa.free(e.name);
        for (e.columns) |c| gpa.free(c);
        gpa.free(e.columns);
    }
    gpa.free(specs);
}

/// 列组合是否等价（顺序敏感、忽略大小写；与 Rust `same_index` 同口径）。
fn sameIndexColumns(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.ascii.eqlIgnoreCase(x, y)) return false;
    }
    return true;
}

/// 库里是否已有满足模型这条索引的索引（**按列组合**，与 Rust `sync_table_indexes` 同口径）：
/// - 模型要唯一 → 需要同列**唯一**索引；
/// - 模型不要求唯一 → 同列任何索引都算满足（不降级）。
fn indexSatisfiedBy(specs: []const ExistingIndex, columns: []const []const u8, want_unique: bool) bool {
    for (specs) |e| {
        if (e.columns.len == 0) continue; // 表达式索引读不回列
        // 扩展索引（FULLTEXT / HNSW / IVF / 部分索引）不能当成普通 B-tree 列索引满足
        if (e.method != .btree or e.where_clause) continue;
        if (!sameIndexColumns(e.columns, columns)) continue;
        if (!want_unique or e.unique) return true;
    }
    return false;
}

fn appendIndexSpec(
    list: *std.ArrayListUnmanaged(ExistingIndex),
    gpa: std.mem.Allocator,
    name: []const u8,
    unique: bool,
    column: ?[]const u8,
) !void {
    return appendIndexSpecEx(list, gpa, name, unique, column, .btree, false);
}

/// 同 [`appendIndexSpec`]，额外带上索引方法（wodenbase FULLTEXT / HNSW / IVF）与是否有部分谓词。
/// 这两个属性只在该索引第一次建条目时记录（同一索引后续行的值一样）。
fn appendIndexSpecEx(
    list: *std.ArrayListUnmanaged(ExistingIndex),
    gpa: std.mem.Allocator,
    name: []const u8,
    unique: bool,
    column: ?[]const u8,
    method: model.IndexMethod,
    where_clause: bool,
) !void {
    for (list.items) |*e| {
        if (!std.ascii.eqlIgnoreCase(e.name, name)) continue;
        if (e.columns.len == 0) return; // 已标记「读不到列」的，保持保守
        if (column) |c| {
            const next = try gpa.alloc([]const u8, e.columns.len + 1);
            errdefer gpa.free(next);
            for (e.columns, 0..) |old, i| next[i] = old;
            next[e.columns.len] = try gpa.dupe(u8, c);
            gpa.free(e.columns);
            e.columns = next;
        } else {
            // 表达式索引（列名读不回来）：整条标记为不可判定，调用方跳过
            for (e.columns) |old| gpa.free(old);
            gpa.free(e.columns);
            e.columns = &.{};
        }
        return;
    }
    const cols: []const []const u8 = if (column) |c| blk: {
        const one = try gpa.alloc([]const u8, 1);
        one[0] = try gpa.dupe(u8, c);
        break :blk one;
    } else &.{};
    try list.append(gpa, .{
        .name = try gpa.dupe(u8, name),
        .unique = unique,
        .columns = cols,
        .method = method,
        .where_clause = where_clause,
    });
}

/// 读取现有索引（名字 + 唯一性 + 列组合）。
///
/// 返回 `null` = 该方言读不到列级信息（调用方回退「按名字」的保守逻辑）。
fn existingIndexSpecs(
    s: *Session,
    gpa: std.mem.Allocator,
    kind: dialect.DatabaseKind,
    table_name: []const u8,
) !?[]ExistingIndex {
    switch (kind) {
        .sqlite, .mysql, .sqlserver, .surreal => {},
        else => return null,
    }

    var list: std.ArrayListUnmanaged(ExistingIndex) = .empty;
    errdefer {
        for (list.items) |e| {
            gpa.free(e.name);
            for (e.columns) |c| gpa.free(c);
            gpa.free(e.columns);
        }
        list.deinit(gpa);
    }

    switch (kind) {
        .surreal => {
            // `INFO FOR TABLE` 的 `indexes` map：`DEFINE INDEX … FIELDS …` 原文
            const entries = try surrealInfoEntries(s, gpa, table_name, "indexes");
            defer freeSurrealInfoEntries(gpa, entries);
            for (entries) |e| {
                const method: model.IndexMethod = if (std.mem.indexOf(u8, e.define, " HNSW ") != null)
                    .hnsw
                else if (std.mem.indexOf(u8, e.define, " FULLTEXT ") != null)
                    .fulltext
                else
                    .btree;
                const unique = std.mem.indexOf(u8, e.define, " UNIQUE") != null;
                const fields = surrealDefineClause(e.define, "FIELDS ") orelse {
                    // 读不到列（表达式索引）→ 按「列未知」记一条
                    try appendIndexSpecEx(&list, gpa, e.name, unique, null, method, false);
                    continue;
                };
                var parts = std.mem.splitScalar(u8, fields, ',');
                while (parts.next()) |raw| {
                    const col = std.mem.trim(u8, raw, " \t`");
                    if (col.len == 0) continue;
                    try appendIndexSpecEx(&list, gpa, e.name, unique, col, method, false);
                }
            }
        },
        .sqlite => {
            const quoted = try kind.quoteAlloc(gpa, table_name);
            defer gpa.free(quoted);
            const sql = try std.fmt.allocPrint(gpa, "PRAGMA index_list({s})", .{quoted});
            defer gpa.free(sql);
            const rows = try s.queryRows(sql, &.{});
            for (rows) |row| {
                const nm = blk: {
                    const v = row.get("name") orelse continue;
                    break :blk v.asText() orelse continue;
                };
                // 主键 / UNIQUE 约束的隐式索引不能删，也不参与「模型外索引」判定
                if (std.ascii.startsWithIgnoreCase(nm, "sqlite_autoindex")) continue;
                const uniq = if (row.get("unique")) |v| (v.asI64() orelse 0) != 0 else false;

                const quoted_idx = try kind.quoteAlloc(gpa, nm);
                defer gpa.free(quoted_idx);
                const info_sql = try std.fmt.allocPrint(gpa, "PRAGMA index_info({s})", .{quoted_idx});
                defer gpa.free(info_sql);
                const info_rows = try s.queryRows(info_sql, &.{});
                for (info_rows) |info| {
                    const col_v = info.get("name") orelse {
                        try appendIndexSpec(&list, gpa, nm, uniq, null);
                        continue;
                    };
                    const col = col_v.asText() orelse {
                        // 表达式索引：列名是 NULL
                        try appendIndexSpec(&list, gpa, nm, uniq, null);
                        continue;
                    };
                    try appendIndexSpec(&list, gpa, nm, uniq, col);
                }
            }
        },
        .mysql => {
            // MySQL 8 的 information_schema 列名返回大写，统一按列序号取
            const rows = try s.queryRows(
                "SELECT index_name, non_unique, seq_in_index, column_name, index_type FROM information_schema.statistics " ++
                    "WHERE table_schema = DATABASE() AND table_name = ? ORDER BY index_name, seq_in_index",
                &.{.{ .text = table_name }},
            );
            // wodenbase 的部分索引谓词只出现在 `WB_INDEXES`；普通 MySQL 没有该视图 → 静默当作没有
            var pred_names: std.ArrayList([]const u8) = .empty;
            defer {
                for (pred_names.items) |n| gpa.free(n);
                pred_names.deinit(gpa);
            }
            if (s.queryRows(
                "SELECT index_name FROM information_schema.WB_INDEXES " ++
                    "WHERE table_schema = DATABASE() AND table_name = ? AND predicate_sql IS NOT NULL",
                &.{.{ .text = table_name }},
            )) |wb_rows| {
                for (wb_rows) |row| {
                    if (row.values.len == 0) continue;
                    const nm = row.values[0].asText() orelse continue;
                    if (nm.len == 0) continue;
                    try pred_names.append(gpa, try gpa.dupe(u8, nm));
                }
            } else |_| {}

            for (rows) |row| {
                if (row.values.len < 4) continue;
                const nm = row.values[0].asText() orelse continue;
                if (std.ascii.eqlIgnoreCase(nm, "PRIMARY")) continue;
                const unique = (row.values[1].asI64() orelse 1) == 0;
                const index_type = if (row.values.len > 4) (row.values[4].asText() orelse "") else "";
                // 普通 MySQL 的 `HASH` 等其它方法按 BTree 口径管理（比较只看列组合）
                const method: model.IndexMethod = blk: {
                    if (index_type.len == 0) break :blk .btree;
                    const m = model.IndexMethod.parse(index_type) orelse break :blk .btree;
                    break :blk m;
                };
                var has_where = false;
                for (pred_names.items) |pn| {
                    if (std.ascii.eqlIgnoreCase(pn, nm)) {
                        has_where = true;
                        break;
                    }
                }
                try appendIndexSpecEx(&list, gpa, nm, unique, row.values[3].asText(), method, has_where);
            }
        },
        .sqlserver => {
            // 只看用户索引：主键 / UNIQUE 约束不参与（与 Rust `read_indexes` 同口径）
            const rows = try s.queryRows(
                "SELECT i.name AS index_name, i.is_unique AS is_unique, c.name AS column_name " ++
                    "FROM sys.indexes i " ++
                    "JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id " ++
                    "AND ic.is_included_column = 0 " ++
                    "JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id " ++
                    "WHERE i.object_id = OBJECT_ID(@p0) AND i.is_primary_key = 0 AND i.is_unique_constraint = 0 " ++
                    "ORDER BY i.name, ic.key_ordinal",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                const nm = blk: {
                    const v = row.get("index_name") orelse continue;
                    break :blk v.asText() orelse continue;
                };
                const uniq = if (row.get("is_unique")) |v| (v.asI64() orelse 0) != 0 else false;
                try appendIndexSpec(&list, gpa, nm, uniq, if (row.get("column_name")) |v| v.asText() else null);
            }
        },
        else => unreachable,
    }
    return try list.toOwnedSlice(gpa);
}

fn existingIndexes(s: *Session, gpa: std.mem.Allocator, kind: DatabaseKind, table_name: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);

    switch (kind) {
        .sqlite => {
            const quoted = try DatabaseKind.sqlite.quoteAlloc(gpa, table_name);
            defer gpa.free(quoted);
            const sql = try std.fmt.allocPrint(gpa, "PRAGMA index_list({s})", .{quoted});
            defer gpa.free(sql);

            const rows = try s.queryRows(sql, &.{});
            for (rows) |row| {
                if (row.get("name")) |v| {
                    if (v.asText()) |text| try list.append(gpa, try gpa.dupe(u8, text));
                }
            }
        },
        .mysql => {
            const rows = try s.queryRows(
                "SELECT DISTINCT index_name FROM information_schema.statistics WHERE table_schema = DATABASE() AND table_name = ?",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                if (row.values.len == 0) continue;
                if (row.values[0].asText()) |text| {
                    if (std.ascii.eqlIgnoreCase(text, "PRIMARY")) continue;
                    try list.append(gpa, try gpa.dupe(u8, text));
                }
            }
        },
        .sqlserver => {
            // `sys.indexes` 只看用户索引（`is_primary_key = 0` / `is_unique_constraint = 0`）
            const rows = try s.queryRows(
                "SELECT i.name FROM sys.indexes i WHERE i.object_id = OBJECT_ID(@p0) AND i.name IS NOT NULL " ++
                    "AND i.is_primary_key = 0 AND i.is_unique_constraint = 0",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                if (row.values.len == 0) continue;
                if (row.values[0].asText()) |text| try list.append(gpa, try gpa.dupe(u8, text));
            }
        },
        .postgresql, .kingbase, .highgo, .vastbase => {
            const rows = try s.queryRows(
                "SELECT indexname FROM pg_indexes WHERE schemaname = current_schema() AND tablename = $1",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                if (row.values.len == 0) continue;
                if (row.values[0].asText()) |text| try list.append(gpa, try gpa.dupe(u8, text));
            }
        },
        else => return error.Unsupported,
    }
    return list.toOwnedSlice(gpa);
}

fn tableExists(s: *Session, kind: DatabaseKind, name: []const u8) !bool {
    const rows = switch (kind) {
        .sqlite => try s.queryRows(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
            &.{.{ .text = name }},
        ),
        .mysql => try s.queryRows(
            "SELECT 1 FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = ? LIMIT 1",
            &.{.{ .text = name }},
        ),
        .sqlserver => try s.queryRows(
            "SELECT TOP 1 1 FROM information_schema.tables WHERE table_name = @p0",
            &.{.{ .text = name }},
        ),
        .postgresql, .kingbase, .highgo, .vastbase => try s.queryRows(
            "SELECT 1 FROM information_schema.tables WHERE table_schema = current_schema() AND table_name = $1 LIMIT 1",
            &.{.{ .text = name }},
        ),
        // SurrealDB 没有 information_schema：`INFO FOR DB` 的 `tables` map 就是表清单
        .surreal => return surrealHasTable(s, name),
        else => return error.Unsupported,
    };
    return rows.len > 0;
}

// ── SurrealDB 结构查询（`INFO FOR DB` / `INFO FOR TABLE` 的 DEFINE 文本）──────────

/// SurrealDB：`INFO FOR DB` 的 `tables` map 里是否有该表。
fn surrealHasTable(s: *Session, name: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(s.gpa);
    defer arena.deinit();
    const rows = try s.queryRows("INFO FOR DB", &.{});
    if (rows.len == 0) return false;
    const tables_json = blk: {
        const v = rows[0].get("tables") orelse return false;
        break :blk v.asText() orelse return false;
    };
    const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), tables_json, .{}) catch return false;
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };
    return obj.get(name) != null;
}

/// SurrealDB：`INFO FOR TABLE \`t\`` 里某个 map（`fields` / `indexes`）的「名字 → DEFINE 文本」。
/// 返回的字符串都分配在 `gpa` 上（调用方按 `Entry` 释放）。
const SurrealInfoEntry = struct {
    name: []const u8,
    define: []const u8,
};

fn surrealInfoEntries(s: *Session, gpa: std.mem.Allocator, table_name: []const u8, key: []const u8) ![]SurrealInfoEntry {
    var list: std.ArrayList(SurrealInfoEntry) = .empty;
    errdefer {
        for (list.items) |e| {
            gpa.free(e.name);
            gpa.free(e.define);
        }
        list.deinit(gpa);
    }

    var arena = std.heap.ArenaAllocator.init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const quoted = try DatabaseKind.surreal.quoteAlloc(a, table_name);
    const sql = try std.fmt.allocPrint(a, "INFO FOR TABLE {s}", .{quoted});
    const rows = try s.queryRows(sql, &.{});
    if (rows.len == 0) return list.toOwnedSlice(gpa);
    const json = blk: {
        const v = rows[0].get(key) orelse return list.toOwnedSlice(gpa);
        break :blk v.asText() orelse return list.toOwnedSlice(gpa);
    };
    const parsed = std.json.parseFromSlice(std.json.Value, a, json, .{}) catch return list.toOwnedSlice(gpa);
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return list.toOwnedSlice(gpa),
    };
    var it = obj.iterator();
    while (it.next()) |kv| {
        const define = switch (kv.value_ptr.*) {
            .string => |t| t,
            else => continue,
        };
        try list.append(gpa, .{
            .name = try gpa.dupe(u8, kv.key_ptr.*),
            .define = try gpa.dupe(u8, define),
        });
    }
    return list.toOwnedSlice(gpa);
}

fn freeSurrealInfoEntries(gpa: std.mem.Allocator, entries: []SurrealInfoEntry) void {
    for (entries) |e| {
        gpa.free(e.name);
        gpa.free(e.define);
    }
    gpa.free(entries);
}

/// 取 DEFINE 文本里某子句的值（到下一个子句关键字为止）。
fn surrealDefineClause(define: []const u8, key: []const u8) ?[]const u8 {
    const pos = std.mem.indexOf(u8, define, key) orelse return null;
    const rest = define[pos + key.len ..];
    var end = rest.len;
    const kws = [_][]const u8{
        " DEFAULT ",  " VALUE ",   " ASSERT ",  " PERMISSIONS ", " READONLY",
        " REFERENCE", " FLEXIBLE", " COMMENT ", " UNIQUE",       " HNSW ",
        " FULLTEXT ", " SEARCH ",  " FIELDS ",
    };
    for (kws) |kw| {
        if (std.mem.indexOf(u8, rest, kw)) |p| {
            if (p < end) end = p;
        }
    }
    const value = std.mem.trim(u8, rest[0..end], " \t");
    return if (value.len == 0) null else value;
}

fn indexExists(s: *Session, kind: DatabaseKind, name: []const u8) !bool {
    const rows = switch (kind) {
        .sqlite => try s.queryRows(
            "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = ? LIMIT 1",
            &.{.{ .text = name }},
        ),
        .mysql => try s.queryRows(
            "SELECT 1 FROM information_schema.statistics WHERE table_schema = DATABASE() AND index_name = ? LIMIT 1",
            &.{.{ .text = name }},
        ),
        .sqlserver => try s.queryRows(
            "SELECT TOP 1 1 FROM sys.indexes WHERE name = @p0",
            &.{.{ .text = name }},
        ),
        .postgresql, .kingbase, .highgo, .vastbase => try s.queryRows(
            "SELECT 1 FROM pg_indexes WHERE schemaname = current_schema() AND indexname = $1 LIMIT 1",
            &.{.{ .text = name }},
        ),
        else => return error.Unsupported,
    };
    return rows.len > 0;
}

/// 读取现有列名（SQLite：`PRAGMA table_info` 第 2 列；MySQL：`information_schema.columns` 第 1 列）。
fn existingColumns(s: *Session, gpa: std.mem.Allocator, kind: DatabaseKind, table_name: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);

    switch (kind) {
        .sqlite => {
            const quoted = try @import("dialect.zig").DatabaseKind.sqlite.quoteAlloc(gpa, table_name);
            defer gpa.free(quoted);
            const sql = try std.fmt.allocPrint(gpa, "PRAGMA table_info({s})", .{quoted});
            defer gpa.free(sql);

            const rows = try s.queryRows(sql, &.{});
            for (rows) |row| {
                if (row.get("name")) |v| {
                    if (v.asText()) |text| try list.append(gpa, try gpa.dupe(u8, text));
                }
            }
        },
        .mysql => {
            // 注意：MySQL 8 的 information_schema 列名返回大写，因此按列序号取，不依赖列名
            const rows = try s.queryRows(
                "SELECT column_name FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = ?",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                if (row.values.len == 0) continue;
                if (row.values[0].asText()) |text| try list.append(gpa, try gpa.dupe(u8, text));
            }
        },
        .surreal => {
            // `INFO FOR TABLE` 的 `fields` map 键即列名（嵌套字段写作 `a.b`，跳过）
            const entries = try surrealInfoEntries(s, gpa, table_name, "fields");
            defer freeSurrealInfoEntries(gpa, entries);
            for (entries) |e| {
                if (std.mem.indexOfScalar(u8, e.name, '.') != null) continue;
                try list.append(gpa, try gpa.dupe(u8, e.name));
            }
        },
        .sqlserver => {
            const rows = try s.queryRows(
                "SELECT column_name FROM information_schema.columns WHERE table_name = @p0",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                if (row.values.len == 0) continue;
                if (row.values[0].asText()) |text| try list.append(gpa, try gpa.dupe(u8, text));
            }
        },
        // PG 系：与 `tableExists` 同一口径（限当前 schema，避免同名表跨 schema 串味）
        .postgresql, .kingbase, .highgo, .vastbase => {
            const rows = try s.queryRows(
                "SELECT column_name FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = $1",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                if (row.values.len == 0) continue;
                if (row.values[0].asText()) |text| try list.append(gpa, try gpa.dupe(u8, text));
            }
        },
        else => return error.Unsupported,
    }
    return list.toOwnedSlice(gpa);
}

fn freeColumnNames(gpa: std.mem.Allocator, names: []const []const u8) void {
    for (names) |n| gpa.free(n);
    gpa.free(names);
}

fn containsIgnoreCase(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |h| {
        if (std.ascii.eqlIgnoreCase(h, needle)) return true;
    }
    return false;
}

// ── 改列比对：现有列类型探测 ────────────────────────────────────────────────

/// 现有列的类型信息（`Migration=Full` 的改列比对用）。
const ExistingColumn = struct {
    name: []const u8,
    type_text: []const u8,
    nullable: bool,
};

fn freeExistingColumns(gpa: std.mem.Allocator, cols: []ExistingColumn) void {
    for (cols) |c| {
        gpa.free(c.name);
        gpa.free(c.type_text);
    }
    gpa.free(cols);
}

fn findExistingColumn(cols: []const ExistingColumn, name: []const u8) ?ExistingColumn {
    for (cols) |c| {
        if (std.ascii.eqlIgnoreCase(c.name, name)) return c;
    }
    return null;
}

/// 读取现有列的类型文本（各类库的来源不同，但都归成「基础名(参数)」形态）。
fn existingColumnInfos(s: *Session, gpa: std.mem.Allocator, kind: DatabaseKind, table_name: []const u8) ![]ExistingColumn {
    var list: std.ArrayList(ExistingColumn) = .empty;
    errdefer {
        for (list.items) |c| {
            gpa.free(c.name);
            gpa.free(c.type_text);
        }
        list.deinit(gpa);
    }

    switch (kind) {
        .surreal => {
            const entries = try surrealInfoEntries(s, gpa, table_name, "fields");
            defer freeSurrealInfoEntries(gpa, entries);
            for (entries) |e| {
                if (std.mem.indexOfScalar(u8, e.name, '.') != null) continue;
                const ty = surrealDefineClause(e.define, "TYPE ") orelse "";
                // `INFO FOR TABLE` 把 `option<T>` 规范化成 `none | T`
                const nullable = std.mem.startsWith(u8, ty, "option<") or std.mem.startsWith(u8, ty, "none |");
                try list.append(gpa, .{
                    .name = try gpa.dupe(u8, e.name),
                    .type_text = try gpa.dupe(u8, ty),
                    .nullable = nullable,
                });
            }
        },
        .sqlite => {
            const quoted = try DatabaseKind.sqlite.quoteAlloc(gpa, table_name);
            defer gpa.free(quoted);
            const sql = try std.fmt.allocPrint(gpa, "PRAGMA table_info({s})", .{quoted});
            defer gpa.free(sql);
            const rows = try s.queryRows(sql, &.{});
            for (rows) |row| {
                const name = row.get("name") orelse continue;
                const type_text = row.get("type") orelse continue;
                const notnull = row.get("notnull") orelse continue;
                try list.append(gpa, .{
                    .name = try gpa.dupe(u8, name.asText() orelse ""),
                    .type_text = try gpa.dupe(u8, type_text.asText() orelse ""),
                    .nullable = (notnull.asI64() orelse 0) == 0,
                });
            }
        },
        .mysql => {
            // MySQL 8 的 information_schema 列名返回大写 → 按序号取
            const rows = try s.queryRows(
                "SELECT column_name, column_type, is_nullable FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = ?",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                if (row.values.len < 3) continue;
                const name = row.values[0].asText() orelse continue;
                const type_text = row.values[1].asText() orelse continue;
                const nullable = if (row.values[2].asText()) |v| std.ascii.eqlIgnoreCase(v, "YES") else false;
                try list.append(gpa, .{
                    .name = try gpa.dupe(u8, name),
                    .type_text = try gpa.dupe(u8, type_text),
                    .nullable = nullable,
                });
            }
        },
        .sqlserver => {
            const rows = try s.queryRows(
                "SELECT column_name, data_type, character_maximum_length, numeric_precision, numeric_scale, is_nullable " ++
                    "FROM information_schema.columns WHERE table_name = @p0",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                if (row.values.len < 6) continue;
                const name = row.values[0].asText() orelse continue;
                const data_type = row.values[1].asText() orelse continue;
                const nullable = if (row.values[5].asText()) |v| std.ascii.eqlIgnoreCase(v, "YES") else false;
                try list.append(gpa, .{
                    .name = try gpa.dupe(u8, name),
                    .type_text = try composeTypeText(gpa, data_type, row.values[2].asI64(), row.values[3].asI64(), row.values[4].asI64()),
                    .nullable = nullable,
                });
            }
        },
        .postgresql, .kingbase, .highgo, .vastbase => {
            const rows = try s.queryRows(
                "SELECT column_name, data_type, character_maximum_length, numeric_precision, numeric_scale, is_nullable " ++
                    "FROM information_schema.columns WHERE table_schema = current_schema() AND table_name = $1",
                &.{.{ .text = table_name }},
            );
            for (rows) |row| {
                if (row.values.len < 6) continue;
                const name = row.values[0].asText() orelse continue;
                const data_type = row.values[1].asText() orelse continue;
                const nullable = if (row.values[5].asText()) |v| std.ascii.eqlIgnoreCase(v, "YES") else false;
                try list.append(gpa, .{
                    .name = try gpa.dupe(u8, name),
                    .type_text = try composeTypeText(gpa, data_type, row.values[2].asI64(), row.values[3].asI64(), row.values[4].asI64()),
                    .nullable = nullable,
                });
            }
        },
        else => return error.Unsupported,
    }
    return list.toOwnedSlice(gpa);
}

/// 把 information_schema 的 `data_type` + 长度/精度拼回「基础名(参数)」。
/// `character_maximum_length < 0` 是 SQL Server 的 `(max)`；`precision/scale` 只对数值型用。
fn composeTypeText(
    gpa: std.mem.Allocator,
    data_type: []const u8,
    char_len: ?i64,
    precision: ?i64,
    scale: ?i64,
) ![]u8 {
    if (char_len) |cl| {
        if (cl < 0) return std.fmt.allocPrint(gpa, "{s}(max)", .{data_type});
        return std.fmt.allocPrint(gpa, "{s}({d})", .{ data_type, cl });
    }
    if (precision) |p| {
        if (scale) |sc| return std.fmt.allocPrint(gpa, "{s}({d},{d})", .{ data_type, p, sc });
        return std.fmt.allocPrint(gpa, "{s}({d})", .{ data_type, p });
    }
    return gpa.dupe(u8, data_type);
}

/// 归一到「类名 + 括号参数」用于比较：小写、压空白、括号内不留空格。
fn normalizeTypeInto(buf: []u8, text: []const u8) []const u8 {
    var out: usize = 0;
    var in_paren = false;
    var last_space = false;
    for (std.mem.trim(u8, text, " \t\r\n")) |ch| {
        var c = ch;
        if (c == '(') in_paren = true;
        if (c == ')') in_paren = false;
        if (c == ' ' or c == '\t') {
            if (in_paren) continue;
            if (last_space) continue;
            last_space = true;
        } else {
            last_space = false;
        }
        if (c >= 'A' and c <= 'Z') c = c + 32;
        if (out >= buf.len) break;
        buf[out] = c;
        out += 1;
    }
    return buf[0..out];
}

/// 拆成「基础名」与「括号参数」（参数**不含括号**，方便逐项 `parseInt`）。
fn splitType(text: []const u8) struct { base: []const u8, args: []const u8 } {
    const i = std.mem.indexOfScalar(u8, text, '(') orelse return .{ .base = text, .args = "" };
    const open = i + 1;
    var close = text.len;
    if (std.mem.lastIndexOfScalar(u8, text, ')')) |j| {
        if (j >= open) close = j;
    }
    return .{ .base = std.mem.trim(u8, text[0..i], " "), .args = std.mem.trim(u8, text[open..close], " ") };
}

/// 不同库对同一类型的叫法归并（PostgreSQL 的 `integer` / `character varying` 尤其明显）。
fn canonicalBaseType(base: []const u8) []const u8 {
    const pairs = [_][2][]const u8{
        .{ "integer", "int" },
        .{ "int4", "int" },
        .{ "int8", "bigint" },
        .{ "int2", "smallint" },
        .{ "character varying", "varchar" },
        .{ "varchar2", "varchar" },
        .{ "nvarchar2", "nvarchar" },
        .{ "character", "char" },
        .{ "timestamp without time zone", "timestamp" },
        .{ "numeric", "decimal" },
        .{ "number", "decimal" },
        .{ "bool", "boolean" },
        .{ "float8", "double precision" },
        .{ "float4", "real" },
        // 变长字符串族：`varchar(n)` → `text` 属于**放宽**（去掉了长度上限），
        // 必须归并到同一基类型，否则 `isWideningColumn` 会判成「改了基类型」而不执行。
        .{ "text", "varchar" },
        .{ "tinytext", "varchar" },
        .{ "mediumtext", "varchar" },
        .{ "longtext", "varchar" },
        .{ "ntext", "varchar" },
        .{ "clob", "varchar" },
    };
    for (pairs) |p| {
        if (std.ascii.eqlIgnoreCase(base, p[0])) return p[1];
    }
    return base;
}

/// 类型文本是否等价。
///
/// 规则：**基础名（归并同义词后）必须相同**；参数只在**两边都写了**的时候才比 ——
/// MySQL 的 `bit(1)` / `int(11)` 这类显示宽度、`tinyint` 与 `tinyint(1)` 的口径差异
/// 都不该被当成「类型变了」而反复 ALTER（反复 ALTER 是真实的生产事故源）。
/// 模型列类型相对库里类型是否 **放宽**（只增不减、不丢数据）。
///
/// 判定（与 Rust `Pek.RCode` 的 widening 同口径）：
/// - 基类型必须相同（基础类型变更不算放宽）；
/// - 模型无参数（如 `text`）而库里有参数 → 放宽；库里已无参数（无限制）→ 无需改；
/// - 参数逐项比较：模型每一项 ≥ 库对应项才算放宽
///   （`varchar(50) → varchar(100)`、`decimal(18,4) → decimal(20,6)`）。
fn isWideningColumn(model_type: []const u8, db_type: []const u8) bool {
    var mbuf: [192]u8 = undefined;
    var dbuf: [192]u8 = undefined;
    if (model_type.len >= mbuf.len or db_type.len >= dbuf.len) return false;
    const m = splitType(normalizeTypeInto(&mbuf, model_type));
    const d = splitType(normalizeTypeInto(&dbuf, db_type));
    if (!std.ascii.eqlIgnoreCase(canonicalBaseType(m.base), canonicalBaseType(d.base))) return false;
    if (d.args.len == 0) return false; // 库里已无限制：无需改
    if (m.args.len == 0) return true; // 模型变成无限制（Text）→ 放宽

    var mi = std.mem.splitScalar(u8, m.args, ',');
    var di = std.mem.splitScalar(u8, d.args, ',');
    // 必须**至少有一项严格变大**才算放宽：全等（`varchar(50)` vs `varchar(50)`）不改，
    // 否则每轮同步都会判成「需要 ALTER」→ 反复改列（生产事故源）。
    var widened = false;
    while (di.next()) |db_part| {
        const dv = std.fmt.parseInt(u32, std.mem.trim(u8, db_part, " "), 10) catch return false;
        const model_part = mi.next() orelse return false;
        const mv = std.fmt.parseInt(u32, std.mem.trim(u8, model_part, " "), 10) catch return false;
        if (mv < dv) return false;
        if (mv > dv) widened = true;
    }
    return widened;
}

/// 幂等 DDL 错误：多实例同时启动时，先到者已经完成了同一动作 —— 目标状态已达成，不能算失败。
///
/// 依据**数据库错误文本**（各库表述不同，全部列在这里，不靠猜）：
/// - 已存在：`already exists` / `Duplicate column` / `Duplicate key name` / `duplicate index`
/// - 已不存在：`no such index` / `no such column` / `Unknown index` / `Unknown column` / `does not exist`
fn isIdempotentDdlError(msg: []const u8) bool {
    const needles = [_][]const u8{
        "already exists",
        "duplicate column",
        "duplicate key name",
        "duplicate index",
        "no such index",
        "no such column",
        "unknown index",
        "unknown column",
        "does not exist",
    };
    for (needles) |needle| {
        if (indexOfIgnoreCase(msg, needle) != null) return true;
    }
    return false;
}

/// MySQL 1089：索引前缀长度非法（典型：给 `varchar(50)` 列加 `(191)` 前缀）。
///
/// 成因见 [`Dal.execIndexDdl`]：模型未声明 Length 的 `String` 列按 longtext 生成前缀索引，
/// 而线上表是 C# 建的短 varchar。只认 MySQL 的 1089 / `Incorrect prefix key`，
/// 不吞其它错误（1064 语法错、1170 无前缀的 TEXT 建索引都必须照常抛出）。
fn isPrefixKeyTooLong(msg: []const u8) bool {
    return indexOfIgnoreCase(msg, "1089") != null or indexOfIgnoreCase(msg, "incorrect prefix key") != null;
}

/// MySQL 1071：索引键超过**行格式**允许的长度（`COMPACT`/`REDUNDANT` 只有 767 字节）。
///
/// 与 1089（前缀比列还长，SQL 写错）不同：1071 是「列本身加起来就超过行格式上限」，
/// 改 SQL 解决不了 → 由 [`Dal.relaxRowFormat`] 放开行格式后重试。
fn isKeyLengthExceeded(msg: []const u8) bool {
    return indexOfIgnoreCase(msg, "1071") != null or indexOfIgnoreCase(msg, "specified key was too long") != null;
}

/// 去掉 MySQL 索引 DDL 里的 `(191)` 前缀（1089 降级重试用；对齐 Rust `strip_mysql_index_prefix`）。
///
/// 例：`... ON \`T\` (\`AccessId\`(191))` → `... ON \`T\` (\`AccessId\`)`；多列索引里的每个
/// `(191)` 都会被去掉。返回 `null` = 语句里没有 `(191)`（调用方据此判断不必重试）。
fn stripMysqlIndexPrefixAlloc(gpa: std.mem.Allocator, sql: []const u8) !?[]u8 {
    var pat_buf: [16]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "({d})", .{dialect.mysql_index_prefix_chars}) catch return null;
    if (std.mem.indexOf(u8, sql, pat) == null) return null;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = sql;
    while (std.mem.indexOf(u8, rest, pat)) |i| {
        try out.appendSlice(gpa, rest[0..i]);
        rest = rest[i + pat.len ..];
    }
    try out.appendSlice(gpa, rest);
    return try out.toOwnedSlice(gpa);
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// SQLite 的「类型亲和性」（官方规则，判定顺序不可打乱）。
///
/// 依据：<https://www.sqlite.org/datatype3.html#determination_of_column_affinity>
/// 1. 含 `INT` → INTEGER；2. 含 `CHAR` / `CLOB` / `TEXT` → TEXT；
/// 3. 空或含 `BLOB` → BLOB；4. 含 `REAL` / `FLOA` / `DOUB` → REAL；5. 其它 → NUMERIC。
const SqliteAffinity = enum { integer, text, blob, real, numeric };

fn sqliteAffinityOf(type_text: []const u8) SqliteAffinity {
    const t = std.mem.trim(u8, type_text, " \t\r\n");
    if (t.len == 0) return .blob;
    if (indexOfIgnoreCase(t, "INT") != null) return .integer;
    if (indexOfIgnoreCase(t, "CHAR") != null or
        indexOfIgnoreCase(t, "CLOB") != null or
        indexOfIgnoreCase(t, "TEXT") != null) return .text;
    if (indexOfIgnoreCase(t, "BLOB") != null) return .blob;
    if (indexOfIgnoreCase(t, "REAL") != null or
        indexOfIgnoreCase(t, "FLOA") != null or
        indexOfIgnoreCase(t, "DOUB") != null) return .real;
    return .numeric;
}

/// SQLite 下按**亲和性**判等价：SQLite 不校验长度/精度参数，
/// `text` 与 `nvarchar(50)` / `varchar(200)` 完全同义，绝不该因此触发整表重建。
fn sqliteAffinityEquiv(a: []const u8, b: []const u8) bool {
    return sqliteAffinityOf(a) == sqliteAffinityOf(b);
}

test "SQLite 按亲和性判等价：TEXT 与 nvarchar(50) 不触发整表重建" {
    // 本次实测的假阳性场景：旧库 `text`，模型按 XCode 语义生成 `nvarchar(50)`
    try std.testing.expect(sqliteAffinityEquiv("nvarchar(50)", "TEXT"));
    try std.testing.expect(sqliteAffinityEquiv("varchar(200)", "clob"));
    try std.testing.expect(sqliteAffinityEquiv("bigint", "int"));
    // 亲和性不同 → 仍是真差异，必须继续提示
    try std.testing.expect(!sqliteAffinityEquiv("text", "int"));
    try std.testing.expect(!sqliteAffinityEquiv("decimal(18,2)", "real"));
    try std.testing.expect(!sqliteAffinityEquiv("bit", "int"));
}

fn typesEquivalent(model_type: []const u8, db_type: []const u8) bool {
    // 超长类型文本（真实库里几乎不会出现）直接判等价：宁可少改一次，也不要因截断
    // 造成「每轮同步都判定不一致」→ 反复 ALTER（那是会破坏生产的循环）
    var mbuf: [192]u8 = undefined;
    var dbuf: [192]u8 = undefined;
    if (model_type.len >= mbuf.len or db_type.len >= dbuf.len) return true;
    const m = splitType(normalizeTypeInto(&mbuf, model_type));
    const d = splitType(normalizeTypeInto(&dbuf, db_type));
    if (!std.ascii.eqlIgnoreCase(canonicalBaseType(m.base), canonicalBaseType(d.base))) return false;
    if (m.args.len == 0 or d.args.len == 0) return true;
    return std.mem.eql(u8, m.args, d.args);
}

test "isWideningColumn：变长/精度变大算放宽，缩窄与改类型不算" {
    // 放宽
    try std.testing.expect(isWideningColumn("varchar(100)", "varchar(50)"));
    try std.testing.expect(isWideningColumn("text", "varchar(50)"));
    try std.testing.expect(isWideningColumn("decimal(20,6)", "decimal(18,4)"));
    // 不算放宽（缩窄 / 同宽 / 库已无限制 / 基类型变了）
    try std.testing.expect(!isWideningColumn("varchar(50)", "varchar(100)"));
    try std.testing.expect(!isWideningColumn("varchar(50)", "varchar(50)"));
    try std.testing.expect(!isWideningColumn("varchar(50)", "text"));
    try std.testing.expect(!isWideningColumn("int", "bigint"));
    try std.testing.expect(!isWideningColumn("decimal(18,2)", "decimal(18,4)"));
}

test "MySQL 1089：只认前缀超长，不吞其它错误" {
    try std.testing.expect(isPrefixKeyTooLong(
        "MySQL 错误 1089（SQLSTATE HY000）：Incorrect prefix key; the used key part isn't a string, " ++
            "the used length is longer than the key part, or the storage engine doesn't support unique prefix keys",
    ));
    try std.testing.expect(isPrefixKeyTooLong("ERROR 1089: Incorrect prefix key"));
    // 其它错误不能被当成前缀问题去重试
    try std.testing.expect(!isPrefixKeyTooLong("MySQL 错误 1064（SQLSTATE 42000）：You have an error in your SQL syntax"));
    try std.testing.expect(!isPrefixKeyTooLong("MySQL 错误 1170（SQLSTATE 42000）：BLOB/TEXT column used in key specification without a key length"));
}

test "stripMysqlIndexPrefixAlloc：去掉 (191) 前缀，无前缀返回 null" {
    const a = std.testing.allocator;
    const sql = "CREATE UNIQUE INDEX `ix_DH_Project_AccessId` ON `DH_Project` (`AccessId`(191))";
    const stripped = (try stripMysqlIndexPrefixAlloc(a, sql)).?;
    defer a.free(stripped);
    try std.testing.expectEqualStrings(
        "CREATE UNIQUE INDEX `ix_DH_Project_AccessId` ON `DH_Project` (`AccessId`)",
        stripped,
    );
    // 多列索引里每个 (191) 都去掉
    const multi = (try stripMysqlIndexPrefixAlloc(a, "CREATE INDEX `i` ON `T` (`A`(191), `B`(191))")).?;
    defer a.free(multi);
    try std.testing.expectEqualStrings("CREATE INDEX `i` ON `T` (`A`, `B`)", multi);
    // 本来就无前缀 → null（调用方据此不重试）
    try std.testing.expect((try stripMysqlIndexPrefixAlloc(a, "CREATE INDEX `i` ON `T` (`A`)")) == null);
}

test "isIdempotentDdlError：已存在/已不存在视为目标状态已达成" {
    try std.testing.expect(isIdempotentDdlError("table User already exists"));
    try std.testing.expect(isIdempotentDdlError("Duplicate column name 'Ex1'"));
    try std.testing.expect(isIdempotentDdlError("Duplicate key name 'IX_User_Name'"));
    try std.testing.expect(isIdempotentDdlError("no such index: IX_User_Name"));
    try std.testing.expect(isIdempotentDdlError("no such column: OldCol"));
    // 真正的错误不能被吞
    try std.testing.expect(!isIdempotentDdlError("syntax error near FROM"));
    try std.testing.expect(!isIdempotentDdlError("database is locked"));
}

test "连接串解析" {
    const a = std.testing.allocator;
    var opts = try parseConnectionString(a, "Data Source=..\\Data\\DG.db;Provider=SQLite;ShowSql=true;Migration=On;Pooling=false;Foo=Bar");
    defer opts.deinit(a);

    try std.testing.expectEqual(DatabaseKind.sqlite, opts.provider);
    try std.testing.expectEqualStrings("..\\Data\\DG.db", opts.data_source);
    try std.testing.expectEqual(true, opts.show_sql.?);
    try std.testing.expectEqual(Migration.on, opts.migration.?);
    try std.testing.expectEqual(false, opts.pooling.?);
    try std.testing.expectEqual(@as(usize, 1), opts.extra.len);
    try std.testing.expectEqualStrings("Foo", opts.extra[0].key);
}

test "连接串缺 Provider 时默认 SQLite，未知 Provider 报错" {
    const a = std.testing.allocator;
    var opts = try parseConnectionString(a, "Data Source=:memory:");
    defer opts.deinit(a);

    try std.testing.expectEqual(DatabaseKind.sqlite, opts.provider);
    try std.testing.expectError(error.Unsupported, parseConnectionString(a, "Data Source=x;Provider=NoSuchDb"));
}

test "默认连接串回退：按连接名生成 SQLite（对齐 C# DAL.Init），非法连接名报错" {
    const a = std.testing.allocator;

    // ① 默认目录 Data（与 C# `Setting.DataPath` 默认值一致）
    const c1 = try defaultSqliteConnStr(a, "Permissions", "Data");
    defer a.free(c1);
    try std.testing.expectEqualStrings("Data Source=Data/Permissions.db;Provider=SQLite;Migration=On", c1);

    // ② 空目录 → 落到当前目录
    const c2 = try defaultSqliteConnStr(a, "DH", "");
    defer a.free(c2);
    try std.testing.expectEqualStrings("Data Source=DH.db;Provider=SQLite;Migration=On", c2);

    // ③ 反斜杠目录原样保留（与 C# CombinePath 一致：不做跨平台归一，由 `resolve` 层负责）
    const c3 = try defaultSqliteConnStr(a, "Log", "Data\\Sys");
    defer a.free(c3);
    try std.testing.expectEqualStrings("Data Source=Data\\Sys/Log.db;Provider=SQLite;Migration=On", c3);

    // ④ 连接名允许字母数字与 - _ .
    const c4 = try defaultSqliteConnStr(a, "my_app-2.0", "Data");
    defer a.free(c4);
    try std.testing.expect(std.mem.indexOf(u8, c4, "my_app-2.0.db") != null);

    // ⑤ 非法连接名（与 C# 的 `_symbols = "-_."` 口径一致）
    try std.testing.expectError(error.InvalidConnName, defaultSqliteConnStr(a, "a b", "Data"));
    try std.testing.expectError(error.InvalidConnName, defaultSqliteConnStr(a, "x;y", "Data"));
    try std.testing.expectError(error.InvalidConnName, defaultSqliteConnStr(a, "", "Data"));
}

test "连接串：时序库 / 国产库 Provider 与 InfluxDB 专属键" {
    const a = std.testing.allocator;

    var td = try parseConnectionString(a, "Provider=TDengine;Server=127.0.0.1;User=root;Password=taosdata;Database=power");
    defer td.deinit(a);
    try std.testing.expectEqual(DatabaseKind.tdengine, td.provider);
    try std.testing.expectEqualStrings("root", td.user);

    var inf = try parseConnectionString(a, "Provider=InfluxDB;Server=http://127.0.0.1:8086;Token=tok;Org=myorg;Bucket=mybucket;Timeout=5000");
    defer inf.deinit(a);
    try std.testing.expectEqual(DatabaseKind.influxdb, inf.provider);
    try std.testing.expectEqualStrings("tok", inf.token);
    try std.testing.expectEqualStrings("myorg", inf.org);
    try std.testing.expectEqualStrings("mybucket", inf.bucket);
    try std.testing.expectEqual(@as(u64, 5000), inf.timeout_ms);

    // 国产库：金仓 / 瀚高 / 海量走 PG 协议，NovaDb 走 MySQL 协议（Provider 别名也要认）
    try std.testing.expectEqual(DatabaseKind.kingbase, DatabaseKind.fromProvider("Kingbase") orelse .sqlite);
    try std.testing.expectEqual(DatabaseKind.highgo, DatabaseKind.fromProvider("瀚高") orelse .sqlite);
    try std.testing.expectEqual(DatabaseKind.vastbase, DatabaseKind.fromProvider("VastBase") orelse .sqlite);
    try std.testing.expectEqual(DatabaseKind.nova, DatabaseKind.fromProvider("NovaDB") orelse .sqlite);

    // MongoDB：文档库，鉴权库用 AuthSource（缺省 admin）
    var mg = try parseConnectionString(a, "Provider=MongoDB;Server=127.0.0.1;User=u;Password=p;Database=app;AuthSource=admin");
    defer mg.deinit(a);
    try std.testing.expectEqual(DatabaseKind.mongodb, mg.provider);
    try std.testing.expectEqualStrings("app", mg.database);
    try std.testing.expectEqualStrings("admin", mg.auth_source);

    // 没有 bucket 也没有 database 的 InfluxDB 连接串无法定位数据 → 明确报错
    const m = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    try std.testing.expectError(error.NoDatabase, Dal.initWithModel(a, "Provider=InfluxDB;Server=127.0.0.1", m));

    // DuckDB：嵌入式，缺 duckdb 动态库时**立即**报错（不拖到第一次查询）
    const m2 = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    const duck = Dal.initWithModel(a, "Data Source=:memory:;Provider=DuckDB", m2);
    if (duck) |d| {
        var dal_ok = d;
        dal_ok.deinit(); // 本机装了 duckdb.dll：能建就好，随后正常释放
    } else |e| {
        try std.testing.expectEqual(@import("zzig").duckdb.Error.DuckDbNotAvailable, e);
    }
}

test "Oracle：连接串解析 + 缺客户端库时立即报 OracleNotAvailable" {
    const a = std.testing.allocator;

    // Provider 认得出，端口缺省按方言（1521），Database 当 service name
    var opts = try parseConnectionString(a, "Provider=Oracle;Server=127.0.0.1;Database=ORCL;UserID=scott;Password=tiger");
    defer opts.deinit(a);
    try std.testing.expectEqual(DatabaseKind.oracle, opts.provider);
    try std.testing.expectEqualStrings("ORCL", opts.database);
    try std.testing.expectEqualStrings("scott", opts.user);

    // 缺 service name 直接拒绝（Oracle 必须有 service/SID 才能定位容器库）
    const m1 = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    try std.testing.expectError(error.NoDatabase, Dal.initWithModel(a, "Provider=Oracle;Server=127.0.0.1;UserID=x;Password=y", m1));

    // 有连接串后：缺 oci.dll 时**立即**报错（不拖到第一次查询）；装了 Instant Client 则建好即可
    const m2 = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    const ora = Dal.initWithModel(a, "Provider=Oracle;Server=127.0.0.1;Database=ORCL;UserID=scott;Password=tiger", m2);
    if (ora) |d| {
        var dal_ok = d;
        dal_ok.deinit(); // 本机有 Oracle 客户端库：能建就好，随后正常释放
    } else |e| {
        try std.testing.expectEqual(@import("zzig").oracle.Error.OracleNotAvailable, e);
    }
}

test "ODBC 家族（Access/SqlCe/DB2/HANA/Firebird/达梦/IRIS）：方言认得出 + 建连失败给明确错误" {
    const a = std.testing.allocator;

    // 7 个方言的 Provider 名都要认得（C# 侧它们都走 OLE DB / ODBC 桥）
    for ([_][]const u8{ "DB2", "Access", "SqlCe", "Hana", "Firebird", "Dameng", "达梦", "IRIS" }) |p| {
        try std.testing.expect(DatabaseKind.fromProvider(p) != null);
    }
    try std.testing.expectEqual(DatabaseKind.db2, DatabaseKind.fromProvider("DB2").?);
    try std.testing.expectEqual(DatabaseKind.dameng, DatabaseKind.fromProvider("达梦").?);

    // 只给 Provider 不给库：直接拒（没有 DSN 名就没法连）
    const m0 = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    try std.testing.expectError(error.NoConnection, Dal.initWithModel(a, "Provider=DB2", m0));

    // Windows 自带 odbc32.dll：Dal 应当能建起来；真去连一个不存在的 DSN 必须报 ConnectFailed，
    // 而不是 panic 或静默返回空会话。
    const m1 = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    const built = Dal.initWithModel(a, "Provider=DB2;Database=zcode_no_such_dsn_xyz;UserID=u;Password=p", m1);
    if (built) |d| {
        var dal = d;
        defer dal.deinit();
        var sess = dal.openSession() catch |e| {
            try std.testing.expectEqual(@as(anyerror, @import("zzig").odbc.Error.ConnectFailed), e);
            return;
        };
        // 真的连上了（本机装了这个 DSN）：不判失败，正常收尾
        sess.deinit();
    } else |e| {
        // Unix 上没装 unixODBC 是正常的
        try std.testing.expectEqual(@as(anyerror, @import("zzig").odbc.Error.OdbcNotAvailable), e);
    }
}

test "索引等价：按列组合判定（顺序敏感 / 忽略大小写 / 唯一性口径）" {
    const code = [_][]const u8{"AccessId"};
    const code_lower = [_][]const u8{"accessid"};
    const code_and_tenant = [_][]const u8{ "AccessId", "TenantId" };

    try std.testing.expect(sameIndexColumns(&code, &code_lower));
    try std.testing.expect(!sameIndexColumns(&code, &code_and_tenant));

    // C# 命名的同列唯一索引 → 模型这条唯一索引已满足（不再建 Zig 名的重复索引）
    const specs = [_]ExistingIndex{
        .{ .name = "IU_DH_Project_AccessId", .unique = true, .columns = &code },
    };
    try std.testing.expect(indexSatisfiedBy(&specs, &code_lower, true));
    // 模型只要普通索引 → 同列唯一索引也算满足（不降级）
    try std.testing.expect(indexSatisfiedBy(&specs, &code, false));
    try std.testing.expect(!indexSatisfiedBy(&specs, &code_and_tenant, false));

    // 库里只有普通索引、模型要唯一 → 不满足（需要升级）
    const plain = [_]ExistingIndex{
        .{ .name = "ix_x", .unique = false, .columns = &code },
    };
    try std.testing.expect(!indexSatisfiedBy(&plain, &code, true));
    try std.testing.expect(indexSatisfiedBy(&plain, &code, false));

    // 读不到列的表达式索引不参与判定
    const unknown = [_]ExistingIndex{
        .{ .name = "ix_expr", .unique = true, .columns = &.{} },
    };
    try std.testing.expect(!indexSatisfiedBy(&unknown, &code, true));
}

test "sync_schema：索引按列组合对齐（同列不同名保留 / 冗余与模型外删除）" {
    const a = std.testing.allocator;
    const db_path = try tempDbPath(a, "idxcol");
    defer a.free(db_path);
    defer @import("zzig").File.DeleteQuiet(db_path);

    const xml =
        \\<EntityModel><Tables><Table Name="JiLiYu" TableName="DH_JiLiYu">
        \\  <Columns>
        \\    <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
        \\    <Column Name="Code" DataType="String" Length="50" />
        \\  </Columns>
        \\  <Indexes><Index Columns="Code" Unique="True" /></Indexes>
        \\</Table></Tables></EntityModel>
    ;

    const m = try EntityModel.parse(a, xml);
    const conn = try std.fmt.allocPrint(a, "Data Source={s};Provider=SQLite", .{db_path});
    defer a.free(conn);

    var dal = try Dal.initWithModel(a, conn, m);
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();
    _ = try dal.syncSchema(&s);

    // 模拟 C# 建的索引：同列、唯一，但名字是 C# 的 `BindIndex` 名
    _ = try s.execute("DROP INDEX \"ix_DH_JiLiYu_Code\"", &.{});
    _ = try s.execute("CREATE UNIQUE INDEX \"IU_DH_JiLiYu_Code\" ON \"DH_JiLiYu\" (\"Code\")", &.{});

    const r2 = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 0), r2.indexes_created); // 同列已满足 → 不再建
    try std.testing.expectEqual(@as(usize, 0), r2.indexes_dropped); // 同列不同名 ≠ 多余
    try std.testing.expect(try indexExists(&s, .sqlite, "IU_DH_JiLiYu_Code"));

    // 同列残留的普通索引 → 冗余，删
    _ = try s.execute("CREATE INDEX \"ix_redundant\" ON \"DH_JiLiYu\" (\"Code\")", &.{});
    const r3 = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 1), r3.indexes_dropped);
    try std.testing.expect(!try indexExists(&s, .sqlite, "ix_redundant"));

    // 模型外的索引 → 删（与 Rust `sync_table_indexes` 的清理段同口径，On 档即执行）
    _ = try s.execute("ALTER TABLE \"DH_JiLiYu\" ADD COLUMN \"Legacy\" TEXT", &.{});
    _ = try s.execute("CREATE INDEX \"ix_legacy\" ON \"DH_JiLiYu\" (\"Legacy\")", &.{});
    const r4 = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 1), r4.indexes_dropped);
    try std.testing.expect(!try indexExists(&s, .sqlite, "ix_legacy"));
}

const MigTestSteps = struct {
    fn v1(dal: *Dal, s: *Session, alloc: std.mem.Allocator) anyerror!void {
        _ = dal;
        _ = alloc;
        _ = try s.execute("CREATE TABLE IF NOT EXISTS \"M1\" (\"Id\" INT PRIMARY KEY)", &.{});
    }
    fn v2(dal: *Dal, s: *Session, alloc: std.mem.Allocator) anyerror!void {
        _ = dal;
        _ = alloc;
        _ = try s.execute("CREATE TABLE IF NOT EXISTS \"M2\" (\"Id\" INT PRIMARY KEY)", &.{});
    }
};

test "结构版本：只跑增量、写历史、幂等、可回退重跑" {
    const a = std.testing.allocator;
    const db_path = try tempDbPath(a, "schemav");
    defer a.free(db_path);
    defer @import("zzig").File.DeleteQuiet(db_path);

    const m = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    const conn = try std.fmt.allocPrint(a, "Data Source={s};Provider=SQLite", .{db_path});
    defer a.free(conn);
    var dal = try Dal.initWithModel(a, conn, m);
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();

    const steps = [_]SchemaMigration{
        .{ .version = 1, .name = "v1", .apply = MigTestSteps.v1 },
        .{ .version = 2, .name = "v2", .apply = MigTestSteps.v2 },
    };

    const first = try dal.applySchemaMigrations(&s, a, &steps);
    defer a.free(first);
    try std.testing.expectEqual(@as(usize, 2), first.len);
    try std.testing.expect(try tableExists(&s, .sqlite, "M1"));
    try std.testing.expect(try tableExists(&s, .sqlite, "M2"));

    // 幂等：再跑不执行任何步骤
    const again = try dal.applySchemaMigrations(&s, a, &steps);
    defer a.free(again);
    try std.testing.expectEqual(@as(usize, 0), again.len);

    // 模拟「老库只到 v1」：删掉 v2 记录后再跑，只补 v2（步骤自身幂等 → IF NOT EXISTS）
    _ = try s.execute("DELETE FROM \"__ZCodeSchemaHistory\" WHERE \"Version\" = 2", &.{});
    const third = try dal.applySchemaMigrations(&s, a, &steps);
    defer a.free(third);
    try std.testing.expectEqual(@as(usize, 1), third.len);
    try std.testing.expectEqual(@as(i32, 2), third[0].version);
}

test "字段升级：SQLite 无长度语义 → 返回空（不报错）" {
    const a = std.testing.allocator;
    const db_path = try tempDbPath(a, "upg");
    defer a.free(db_path);
    defer @import("zzig").File.DeleteQuiet(db_path);

    const m = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    const conn = try std.fmt.allocPrint(a, "Data Source={s};Provider=SQLite", .{db_path});
    defer a.free(conn);
    var dal = try Dal.initWithModel(a, conn, m);
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();

    const ups = try dal.upgradeStringColumns(&s, a);
    defer freeColumnUpgrades(a, ups);
    try std.testing.expectEqual(@as(usize, 0), ups.len);
}

test "字段放宽（widenTextColumns）：SQLite 无长度语义 → 返回空（不报错）" {
    const a = std.testing.allocator;
    const db_path = try tempDbPath(a, "widen");
    defer a.free(db_path);
    defer @import("zzig").File.DeleteQuiet(db_path);

    const m = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    const conn = try std.fmt.allocPrint(a, "Data Source={s};Provider=SQLite", .{db_path});
    defer a.free(conn);
    var dal = try Dal.initWithModel(a, conn, m);
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();

    const ups = try dal.widenTextColumns(&s, a);
    defer freeColumnUpgrades(a, ups);
    try std.testing.expectEqual(@as(usize, 0), ups.len);
}

test "sync_schema 幂等（临时文件库）" {
    const a = std.testing.allocator;

    const db_path = try tempDbPath(a, "sync");
    defer a.free(db_path);
    defer @import("zzig").File.DeleteQuiet(db_path);

    const xml =
        \\<EntityModel><Tables><Table Name="JiLiYu" TableName="DH_JiLiYu">
        \\  <Columns>
        \\    <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
        \\    <Column Name="Code" DataType="String" Length="50" />
        \\  </Columns>
        \\  <Indexes><Index Columns="Code" Unique="True" /></Indexes>
        \\</Table></Tables></EntityModel>
    ;

    const m = try EntityModel.parse(a, xml);
    const conn = try std.fmt.allocPrint(a, "Data Source={s};Provider=SQLite", .{db_path});
    defer a.free(conn);

    var dal = try Dal.initWithModel(a, conn, m);
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();

    const r1 = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 1), r1.tables_created);
    try std.testing.expectEqual(@as(usize, 1), r1.indexes_created);

    // 二次同步：幂等
    const r2 = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 0), r2.tables_created);
    try std.testing.expectEqual(@as(usize, 0), r2.columns_added);
    try std.testing.expectEqual(@as(usize, 0), r2.indexes_created);

    // 表已可写入
    const t = try dal.table("JiLiYu");
    const id = try t.insert(&s, &[_]@import("sqlbuild.zig").Field{
        .{ .name = "Code", .value = .{ .text = "k1" } },
    });
    try std.testing.expectEqual(@as(i64, 1), id);
    try std.testing.expectEqual(@as(i64, 1), try t.count(&s, null));
}

test "Migration=Off 不做任何 DDL" {
    const a = std.testing.allocator;

    const db_path = try tempDbPath(a, "off");
    defer a.free(db_path);
    defer @import("zzig").File.DeleteQuiet(db_path);

    const xml =
        \\<EntityModel><Tables><Table Name="T">
        \\  <Columns><Column Name="Id" DataType="Int32" PrimaryKey="True" /></Columns>
        \\</Table></Tables></EntityModel>
    ;
    const m = try EntityModel.parse(a, xml);
    const conn = try std.fmt.allocPrint(a, "Data Source={s};Provider=SQLite;Migration=Off", .{db_path});
    defer a.free(conn);

    var dal = try Dal.initWithModel(a, conn, m);
    defer dal.deinit();
    var s = try dal.openSession();
    defer s.deinit();

    const r = try dal.syncSchema(&s);
    try std.testing.expectEqual(@as(usize, 1), r.tables_skipped);
    try std.testing.expect(!r.executed);
}

test "类型等价判定：同义词归并、参数只在两边都写时比较" {
    // 完全一致
    try std.testing.expect(typesEquivalent("nvarchar(50)", "NVARCHAR(50)"));
    try std.testing.expect(typesEquivalent("decimal(18,2)", "DECIMAL(18, 2)"));
    // 一边没写参数 → 等价（MySQL 的显示宽度不该触发 ALTER）
    try std.testing.expect(typesEquivalent("bit", "bit(1)"));
    try std.testing.expect(typesEquivalent("tinyint", "tinyint(1)"));
    // 同义词归并（PostgreSQL 的 information_schema 叫法与 DDL 不同）
    try std.testing.expect(typesEquivalent("varchar(50)", "character varying(50)"));
    try std.testing.expect(typesEquivalent("int", "integer"));
    try std.testing.expect(typesEquivalent("decimal(18,2)", "numeric(18,2)"));
    try std.testing.expect(typesEquivalent("timestamp", "timestamp without time zone"));
    try std.testing.expect(typesEquivalent("double precision", "float8"));
    // 真的变了
    try std.testing.expect(!typesEquivalent("nvarchar(20)", "nvarchar(50)"));
    try std.testing.expect(!typesEquivalent("nvarchar(50)", "text"));
    try std.testing.expect(!typesEquivalent("int", "bigint"));
    try std.testing.expect(!typesEquivalent("decimal(18,2)", "decimal(18,4)"));
}

test "Migration=Full：SQLite 改列类型走整表重建，数据与索引保留" {
    const a = std.testing.allocator;

    const db_path = try tempDbPath(a, "alter");
    defer a.free(db_path);
    defer @import("zzig").File.DeleteQuiet(db_path);

    const conn = try std.fmt.allocPrint(a, "Data Source={s};Provider=SQLite;Migration=Full", .{db_path});
    defer a.free(conn);

    // 先用「Code 是整数列」的模型建表并写入一行（INTEGER 亲和性）。
    // 注意：**不能再拿「字符串长度 20 → 50」当重建触发器** —— SQLite 不校验长度，
    // `nvarchar(20)` 与 `nvarchar(50)` 同属 TEXT 亲和性，属等价（见 `sqliteAffinityEquiv`），
    // 判为差异就会白白重建整表、丢掉视图/触发器。这里改用真正的亲和性差异：INTEGER → TEXT。
    {
        const xml =
            \\<EntityModel><Tables><Table Name="AlterT">
            \\  <Columns>
            \\    <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
            \\    <Column Name="Code" DataType="Int32" />
            \\  </Columns>
            \\  <Indexes><Index Columns="Code" /></Indexes>
            \\</Table></Tables></EntityModel>
        ;
        const m1 = try EntityModel.parse(a, xml);
        var dal1 = try Dal.initWithModel(a, conn, m1);
        defer dal1.deinit();
        var s1 = try dal1.openSession();
        defer s1.deinit();
        const r1 = try dal1.syncSchema(&s1);
        try std.testing.expectEqual(@as(usize, 1), r1.tables_created);

        const t1 = try dal1.table("AlterT");
        _ = try t1.insert(&s1, &[_]@import("sqlbuild.zig").Field{
            .{ .name = "Code", .value = .{ .text = "123" } },
        });
    }

    // 再用「Code 变成 50 长字符串」的模型同步：Full 档应改列（INTEGER → TEXT 亲和性真的变了）
    {
        const xml =
            \\<EntityModel><Tables><Table Name="AlterT">
            \\  <Columns>
            \\    <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
            \\    <Column Name="Code" DataType="String" Length="50" />
            \\  </Columns>
            \\  <Indexes><Index Columns="Code" /></Indexes>
            \\</Table></Tables></EntityModel>
        ;
        const m2 = try EntityModel.parse(a, xml);
        var dal2 = try Dal.initWithModel(a, conn, m2);
        defer dal2.deinit();
        var s2 = try dal2.openSession();
        defer s2.deinit();

        const r2 = try dal2.syncSchema(&s2);
        try std.testing.expectEqual(@as(usize, 1), r2.columns_altered);
        try std.testing.expectEqual(@as(usize, 0), r2.tables_created);

        // 列类型已经变成 nvarchar(50)，且 NOT NULL 约束在重建后被保留
        const infos = try existingColumnInfos(&s2, a, .sqlite, "AlterT");
        defer freeExistingColumns(a, infos);
        const code = findExistingColumn(infos, "Code").?;
        try std.testing.expectEqualStrings("nvarchar(50)", code.type_text);
        try std.testing.expect(!code.nullable);

        // 数据没丢（`INSERT SELECT` 按目标列 TEXT 亲和性把整数 123 转成文本），索引也重建了
        const t2 = try dal2.table("AlterT");
        try std.testing.expectEqual(@as(i64, 1), try t2.count(&s2, null));
        const rows = try s2.queryRows("SELECT Code FROM AlterT", &.{});
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("123", rows[0].values[0].text);

        const idx = try existingIndexes(&s2, a, .sqlite, "AlterT");
        defer freeColumnNames(a, idx);
        try std.testing.expectEqual(@as(usize, 1), idx.len);
        try std.testing.expectEqualStrings("ix_AlterT_Code", idx[0]);

        // 临时表已清理干净
        try std.testing.expect(!try tableExists(&s2, .sqlite, "AlterT_zcode_old"));

        // 再同步一次：幂等（不该反复重建）
        const r3 = try dal2.syncSchema(&s2);
        try std.testing.expectEqual(@as(usize, 0), r3.columns_altered);
    }
}

test "SQLite 字符串长度差异不算差异：Full 档也不重建整表" {
    const a = std.testing.allocator;

    const db_path = try tempDbPath(a, "lenign");
    defer a.free(db_path);
    defer @import("zzig").File.DeleteQuiet(db_path);

    const conn = try std.fmt.allocPrint(a, "Data Source={s};Provider=SQLite;Migration=Full", .{db_path});
    defer a.free(conn);

    // 旧库：Code = nvarchar(20)（更早版本建的），写一行
    {
        const xml =
            \\<EntityModel><Tables><Table Name="LenT">
            \\  <Columns>
            \\    <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
            \\    <Column Name="Code" DataType="String" Length="20" />
            \\  </Columns>
            \\</Table></Tables></EntityModel>
        ;
        const m1 = try EntityModel.parse(a, xml);
        var dal1 = try Dal.initWithModel(a, conn, m1);
        defer dal1.deinit();
        var s1 = try dal1.openSession();
        defer s1.deinit();
        _ = try dal1.syncSchema(&s1);
        const t1 = try dal1.table("LenT");
        _ = try t1.insert(&s1, &[_]@import("sqlbuild.zig").Field{
            .{ .name = "Code", .value = .{ .text = "keep-me" } },
        });
    }

    // 模型改成 Length=50：SQLite 无长度语义 → 不算差异，Full 档也不该重建
    {
        const xml =
            \\<EntityModel><Tables><Table Name="LenT">
            \\  <Columns>
            \\    <Column Name="Id" DataType="Int32" Identity="True" PrimaryKey="True" />
            \\    <Column Name="Code" DataType="String" Length="50" />
            \\  </Columns>
            \\</Table></Tables></EntityModel>
        ;
        const m2 = try EntityModel.parse(a, xml);
        var dal2 = try Dal.initWithModel(a, conn, m2);
        defer dal2.deinit();
        var s2 = try dal2.openSession();
        defer s2.deinit();

        const r2 = try dal2.syncSchema(&s2);
        try std.testing.expectEqual(@as(usize, 0), r2.columns_altered);

        // 库里的声明仍是 nvarchar(20)（SQLite 不校验，无需改），数据原样
        const infos = try existingColumnInfos(&s2, a, .sqlite, "LenT");
        defer freeExistingColumns(a, infos);
        try std.testing.expectEqualStrings("nvarchar(20)", findExistingColumn(infos, "Code").?.type_text);
        const rows = try s2.queryRows("SELECT Code FROM LenT", &.{});
        try std.testing.expectEqualStrings("keep-me", rows[0].values[0].text);
    }
}

test "Migration=On 不改列类型（只创建语义）" {
    const a = std.testing.allocator;

    const db_path = try tempDbPath(a, "ononly");
    defer a.free(db_path);
    defer @import("zzig").File.DeleteQuiet(db_path);

    const conn = try std.fmt.allocPrint(a, "Data Source={s};Provider=SQLite;Migration=On", .{db_path});
    defer a.free(conn);

    {
        const xml =
            \\<EntityModel><Tables><Table Name="OnT">
            \\  <Columns>
            \\    <Column Name="Id" DataType="Int32" PrimaryKey="True" />
            \\    <Column Name="Code" DataType="String" Length="20" />
            \\  </Columns>
            \\</Table></Tables></EntityModel>
        ;
        const m1 = try EntityModel.parse(a, xml);
        var dal1 = try Dal.initWithModel(a, conn, m1);
        defer dal1.deinit();
        var s1 = try dal1.openSession();
        defer s1.deinit();
        _ = try dal1.syncSchema(&s1);
    }

    {
        const xml =
            \\<EntityModel><Tables><Table Name="OnT">
            \\  <Columns>
            \\    <Column Name="Id" DataType="Int32" PrimaryKey="True" />
            \\    <Column Name="Code" DataType="String" Length="50" />
            \\  </Columns>
            \\</Table></Tables></EntityModel>
        ;
        const m2 = try EntityModel.parse(a, xml);
        var dal2 = try Dal.initWithModel(a, conn, m2);
        defer dal2.deinit();
        var s2 = try dal2.openSession();
        defer s2.deinit();
        const r = try dal2.syncSchema(&s2);
        try std.testing.expectEqual(@as(usize, 0), r.columns_altered);

        const infos = try existingColumnInfos(&s2, a, .sqlite, "OnT");
        defer freeExistingColumns(a, infos);
        // 仍是建表时的 20 长（On 档不动结构）
        try std.testing.expectEqualStrings("nvarchar(20)", findExistingColumn(infos, "Code").?.type_text);
    }
}

test "MapTo 别名：指向已挂载连接 / 主库 / 未知目标" {
    const a = std.testing.allocator;
    const m = try EntityModel.parse(a, "<EntityModel><Tables/></EntityModel>");
    var d = try Dal.initWithModel(a, "Data Source=:memory:;Provider=SQLite", m);
    defer d.deinit();

    try d.attachConnection("Membership", "Data Source=:memory:;Provider=SQLite");
    try std.testing.expect(d.hasConnection("Membership"));

    // 别名 → 已挂载连接（复制其参数）
    try d.attachConnection("Alias1", "MapTo=Membership");
    try std.testing.expect(d.hasConnection("Alias1"));

    // 别名 → 主库（main_name 默认 DH）
    try d.attachConnection("Alias2", "MapTo=dh");
    try std.testing.expect(d.hasConnection("Alias2"));

    // 未知目标明确报错（不静默连错库）
    try std.testing.expectError(error.MapToUnknownTarget, d.attachConnection("Bad", "MapTo=NotExist"));
}

test "mapToOf：大小写不敏感取别名" {
    try std.testing.expectEqualStrings("Pek", mapToOf("Provider=MySQL;MapTo=Pek").?);
    try std.testing.expect(mapToOf("Provider=MySQL;Server=x") == null);
    // 键名大小写不敏感；值原样返回（由调用方自己 decide 大小写）
    try std.testing.expect(std.ascii.eqlIgnoreCase("Log", mapToOf("mapto= log ").?));
}

test "MySQL 1071 与 1089 是两种错误：识别分开，兜底动作才不会串" {
    // 1071：索引键超过行格式上限（COMPACT/REDUNDANT 767 字节）→ 放开行格式后重试
    try std.testing.expect(isKeyLengthExceeded("ERROR 1071 (42000): Specified key was too long; max key length is 767 bytes"));
    try std.testing.expect(!isPrefixKeyTooLong("ERROR 1071 (42000): Specified key was too long; max key length is 767 bytes"));
    // 1089：前缀比列还长 → 去掉 (191) 后重试
    try std.testing.expect(isPrefixKeyTooLong("ERROR 1089 Incorrect prefix key"));
    try std.testing.expect(!isKeyLengthExceeded("ERROR 1089 Incorrect prefix key"));
    // 其它错误不能被当成 1071（否则会去 ALTER 行格式，白改一张表）
    try std.testing.expect(!isKeyLengthExceeded("ERROR 1062 Duplicate entry 'a' for key 'ix'"));
}
