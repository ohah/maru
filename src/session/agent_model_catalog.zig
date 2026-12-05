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
}
