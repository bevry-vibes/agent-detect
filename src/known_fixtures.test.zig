// Schema/shape tests for the fixture files under `fixtures/from-identity/` and `fixtures/from-capture/` (the `{ outputs, meta }` envelope — see fixtures/fixture.d.ts) and the committed `fixtures/index.json` state store (see fixtures/index.d.ts).
// See DESIGN.md for the fixture lifecycle (daemon + capture + index.json store) and CONTRIBUTING.md for adding agents to the rule registry.
//
// The suite validates committed-file shape only.
// The per-folder universe is the union of the two folders' filename stems; channel presence = file existence — no JSON parse needed.
// The subfolders are scanned only as their own universes.

const std = @import("std");
const testing = std.testing;
const main = @import("main.zig");
const core = @import("lib/core.zig");
const rules = @import("lib/rules.zig");

const identity_dir = "fixtures/from-identity";
const capture_dir = "fixtures/from-capture";

/// Whether stderr is a live terminal, i.e. whether the suite's WARNING prints have a watcher. The warnings are maintainer reminders (see the two fixture-hygiene tests below), so they only print when someone can see them: under `zig build test` the build runner pipes the test binary's stderr and — even when every test passes — re-dumps whatever was captured under a red "failed command:" banner (zig 0.16 prints that banner for any step with captured stderr), so writing the reminders there only manufactures build noise. Terminal runs (`zig test`, the dev binary's own checks) keep them.
fn warningsTerminal() bool {
    return std.Io.File.stderr().supportsAnsiEscapeCodes(testing.io) catch false;
}

/// Discover every `<stem>.json` fixture file in one channel folder, returning the stems (sorted for deterministic iteration).
fn discoverFolderStems(a: std.mem.Allocator, folder: []const u8) ![][]u8 {
    var stems: std.ArrayList([]u8) = .empty;

    var dir = std.Io.Dir.cwd().openDir(testing.io, folder, .{ .iterate = true }) catch return stems.toOwnedSlice(a) catch &.{};
    defer dir.close(testing.io);
    var it = dir.iterate();
    while (it.next(testing.io) catch null) |ent| {
        if (ent.kind != .file) continue;
        const name = ent.name;
        const suffix = ".json";
        if (name.len <= suffix.len or !std.mem.endsWith(u8, name, suffix)) continue;
        const stem = name[0 .. name.len - suffix.len];
        try stems.append(a, try a.dupe(u8, stem));
    }
    const out = try stems.toOwnedSlice(a);
    std.mem.sort([]u8, out, {}, struct {
        fn less(_: void, x: []u8, y: []u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return out;
}

/// both folders' stems (the known universe). Caller frees.
fn discoverStems(a: std.mem.Allocator) ![][]u8 {
    var stems: std.ArrayList([]u8) = .empty;
    for ([_][]const u8{ identity_dir, capture_dir }) |folder| {
        const add = try discoverFolderStems(a, folder);
        defer {
            for (add) |s| a.free(s);
            a.free(add);
        }
        outer: for (add) |s| {
            for (stems.items) |have| {
                if (std.mem.eql(u8, have, s)) continue :outer;
            }
            try stems.append(a, try a.dupe(u8, s));
        }
    }
    return stems.toOwnedSlice(a);
}

/// Load a channel file as a parsed JSON value, or null if the file is missing/unparseable (callers iterate the features a file may not carry — the envelope test is what flags unparseable files).
fn readChannelParsed(a: std.mem.Allocator, folder: []const u8, stem: []const u8) !?std.json.Value {
    const path = try std.fmt.allocPrint(a, "{s}/{s}.json", .{ folder, stem });
    const data = std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, @fromBackingInt(@intCast(1 << 20))) catch return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return null;
    return parsed.value;
}

/// Load the committed `fixtures/index.json` store. The store is committed — absent or unparseable is a broken tree, not a skip.
fn readIndexParsed(a: std.mem.Allocator) !std.json.Value {
    const data = std.Io.Dir.cwd().readFileAlloc(testing.io, "fixtures/index.json", a, @fromBackingInt(@intCast(1 << 26))) catch return error.MissingStore;
    const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return error.InvalidStore;
    if (parsed.value != .object) return error.InvalidStore;
    return parsed.value;
}

/// The 29 canonical `identify` fields, in emission order. No `trailer` key (the root trailer and the cooked trailer are gone).
const identify_keys = [_][]const u8{
    "harness_label", // harness group
    "harness_short_title",
    "harness_name",
    "harness_id",
    "harness_license",
    "harness_open_training",
    "harness_closed_training",
    "harness_open_setting",
    "harness_closed_setting",
    "harness_reciprocity_scandal", // explicit boolean (ruling, 2026-09-21) — the false state is visible, not inferred from absence
    "harness_reciprocity",
    "provider_label", // provider group
    "provider_name",
    "provider_id",
    "provider_closed_training",
    "provider_open_training",
    "provider_reciprocity_scandal",
    "provider_reciprocity",
    "model_label", // model group
    "model_short_title",
    "model_name",
    "model_id",
    "model_openness",
    "model_open_training",
    "model_closed_training",
    "model_license",
    "model_reciprocity", // the computed deduction (the former openness field renamed)
    "agent_id", // composed from harness+provider+model
    "reciprocal", // policy / output
};
/// the keyset-growth transition keys: pre-growth files may lack them (null-as-absent / pre-rename / pre-explicit-boolean), and the queued regen sweeps bring older files up to the full set.
/// A missing key below is exempt (skipped), not a failure. Once the sweeps complete, drop the entries from this list.
/// (The setting fields stay null-as-absent by design — only their growth transition rides here.)
const growth_exempt_keys = [_][]const u8{
    "harness_open_training",
    "harness_closed_training",
    "harness_open_setting",
    "harness_closed_setting",
    "harness_reciprocity",
    "provider_reciprocity",
    "model_openness",
    "model_open_training",
    "model_closed_training",
    "model_reciprocity",
    "harness_reciprocity_scandal",
    "provider_reciprocity_scandal",
};

fn isGrowthExemptKey(key: []const u8) bool {
    for (growth_exempt_keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

/// strict-slug equality: is `name`'s lowercase-alphanumeric slug equal to `slug`? Mirrors `main.slugId` without allocating.
/// does a rule resolve the dim slug — by its name or any of its variation spellings?
/// Fixture stems are captured spellings, so an alias-captured stem covers the rule the alias folds into.
fn ruleMatchesDim(rr: anytype, slug: []const u8) bool {
    if (slugifyMatches(rr.name, slug)) return true;
    for (rr.variations) |v| {
        if (slugifyMatches(v, slug)) return true;
    }
    return false;
}

fn slugifyMatches(name: []const u8, slug: []const u8) bool {
    var i: usize = 0;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c)) continue;
        if (i >= slug.len) return false;
        if (std.ascii.toLower(c) != slug[i]) return false;
        i += 1;
    }
    return i == slug.len;
}

/// split a `-`-separated fixture stem into exactly four non-empty parts.
fn split4(stem: []const u8) ?[4][]const u8 {
    var it = std.mem.tokenizeScalar(u8, stem, '-');
    const h = it.next() orelse return null;
    const p = it.next() orelse return null;
    const m = it.next() orelse return null;
    const plat = it.next() orelse return null;
    if (it.next() != null) return null;
    if (h.len == 0 or p.len == 0 or m.len == 0 or plat.len == 0) return null;
    return .{ h, p, m, plat };
}

/// the from-identity channel's stem shape — the 3-part agent id.
fn split3(stem: []const u8) ?[3][]const u8 {
    var it = std.mem.tokenizeScalar(u8, stem, '-');
    const h = it.next() orelse return null;
    const p = it.next() orelse return null;
    const m = it.next() orelse return null;
    if (it.next() != null) return null;
    if (h.len == 0 or p.len == 0 or m.len == 0) return null;
    return .{ h, p, m };
}

/// the three dims of either channel's stem — 3-part (identity) or 4-part (capture), with the platform when present.
fn splitDims(stem: []const u8) ?struct { dims: [3][]const u8, platform: ?[]const u8 } {
    var it = std.mem.tokenizeScalar(u8, stem, '-');
    const h = it.next() orelse return null;
    const p = it.next() orelse return null;
    const m = it.next() orelse return null;
    if (h.len == 0 or p.len == 0 or m.len == 0) return null;
    const plat = it.next() orelse return .{ .dims = .{ h, p, m }, .platform = null };
    if (it.next() != null) return null;
    if (plat.len == 0) return null;
    return .{ .dims = .{ h, p, m }, .platform = plat };
}

test "fixtures: at least one fixture is committed" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const stems = try discoverStems(arena.allocator());
    // If this fails, capture new fixtures with `agent-detect-dev fixtures capture` inside each harness session you're targeting, then commit the resulting fixture files under `fixtures/from-capture/`.
    try testing.expect(stems.len >= 1);
}

