// Help-text contract tests: section order, action markers, shared groups, and the
// echo-help grammar the released binary must keep.

const std = @import("std");
const testing = std.testing;
const core = @import("lib/core.zig");

fn indexOf(text: []const u8, needle: []const u8) usize {
    return std.mem.indexOf(u8, text, needle) orelse return std.math.maxInt(usize);
}

test "main help keeps the section order" {
    const usage = core.usage;
    const about = indexOf(usage, "ABOUT:");
    const use = indexOf(usage, "USAGE:");
    const options = indexOf(usage, "OPTIONS:");
    const actions = indexOf(usage, "ACTIONS:");
    const dims = indexOf(usage, "DIMS OPTIONS:");
    const modes = indexOf(usage, "MODES OPTIONS:");
    const statuses = indexOf(usage, "EXIT STATUSES:");
    const examples = indexOf(usage, "EXAMPLES:");
    try testing.expect(about < use);
    try testing.expect(use < options);
    try testing.expect(options < actions);
    try testing.expect(actions < dims);
    try testing.expect(dims < modes);
    try testing.expect(modes < statuses);
    try testing.expect(statuses < examples);
}

test "main help uses action markers and aliases" {
    const usage = core.usage;
    try testing.expect(std.mem.indexOf(u8, usage, "& identify [...dims] [...modes]") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "& found [...dims]") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "& explain [...dims]") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "& trailer <type:co-author|assisted-by> [...dims] [...modes]") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "& check-reciprocal [...dims]") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "& index|registry|web [...dims] [...arguments]") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "& help") == null);
    try testing.expect(std.mem.indexOf(u8, usage, "& version") == null);
}

test "main help keeps the option and conflict grammar" {
    const usage = core.usage;
    try testing.expect(std.mem.indexOf(u8, usage, "--help | -h | help") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--version | -V | version") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--agents=...<agent-id>") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--[no-]web") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--[no-]json") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "! [...dims], <agents>, <all> and <latest> are mutually exclusive.") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "! Two dims are a conflict.") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "Full registry under `exit status registry` inside `DESIGN.md`") != null);
}

test "main help backticks literals, commands, and exit statuses" {
    const usage = core.usage;
    try testing.expect(std.mem.indexOf(u8, usage, "`agent-detect [...options] <action> [...arguments]`") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "`kimicode`, `Kimi Code`, and `kimi-code`") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "`id@local`") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "`bevry-vibes/skills#commits.md`") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "`agent-detect identify`") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "[0]  success") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "[14] found, filtered out") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "STDERR") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "stdout") == null);
    try testing.expect(std.mem.indexOf(u8, usage, "stderr") == null);
    try testing.expect(std.mem.indexOf(u8, usage, "--no-open") == null);
}

test "main help keeps the shared-group and option grammar" {
    const usage = core.usage;
    try testing.expect(std.mem.indexOf(u8, usage, "& trailer <type:co-author|assisted-by> [...dims] [...modes]") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "& index|registry|web [...dims] [...arguments]") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--platform=<platform:darwin|macos|linux|windows>") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--agents=...<agent-id>") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--[no-]free") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--[no-]reciprocal") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--[no-]web") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "--[no-]json") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "<provider_map_to_free_models>") != null);
    try testing.expect(std.mem.indexOf(u8, usage, "<id>") == null);
    try testing.expect(std.mem.indexOf(u8, usage, "[topic]") == null);
    try testing.expect(std.mem.indexOf(u8, usage, "exit 14") == null);
    try testing.expect(std.mem.indexOf(u8, usage, "exit [14]") != null);
}
