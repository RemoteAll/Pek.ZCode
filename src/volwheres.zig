//! 前端表格查询条件（VOL 的 `wheres`）解析。
//!
//! ## 为什么需要
//!
//! 本项目前端基于 VOL，`VolTable/VolTableLoadData.js` 会把筛选条件序列化成
//! `wheres = [{"name":"Name","value":"abc","displayType":"text"}, ...]`（JSON 字符串）
//! POST 给列表接口；`VolProvider.js::getSearchParameters` 生成的就是这个形状。
//! 后端必须按 `displayType` 解释，否则前端所有筛选都会失效
//! （2026-11-29 实测：HlktechFenLiu 的 Zig 版把整串 JSON 当关键词 `LIKE`，永远匹配不到）。
//!
//! ## 语义（按 VOL 前端 `displayType` 约定）
//!
//! | `displayType` | 条件 |
//! |---|---|
//! | `selectList` | `IN (v1, v2, ...)`（值为逗号分隔） |
//! | `thanorequal` | `>= v`（区间查询上传的两条之一） |
//! | `lessorequal` | `<= v` |
//! | 其余（`text`/`select`/`date`…） | 字符串列 → `LIKE %v%`；数值/BOOL/GUID 等 → `= v` |
//!
//! 规则细节：
//! - `name` 在模型里不存在 → **忽略该条件**（防注入，也兼容前端遗留字段）；
//! - `value` 为空串 / 空数组 → 忽略；
//! - JSON 解析失败 → 返回 0（不抛错：筛选参数坏了不该把整个列表打挂）。
//!
//! ## 与 C# 的关系
//!
//! C# 侧走 `EntityXxx.Searchs(wheres, pages)`（扩展方法在预编译包内，源码不可读），
//! 从调用点与前端约定看语义与上表一致。本实现以**前端 `displayType` 约定**为口径。

const std = @import("std");
const model = @import("model.zig");
const types = @import("types.zig");
const query = @import("query.zig");
const Where = query.Where;
const Value = @import("zzig").db.Value;

const Item = struct {
    name: []const u8 = "",
    value: std.json.Value = .null,
    display_type: []const u8 = "",
};

/// 把 `wheres` JSON 追加进 `where`，返回**实际生效**的条件条数。
pub fn applyAlloc(
    where: *Where,
    a: std.mem.Allocator,
    table: *const model.TableMeta,
    json: []const u8,
) !usize {
    const text = std.mem.trim(u8, json, " \t\r\n");
    if (text.len == 0 or text[0] != '[') return 0;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return 0;
    if (parsed != .array) return 0;

    var applied: usize = 0;
    for (parsed.array.items) |entry| {
        if (entry != .object) continue;
        const name_value = entry.object.get("name") orelse continue;
        if (name_value != .string) continue;
        const name = std.mem.trim(u8, name_value.string, " \t\r\n");
        if (name.len == 0) continue;

        // 列必须存在于模型（防注入：不能凭前端传的字符串拼列名）
        const column = table.column(name) orelse continue;

        const display_type = blk: {
            const d = entry.object.get("displayType") orelse break :blk "";
            break :blk if (d == .string) d.string else "";
        };

        const raw = entry.object.get("value") orelse continue;
        const value_text = valueTextAlloc(a, raw) catch continue;
        const trimmed = std.mem.trim(u8, value_text, " \t\r\n");
        if (trimmed.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(display_type, "selectList")) {
            const values = try splitListAlloc(a, column.data_type, trimmed);
            if (values.len == 0) continue;
            _ = try where.in(column.name, values);
            applied += 1;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(display_type, "thanorequal")) {
            _ = try where.ge(column.name, try valueForAlloc(a, column, trimmed));
            applied += 1;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(display_type, "lessorequal")) {
            _ = try where.le(column.name, try valueForAlloc(a, column, trimmed));
            applied += 1;
            continue;
        }

        if (isTextual(column.data_type)) {
            const pattern = try std.fmt.allocPrint(a, "%{s}%", .{trimmed});
            _ = try where.like(column.name, pattern);
        } else {
            _ = try where.eq(column.name, try valueForAlloc(a, column, trimmed));
        }
        applied += 1;
    }
    return applied;
}

/// 字符串类列（用 LIKE）；其余（数值/BOOL/日期/GUID）按值比较。
fn isTextual(dt: types.DataType) bool {
    return switch (dt) {
        .string, .json => true,
        else => false,
    };
}