test "fixtures: envelope shape — every channel file is exactly { outputs, meta }" {
    // from-identity files always carry `outputs` (identify + both trailers);
    // from-capture files are written only on success, so they always carry `outputs` (…+ raw) too — no meta-only stubs exist.
    // No other top-level keys exist — the directory IS the channel.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    for ([_][]const u8{ identity_dir, capture_dir }) |folder| {
        const stems = try discoverFolderStems(aa, folder);
        for (stems) |stem| {
            const root = (try readChannelParsed(aa, folder, stem)) orelse {
                std.debug.print("fixture {s}/{s}.json is unparseable\n", .{ folder, stem });
                return error.InvalidFixtureShape;
            };
            if (root != .object) return error.InvalidFixtureShape;
            const o = root.object;
            for (o.keys()) |key| {
                if (std.mem.eql(u8, key, "outputs") or std.mem.eql(u8, key, "meta")) continue;
                std.debug.print("fixture {s}/{s}.json has disallowed top-level key '{s}'\n", .{ folder, stem, key });
                return error.UnexpectedRootKey;
            }
            const outputs = o.get("outputs") orelse {
                std.debug.print("fixture {s}/{s}.json has no outputs object (meta-only stubs are not written)\n", .{ folder, stem });
                return error.MissingOutputs;
            };
            const meta = o.get("meta") orelse {
                std.debug.print("fixture {s}/{s}.json has no meta object\n", .{ folder, stem });
                return error.MissingMeta;
            };
            if (meta != .object) return error.InvalidFixtureShape;
            const mo = meta.object;
            // output-bearing file: identify + both trailers, and the full ledger meta.
            if (outputs != .object) return error.InvalidFixtureShape;
            const oo = outputs.object;
            const identify = oo.get("identify") orelse return error.MissingIdentify;
            if (identify != .object) return error.InvalidFixtureShape;
            try testing.expect(oo.get("trailer co-author") != null);
            try testing.expect(oo.get("trailer assisted-by") != null);
            // the introspection channels, when present: explain is an object, the `.stderr` channels are arrays of non-empty line strings (arrays-not-multiline ruling).
            if (oo.get("explain")) |ev| {
                if (ev != .object) return error.InvalidFixtureShape;
            }
            if (oo.get("identify.stderr")) |sv| {
                if (sv != .array) return error.InvalidFixtureShape;
            }
            if (oo.get("explain.stderr")) |sv| {
                if (sv != .array) return error.InvalidFixtureShape;
            }
            if (oo.get("check-reciprocal.stderr")) |sv| {
                if (sv != .array) return error.InvalidFixtureShape;
            }
            if (std.mem.eql(u8, folder, identity_dir)) {
                // from-identity outputs: identify + trailers + the declared raw (the rule-derived evidence; pre-declared-raw files predate the key — their next sweep adds it, decision #16)
                for (oo.keys()) |k| {
                    if (std.mem.eql(u8, k, "identify") or
                        std.mem.eql(u8, k, "trailer co-author") or
                        std.mem.eql(u8, k, "trailer assisted-by") or
                        std.mem.eql(u8, k, "raw") or // legacy key — files keep it until their next sweep (the found rename)
                        std.mem.eql(u8, k, "found") or
                        std.mem.eql(u8, k, "explain") or
                        std.mem.eql(u8, k, "identify.stderr") or
                        std.mem.eql(u8, k, "explain.stderr") or
                        std.mem.eql(u8, k, "check-reciprocal") or
                        std.mem.eql(u8, k, "check-reciprocal.stderr")) continue;
                    std.debug.print("fixture {s}/{s}.json has unexpected outputs key '{s}'\n", .{ folder, stem, k });
                    return error.UnexpectedOutputKey;
                }
                // meta is exactly updated_at
                try testing.expectEqual(@as(usize, 1), mo.count());
                try testing.expect(mo.get("updated_at") != null);
            } else {
                // from-capture outputs may additionally carry raw
                for (oo.keys()) |k| {
                    if (std.mem.eql(u8, k, "identify") or
                        std.mem.eql(u8, k, "trailer co-author") or
                        std.mem.eql(u8, k, "trailer assisted-by") or
                        std.mem.eql(u8, k, "raw") or // legacy key — files keep it until their next sweep (the found rename)
                        std.mem.eql(u8, k, "found") or
                        std.mem.eql(u8, k, "explain") or
                        std.mem.eql(u8, k, "identify.stderr") or
                        std.mem.eql(u8, k, "explain.stderr") or
                        std.mem.eql(u8, k, "check-reciprocal") or
                        std.mem.eql(u8, k, "check-reciprocal.stderr")) continue;
                    std.debug.print("fixture {s}/{s}.json has unexpected outputs key '{s}'\n", .{ folder, stem, k });
                    return error.UnexpectedOutputKey;
                }
                // meta: updated_at + the required full invocation of record (harness_version, prompt_invocation, version_invocation — from-capture only gets fully programmatically-invokable captures; the writer fails instead of a partial meta).
                // The legacy stems below predate the rule and lack the fields; each is rewritten by its next re-capture (drop the stem as it lands).
                const legacy = isLegacyRequiredMeta(stem);
                const kind = mo.get("capture_kind");
                if (kind) |kv| {
                    if (kv != .string or
                        (!std.mem.eql(u8, kv.string, "programmatic") and !std.mem.eql(u8, kv.string, "manual")))
                    {
                        std.debug.print("fixture {s}/{s}.json meta has an invalid capture_kind\n", .{ folder, stem });
                        return error.InvalidCaptureKind;
                    }
                }
                const manual = kind != null and kind.? == .string and std.mem.eql(u8, kind.?.string, "manual");
                try testing.expect(mo.get("updated_at") != null);
                if (!legacy) {
                    if (mo.get("harness_version") == null) {
                        std.debug.print("fixture {s}/{s}.json meta is missing required harness_version\n", .{ folder, stem });
                        return error.MissingRequiredMeta;
                    }
                    if (manual) {
                        // manual captures have no launch argv (the harness has no headless launcher).
                        if (mo.get("prompt_invocation") != null) {
                            std.debug.print("fixture {s}/{s}.json manual capture carries a prompt_invocation\n", .{ folder, stem });
                            return error.InvalidManualMeta;
                        }
                    } else {
                        if (mo.get("prompt_invocation") == null) {
                            std.debug.print("fixture {s}/{s}.json meta is missing required prompt_invocation\n", .{ folder, stem });
                            return error.MissingRequiredMeta;
                        }
                        if (mo.get("version_invocation") == null) {
                            std.debug.print("fixture {s}/{s}.json meta is missing required version_invocation\n", .{ folder, stem });
                            return error.MissingRequiredMeta;
                        }
                    }
                }
            }
        }
    }
}

/// from-capture stems that predate the cross-channel rule (a from-capture file exists but no from-identity channel was ever declared).
/// Each is declared by its next queue drain (the staged entries are in fixtures/index.json) — drop the stem as it lands.
fn isLegacyCrossChannel(stem: []const u8) bool {
    const legacy = [_][]const u8{
        "goose-opencodego-deepseekv4flash-darwin",
        "hermes-ollamacloud-glm53flash-darwin",
    };
    for (legacy) |id| {
        if (std.mem.eql(u8, id, stem)) return true;
    }
    return false;
}

