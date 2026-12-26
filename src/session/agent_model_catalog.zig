//! Only public model identifiers cross from a provider cache into the UI. Account
//! metadata, prompts and provider configuration never enter the catalog.
const std = @import("std");
const ModelId = @import("agent_hub.zig").ModelId;

pub fn append(a: std.mem.Allocator, choices: *std.ArrayList(ModelId), text: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidCatalog;
    const models = parsed.value.object.get("models") orelse return error.InvalidCatalog;
    if (models != .array) return error.InvalidCatalog;
    for (models.array.items) |item| {
        if (item != .object) continue;
        const visibility = item.object.get("visibility") orelse continue;
        if (visibility != .string or !std.mem.eql(u8, visibility.string, "list")) continue;
        const slug = item.object.get("slug") orelse continue;
        if (slug != .string or slug.string.len == 0) continue;
        const model = ModelId.init(slug.string) catch continue;
        try add(a, choices, model);
    }
}
/// 그 모델이 받는 추론 단계들(모르면 빈 목록). 글은 `a` 의 것이다.
pub fn efforts(a: std.mem.Allocator, text: []const u8, slug: []const u8) ![]const []const u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    if (parsed.value != .object) return error.InvalidCatalog;
    const models = parsed.value.object.get("models") orelse return error.InvalidCatalog;
    if (models != .array) return error.InvalidCatalog;
    for (models.array.items) |item| {
        if (item != .object) continue;
        const name = item.object.get("slug") orelse continue;
        if (name != .string or !std.mem.eql(u8, name.string, slug)) continue;
        const levels = item.object.get("supported_reasoning_levels") orelse break;
        if (levels != .array) break;
        for (levels.array.items) |level| {
            const effort = if (level == .object) level.object.get("effort") orelse continue else level;
            if (effort == .string and isEffort(effort.string)) try out.append(a, try a.dupe(u8, effort.string));
        }
        break;
    }
    return out.items;
}
/// 실행 인자에 넣어도 되는 단계 이름인가.
pub fn isEffort(name: []const u8) bool {
    if (name.len == 0 or name.len > 16) return false;
    for (name) |c| if (!std.ascii.isLower(c)) return false;
    return true;
}

pub fn add(a: std.mem.Allocator, choices: *std.ArrayList(ModelId), model: ModelId) !void {
    for (choices.items) |previous| if (std.mem.eql(u8, previous.slice(), model.slice())) return;
    try choices.append(a, model);
}

test "agent hub catalog rejects hidden unsafe and duplicate entries without importing account metadata" {
    const a = std.testing.allocator;
    var choices: std.ArrayList(ModelId) = .empty;
    defer choices.deinit(a);
    try append(a, &choices,
        \\{"identity":{"account":"private"},"models":[{"slug":"good/model:v1","visibility":"list"},{"slug":"hidden","visibility":"hide"},{"slug":"-flag","visibility":"list"},{"slug":"good/model:v1","visibility":"list"},{"slug":"bad model","visibility":"list"}]}
    );
    try std.testing.expectEqual(@as(usize, 1), choices.items.len);
    try std.testing.expectEqualStrings("good/model:v1", choices.items[0].slice());
    try std.testing.expectError(error.InvalidCatalog, append(a, &choices, "[]"));

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const levels = try efforts(arena.allocator(), "{\"models\":[{\"slug\":\"x\"},{\"slug\":\"m\",\"supported_reasoning_levels\":[{\"effort\":\"low\"},{\"effort\":\"--x\"},\"ultra\",7]}]}", "m");
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "low", "ultra" }), levels);
    try std.testing.expectEqual(@as(usize, 0), (try efforts(arena.allocator(), "{\"models\":[{\"slug\":\"x\"}]}", "x")).len);
}