/// 把 JSON 值拍平成文本：字符串原样、数字/布尔转文本、数组用逗号拼。
fn valueTextAlloc(a: std.mem.Allocator, raw: std.json.Value) ![]const u8 {
    return switch (raw) {
        .string => |s| s,
        .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
        .bool => |b| if (b) "1" else "0",
        .array => |arr| blk: {
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            for (arr.items, 0..) |item, i| {
                if (i > 0) try out.writer.writeAll(",");
                try out.writer.writeAll(try valueTextAlloc(a, item));
            }
            break :blk try out.toOwnedSlice();
        },
        else => error.UnsupportedValue,
    };
}

/// `selectList`：逗号分隔 → `IN` 的值数组（按列类型转换）。
fn splitListAlloc(a: std.mem.Allocator, dt: types.DataType, text: []const u8) ![]const Value {
    var list: std.ArrayList(Value) = .empty;
    errdefer list.deinit(a);
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |part| {
        const item = std.mem.trim(u8, part, " \t\r\n");
        if (item.len == 0) continue;
        try list.append(a, valueForType(dt, item));
    }
    return list.toOwnedSlice(a);
}

/// 按列类型把文本转成 `Value`（数字列转数字，布尔列识别 1/0/true/false）。
pub fn valueForType(dt: types.DataType, text: []const u8) Value {
    return switch (dt) {
        .boolean => .{ .boolean = std.mem.eql(u8, text, "1") or std.ascii.eqlIgnoreCase(text, "true") },
        .byte, .int16, .int32, .int64 => .{ .int = std.fmt.parseInt(i64, text, 10) catch 0 },
        .single, .double, .decimal => .{ .float = std.fmt.parseFloat(f64, text) catch 0 },
        else => .{ .text = text },
    };
}

fn valueForAlloc(a: std.mem.Allocator, column: *const model.ColumnMeta, text: []const u8) !Value {
    _ = a;
    return valueForType(column.data_type, text);
}

// ————— 单测 —————

fn testTable() struct { columns: [3]model.ColumnMeta, table: model.TableMeta } {
    const columns = [3]model.ColumnMeta{
        .{ .name = "Name", .data_type = .string },
        .{ .name = "Enable", .data_type = .boolean },
        .{ .name = "ID", .data_type = .int32, .primary_key = true },
    };
    return .{ .columns = columns, .table = .{ .name = "User", .table_name = "User", .columns = &columns } };
}

test "volwheres：text→like、selectList→in、未知列忽略" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var holder = testTable();
    var where = Where.init(a);
    defer where.deinit();

    const json =
        "[{\"name\":\"Name\",\"value\":\"admi\",\"displayType\":\"text\"}," ++
        "{\"name\":\"Enable\",\"value\":\"1\",\"displayType\":\"selectList\"}," ++
        "{\"name\":\"NotAColumn\",\"value\":\"x\",\"displayType\":\"text\"}]";
    const applied = try applyAlloc(&where, a, &holder.table, json);
    try std.testing.expectEqual(@as(usize, 2), applied);
    try std.testing.expectEqual(@as(usize, 2), where.conds.items.len);
}

test "volwheres：空/坏 JSON 不抛错、不加条件" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var holder = testTable();
    var where = Where.init(a);
    defer where.deinit();

    try std.testing.expectEqual(@as(usize, 0), try applyAlloc(&where, a, &holder.table, ""));
    try std.testing.expectEqual(@as(usize, 0), try applyAlloc(&where, a, &holder.table, "not-json"));
    try std.testing.expectEqual(@as(usize, 0), try applyAlloc(&where, a, &holder.table, "[{\"name\":\"Name\",\"value\":\"  \"}]"));
    try std.testing.expectEqual(@as(usize, 0), where.conds.items.len);
}

test "volwheres：区间（thanorequal / lessorequal）与数值列等值" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var holder = testTable();
    var where = Where.init(a);
    defer where.deinit();

    const json =
        "[{\"name\":\"ID\",\"value\":\"10\",\"displayType\":\"thanorequal\"}," ++
        "{\"name\":\"ID\",\"value\":\"20\",\"displayType\":\"lessorequal\"}," ++
        "{\"name\":\"ID\",\"value\":\"15\"}]";
    const applied = try applyAlloc(&where, a, &holder.table, json);
    try std.testing.expectEqual(@as(usize, 3), applied);
    try std.testing.expectEqual(@as(usize, 3), where.conds.items.len);
}