test "fixtures: every from-capture stem carries a from-identity channel" {
    // The declared channel is the baseline record for an agent — a capture-only trio means the declaration was never made.
    // The channels join on the shared trio, CANONICALLY: the capture stem's dims resolve through the rule tables
    // (rename transitions keep the old slug in the stem until the file's next re-capture), and the canonical agent's
    // identity file must exist (the identity filename IS the 3-part agent id).
    // The missing declaration is queued (never hand-written — fixture files are regenerated, not edited); the grandfather list holds the gap until the queue drains it.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const capture_stems = try discoverFolderStems(aa, capture_dir);
    for (capture_stems) |stem| {
        if (isLegacyCrossChannel(stem)) continue;
        // the trio prefix of the capture stem — everything before the final (platform) segment
        const last_dash = std.mem.lastIndexOfScalar(u8, stem, '-') orelse return error.InvalidFixtureId;
        const trio = stem[0..last_dash];
        var it = std.mem.tokenizeScalar(u8, trio, '-');
        const h_raw = it.next() orelse return error.InvalidFixtureId;
        const p_raw = it.next() orelse return error.InvalidFixtureId;
        const m_raw = it.next() orelse return error.InvalidFixtureId;
        const h_name = main.canonicalIdFor(aa, main.HarnessRule, &main.rulesForHarnesses, h_raw) orelse h_raw;
        const p_name = main.canonicalIdFor(aa, rules.ProviderRule, &main.rulesForProviders, p_raw) orelse p_raw;
        const m_name = main.canonicalIdFor(aa, rules.ModelRule, &main.rulesForModels, m_raw) orelse m_raw;
        // the agent id's segments are strict slugs of the canonical names
        const h = try rules.slugId(aa, h_name);
        const p = try rules.slugId(aa, p_name);
        const m = try rules.slugId(aa, m_name);
        const agent = try std.fmt.allocPrint(aa, "{s}-{s}-{s}", .{ h, p, m });
        const id_path = try std.fmt.allocPrint(aa, "{s}/{s}.json", .{ identity_dir, agent });
        std.Io.Dir.cwd().access(testing.io, id_path, .{}) catch {
            std.debug.print("from-capture fixture {s}.json has no from-identity channel — queue it via `fixtures queue --agent={s} --from-identity`\n", .{ stem, agent });
            return error.MissingIdentityChannel;
        };
    }
}

test "fixtures: Copilot Fusion capture records the auto selection, not an underlying model" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = (try readChannelParsed(a, capture_dir, "githubcopilot-githubcopilot-copilotfusion-darwin")) orelse return error.MissingCopilotFusionCapture;
    const outputs = root.object.get("outputs") orelse return error.InvalidFixtureShape;
    if (outputs != .object) return error.InvalidFixtureShape;
    const identify = outputs.object.get("identify") orelse return error.InvalidFixtureShape;
    if (identify != .object) return error.InvalidFixtureShape;
    try testing.expectEqualStrings("GitHub Copilot", identify.object.get("harness_label").?.string);
    try testing.expectEqualStrings("copilotfusion", identify.object.get("model_name").?.string);
    try testing.expectEqualStrings("copilotfusion", identify.object.get("model_id").?.string);
    try testing.expectEqualStrings("Copilot Fusion", identify.object.get("model_label").?.string);
    try testing.expect(identify.object.get("model_openness").? == .null);

    // the fold is canonical only: the observation keeps the raw selector the session store recorded.
    const found = outputs.object.get("found") orelse return error.InvalidFixtureShape;
    if (found != .object) return error.InvalidFixtureShape;
    const evidence = found.object.get("evidence") orelse return error.InvalidFixtureShape;
    if (evidence != .array) return error.InvalidFixtureShape;
    var saw_raw_auto = false;
    for (evidence.array.items) |claim| {
        if (claim != .object) continue;
        if (!std.mem.eql(u8, claim.object.get("dim").?.string, "model")) continue;
        try testing.expectEqualStrings("auto", claim.object.get("value").?.string);
        saw_raw_auto = true;
    }
    try testing.expect(saw_raw_auto);

    const meta = root.object.get("meta") orelse return error.InvalidFixtureShape;
    if (meta != .object) return error.InvalidFixtureShape;
    try testing.expectEqualStrings("manual", meta.object.get("capture_kind").?.string);
    try testing.expectEqualStrings("1.4.0", meta.object.get("harness_version").?.string);
}

/// from-capture stems written before the required-meta rule (their meta carries only `updated_at`). Each is rewritten by its next re-capture — drop the stem as it lands.
fn isLegacyRequiredMeta(stem: []const u8) bool {
    const legacy = [_][]const u8{
        "pi-anthropic-claudesonnet4-darwin",
        "pi-groq-llama318b-darwin",
        "pi-groq-llama3370b-darwin",
        "pi-groq-llama4-darwin",
        "pi-moonshotai-kimik3-darwin",
        "pi-opencodego-glm53flash-darwin",
        "pi-xai-grok4-darwin",
        "reasonix-deepseek-deepseekv4flash-darwin",
        "reasonix-minimax-minimaxm3-darwin",
    };
    for (legacy) |id| {
        if (std.mem.eql(u8, id, stem)) return true;
    }
    return false;
}

test "fixtures: identify carries the 29-field contract in emission order, no trailer key" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const stems = try discoverStems(aa);
    for (stems) |stem| {
        const root = (try readChannelParsed(aa, identity_dir, stem)) orelse continue;
        const outputs = root.object.get("outputs") orelse continue;
        if (outputs != .object) continue;
        const identify = outputs.object.get("identify") orelse continue;
        if (identify != .object) continue;
        const cooked = identify.object;
        for (identify_keys, 0..) |key, i| {
            if (!cooked.contains(key)) {
                // Pre-keyset-growth fixtures may lack the newer keys (null-as-absent or pre-rename) — the queued regen sweeps bring older files up to the full set.
                if (isGrowthExemptKey(key)) continue;
                std.debug.print("fixture {s} missing identify key {s} at index {d}\n", .{ stem, key, i });
                return error.MissingCookedKey;
            }
        }
        try testing.expect(!cooked.contains("trailer"));
    }
}

test "fixtures: outputs.raw is the dev-raw schema — exactly the raw output keys" {
    // The from-capture `outputs.raw` block is the dev `raw` output verbatim: platform_id, harness_version (null when not yet knowable), detectable, detected, process_lineage, *-urls, evidence.
    // No env/file objects; secret env evidence is `<redacted>`.
    // Pre- keyset-growth fixtures may carry fewer keys — the check is "no unexpected keys", and the queued regen sweeps bring older files up to the full set.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const fixed_keys = [_][]const u8{
        "platform_id",     "harness_version", "detectable",    "detected",
        "process_lineage", "harness-urls",    "provider-urls", "model-urls",
        "scandal-urls",    "evidence",
    };
    const stems = try discoverFolderStems(aa, capture_dir);
    for (stems) |stem| {
        const root = (try readChannelParsed(aa, capture_dir, stem)) orelse continue;
        const outputs = root.object.get("outputs") orelse continue;
        if (outputs != .object) continue;
        const raw = outputs.object.get("raw") orelse continue;
        if (raw != .object) continue;
        const raw_o = raw.object;
        try testing.expect(!raw_o.contains("env"));
        try testing.expect(!raw_o.contains("detection"));
        try testing.expect(!raw_o.contains("session"));
        try testing.expect(!raw_o.contains("sources"));
        try testing.expect(!raw_o.contains("rule"));
        try testing.expect(!raw_o.contains("harness-env-markers"));
        try testing.expect(!raw_o.contains("harness-proc-names"));
        for (raw_o.keys()) |key| {
            var known = false;
            for (fixed_keys) |fk| {
                if (std.mem.eql(u8, key, fk)) known = true;
            }
            if (!known) {
                std.debug.print("fixture {s} has unexpected outputs.raw top-level key '{s}'\n", .{ stem, key });
                return error.UnexpectedRawKey;
            }
        }
        if (raw_o.get("platform_id")) |pid| try testing.expect(pid == .string and pid.string.len > 0);
        // evidence claims: env-source on non-allowlisted names → `<redacted>`.
        const evidence = raw_o.get("evidence") orelse continue;
        if (evidence != .array) continue;
        for (evidence.array.items) |ev| {
            if (ev != .object) continue;
            const eo = ev.object;
            const source = eo.get("source") orelse continue;
            if (source != .string or !std.mem.eql(u8, source.string, "env")) continue;
            const name = eo.get("name") orelse continue;
            if (name != .string) continue;
            const value = eo.get("value") orelse continue;
            try testing.expect(value == .string);
            if (!main.dev.isEnvValueAllowed(name.string)) {
                try testing.expectEqualStrings("<redacted>", value.string);
            } else {
                try testing.expect(!std.mem.eql(u8, value.string, "<redacted>"));
            }
        }
    }
}

