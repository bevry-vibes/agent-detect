// Explicit-agent and JSONL contract tests.

const std = @import("std");
const testing = std.testing;
const core = @import("lib/core.zig");

test "resolveAgentId resolves a three-part id and the @local form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = (try core.resolveAgentId(a, "opencode-opencodego-glm53flash")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("opencode-opencodego-glm53flash", d.agent_id.?);
    const local = (try core.resolveAgentId(a, "opencode-opencodego-glm53flash@local")) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("opencode-opencodego-glm53flash", local.agent_id.?);
}

test "resolveAgentId rejects malformed and unknown ids" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try core.resolveAgentId(a, "")) == null);
    try testing.expect((try core.resolveAgentId(a, "opencode")) == null);
    try testing.expect((try core.resolveAgentId(a, "opencode-opencodego")) == null);
    try testing.expect((try core.resolveAgentId(a, "opencode-opencodego-glm53flash-extra")) == null);
    try testing.expect((try core.resolveAgentId(a, "opencode_opencodego_glm53flash")) == null);
    try testing.expect((try core.resolveAgentId(a, "opencode-unknown-glm53flash")) == null);
    try testing.expect((try core.resolveAgentId(a, "unknown-opencodego-glm53flash")) == null);
}

test "buildJsonLine emits one compact object per line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = (try core.resolveRecipe(a, "opencode", "opencode-go", "glm-5.3-flash")) orelse return error.TestUnexpectedResult;
    var buf: std.ArrayList(u8) = .empty;
    try core.buildJsonLine(a, &d, &buf);
    try testing.expect(std.mem.startsWith(u8, buf.items, "{"));
    try testing.expect(std.mem.endsWith(u8, buf.items, "}\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, buf.items, "\n"));
    try testing.expect(std.mem.indexOf(u8, buf.items, "\n  ") == null);
}

test "detectionForPair applies the observed model to the base harness" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = (try core.resolveRecipe(a, "opencode", "opencode-go", "deepseek-v4.1-flash")) orelse return error.TestUnexpectedResult;
    const pair = try core.detectionForPair(a, &base, "opencode-go", "glm-5.3-flash");
    try testing.expectEqualStrings("glm-5.3-flash", pair.model_name.?);
    try testing.expectEqualStrings("opencode-opencodego-glm53flash", pair.agent_id.?);
    try testing.expect(pair.trailer != null);
}