test "fixtures: outputs.raw carries detectable + detected, process_lineage, and https *-urls" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const stems = try discoverFolderStems(aa, capture_dir);
    for (stems) |stem| {
        const root = (try readChannelParsed(aa, capture_dir, stem)) orelse continue;
        const outputs = root.object.get("outputs") orelse continue;
        if (outputs != .object) continue;
        const raw = outputs.object.get("raw") orelse continue;
        if (raw != .object) continue;
        const raw_o = raw.object;
        // process_lineage always present (at least agent-detect), entries are subobjects with pid + name.
        if (raw_o.get("process_lineage")) |pl| {
            try testing.expect(pl == .array);
            try testing.expect(pl.array.items.len >= 1);
            for (pl.array.items) |entry| {
                const obj = entry.object;
                try testing.expect(obj.get("pid") != null);
                try testing.expect(obj.get("name") != null);
                try testing.expect(obj.get("name").? == .string);
                try testing.expect(obj.get("pid").? == .integer);
            }
        }
        // detectable/detected carry the three dims when present.
        if (raw_o.get("detectable")) |det| {
            try testing.expect(det == .array);
            try testing.expect(det.array.items.len == 3);
        }
        if (raw_o.get("detected")) |det| {
            try testing.expect(det == .array);
            try testing.expect(det.array.items.len == 3);
        }
        // *-urls arrays are arrays of https:// URLs (may be empty for closed-source).
        inline for ([_][]const u8{ "harness-urls", "provider-urls", "model-urls" }) |key| {
            if (raw_o.get(key)) |arr| {
                try testing.expect(arr == .array);
                for (arr.array.items) |item| {
                    try testing.expect(item == .string);
                    try testing.expect(std.mem.startsWith(u8, item.string, "https://"));
                }
            }
        }
    }
}

test "fixtures: from-identity outputs.raw is the declared-raw schema — exactly the six rule-derived keys" {
    // The declared raw (ruling, 2026-09-21): a declared fixture ships what the rules assert and nothing else — detectable/detected plus the four source arrays.
    // The instance-only fields (platform_id, harness_version, process_lineage, evidence) must NOT appear: nothing was observed, and the worker's own lineage would be fiction.
    // Pre-declared-raw files lack the key entirely — tolerated (decision #16); the queued regen sweeps add it.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const stems = try discoverFolderStems(aa, identity_dir);
    for (stems) |stem| {
        const root = (try readChannelParsed(aa, identity_dir, stem)) orelse continue;
        const outputs = root.object.get("outputs") orelse continue;
        if (outputs != .object) continue;
        const raw = outputs.object.get("raw") orelse continue; // pre-growth: absent until its next sweep
        if (raw != .object) return error.InvalidDeclaredRaw;
        const ro = raw.object;
        const fixed_keys = [_][]const u8{ "detectable", "detected", "harness-urls", "provider-urls", "model-urls", "scandal-urls" };
        if (ro.count() != fixed_keys.len) {
            std.debug.print("declared raw of {s}.json carries {d} keys, expected exactly {d}\n", .{ stem, ro.count(), fixed_keys.len });
            return error.InvalidDeclaredRaw;
        }
        for (fixed_keys) |k| {
            if (ro.get(k) == null) {
                std.debug.print("declared raw of {s}.json is missing {s}\n", .{ stem, k });
                return error.InvalidDeclaredRaw;
            }
        }
        for ([_][]const u8{ "detectable", "detected" }) |k| {
            const arr = ro.get(k).?;
            if (arr != .array or arr.array.items.len != 3) {
                std.debug.print("declared raw of {s}.json: {s} must list all three dims (a resolved recipe implies them)\n", .{ stem, k });
                return error.InvalidDeclaredRaw;
            }
        }
        for ([_][]const u8{ "harness-urls", "provider-urls", "model-urls", "scandal-urls" }) |k| {
            const arr = ro.get(k).?;
            if (arr != .array) return error.InvalidDeclaredRaw;
            for (arr.array.items) |item| {
                if (item != .string or !std.mem.startsWith(u8, item.string, "https://")) {
                    std.debug.print("declared raw of {s}.json: {s} carries a non-https entry\n", .{ stem, k });
                    return error.InvalidDeclaredRaw;
                }
            }
        }
    }
}

test "fixtures: every fixture's identify has all 8 identity fields populated" {
    // The capture refuses to write a fixture with null provider or null model, so every committed fixture has the harness+provider +model triad populated.
    // The four policy fields — harness_license, model_reciprocity, provider_closed_training, provider_open_training — may legitimately be `null` per the schema.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const required_non_null = [_][]const u8{
        "harness_label",  "harness_name",
        "provider_label", "provider_name",
        "model_label",    "model_name",
        "reciprocal",
    };
    const stems = try discoverStems(aa);
    for (stems) |stem| {
        const root = (try readChannelParsed(aa, identity_dir, stem)) orelse continue;
        const outputs = root.object.get("outputs") orelse continue;
        if (outputs != .object) continue;
        const identify = outputs.object.get("identify") orelse continue;
        if (identify != .object) continue;
        const cooked = identify.object;
        for (required_non_null) |k| {
            if (cooked.get(k) == null) {
                std.debug.print("fixture {s} missing identify key {s}\n", .{ stem, k });
                return error.MissingCookedKey;
            }
            try testing.expect(cooked.get(k).? != .null);
        }
    }
}

test "fixtures: identify *_name fields are non-empty strings" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const id_fields = [_][]const u8{ "harness_name", "provider_name", "model_name" };
    const stems = try discoverStems(aa);
    for (stems) |stem| {
        const root = (try readChannelParsed(aa, identity_dir, stem)) orelse continue;
        const outputs = root.object.get("outputs") orelse continue;
        if (outputs != .object) continue;
        const identify = outputs.object.get("identify") orelse continue;
        if (identify != .object) continue;
        const cooked = identify.object;
        for (id_fields) |field| {
            const v = cooked.get(field) orelse continue;
            try testing.expect(v == .string);
            try testing.expect(v.string.len > 0);
        }
    }
}

test "fixtures: fixture JSON is pretty-printed (outputs/meta envelope, identify expanded)" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const stems = try discoverFolderStems(aa, identity_dir);
    for (stems) |stem| {
        const path = try std.fmt.allocPrint(aa, "{s}/{s}.json", .{ identity_dir, stem });
        const data = std.Io.Dir.cwd().readFileAlloc(testing.io, path, aa, @fromBackingInt(@intCast(1 << 20))) catch continue;

        // 1. the envelope objects; identify field per line.
        try testing.expect(std.mem.indexOf(u8, data, "\"outputs\":") != null);
        try testing.expect(std.mem.indexOf(u8, data, "\"meta\":") != null);
        try testing.expect(std.mem.indexOf(u8, data, "    \"harness_label\"") != null);

        // 2. both trailer variants present.
        try testing.expect(std.mem.indexOf(u8, data, "\"trailer co-author\":") != null);
        try testing.expect(std.mem.indexOf(u8, data, "\"trailer assisted-by\":") != null);

        // 3. no env block, no legacy cooked/raw/trailer top-level keys.
        try testing.expect(std.mem.indexOf(u8, data, "\"env\":") == null);
        try testing.expect(std.mem.indexOf(u8, data, "\"cooked\":") == null);
        try testing.expect(std.mem.indexOf(u8, data, "\"from-identity\":") == null);
        try testing.expect(std.mem.indexOf(u8, data, "\"from-capture\":") == null);
    }
}

test "fixtures: warn on null / NOASSERTION harness_license (dev should fill in from upstream)" {
    // Decision #1 — the license tri-state: `null` (no data) and `NOASSERTION` (attempted, inconclusive) warn; `NONE` (concluded: verified proprietary/closed) is a deliberate, valid value and must NOT warn.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var warnings: usize = 0;
    const stems = try discoverStems(aa);
    for (stems) |stem| {
        const root = (try readChannelParsed(aa, identity_dir, stem)) orelse continue;
        const outputs = root.object.get("outputs") orelse continue;
        if (outputs != .object) continue;
        const identify = outputs.object.get("identify") orelse continue;
        if (identify != .object) continue;
        const cooked = identify.object;
        const hl = cooked.get("harness_license");
        const is_unverified = hl == null or hl.? == .null or
            (hl.? == .string and std.mem.eql(u8, hl.?.string, "NOASSERTION"));
        if (is_unverified) {
            if (warningsTerminal()) {
                std.debug.print("WARNING: fixture {s} has unverified harness_license ({s}) — look up the upstream license and fill it in\n", .{ stem, if (hl == null or hl.? == .null) "null" else hl.?.string });
            }
            warnings += 1;
        }
    }
    if (warnings > 0 and warningsTerminal()) {
        std.debug.print("WARNING: {d} fixture(s) have an unverified harness_license\n", .{warnings});
    }
}

test "fixtures: envelope combo-match — each folder's identify ids equal the filename's dims" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    for ([_][]const u8{ identity_dir, capture_dir }) |folder| {
        const stems = try discoverFolderStems(aa, folder);
        for (stems) |stem| {
            // channel-shape: from-identity stems are the 3-part agent id, from-capture stay the 4-part fixture id
            const parts: [3][]const u8 = if (std.mem.eql(u8, folder, identity_dir))
                (split3(stem)) orelse {
                    std.debug.print("fixture stem {s}/{s} is not a 3-part <h>-<p>-<m> agent id\n", .{ folder, stem });
                    return error.MalformedStem;
                }
            else blk: {
                const p4 = (split4(stem)) orelse {
                    std.debug.print("fixture stem {s}/{s} is not a 4-part <h>-<p>-<m>-<platform> id\n", .{ folder, stem });
                    return error.MalformedStem;
                };
                break :blk .{ p4[0], p4[1], p4[2] };
            };
            const root = (try readChannelParsed(aa, folder, stem)) orelse continue;
            const outputs = root.object.get("outputs") orelse continue;
            if (outputs != .object) continue;
            const identify = outputs.object.get("identify") orelse continue;
            if (identify != .object) continue;
            const cooked = identify.object;
            const h = cooked.get("harness_id") orelse {
                std.debug.print("fixture {s} identify lacks harness_id\n", .{stem});
                return error.MissingId;
            };
            const p = cooked.get("provider_id") orelse {
                std.debug.print("fixture {s} identify lacks provider_id\n", .{stem});
                return error.MissingId;
            };
            const m = cooked.get("model_id") orelse {
                std.debug.print("fixture {s} identify lacks model_id\n", .{stem});
                return error.MissingId;
            };
            if (h != .string or p != .string or m != .string) return error.InvalidId;
            if (!std.mem.eql(u8, h.string, parts[0]) or
                !std.mem.eql(u8, m.string, parts[2]) or
                !std.mem.eql(u8, p.string, parts[1]))
            {
                // The 2026-09-20 ollama individuation rename-transition (.plans/1789895398; DESIGN decision #16 — files are renamed, content refreshes only on regeneration):
                // a stem whose provider segment is `ollamacloud` may still carry the pre-split `provider_id: "ollama"` until its queue drain rewrites it. Warn, do not fail — drop the mapping when no warning remains.
                if (std.mem.eql(u8, parts[1], "ollamacloud") and std.mem.eql(u8, p.string, "ollama")) {
                    if (warningsTerminal()) {
                        std.debug.print("WARNING: fixture {s} still carries the pre-individuation provider_id \"ollama\" — queue it via `fixtures queue --provider=ollamacloud --refresh --from-identity`\n", .{stem});
                    }
                    continue;
                }
                std.debug.print("fixture {s}: identify ids '{s}/{s}/{s}' do not match the filename '{s}/{s}/{s}'\n", .{ stem, h.string, p.string, m.string, parts[0], parts[1], parts[2] });
                return error.IdMismatch;
            }
        }
    }
}

test "fixtures: invocation argv — exactly one <prompt> placeholder; version_invocation is [<binary>, --version]" {
    // An invocation saves the literal `"<prompt>"` placeholder in place of the launch prompt (the daemon interpolates the real prompt at spawn time).
    // version_invocation is always the same binary plus `--version` (minimal invocation: only the args necessary to pin harness + provider + model and run the capture prompt).
    // Invocations live in two places: a from-capture file's meta (the invocation it ran under) and the store's `invocations` table (authored, pre- or post-success).
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const stems = try discoverFolderStems(aa, capture_dir);
    for (stems) |stem| {
        const root = (try readChannelParsed(aa, capture_dir, stem)) orelse continue;
        const meta = root.object.get("meta") orelse continue;
        if (meta != .object) continue;
        const launch = meta.object.get("prompt_invocation") orelse continue;
        try checkInvocation(aa, stem, launch, meta.object.get("version_invocation"));
    }
    // the store's invocations table too
    const store = try readIndexParsed(aa);
    const invocations = store.object.get("invocations") orelse return error.MissingInvocations;
    var it = invocations.object.iterator();
    while (it.next()) |kv| {
        const o = kv.value_ptr.object;
        const launch = o.get("prompt_invocation") orelse return error.InvalidLaunchArgv;
        try checkInvocation(aa, kv.key_ptr.*, launch, o.get("version_invocation"));
    }
}

fn checkInvocation(a: std.mem.Allocator, id: []const u8, launch: std.json.Value, vl: ?std.json.Value) !void {
    _ = a;
    if (launch != .array or launch.array.items.len == 0) return error.InvalidLaunchArgv;
    var placeholders: usize = 0;
    for (launch.array.items) |arg| {
        if (arg == .string and std.mem.eql(u8, arg.string, "<prompt>")) placeholders += 1;
    }
    if (placeholders != 1) {
        std.debug.print("invocation {s} has {d} <prompt> placeholders (want 1)\n", .{ id, placeholders });
        return error.InvalidPromptPlaceholder;
    }
    const v = vl orelse return;
    if (v != .array or v.array.items.len != 2) return error.InvalidVersionInvocation;
    const v0 = v.array.items[0];
    const v1 = v.array.items[1];
    if (v0 != .string or v1 != .string or !std.mem.eql(u8, v1.string, "--version")) return error.InvalidVersionInvocation;
    if (launch.array.items[0] != .string or !std.mem.eql(u8, launch.array.items[0].string, v0.string)) {
        std.debug.print("invocation {s} version_invocation argv[0] != prompt_invocation argv[0]\n", .{id});
        return error.InvalidVersionInvocation;
    }
}

test "fixtures: invocation argv[0] ∈ the harness rule's binary_names (host platform)" {
    // The curated argv must name a real binary for the platform the file targets.
    // Only the files for the platform this test runs on are checked — the other platforms' name lists differ at compile time.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const host = core.platformId();
    const stems = try discoverFolderStems(aa, capture_dir);
    for (stems) |stem| {
        const parts = (split4(stem)) orelse continue;
        if (!std.mem.eql(u8, parts[3], host)) continue;
        const root = (try readChannelParsed(aa, capture_dir, stem)) orelse continue;
        const meta = root.object.get("meta") orelse continue;
        if (meta != .object) continue;
        const rule = main.harnessRuleForFixtureId(aa, stem) orelse continue;
        for ([_][]const u8{ "prompt_invocation", "version_invocation" }) |field| {
            const arr_v = meta.object.get(field) orelse continue;
            if (arr_v != .array or arr_v.array.items.len == 0) continue;
            const argv0 = arr_v.array.items[0];
            if (argv0 != .string) return error.InvalidLaunchArgv;
            var found = false;
            for (rule.binary_names) |name| {
                if (std.mem.eql(u8, name, argv0.string)) found = true;
            }
            if (!found) {
                std.debug.print("fixture {s} {s} argv[0] {s} is not in the harness rule's binary_names\n", .{ stem, field, argv0.string });
                return error.UnknownLaunchBinary;
            }
        }
    }
}

test "fixtures: manual-capture harnesses carry capture_kind manual and no prompt_invocation" {
    // A harness rule with `capture = .manual` has no headless launcher: every from-capture file for it is a hand-run observation, marked `capture_kind: "manual"`, and never carries a prompt_invocation.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const stems = try discoverFolderStems(aa, capture_dir);
    for (stems) |stem| {
        const root = (try readChannelParsed(aa, capture_dir, stem)) orelse continue;
        const meta = root.object.get("meta") orelse continue;
        const rule = main.harnessRuleForFixtureId(aa, stem) orelse continue;
        const kind = meta.object.get("capture_kind");
        const manual = kind != null and kind.? == .string and std.mem.eql(u8, kind.?.string, "manual");
        if (rule.capture == .manual) {
            if (!manual) {
                std.debug.print("fixture {s} belongs to a manual-capture harness but is not marked manual\n", .{stem});
                return error.ManualHarnessCaptureNotMarked;
            }
            try testing.expect(meta.object.get("prompt_invocation") == null);
        }
        if (manual) {
            try testing.expect(meta.object.get("prompt_invocation") == null);
            try testing.expect(meta.object.get("harness_version") != null);
        }
    }
}

test "index.json: store_version is 5 and the tables are exactly queue + backlog + invocations + blocklist" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try readIndexParsed(arena.allocator());
    for (root.object.keys()) |key| {
        if (std.mem.eql(u8, key, "store_version") or
            std.mem.eql(u8, key, "queue") or
            std.mem.eql(u8, key, "backlog") or
            std.mem.eql(u8, key, "invocations") or
            std.mem.eql(u8, key, "blocklist")) continue;
        std.debug.print("index.json has unexpected top-level key '{s}' — the fixture state lives in the fixture files now\n", .{key});
        return error.UnexpectedStoreKey;
    }
    const sv = root.object.get("store_version").?;
    try testing.expectEqual(@as(i64, 5), sv.integer);
}

test "index.json: blocklist maps usernames → { providers: strict-slug string arrays }" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try readIndexParsed(arena.allocator());
    const bl = root.object.get("blocklist") orelse return;
    if (bl != .object) return error.InvalidBlocklist;
    var it = bl.object.iterator();
    while (it.next()) |kv| {
        if (kv.key_ptr.*.len == 0) return error.InvalidBlocklistKey;
        if (kv.value_ptr.* != .object) return error.InvalidBlocklistEntry;
        const providers = kv.value_ptr.object.get("providers") orelse continue; // {} entry = nothing blocked
        if (providers != .array) return error.InvalidBlocklistProviders;
        for (providers.array.items) |item| {
            if (item != .string or item.string.len == 0) return error.InvalidBlocklistProvider;
            // strict provider slugs — alphanumeric only, the fixture-dim form
            for (item.string) |c| {
                if (!std.ascii.isAlphanumeric(c)) return error.InvalidBlocklistProvider;
            }
        }
    }
}

test "index.json: backlog sets are unique sorted slug/id string arrays" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try readIndexParsed(arena.allocator());
    const backlog = root.object.get("backlog") orelse return;
    if (backlog != .object) return error.InvalidBacklog;
    const sets = [_][]const u8{ "unknown_harnesses", "unknown_providers", "unknown_models", "unknown_invocations" };
    for (sets) |set| {
        const arr = backlog.object.get(set) orelse continue;
        if (arr != .array) return error.InvalidBacklogSet;
        var prev: ?[]const u8 = null;
        for (arr.array.items) |item| {
            if (item != .string or item.string.len == 0) return error.InvalidBacklogItem;
            for (item.string) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidBacklogItem;
            }
            if (prev) |p| {
                try testing.expect(std.mem.lessThan(u8, p, item.string)); // sorted, unique
            }
            prev = item.string;
        }
    }
}

test "index.json: unknown_invocations ids are from-capture files with no invocation of record anywhere" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const root = try readIndexParsed(aa);
    const backlog = root.object.get("backlog") orelse return;
    if (backlog != .object) return;
    const arr = backlog.object.get("unknown_invocations") orelse return;
    if (arr != .array) return;
    const invocations = root.object.get("invocations") orelse return error.MissingInvocations;
    if (invocations != .object) return error.MissingInvocations;
    for (arr.array.items) |item| {
        if (item != .string) return error.InvalidBacklogItem;
        const root_v = (try readChannelParsed(aa, capture_dir, item.string)) orelse {
            std.debug.print("unknown_invocations id {s} has no from-capture file\n", .{item.string});
            return error.UnknownInvocationWithoutFile;
        };
        const meta = root_v.object.get("meta") orelse return error.InvalidFixtureShape;
        if (meta != .object) return error.InvalidFixtureShape;
        try testing.expect(meta.object.get("prompt_invocation") == null);
        try testing.expect(invocations.object.get(item.string) == null);
    }
}

test "index.json: backlog.known_but_failed is a flat id → message string map" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try readIndexParsed(arena.allocator());
    const backlog = root.object.get("backlog") orelse return;
    if (backlog != .object) return error.InvalidBacklog;
    const kb = backlog.object.get("known_but_failed") orelse return;
    if (kb != .object) return error.InvalidKnownButFailed;
    var it = kb.object.iterator();
    while (it.next()) |kv| {
        // keys are channel-shaped ids — the 4-part capture fixture id or the 3-part identity agent id
        _ = (splitDims(kv.key_ptr.*)) orelse return error.InvalidKnownButFailedKey;
        if (kv.value_ptr.* != .string or kv.value_ptr.string.len == 0) return error.InvalidKnownButFailedMessage;
        // messages are home-path redacted
        if (std.mem.indexOf(u8, kv.value_ptr.string, "/Users/") != null or
            std.mem.indexOf(u8, kv.value_ptr.string, "/home/") != null)
        {
            std.debug.print("known_but_failed[{s}] leaks a home path\n", .{kv.key_ptr.*});
            return error.UnredactedFailureMessage;
        }
    }
}

test "index.json: queue entries match their field invariants" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try readIndexParsed(arena.allocator());
    // mode ∈ {from-identity, from-capture}; the criteria set is booleans (true|absent) + an age threshold in minutes ≥ 0; `free` is an optional boolean.
    const queue = root.object.get("queue") orelse return;
    if (queue != .array) return error.InvalidQueue;
    for (queue.array.items) |item| {
        if (item != .object) return error.InvalidQueueEntry;
        const o = item.object;
        const mode = o.get("mode") orelse return error.InvalidQueueEntry;
        if (mode != .string or
            (!std.mem.eql(u8, mode.string, "from-identity") and !std.mem.eql(u8, mode.string, "from-capture")))
        {
            return error.InvalidQueueMode;
        }
        for ([_][]const u8{ "stale_by_output", "stale_by_minutes", "stale_by_harness_version", "stale_by_invocation", "stale", "free" }) |flag| {
            const v = o.get(flag) orelse continue;
            if (v != .bool) return error.InvalidQueueFlag;
        }
        if (o.get("stale_by_minutes")) |mins| {
            if (mins != .integer or mins.integer < 0) return error.InvalidQueueFlag;
        }
    }
}

test "coverage: every harness/provider/model rule appears in ≥1 fixture stem" {
    // The known universe is the union of the two folders' filename stems, so coverage scans the folders (not the store).
    // Per-platform coverage is derived at expansion time from the feasible-unfixtured universe (the reference grids) and the daemon's identity drain —
    // the folder scan only has to show each rule at least once.
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const stems = try discoverStems(aa);
    try testing.expect(stems.len >= 1);

    var harnesses_seen = std.StringHashMap(void).init(aa);
    var providers_seen = std.StringHashMap(void).init(aa);
    var models_seen = std.StringHashMap(void).init(aa);

    for (stems) |stem| {
        const split = (splitDims(stem)) orelse {
            std.debug.print("fixture stem {s} is neither a 3-part <h>-<p>-<m> agent id nor a 4-part <h>-<p>-<m>-<platform> id\n", .{stem});
            return error.MalformedStem;
        };
        const parts = split.dims;
        var h_ok = false;
        for (main.rulesForHarnesses) |rr| {
            if (ruleMatchesDim(rr, parts[0])) h_ok = true;
        }
        var p_ok = false;
        for (main.rulesForProviders) |rr| {
            if (ruleMatchesDim(rr, parts[1])) p_ok = true;
        }
        var m_ok = false;
        for (main.rulesForModels) |rr| {
            if (ruleMatchesDim(rr, parts[2])) m_ok = true;
        }
        if (!h_ok or !p_ok or !m_ok) {
            // unresolvable dims are backlog items (unknown_* sets), not a failure — but the store scan must have recorded them.
            const bl = try readIndexParsed(aa);
            const backlog = bl.object.get("backlog") orelse return error.MissingBacklog;
            const set: []const u8 = if (!h_ok) "unknown_harnesses" else if (!p_ok) "unknown_providers" else "unknown_models";
            const dim: []const u8 = if (!h_ok) parts[0] else if (!p_ok) parts[1] else parts[2];
            const arr = backlog.object.get(set) orelse {
                std.debug.print("fixture stem {s} references an unknown {s} dim '{s}' and backlog.{s} is empty\n", .{ stem, set, dim, set });
                return error.UnknownFixtureDim;
            };
            var recorded = false;
            for (arr.array.items) |item| {
                if (item == .string and std.mem.eql(u8, item.string, dim)) recorded = true;
            }
            if (!recorded) {
                std.debug.print("fixture stem {s} references an unknown {s} dim '{s}' not recorded in backlog.{s}\n", .{ stem, set, dim, set });
                return error.UnknownFixtureDim;
            }
            std.debug.print("NOTE: fixture stem {s} references an unknown {s} dim '{s}' — recorded in backlog.{s} (add a rule to resolve)\n", .{ stem, set, dim, set });
            continue;
        }
        if (split.platform) |plat| {
            var plat_ok = false;
            for ([_][]const u8{ "darwin", "linux", "windows" }) |want| {
                if (std.mem.eql(u8, want, plat)) plat_ok = true;
            }
            if (!plat_ok) {
                std.debug.print("fixture stem {s} has an unknown platform {s}\n", .{ stem, plat });
                return error.UnknownPlatform;
            }
        }
        try harnesses_seen.put(parts[0], {});
        try providers_seen.put(parts[1], {});
        try models_seen.put(parts[2], {});
    }

    for (main.rulesForHarnesses) |rr| {
        // rule-only harnesses (2026-09-07): autoclaw — the maintainer uninstalled the app after its rule landed; its fixture sweep is contributor scope (the staged entry was dropped).
        const rule_only_harnesses = [_][]const u8{"autoclaw"};
        var h_exempt = false;
        for (rule_only_harnesses) |name| {
            if (std.mem.eql(u8, rr.name, name)) h_exempt = true;
        }
        if (h_exempt) continue;
        var h_found = false;
        var it1 = harnesses_seen.iterator();
        while (it1.next()) |kv| {
            if (ruleMatchesDim(rr, kv.key_ptr.*)) h_found = true;
        }
        if (!h_found) {
            std.debug.print("harness rule {s} has no fixture stems\n", .{rr.name});
            return error.HarnessWithoutStems;
        }
    }
    // Rule-only entries — detection-coverage rules no fixture combo uses yet (a provider alias/mirror, or a model registered for detection without a curated launch).
    // The guard still fires for any NEW rule that lands without stems; these are the pre-existing exemptions.
    // chutes: the pi-chutes invocations live in the store's invocations table (their captures are pending), so no fixture stem covers it yet.
    // hermes-facing provider surfaces (2026-09-06): alibaba-coding-plan, openai-codex, google-vertex, amazon-bedrock, azure-foundry, novita-ai, deepinfra, nebius, nvidia, upstage, xiaomi, stepfun, arcee, vercel, nous — ruled for detection coverage;
    // the maintainer uninstalled hermes, so their fixture sweeps are contributor scope.
    // autoclaw: the app is uninstalled (contributor scope, same as the harness exemption above).
    // phala: the zcode-phala-glm53 from-identity entry is staged — resolves when the user-run daemon drains it.
    // ollama: resolved 2026-09-21 — the local runtime's first stems landed (zcode-ollama-{granite332b,nemotron3nano,qwen3}-linux, .plans/1789895398's local sweep).
    // (The 2026-09-07 folds — moonshotai, kimi-coding, opencode — carry stems from the renamed fixtures, so they need no exemptions.)
    const rule_only_providers = [_][]const u8{
        "cline",               "chutes",        "google",
        "alibaba-coding-plan", "openai-codex",  "google-vertex",
        "amazon-bedrock",      "azure-foundry", "novita-ai",
        "deepinfra",           "nebius",        "nvidia",
        "upstage",             "xiaomi",        "stepfun",
        "arcee",               "vercel",        "nous",
        "autoclaw",            "phala",
    };
    const rule_only_models = [_][]const u8{
        "claude-haiku-4",         "claude-opus-4",              "devstral-2",
        "gemini-3.1-pro",         "glm-4.6",                    "glm-5",
        "glm-5.1",                "glm-5.3",                    "gpt-5.5",
        "grok-3-mini",            "grok-4.6",                   "hy3",
        "hy4-preview",            "kimi-k2.6",                  "mimo-v2.5",
        "mimo-v2.5-pro",          "mistral-nemo-instruct-2407", "nemotron-3-nano-omni",
        "qwen3-235b-a22b",        "qwen3-32b",                  "qwen3.5",
        "qwen3.5-397b-a17b",      "qwen3.6-27b",                "qwen3.8-27b",
        "gpt-oss-20b",            "laguna-s-2.1",               "laguna-xs-2.1",
        "glm-5-turbo",            "big-pickle",
        // the 2026-09-20 free-axis refresh (.plans/1789895398) — new rules land rule-only until the free sweeps fixture them.
                        "north-mini-code",
        "ling-3.0-flash-vl",      "dots-3-note-preview",        "nex-n2.5-mini",
        "nex-n2.5-pro",           "inkling",                    "inkling-small",
        "nemotron-3.5-lightning",
        // the 2026-10-29 opencode-zen free-period sweep — the new free-period exception rules (flint-40b; mimo-v2.6-flash) land rule-only until the free sweeps fixture them (the free-grid combos are derivable; the sweep is user-run via the daemon).
        "flint-40b",                  "mimo-v2.6-flash",
        // the 2026-11-17 catalogue refresh — the newly released hosted/open-weight models land rule-only until the free sweeps fixture them.
        "qwen4-max",              "hy4",                        "hy4-flash",
        "ling-3.2-flash",         "nex-n2.6",                   "gemma-4-26b-a4b",
        "particle-1",
        // the 2026-11-21 OpenCode Go / Console catalogue refresh — the newly observed models land rule-only until their sweeps fixture them; the paid tiers (Kimi K3.1 Pro, Gemini 4 Argon, …) are deliberately not from-captured yet.
        "kimi-k3.1-pro",          "gemini-4-argon",             "gemini-4-neon",
        "gemini-4-carbon",        "gemini-4-hydrogen",          "claude-haiku-5-5",
        "claude-sonnet-5-5",      "claude-opus-5-5",            "claude-fable-5-2",
        "gpt-6-luna",             "gpt-6-sol",                  "gpt-6-astra",
        "gpt-6.1-sol",            "gpt-6.2-sol",                "gpt-6.2-astra",
        "grok-4.7",               "grok-build-0.1",             "qwen3.5-plus",
        "qwen3.6-plus",           "muse-spark-1.3",             "muse-ember-1.0",
        "muse-wonder-1.0",        "step-5-preview",             "longcat-2.0",
        "tidepool-alpha",
        // the 2026-11-23 source sweep — the newly observed models (open weights on HF, or served on OpenRouter) land rule-only until their sweeps fixture them.
        "glm-5.4",                "inkling-2-mini",             "daisyrose-27b",
        "ripple-65b-preview",     "motif-3",                    "midm-k-3.0-pro",
        "pixtral-large-2502",     "gemini-omni-1.2-flash",      "ernie-light-dt-1.0",
        "lingsante-3.1-flash",    "lingsante-3.1-air-vl",       "lingsante-pulse-1.0",
        // the 2026-12-03 sweep — the new open-weight records and the OpenCode catalogue changes land rule-only until their sweeps fixture them.
        "amazon-ergo",            "cactus-mirage",              "sperid-idol",
        "xiaomi-lens-0",          "velvet-voice",               "earlybird",
        "paradee",                "hy-mt3",                     "omnievie",
        "wemm-video",             "wepocketmodel",              "dr-tulu2",
        "singvl-s1-27b",          "skill-venus-embedding",      "zwz2-27b-qwen3-8",
        "ming-image-0-2-design",  "ming-image-0-2-design-layer", "unlimited-svg",
        "qwen-audio-3-1-jev",     "ocr-decision",               "iris-content-guard",
        "iris-cyber-probe",       "mistral-multimodal-embed-1b", "step-5",
        "seaglass-alpha",         "jev-1.14",
        // the 2026-12-04 MiniMax M4 announcement — hosted-only for now; weights are promised, so the rule is rule-only.
        "minimax-m4",             "qwen4-35b-a3b",             "minicpm5-15b-a2.5b",
        "medgemma-2-e4b-it",      "medgemma-2-26b-a4b-it",      "subq-savant-1.4",
        "tinsel-alpha",          "cohere-transcribe-2.0",      "cohere-transcribe-2.0-nano",
        "search-asr",            "lingdt-decision-fast-1.0",
    };
    for (main.rulesForProviders) |rr| {
        var exempt = false;
        for (rule_only_providers) |name| {
            if (std.mem.eql(u8, rr.name, name)) exempt = true;
        }
        if (exempt) continue;
        var found = false;
        var it2 = providers_seen.iterator();
        while (it2.next()) |kv| {
            if (ruleMatchesDim(rr, kv.key_ptr.*)) found = true;
        }
        if (!found) {
            std.debug.print("provider rule {s} appears in no fixture stems\n", .{rr.name});
            return error.ProviderWithoutStems;
        }
    }
    for (main.rulesForModels) |rr| {
        var exempt = false;
        for (rule_only_models) |name| {
            if (std.mem.eql(u8, rr.name, name)) exempt = true;
        }
        if (exempt) continue;
        var found = false;
        var it2 = models_seen.iterator();
        while (it2.next()) |kv| {
            if (ruleMatchesDim(rr, kv.key_ptr.*)) found = true;
        }
        if (!found) {
            std.debug.print("model rule {s} appears in no fixture stems\n", .{rr.name});
            return error.ModelWithoutStems;
        }
    }
}

/// Free-listed models whose served id carries no tier marker: the provider grants the free
/// period on the plain model id (OpenCode Console's `big-pickle`), so the free map is the
/// authoritative signal and the argv heuristic does not apply.
fn freeSignalExempt(provider: []const u8, model: []const u8) bool {
    const exempt = [_][]const u8{"opencode|bigpickle"};
    var buf: [128]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{s}|{s}", .{ provider, model }) catch return false;
    for (exempt) |e| {
        if (std.mem.eql(u8, e, key)) return true;
    }
    return false;
}

test "the index file's provider_map_to_free_models: free entries resolve to known rules, and curated capture files carry a free-signal in their launch model spec" {
    // The free map is the free-axis source of truth (the free-grid CSV's successor): one row per provider with ≥1 free model, values the free model slugs.
    // Every fixtured (provider, model) row that is free-listed must carry a free signal (`:free`, `-free`, `free/`) in its meta.prompt_invocation model spec — files whose launch implies the model via harness config are exempt.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = std.Io.Dir.cwd().readFileAlloc(testing.io, "fixtures/index-data.json", a, @fromBackingInt(@intCast(1 << 26))) catch {
        std.debug.print("fixtures/index-data.json is missing — it is the index's source of truth\n", .{});
        return error.MissingIndexData;
    };
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, data, .{});
    if (root != .object) return error.InvalidIndexData;
    const free_v = root.object.get("provider_map_to_free_models") orelse return error.InvalidIndexData;
    if (free_v != .object) return error.InvalidIndexData;

    var it = free_v.object.iterator();
    while (it.next()) |kv| {
        const provider = kv.key_ptr.*;
        if (kv.value_ptr.* != .array) return error.InvalidIndexData;
        var p_ok = false;
        for (main.rulesForProviders) |rr| {
            if (slugifyMatches(rr.name, provider)) p_ok = true;
        }
        if (!p_ok) {
            std.debug.print("free map provider {s} resolves to no rule\n", .{provider});
            return error.UnknownFreeProvider;
        }
        if (kv.value_ptr.*.array.items.len == 0) {
            std.debug.print("free map row {s} has no free model — sparse map violation\n", .{provider});
            return error.NonSparseFreeRow;
        }
        for (kv.value_ptr.*.array.items) |mv| {
            if (mv != .string) return error.InvalidIndexData;
            var m_ok = false;
            for (main.rulesForModels) |rr| {
                if (slugifyMatches(rr.name, mv.string)) m_ok = true;
            }
            if (!m_ok) {
                std.debug.print("free map model {s} resolves to no model rule\n", .{mv.string});
                return error.UnknownFreeModel;
            }
            // free-signal cross-check against the from-capture files' argv
            const stems = try discoverFolderStems(a, capture_dir);
            for (stems) |stem| {
                const parts = (split4(stem)) orelse continue;
                if (!std.mem.eql(u8, parts[1], provider) or !std.mem.eql(u8, parts[2], mv.string)) continue;
                // the local ollama runtime has no paid tier — every combo is free by construction, and the `:` in its tags (`qwen3:1.7b`) is a size tag, never a tier marker; the free-signal probe does not apply.
                if (std.mem.eql(u8, provider, "ollama")) continue;
                const root_v = (try readChannelParsed(a, capture_dir, stem)) orelse continue;
                const meta = root_v.object.get("meta") orelse continue;
                if (meta != .object) continue;
                const launch = meta.object.get("prompt_invocation") orelse continue;
                if (launch != .array) continue;
                var has_model_spec = false;
                var has_free_signal = false;
                for (launch.array.items) |arg| {
                    if (arg != .string) continue;
                    if (std.mem.startsWith(u8, arg.string, "--model") or
                        std.mem.indexOfScalar(u8, arg.string, '/') != null or
                        std.mem.indexOfScalar(u8, arg.string, ':') != null)
                    {
                        has_model_spec = true;
                    }
                    if (std.mem.indexOf(u8, arg.string, ":free") != null or
                        std.mem.indexOf(u8, arg.string, "-free") != null or
                        std.mem.indexOf(u8, arg.string, "free/") != null)
                    {
                        has_free_signal = true;
                    }
                }
                if (has_model_spec and !has_free_signal and !freeSignalExempt(provider, mv.string)) {
                    std.debug.print("fixture {s} is free-listed but its meta.prompt_invocation carries no free signal\n", .{stem});
                    return error.MissingFreeSignal;
                }
            }
        }
    }
}

test "redactPaths: project before home, backslash + slash + EOL boundaries, home backslash-aware" {
    const a = testing.allocator;

    // the reported bug: a Windows project-local db path redacts to <project>, not the raw drive path (project passed first, so the home prefix inside it is consumed whole).
    const win = try core.redactPaths(a, "C:\\Users\\balup\\Projects\\vibes\\agent-detect\\.crush/crush.db", "C:\\Users\\balup\\Projects\\vibes\\agent-detect", "C:\\Users\\balup");
    try testing.expectEqualStrings("<project>/.crush/crush.db", win);
    a.free(win);

    // home-only reference, Windows spelling: the full path normalizes to forward slashes after the `<home>` token.
    const home_win = try core.redactPaths(a, "C:\\Users\\balup\\.omp\\agent\\config.yml", "", "C:\\Users\\balup");
    try testing.expectEqualStrings("<home>/.omp/agent/config.yml", home_win);
    a.free(home_win);

    // POSIX project + a sibling prefix must NOT match (proj != proj2): the home pass still fires, but the project token never appears.
    const posix = try core.redactPaths(a, "/Users/balup/proj/.kilo/db", "/Users/balup/proj2", "/Users/balup");
    try testing.expectEqualStrings("<home>/proj/.kilo/db", posix);
    a.free(posix);

    // project at end-of-string redacts too.
    const eol = try core.redactPaths(a, "/Users/balup/proj", "/Users/balup/proj", "/Users/balup");
    try testing.expectEqualStrings("<project>", eol);
    a.free(eol);

    // no references at all: untouched.
    const none = try core.redactPaths(a, "plain text", "/Users/balup/proj", "/Users/balup");
    try testing.expect(std.mem.eql(u8, none, "plain text"));
    a.free(none);
}

test "fixtures: every harness rule's binary_names is non-empty, lowercase, and Windows-complete" {
    // binary_names is the single hand-maintained name list (probe, launch, ancestry, daemon guard).
    // Contract: non-empty;
    // only lowercase letters/digits/./-;
    // and on Windows every bare stem (no `.` extension) has its `<stem>.exe` twin so the .exe-first process ancestry and .cmd-shim launching both find their name.
    const builtin = @import("builtin");
    for (main.rulesForHarnesses) |rule| {
        try testing.expect(rule.binary_names.len >= 1);
        for (rule.binary_names) |name| {
            for (name) |c| {
                if (std.ascii.isAlphabetic(c)) try testing.expect(std.ascii.isLower(c));
            }
            if (builtin.os.tag == .windows and std.mem.indexOfScalar(u8, name, '.') == null) {
                const exe = try std.fmt.allocPrint(testing.allocator, "{s}.exe", .{name});
                defer testing.allocator.free(exe);
                var found = false;
                for (rule.binary_names) |other| {
                    if (std.mem.eql(u8, other, exe)) found = true;
                }
                if (!found) {
                    std.debug.print("harness rule {s}: bare stem {s} has no {s} twin\n", .{ rule.name, name, exe });
                    return error.MissingExeTwin;
                }
            }
        }
    }
}

test "models: floating catalog aliases (-latest) fold as variations, never their own rule" {
    // CONTRIBUTING "model rule identity & family folding": a vendor alias that tracks whatever the upstream currently ships
    // (`-latest` and friends) is a spelling of the stamped rule it resolves to at that moment. A `-latest` rule strands its
    // combos on a dead version and churns ids at every upstream repoint — fold it as a variation instead, and move the
    // variation when the alias repoints (the queue's --repair re-keys the affected combos).
    for (main.rulesForModels) |rr| {
        if (std.mem.endsWith(u8, rr.name, "-latest")) {
            std.debug.print("model rule {s} carries a floating -latest id — fold it as a variation on the stamped rule\n", .{rr.name});
            return error.FloatingAliasRule;
        }
    }
}
