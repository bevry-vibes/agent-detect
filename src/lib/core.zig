// Unless explicitly acquired and licensed from Licensor under another
// license, the contents of this file are subject to the Reciprocal Public
// License ("RPL") Version 1.5, or subsequent versions as allowed by the RPL,
// and You may not copy or use this file in either source code or executable
// form, except in compliance with the terms and conditions of the RPL.
//
// All software distributed under the RPL is provided strictly on an "AS IS" basis, WITHOUT WARRANTY OF ANY KIND. See LICENSE.md (RPL-1.5).

// agent-detect core — the detection ladder and policy. In the least-invasive order, detection reads:
//   1. environment variables        (harness)
//   2. <harness data>/settings      (live provider + model)
//   3. own session via pid ancestry (session snapshot; parallel-safe)
//   4. session messages.json        (generation truth: last modelInfo)
// Never prints or persists secrets (auth tokens are never read into output). Depends on lib/rules.zig (data + pure lookups); never imports dev/dev.zig — only dev imports core.
//
// Written against zig 0.16 std (std.Io interface; main takes std.process.Init).

const std = @import("std");
const builtin = @import("builtin");
const rules = @import("rules.zig");

const HarnessRule = rules.HarnessRule;
const ProviderRule = rules.ProviderRule;
const ModelRule = rules.ModelRule;
const rulesForHarnesses = rules.rulesForHarnesses;
const rulesForProviders = rules.rulesForProviders;
const rulesForModels = rules.rulesForModels;
const titleCase = rules.titleCase;
const modelForName = rules.modelForName;
const modelRuleForName = rules.modelRuleForName;
const providerForName = rules.providerForName;
const providerMetaForName = rules.providerMetaForName;
const providerForBaseUrl = rules.providerForBaseUrl;
const slugId = rules.slugId;
const canonicalIdFor = rules.canonicalIdFor;
const harnessRuleForName = rules.harnessRuleForName;
const envValueAllowed = rules.envValueAllowed;

// Exit status registry — canonical numbers, one per distinct kind of outcome.
// `1` is NOT a fallback for everything; it is reserved for genuinely unexpected/unclassified failures (uncaught zig errors, bugs).
// The full table + per-code examples live in DESIGN.md "exit status registry".
pub const EXIT_OK: u8 = 0;
pub const EXIT_UNRECOGNISED_ERROR: u8 = 1;
pub const EXIT_UNRECOGNISED_ARG: u8 = 2;
pub const EXIT_CONFLICTING_ARG: u8 = 3;
pub const EXIT_MISSING_ARG: u8 = 4;
pub const EXIT_ENV_INCOMPATIBLE: u8 = 5;
pub const EXIT_ENV_INCOMPLETE: u8 = 6;
pub const EXIT_MISSING_SPECIFIED_AGENT: u8 = 7;
pub const EXIT_UNABLE_TO_DETECT: u8 = 8;
pub const EXIT_AGENT_DATA_INCOMPLETE: u8 = 9;
pub const EXIT_REQUIREMENT_FAILED: u8 = 10;
pub const EXIT_OUT_OF_MEMORY: u8 = 11;
pub const EXIT_INDEX_STORE: u8 = 12;
pub const EXIT_IO: u8 = 13;
/// the entity view resolved, but a filter excluded it — the match report went to stdout (unless --no-json) and the explanation to stderr.
pub const EXIT_FOUND_FILTERED: u8 = 14;

// Error-message strings = the exit-status registry names, verbatim.
// STDERR carries the full registry-name message; STDOUT carries the concise verdict (determination / data).
// No repo clause, no prose — the repo-update rules live in README.md per use case.
pub const MSG_UNRECOGNISED_ARG = "unrecognised argument: '";
pub const MSG_CONFLICTING_ARG = "conflicting argument\n";
pub const MSG_MISSING_ARG_COMBO = "missing required arguments: --harness= --provider= --model=\n";
pub const MSG_MISSING_ARG_TRAILER_SUBTYPE = "missing required arguments: trailer subtype (co-author | assisted-by)\n";
pub const MSG_MISSING_ARG = "missing required arguments\n";
pub const MSG_ENV_INCOMPATIBLE = "incompatible environment refusing run\n";
pub const MSG_ENV_INCOMPLETE = "incomplete environment preventing run\n";
pub const MSG_AGENT_DATA_INCOMPLETE = "agent (harness, provider, model) data incomplete to make a determination\n";
pub const MSG_REQUIREMENT_FAILED = "agent (harness, provider, model) data complete and requirement failed\n";
/// the exit-8 message's fixed prefix; the per-dim `(harness = …, provider = …, model = …)` block follows (see `writeUnableToDetect` / `unableToDetectLine`).
pub const MSG_UNABLE_TO_DETECT_PREFIX = "unable to detect unspecified agent ";
pub const MSG_OUT_OF_MEMORY = "out of memory\n";
pub const MSG_INDEX_STORE = "index store error\n";
pub const MSG_IO = "filesystem I/O error\n";

/// exit-7 stderr message for recipe mode, reporting which of the three dims resolved to a known rule (as its strict alphanumeric slug id) and which did not (`null`) — so the user sees at a glance which dim is the unknown one: `missing specified agent (harness = "kilo", provider = null, model = "deepseekv4pro")`
pub fn writeMissingSpecifiedAgent(io: std.Io, h: ?[]const u8, p: ?[]const u8, m: ?[]const u8) void {
    writeErr(io, "missing specified agent (");
    writeAgentDims(io, h, p, m);
    writeErr(io, ")\n");
}

/// exit-8 stderr message for live detection, reporting which of the three dims resolved (as its strict alphanumeric id) and which did not (`null`): `unable to detect unspecified agent (harness = "kilo", provider = null, model = null)`
pub fn writeUnableToDetect(io: std.Io, h: ?[]const u8, p: ?[]const u8, m: ?[]const u8) void {
    writeErr(io, MSG_UNABLE_TO_DETECT_PREFIX);
    writeErr(io, "(");
    writeAgentDims(io, h, p, m);
    writeErr(io, ")\n");
}

/// the shared `harness = "<id>", provider = "<id>", model = "<id>"` dims block for the resolved-dims error messages.
fn writeAgentDims(io: std.Io, h: ?[]const u8, p: ?[]const u8, m: ?[]const u8) void {
    writeErr(io, "harness = ");
    writeErrIdOrNull(io, h);
    writeErr(io, ", provider = ");
    writeErrIdOrNull(io, p);
    writeErr(io, ", model = ");
    writeErrIdOrNull(io, m);
}

/// write `"<id>"` when present, bare `null` when absent.
fn writeErrIdOrNull(io: std.Io, id: ?[]const u8) void {
    if (id) |s| {
        writeErr(io, "\"");
        writeErr(io, s);
        writeErr(io, "\"");
    } else {
        writeErr(io, "null");
    }
}

// macOS process walking (libproc + sysctl).
// zig 0.17 removed @cImport, so the two libc declarations used below are externs.
// `<libproc.h>` functions are declared as externs for the same reason.
// Available on native macOS builds (which link libSystem by default).
// Cross-builds still fall through to the empty-ancestry path because the cross-built executable cannot call libc.
extern "c" fn getpid() c_int;
extern "c" fn sysctl(name: [*]c_int, namelen: c_uint, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*anyopaque, newlen: usize) c_int;
extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, buffersize: c_uint) c_int;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: c_ulong, buffer: [*]u8, buffersize: c_int) c_int;

pub const Detection = struct {
    // canonical — grouped by entity, in emission order harness group
    harness_label: ?[]const u8 = null, // human-readable display label, e.g. "Kimi Code" (note some have no title-cased form, such as omp, as such retain omp for omp)
    harness_short_title: ?[]const u8 = null, // optional short brand form, e.g. "Kimi" for "Kimi Code"; null when no established short form
    harness_name: ?[]const u8 = null, // canonical name (whatever casing the service uses to refer to it), e.g. "kimi-code"
    harness_id: ?[]const u8 = null, // strictly lowercase-alphanumeric form of `harness_name` (no separators), e.g. "kimi-code" -> "kimicode" — the only id we constrain; `harness_name` carries whatever the service uses
    harness_version: ?[]const u8 = null, // optional release version, e.g. "1.2.3"
    harness_license: ?[]const u8 = null, // SPDX id — INFORMATION ONLY (the licence does not gate the determination: Grok Build is Apache-2.0 and still uploaded whole repositories)
    harness_open_training: ?[]const u8 = null, // what the published terms permit for the data use on the open axis (the rule's static value; no detector writes it)
    harness_closed_training: ?[]const u8 = null, // same, closed axis — the gating value
    harness_open_setting: ?[]const u8 = null, // instance state: what the local artifact configures for the data use on the open axis ("enabled" | "disabled" | "NOASSERTION" | null) — harness only (providers have no readable setting; the --query-remote future flag)
    harness_closed_setting: ?[]const u8 = null, // same, closed axis — the ladder input
    harness_reciprocity_scandal: bool = false, // true when the rule flags a reciprocity scandal (null-as-absent in output)
    harness_reciprocity: ?bool = null, // computed per-entity deduction: true (passes) | false (fails) | null (undeterminable)
    // provider group
    provider_label: ?[]const u8 = null, // e.g. "Cline Pass"
    provider_name: ?[]const u8 = null, // canonical name (whatever casing the service uses to refer to it), e.g. "cline-pass"
    provider_id: ?[]const u8 = null, // strictly lowercase-alphanumeric form of `provider_name` (no separators), e.g. "cline-pass" -> "clinepass" — the only id we constrain; `provider_name` carries whatever the service uses
    provider_closed_training: ?[]const u8 = null, // "enforced" | "opt-in" | "opt-out" | "never" | "NOASSERTION" | null
    provider_open_training: ?[]const u8 = null, // same enum — informational
    provider_reciprocity_scandal: bool = false, // true when the rule flags a reciprocity scandal
    provider_reciprocity: ?bool = null, // computed per-entity deduction
    // model group
    model_label: ?[]const u8 = null, // e.g. "Kimi K3"
    model_short_title: ?[]const u8 = null, // optional short brand form, e.g. "M3" for "MiniMax M3"; null when no established short form
    model_name: ?[]const u8 = null, // canonical bare slug (whatever casing the service uses canonically), e.g. "kimi-k3"
    model_id: ?[]const u8 = null, // strictly lowercase-alphanumeric form of `model_name` (no separators), e.g. "kimi-k3" -> "kimik3"
    model_openness: ?[]const u8 = null, // the openness tier of the weights: "open-source" | "open-weight" | "closed" | null (the former model_reciprocity field; the freed name is the computed deduction below)
    model_open_training: ?[]const u8 = null, // what YOUR DATA trains on the open axis as a consequence of the model selection (model-intrinsic arrangements only)
    model_closed_training: ?[]const u8 = null, // same, closed axis — the gating value; never guess an axis (the deduction guidance)
    model_license: ?[]const u8 = null, // SPDX license id of the model weights — informational
    model_reciprocity: ?bool = null, // computed per-entity deduction
    // agent (composed from harness + provider + model)
    agent_id: ?[]const u8 = null, // "<harness_id>-<provider_id>-<model_id>" — the user-visible identity of the agent
    // policy / output
    reciprocal: ?bool = null, // computed: all three per-entity deductions true (conservative false on any undeterminable)
    trailer: ?[]const u8 = null,
    // raw — typed observations; buildRaw converts these to a shapeless JSON object whose top-level keys identify the source of evidence
    raw: RawObservation = .{},
    // the dims this run's detection ladder (or recipe) *could* resolve; a stale per-capture record of what landed in the raw block's `detectable` key.
    // `detected` is derived post-hoc from which canonical dims actually populated the canonical fields.
    detectable: []const []const u8 = &.{},
    // the matched harness rule, stashed by detect()/resolveRecipe() so post-hoc layers (reasons, explain) can cite rule-carried sources the raw URL arrays do not carry (harness training_sources — raw.harness_urls holds the licence sources instead). Never emitted.
    matched_rule: ?HarnessRule = null,
};

/// one env-var observation.
/// `name` is always emitted (env-var names are non-secret).
/// `value` is the env-var's content if `present` and the name is on the `env_value_allowlist`, otherwise the empty string (secrets hygiene — `value=""` + `present=false` means the var was declared by the rule but unset in the environment;
/// `value=""` + `present=true` means the var was present but is on the not-allowed list and got redacted).
/// Every env-marker declared by the matched harness rule gets one entry here, regardless of whether the var was in the runtime environment — a maintainer reading the fixture can see what the rule actually checked.
pub const EnvVarObservation = struct {
    name: []const u8,
    value: []const u8,
    present: bool,
};

/// one process-tree observation: pid + executable basename.
/// Subobjects (not `[pid, name]` tuples) so the convention is explicit in the JSON shape — a reader doesn't need to remember which index is which.
pub const Ancestor = struct {
    pid: u32,
    name: []const u8,
};

/// process-tree observations: the chain of processes at detection time, ordered most-immediate first (index 0 = the running `agent-detect`, index 1 = its parent, etc.).
/// Full argv is deliberately NOT captured — see DESIGN.md for the leak vectors (tokens, paths, positional-secret parsing).
/// Inlined as a direct `[]const Ancestor` field of `RawObservation`.
///
/// one field read from a file: a dotted-path pointer (e.g. "providers.cline-pass.settings.model") + the value observed.
pub const FieldObservation = struct {
    dotted_path: []const u8,
    value: []const u8,
};

/// one file read: the file path + the fields that informed canonical.
/// Used for both provider config files (providers.json, config.toml, config.yaml, config.json) and Cline session files (session.json, messages.json).
/// The path is the raw block's top-level key in the JSON output.
pub const FileObservation = struct {
    path: []const u8,
    fields: []const FieldObservation = &.{},
};

/// One evidence claim: "dim X was resolved from source Y, which is present in raw, and whose value was Z".
/// Decision #11 — every detected dim in an observed fixture must carry a claim so code can mechanically verify the attribution chain (source present + value matches the canonical dim).
/// `source` is one of "env" | "config" | "session" | "lineage":
///   - "env":     `name` is the env-var name (must appear in raw.env)
/// - "config"/"session": `name` is the file path (a top-level raw key after redaction) and `field` the dotted path within it
/// - "lineage": `name` is a process basename (must appear in raw.process_lineage)
/// `value` is the value the detector read (or, for lineage harness claims, the matched proc name). Semantic deducibility is human review; this struct only pins the attribution chain.
pub const EvidenceClaim = struct {
    dim: []const u8, // "harness" | "provider" | "model"
    source: []const u8, // "env" | "config" | "session" | "lineage"
    name: []const u8, // env var / file path / proc name
    field: ?[]const u8 = null, // dotted path for config/session claims
    value: ?[]const u8 = null, // the value read (null = no value seen)
};

/// All unprocessed observations in a typed shape that maps cleanly to the shapeless JSON output emitted by `buildRaw`. Top-level groups:
/// - `env_vars` — env-var observations (one per matched marker)
/// - `process_lineage` — process tree (most-immediate first)
/// - `config_files` — provider config file reads (one per file)
/// - `session_files` — Cline session file reads (one per file)
/// - `harness_urls` / `provider_urls` / `model_urls` — reference URLs that informed the corresponding canonical deductions
pub const RawObservation = struct {
    env_vars: []const EnvVarObservation = &.{},
    process_lineage: []const Ancestor = &.{},
    config_files: []const FileObservation = &.{},
    session_files: []const FileObservation = &.{},
    harness_urls: []const []const u8 = &.{},
    provider_urls: []const []const u8 = &.{},
    model_urls: []const []const u8 = &.{},
    /// the scandal citations of the matched harness and provider rules — surfaced under raw `scandal-urls` (the "like licences" convention).
    scandal_urls: []const []const u8 = &.{},
    /// decision #11 evidence claims — per detected dim, what source was read and with what value. Empty for `from-identity` (declared, not observed) fixtures.
    evidence: []const EvidenceClaim = &.{},
};

/// append one evidence claim to `d.raw.evidence`. The old slice is leaked (arena-backed) — fine for the short-lived Detection.
fn addEvidenceClaim(a: std.mem.Allocator, d: *Detection, claim: EvidenceClaim) !void {
    const new_len = d.raw.evidence.len + 1;
    const new_slice = try a.alloc(EvidenceClaim, new_len);
    @memcpy(new_slice[0..d.raw.evidence.len], d.raw.evidence);
    new_slice[d.raw.evidence.len] = claim;
    d.raw.evidence = new_slice;
}

/// apply a model slug to the detection.
/// `slug` is the bare model id (e.g. "kimi-k3"); it becomes `d.model_name` unchanged.
/// `raw_input` is the original string from the config file (e.g. "cline-pass/kimi-k3" or "minimax/kimi-k3"); this function does not use it — the caller records it in the corresponding config-file FileObservation under `d.raw.config_files` for the audit trail.
/// The provider prefix on the config value stays out of the canonical model identity.
pub fn applyModel(a: std.mem.Allocator, d: *Detection, name: []const u8, raw_input: []const u8) !void {
    const lower = try std.ascii.allocLowerString(a, name);
    // everything before the LAST `/` is catalog namespace (provider or org), not model data —
    // shed all of it, not just the first segment, so `provider/org/Model` and `Model` resolve alike.
    var canonical_name = rules.modelIdAfterNamespace(lower);
    defer a.free(lower);
    // Kilo Gateway's auto selectors are recorded as provider `kilo` + model `kilo-auto/<mode>`; preserve selector identity by resolving the dash form through the model rules (a new selector needs only its rule, not another branch here).
    if (std.mem.startsWith(u8, lower, "kilo-auto/")) {
        const alias = try a.dupe(u8, lower);
        defer a.free(alias);
        for (alias) |*c| {
            if (c.* == '/') c.* = '-';
        }
        if (canonicalIdFor(a, ModelRule, &rulesForModels, alias)) |canonical| {
            canonical_name = canonical;
        } else {
            canonical_name = lower;
        }
    }
    // the ollama local/cloud boundary (DESIGN.md decision #15, executed 2026-09-20): a `:cloud`-tagged model serves through ollama.com even under a local-looking provider key (ZCode's custom provider `name: "ollama"` on localhost:11434 was the observed fold flaw) — the suffix is the cloud signal, so the provider re-resolves to the cloud rule.
    // This runs before the variation fold because the fold sheds the suffix (`glm-5.3-flash:cloud` → `glm-5.3-flash`); every caller runs setProvider before applyModel, so the provider dim is already present.
    if (d.provider_id) |pid| {
        if (std.mem.eql(u8, pid, "ollama") and std.mem.endsWith(u8, canonical_name, ":cloud")) {
            try setProvider(a, d, "ollama-cloud");
        }
    }
    // fold provider-served id spellings (e.g. chutes' TEE-stamped "Qwen3.8-27B-TEE") through the rule's variation aliases before the exact-name lookup —
    // never-guess: an id no variation names keeps the raw passthrough + family/titleCase fallback below.
    const folded_name = canonicalIdFor(a, ModelRule, &rulesForModels, canonical_name);
    const lookup_name = folded_name orelse canonical_name;
    d.model_name = folded_name orelse if (std.mem.startsWith(u8, canonical_name, "kilo-auto-")) canonical_name else name;
    const mi = try modelForName(a, lookup_name);
    // display name is emitted verbatim from the rules table — the rules are the source of truth and maintainers edit them directly when adding new harnesses/models.
    d.model_label = try a.dupe(u8, mi.label);
    // short_title is optional — null when the rule didn't declare one. Consumers should fall back to `model_label` (or `model_name`) when this is null.
    if (mi.short_title) |st| d.model_short_title = try a.dupe(u8, st);
    d.model_id = try slugId(a, lookup_name);
    d.model_openness = mi.openness;
    d.model_license = mi.license;
    d.model_open_training = mi.open_training;
    d.model_closed_training = mi.closed_training;
    if (mi.sources.len > 0) d.raw.model_urls = mi.sources;
    _ = raw_input; // caller is responsible for recording it in a config_file observation
    // recompute the agent id now that model_id is set — this depends on harness_id and provider_id being set first, which the calling detector is responsible for.
    try setAgentId(a, d);
}

pub fn writeOut(io: std.Io, bytes: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io, bytes) catch {};
}

pub fn writeErr(io: std.Io, bytes: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

/// apply provider rule metadata (training policies + their cross-reference sources) to `d`.
/// No-op if the provider id is not in the table; this is the single place the four detectors should call to populate `provider_*` and the matching `raw.provider_urls` array.
/// Also sets `provider_id` (the strict-slug form of the canonical name) so detectors that use the three-line `provider_name + label + meta` pattern still keep the slug id in lockstep with the name.
fn applyProviderMeta(a: std.mem.Allocator, d: *Detection, id: []const u8) !void {
    // Provider spelling folding, symmetric with applyModel's model fold: an alternate key that resolves to a known provider rule via its alias set (e.g. omp's `minimax-code`, reasonix's `deepseek-flash` config entries) reports the canonical provider the user is engaged with — never the harness's internal routing name.
    // Unknown ids keep today's raw passthrough (never-guess).
    const canonical = canonicalIdFor(a, ProviderRule, &rulesForProviders, id) orelse id;
    if (providerMetaForName(canonical)) |meta| {
        d.provider_name = meta.name;
        d.provider_label = meta.label;
        d.provider_id = try slugId(a, meta.name);
        d.provider_closed_training = meta.closed_training;
        d.provider_open_training = meta.open_training;
        d.provider_reciprocity_scandal = meta.reciprocity_scandal;
        d.raw.provider_urls = meta.sources;
        d.raw.scandal_urls = appendScandalUrls(a, d.raw.scandal_urls, meta.reciprocity_scandal_sources) catch d.raw.scandal_urls;
    } else {
        d.provider_id = try slugId(a, canonical);
    }
}

/// append a rule's scandal citations to the detection's raw.scandal_urls (arena-backed; the old slice is leaked on growth — fine for the short-lived Detection).
fn appendScandalUrls(a: std.mem.Allocator, existing: []const []const u8, add: []const []const u8) ![]const []const u8 {
    if (add.len == 0) return existing;
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(a, existing);
    try list.appendSlice(a, add);
    return list.toOwnedSlice(a);
}

/// set d.provider_label, d.provider_name, and d.provider_id together from a single id. This is the helper detectors should call instead of the old "label + applyProviderMeta" pair — it keeps the slug id in lockstep with the name so consumers can always trust the canonical trio.
fn setProvider(a: std.mem.Allocator, d: *Detection, id: []const u8) !void {
    const display = providerForName(id) orelse try titleCase(a, id);
    d.provider_name = try a.dupe(u8, id);
    d.provider_label = display;
    d.provider_id = try slugId(a, id);
    try applyProviderMeta(a, d, id);
}

/// compose the agent_id from the three sub-ids. Writes `null` if any of the three is null (the agent is not fully identified yet, and a partial id is more misleading than null).
fn setAgentId(a: std.mem.Allocator, d: *Detection) !void {
    const h = d.harness_id orelse return;
    const p = d.provider_id orelse return;
    const m = d.model_id orelse return;
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(a, h);
    try list.append(a, '-');
    try list.appendSlice(a, p);
    try list.append(a, '-');
    try list.appendSlice(a, m);
    d.agent_id = try list.toOwnedSlice(a);
}

pub fn jstr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

pub fn jint(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        else => null,
    };
}

/// extract the string value of `key` appearing at/after byte offset `from` (scan-after-position parse; used on the last modelInfo block only)
fn extractAfter(raw: []const u8, from: usize, key: []const u8) ?[]const u8 {
    const k = std.mem.findPos(u8, raw, from, key) orelse return null;
    const colon = std.mem.findScalarPos(u8, raw, k + key.len, ':') orelse return null;
    const q1 = std.mem.findScalarPos(u8, raw, colon, '"') orelse return null;
    const q2 = std.mem.findScalarPos(u8, raw, q1 + 1, '"') orelse return null;
    return raw[q1 + 1 .. q2];
}

// ============================================================================ ladder step 3: process ancestry (own session identification)

// toolhelp32 (removed from zig 0.16 std.os.windows; declared here)
const TH32CS_SNAPPROCESS: u32 = 2;
const PROCESSENTRY32W = extern struct {
    dwSize: u32 = 0,
    cntUsage: u32 = 0,
    th32ProcessID: u32 = 0,
    th32DefaultHeapID: usize = 0,
    th32ModuleID: u32 = 0,
    cntThreads: u32 = 0,
    th32ParentProcessID: u32 = 0,
    pcPriClassBase: i32 = 0,
    dwFlags: u32 = 0,
    szExeFile: [260]u16 = @splat(0),
};
extern "kernel32" fn CreateToolhelp32Snapshot(dwFlags: u32, th32ProcessID: u32) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn Process32FirstW(hSnapshot: std.os.windows.HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) c_int;
extern "kernel32" fn Process32NextW(hSnapshot: std.os.windows.HANDLE, lppe: *PROCESSENTRY32W) callconv(.winapi) c_int;
// Windows process id — dev's capture timeout watchdog reads the spawned worker's pid (GetProcessId fills in for Windows' missing libc getpid on the child handle).
pub extern "kernel32" fn GetProcessId(hProcess: std.os.windows.HANDLE) callconv(.winapi) u32;
// Windows console code page — the default OEM page (cp437/850/1252) mangles UTF-8 output (em dash, middle dot);
// the binary sets both directions to CP_UTF8 at startup so terminals render it as-is.
pub extern "kernel32" fn SetConsoleOutputCP(wCodePage: u32) callconv(.winapi) c_int;
pub extern "kernel32" fn SetConsoleCP(wCodePage: u32) callconv(.winapi) c_int;

pub const Ancestry = struct { pids: []const u32 = &.{}, names: []const []const u8 = &.{} };

/// Our own process id.
/// Windows has no libc `getpid`; macOS goes through the `unistd.h` cImport above (native builds only — a cross-built binary never prints its pid from a foreign libc).
pub fn selfPid() u32 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    if (builtin.os.tag == .linux) return @intCast(std.os.linux.getpid());
    if (builtin.os.tag == .macos) return @intCast(getpid());
    return 0;
}

pub fn ancestorInfo(a: std.mem.Allocator, io: std.Io) Ancestry {
    if (builtin.os.tag == .windows) return ancestorsWindows(a) catch .{};
    if (builtin.os.tag == .linux) return ancestorsLinux(a, io) catch .{};
    if (builtin.os.tag == .macos) return ancestorsMacos(a) catch .{};
    return .{};
}

/// utf16 exe name -> lowercase ascii (lossy for non-ascii, which is fine for matching)
fn exeName16(a: std.mem.Allocator, buf: *const [260]u16) ![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    for (buf) |c| {
        if (c == 0) break;
        try list.append(a, if (c < 128) std.ascii.toLower(@as(u8, @intCast(c))) else '?');
    }
    return list.toOwnedSlice(a);
}

const ProcPair = struct { pid: u32, ppid: u32, name: []const u8 };

fn ancestorsWindows(a: std.mem.Allocator) !Ancestry {
    if (builtin.os.tag != .windows) return .{};
    const w = std.os.windows;
    const snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    const invalid: w.HANDLE = @ptrFromInt(std.math.maxInt(usize));
    if (snap == invalid) return error.SnapshotFailed;
    defer w.CloseHandle(snap);
    var procs: std.ArrayList(ProcPair) = .empty;
    var entry: PROCESSENTRY32W = .{};
    entry.dwSize = @sizeOf(PROCESSENTRY32W);
    if (Process32FirstW(snap, &entry) != 0) {
        while (true) {
            try procs.append(a, .{
                .pid = entry.th32ProcessID,
                .ppid = entry.th32ParentProcessID,
                .name = try exeName16(a, &entry.szExeFile),
            });
            if (Process32NextW(snap, &entry) == 0) break;
            if (procs.items.len >= 65536) break;
        }
    }
    var pids: std.ArrayList(u32) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var pid: u32 = w.GetCurrentProcessId();
    // Parent links in a single process snapshot are not acyclic: a parent PID can be reused between the
    // snapshot and now, closing a cycle. Bound the walk and stop on repeats so ancestry can never spin.
    var hops: usize = 0;
    while (pid != 0 and hops < 128) : (hops += 1) {
        var repeated = false;
        for (pids.items) |seen| {
            if (seen == pid) {
                repeated = true;
                break;
            }
        }
        if (repeated) break;
        try pids.append(a, pid);
        var name: []const u8 = "";
        var next: u32 = 0;
        for (procs.items) |p| {
            if (p.pid == pid) {
                next = p.ppid;
                name = p.name;
                break;
            }
        }
        try names.append(a, name);
        pid = next;
    }
    return .{ .pids = try pids.toOwnedSlice(a), .names = try names.toOwnedSlice(a) };
}

fn ancestorsLinux(a: std.mem.Allocator, io: std.Io) !Ancestry {
    if (builtin.os.tag != .linux) return .{};
    const cwd_dir = std.Io.Dir.cwd();
    var pids: std.ArrayList(u32) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var pid: u32 = @intCast(std.os.linux.getpid());
    var hops: usize = 0;
    while (pid > 1 and hops < 128) : (hops += 1) {
        var repeated = false;
        for (pids.items) |seen| {
            if (seen == pid) {
                repeated = true;
                break;
            }
        }
        if (repeated) break;
        try pids.append(a, pid);
        // `/proc` pseudo-files report st_size = 0, so a size-hinted read (`Dir.readFileAlloc` — a bare reader) hits immediate EOF and returns nothing on Linux.
        // Use readProcFile (explicitly buffered reader) instead.
        const comm_path = try std.fmt.allocPrint(a, "/proc/{d}/comm", .{pid});
        const comm = readProcFile(a, io, cwd_dir, comm_path) catch "";
        try names.append(a, try std.ascii.allocLowerString(a, std.mem.trim(u8, comm, " \r\n")));
        const stat_path = try std.fmt.allocPrint(a, "/proc/{d}/stat", .{pid});
        const data = readProcFile(a, io, cwd_dir, stat_path) catch break;
        const close = std.mem.findScalarLast(u8, data, ')') orelse break;
        var tok = std.mem.tokenizeScalar(u8, data[close + 2 ..], ' ');
        _ = tok.next(); // state
        const ppid = tok.next() orelse break;
        pid = std.fmt.parseInt(u32, ppid, 10) catch break;
    }
    return .{ .pids = try pids.toOwnedSlice(a), .names = try names.toOwnedSlice(a) };
}

/// Read a `/proc` pseudo-file fully.
/// These files report `st_size = 0`, so `Dir.readFileAlloc` (a bare reader trusting the size hint) sees immediate EOF and returns empty on Linux —
/// open the file and read through an explicitly-buffered reader instead.
fn readProcFile(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ![]const u8 {
    var file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const out = try a.alloc(u8, buffer.len);
    const n = reader.interface.readSliceShort(out) catch return error.FilesystemIoError;
    return out[0..n];
}

/// Walk process ancestors on macOS.
/// For each pid, reads the executable basename via `proc_pidpath`, and uses `proc_pidinfo` with `PROC_PIDT_SHORTBSDINFO` (a small fixed-layout struct that begins with `pid_t pbsi_pid, pbsi_ppid`) to fetch the immediate parent pid.
/// Stops when the parent is init (pid 1), any syscall fails, or the chain exceeds 32 hops.
/// Cross-builds still fall through because they cannot call libc at all.
const PROC_PIDT_SHORTBSDINFO: c_int = 2;

fn ancestorsMacos(a: std.mem.Allocator) !Ancestry {
    if (builtin.os.tag != .macos) return .{};
    var pids: std.ArrayList(u32) = .empty;
    var names: std.ArrayList([]const u8) = .empty;

    var pid: i32 = getpid();
    var safety: u8 = 0;
    while (pid > 1 and safety < 32) : (safety += 1) {
        var info: [4096]u8 = undefined;
        const filled_raw = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, @intCast(info.len));
        if (filled_raw < 32) break;

        // `pbsi_pid` / `pbsi_ppid` are read at hard-coded offsets rather than through the full struct —
        // `PROC_PIDT_SHORTBSDINFO` on macOS 26.x arm64 returns the larger `proc_taskallinfo` (~232 bytes) instead of the legacy 24-byte `proc_bsdshortinfo`.
        // The leading 12 bytes are filled with header fields (signature / opaque token), after which `pid_t` fields appear in the documented order: pid, ppid, pgid, status.
        const own_pid: u32 = std.mem.readInt(u32, info[12..16], .little);
        const ppid: u32 = std.mem.readInt(u32, info[16..20], .little);

        var path_buf: [4096]u8 = undefined;
        const path_len_raw = proc_pidpath(pid, &path_buf, @intCast(path_buf.len));
        var basename: []const u8 = "";
        if (path_len_raw > 0) {
            const path_len: usize = @intCast(path_len_raw);
            const full = path_buf[0..path_len];
            basename = std.fs.path.basename(full);
        }

        // Node.js-launched harnesses (kimi-code, etc.) have executable = `node` but their argv carries the harness marker (argv[1] = `kimi-code` when launched with `exec -a "kimi-code" node …`).
        // Probe `KERN_PROCARGS` to detect the harness and override the ancestor name.
        if (std.mem.eql(u8, basename, "node")) {
            if (try kimiArgvOverride(a, pid)) basename = "kimi-code";
        }

        // sanity: the kernel should echo back our pid at the expected offset. if it doesn't, the layout shifted; bail out instead of walking bogus ppids.
        if (own_pid != @as(u32, @intCast(pid))) break;
        if (ppid == own_pid or ppid == 0) break;
        try pids.append(a, own_pid);
        try names.append(a, try std.ascii.allocLowerString(a, basename));

        if (ppid <= 1) break;
        pid = @intCast(ppid);
    }
    return .{ .pids = try pids.toOwnedSlice(a), .names = try names.toOwnedSlice(a) };
}

/// If the given pid's argv (read via `KERN_PROCARGS`) contains the literal `kimi-code` substring, return true so the caller can override the ancestor name.
/// Returns false on any sysctl failure, empty input, or no match.
fn kimiArgvOverride(a: std.mem.Allocator, pid: i32) !bool {
    // CTL_KERN = 1, KERN_PROCARGS = 38 on darwin
    var mib: [3]c_int = .{ 1, 38, pid };
    var size: usize = 0;
    if (sysctl(&mib, mib.len, null, &size, null, 0) != 0) return false;
    if (size == 0) return false;
    var buf = try a.alloc(u8, size);
    defer a.free(buf);
    var read_size: usize = size;
    if (sysctl(&mib, mib.len, buf.ptr, &read_size, null, 0) != 0) return false;
    return std.mem.indexOf(u8, buf[0..read_size], "kimi-code") != null;
}

/// `extern "c"` decl for `proc_pidpath` (libproc), declared at file scope above — see the `<libproc.h>` note at the top of the macOS section for why it is an extern rather than a `@cImport`.

// ============================================================================ cline session discovery

const Session = struct {
    id: []const u8 = "",
    pid: ?i64 = null,
    status: []const u8 = "",
    cwd: []const u8 = "",
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    messages_path: ?[]const u8 = null,
    started_at: []const u8 = "",
};

fn loadSessions(a: std.mem.Allocator, io: std.Io, sessions_root: []const u8) []Session {
    var list: std.ArrayList(Session) = .empty;
    const cwd_dir = std.Io.Dir.cwd();
    var dir = cwd_dir.openDir(io, sessions_root, .{ .iterate = true }) catch return list.toOwnedSlice(a) catch &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .directory) continue;
        const path = std.fmt.allocPrint(a, "{s}/{s}/{s}.json", .{ sessions_root, ent.name, ent.name }) catch continue;
        const data = cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch continue;
        if (parsed.value != .object) continue;
        const o = parsed.value.object;
        list.append(a, .{
            .id = a.dupe(u8, ent.name) catch continue,
            .pid = jint(o, "pid"),
            .status = jstr(o, "status") orelse "",
            .cwd = jstr(o, "cwd") orelse "",
            .provider = jstr(o, "provider"),
            .model = jstr(o, "model"),
            .messages_path = jstr(o, "messages_path"),
            .started_at = jstr(o, "started_at") orelse "",
        }) catch continue;
    }
    return list.toOwnedSlice(a) catch &.{};
}

fn normCwd(a: std.mem.Allocator, cwd: []const u8) ![]u8 {
    const lowered = try std.ascii.allocLowerString(a, cwd);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, lowered, '/', '\\');
    return lowered;
}

const FoundSession = struct { s: ?Session, how: []const u8 };

fn findOwnSession(a: std.mem.Allocator, io: std.Io, sessions: []Session, ancestors: []const u32) !FoundSession {
    // nearest ancestor pid wins (parallel-session safe)
    for (ancestors) |ap| {
        for (sessions) |s| {
            const sp = s.pid orelse continue;
            if (sp == ap and std.ascii.eqlIgnoreCase(s.status, "running"))
                return .{ .s = s, .how = "ancestry" };
        }
    }
    // fallback: newest running session in our working directory
    const cwd = std.process.currentPathAlloc(io, a) catch return .{ .s = null, .how = "none" };
    const ncwd = normCwd(a, cwd) catch return .{ .s = null, .how = "none" };
    var best: ?Session = null;
    for (sessions) |s| {
        if (!std.ascii.eqlIgnoreCase(s.status, "running")) continue;
        const scwd = normCwd(a, s.cwd) catch continue;
        if (!std.mem.eql(u8, scwd, ncwd)) continue;
        if (best == null or std.mem.order(u8, s.started_at, best.?.started_at) == .gt) best = s;
    }
    if (best) |b| return .{ .s = b, .how = "fallback-cwd" };
    return .{ .s = null, .how = "none" };
}

// ============================================================================ ladder step 4: generation truth (last assistant modelInfo in messages.json)

const LastMsg = struct { id: ?[]const u8, provider: ?[]const u8 };

fn lastModelInfo(a: std.mem.Allocator, io: std.Io, messages_path: []const u8) LastMsg {
    const none = LastMsg{ .id = null, .provider = null };
    const data = std.Io.Dir.cwd().readFileAlloc(io, messages_path, a, @fromBackingInt(@intCast(512 << 20))) catch return none;
    const p = std.mem.findLast(u8, data, "\"modelInfo\"") orelse return none;
    return .{
        .id = extractAfter(data, p, "\"id\""),
        .provider = extractAfter(data, p, "\"provider\""),
    };
}

// ============================================================================ per-harness extraction (ladder steps 2-4)

fn detectCline(a: std.mem.Allocator, io: std.Io, anc: Ancestry, home: []const u8, d: *Detection) !void {
    if (home.len == 0) return;
    const cwd_dir = std.Io.Dir.cwd();
    // step 2: live selection (never emit auth fields)
    const prov_path = try std.fmt.allocPrint(a, "{s}/.cline/data/settings/providers.json", .{home});
    var config_fields = std.ArrayList(FieldObservation).empty;
    defer config_fields.deinit(a);
    if (cwd_dir.readFileAlloc(io, prov_path, a, @fromBackingInt(@intCast(1 << 20))) catch null) |pdata| {
        if (std.json.parseFromSlice(std.json.Value, a, pdata, .{}) catch null) |parsed| {
            if (parsed.value == .object) {
                const root = parsed.value.object;
                if (jstr(root, "lastUsedProvider")) |prov| {
                    d.provider_name = prov;
                    d.provider_label = providerForName(prov) orelse try titleCase(a, prov);
                    try applyProviderMeta(a, d, prov);
                    try config_fields.append(a, .{ .dotted_path = "lastUsedProvider", .value = prov });
                    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = prov_path, .field = "lastUsedProvider", .value = prov });
                    if (root.get("providers")) |pv| {
                        if (pv == .object) {
                            if (pv.object.get(prov)) |ev| {
                                if (ev == .object) {
                                    const eo = ev.object;
                                    if (jstr(eo, "updatedAt")) |uat| {
                                        const dotted = try std.fmt.allocPrint(a, "providers.{s}.updatedAt", .{prov});
                                        try config_fields.append(a, .{ .dotted_path = dotted, .value = uat });
                                    }
                                    if (eo.get("settings")) |sv| {
                                        if (sv == .object) {
                                            if (jstr(sv.object, "model")) |mid| {
                                                // `mid` is "provider/model" in Cline's providers.json.
                                                // canonical model_name is the bare slug; raw_input preserves the original "provider/model" string.
                                                const slash = std.mem.findScalar(u8, mid, '/');
                                                const slug = if (slash) |i| mid[i + 1 ..] else mid;
                                                try applyModel(a, d, slug, mid);
                                                const dotted = try std.fmt.allocPrint(a, "providers.{s}.settings.model", .{prov});
                                                try config_fields.append(a, .{ .dotted_path = dotted, .value = mid });
                                                try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = prov_path, .field = dotted, .value = mid });
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // assemble config_files FileObservation from accumulated fields
    if (config_fields.items.len > 0) {
        const fields_slice = try config_fields.toOwnedSlice(a);
        const obs_slice = try a.alloc(FileObservation, 1);
        obs_slice[0] = .{ .path = prov_path, .fields = fields_slice };
        d.raw.config_files = obs_slice;
    }

    // step 3: own session (ancestry, then cwd fallback)
    const sessions_root = try std.fmt.allocPrint(a, "{s}/.cline/data/sessions", .{home});
    const found = try findOwnSession(a, io, loadSessions(a, io, sessions_root), anc.pids);
    if (found.s) |s| {
        // build session_file FileObservation for the session.json — emit every field the Session struct carries so the fixture is informative enough to revise architecture decisions from.
        var sess_fields = std.ArrayList(FieldObservation).empty;
        defer sess_fields.deinit(a);
        try sess_fields.append(a, .{ .dotted_path = "id", .value = s.id });
        try sess_fields.append(a, .{ .dotted_path = "status", .value = s.status });
        try sess_fields.append(a, .{ .dotted_path = "started_at", .value = s.started_at });
        try sess_fields.append(a, .{ .dotted_path = "cwd", .value = s.cwd });
        if (s.pid) |p| try sess_fields.append(a, .{ .dotted_path = "pid", .value = try std.fmt.allocPrint(a, "{d}", .{p}) });
        if (s.provider) |p| {
            try sess_fields.append(a, .{ .dotted_path = "provider", .value = p });
        }
        if (s.model) |m| {
            try sess_fields.append(a, .{ .dotted_path = "model", .value = m });
        }
        if (s.messages_path) |mp| {
            try sess_fields.append(a, .{ .dotted_path = "messages_path", .value = mp });
        }
        const sess_fields_slice = try sess_fields.toOwnedSlice(a);
        const sess_path = try std.fmt.allocPrint(a, "{s}/{s}/{s}.json", .{ sessions_root, s.id, s.id });
        const sess_obs = try a.alloc(FileObservation, 1);
        sess_obs[0] = .{ .path = sess_path, .fields = sess_fields_slice };

        // build session_file FileObservation for the messages.json (if present)
        var session_files_list = std.ArrayList(FileObservation).empty;
        try session_files_list.append(a, sess_obs[0]);
        if (s.messages_path) |mp| {
            const lm = lastModelInfo(a, io, mp);
            var msg_fields = std.ArrayList(FieldObservation).empty;
            defer msg_fields.deinit(a);
            if (lm.id) |id| {
                try msg_fields.append(a, .{ .dotted_path = "lastModelInfo.id", .value = id });
            }
            if (lm.provider) |p| {
                try msg_fields.append(a, .{ .dotted_path = "lastModelInfo.provider", .value = p });
            }
            const msg_fields_slice = try msg_fields.toOwnedSlice(a);
            try session_files_list.append(a, .{ .path = mp, .fields = msg_fields_slice });
        }
        d.raw.session_files = try session_files_list.toOwnedSlice(a);

        // step 3 override: the session snapshot carries the live provider/model, which may differ from the stale config (step 2). Apply when present.
        if (s.provider) |sp| {
            try applyProviderMeta(a, d, sp);
            d.provider_name = sp;
            d.provider_label = providerForName(sp) orelse try titleCase(a, sp);
            d.provider_id = try slugId(a, sp);
        }
        if (s.model) |sm| {
            try applyModel(a, d, sm, sm);
        }

        // step 4: generation truth (last assistant modelInfo in messages.json) overrides session.
        if (s.messages_path) |mp| {
            const lm = lastModelInfo(a, io, mp);
            if (lm.provider) |lp| {
                try applyProviderMeta(a, d, lp);
                d.provider_name = lp;
                d.provider_label = providerForName(lp) orelse try titleCase(a, lp);
                d.provider_id = try slugId(a, lp);
            }
            if (lm.id) |li| {
                try applyModel(a, d, li, li);
            }
        }
    }
}

fn detectGoose(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, appdata: []const u8, home: []const u8, d: *Detection) !void {
    const cwd_dir = std.Io.Dir.cwd();
    // goose: env vars override the config file. Per-dim source tracking (decision #11) — with one shared
    // stamp, GOOSE_PROVIDER + config-resolved model (or the reverse) misattributed which channel resolved which dim.
    var provider: ?[]const u8 = null;
    var model: ?[]const u8 = null;
    var provider_src: []const u8 = "none";
    var model_src: []const u8 = "none";
    if (env.get("GOOSE_PROVIDER")) |v| {
        provider = v;
        provider_src = "env";
    }
    if (env.get("GOOSE_MODEL")) |v| {
        model = v;
        model_src = "env";
    }
    const path = if (builtin.os.tag == .windows and appdata.len > 0)
        try std.fmt.allocPrint(a, "{s}/Block/goose/config/config.yaml", .{appdata})
    else if (home.len > 0)
        try std.fmt.allocPrint(a, "{s}/.config/goose/config.yaml", .{home})
    else
        return;
    var active: ?[]const u8 = null;
    if (cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch null) |ydata| {
        // pass 1: active_provider (top-level key)
        var lines = std.mem.splitScalar(u8, ydata, '\n');
        while (lines.next()) |raw| {
            const t = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, t, "active_provider:")) {
                const v = std.mem.trim(u8, t["active_provider:".len..], " ");
                if (v.len > 0) active = v;
            }
        }
        // pass 2: providers.<active>.model (indent-tracked)
        if (active) |act| {
            var in_providers = false;
            var in_active = false;
            var lines2 = std.mem.splitScalar(u8, ydata, '\n');
            while (lines2.next()) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                const t = std.mem.trim(u8, line, " \t");
                if (t.len == 0 or t[0] == '#') continue;
                const indent = line.len - std.mem.trimStart(u8, line, " ").len;
                if (indent == 0) {
                    in_providers = std.mem.startsWith(u8, t, "providers:");
                    in_active = false;
                    continue;
                }
                if (!in_providers) continue;
                if (indent == 2) {
                    const name = std.mem.trimEnd(u8, t, ":");
                    in_active = std.mem.eql(u8, name, act);
                    continue;
                }
                if (in_active and indent >= 4 and std.mem.startsWith(u8, t, "model:")) {
                    if (model == null) {
                        const v = std.mem.trim(u8, t["model:".len..], " ");
                        if (v.len > 0) {
                            model = v;
                            model_src = "config.yaml";
                        }
                    }
                    break;
                }
            }
        }
        if (provider == null and active != null) {
            provider = active;
            provider_src = "config.yaml";
        }
    }
    if (provider) |p| {
        d.provider_name = p;
        d.provider_label = providerForName(p) orelse try titleCase(a, p);
        try applyProviderMeta(a, d, p);
    }
    if (model) |m| {
        // `m` is the bare model id from config.yaml / GOOSE_MODEL env.
        try applyModel(a, d, m, m);
    }
    // decision #11: claims against the source that actually resolved each dim (env vars override the config file).
    if (provider) |p| {
        if (std.mem.eql(u8, provider_src, "env")) {
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "GOOSE_PROVIDER", .value = p });
        } else if (active) |act| {
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = path, .field = "active_provider", .value = act });
        }
    }
    if (model) |m| {
        if (std.mem.eql(u8, model_src, "env")) {
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "GOOSE_MODEL", .value = m });
        } else if (active) |act| {
            const dotted = try std.fmt.allocPrint(a, "providers.{s}.model", .{act});
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = path, .field = dotted, .value = m });
        }
    }
    // build config_files FileObservation if the config file contributed a dim
    if (std.mem.eql(u8, provider_src, "config.yaml") or std.mem.eql(u8, model_src, "config.yaml")) {
        var fields = std.ArrayList(FieldObservation).empty;
        defer fields.deinit(a);
        if (active) |act| {
            try fields.append(a, .{ .dotted_path = "active_provider", .value = act });
        }
        if (model) |m| {
            if (active) |act| {
                const dotted = try std.fmt.allocPrint(a, "providers.{s}.model", .{act});
                try fields.append(a, .{ .dotted_path = dotted, .value = m });
            }
        }
        if (fields.items.len > 0) {
            const fields_slice = try fields.toOwnedSlice(a);
            const obs = try a.alloc(FileObservation, 1);
            obs[0] = .{ .path = path, .fields = fields_slice };
            d.raw.config_files = obs;
        }
    }
}

fn detectKimi(a: std.mem.Allocator, io: std.Io, home: []const u8, d: *Detection) !void {
    if (home.len == 0) return;
    const cwd_dir = std.Io.Dir.cwd();
    const path = try std.fmt.allocPrint(a, "{s}/.kimi-code/config.toml", .{home});
    if (cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch null) |data| {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const t = std.mem.trim(u8, raw, " \t\r");
            if (!std.mem.startsWith(u8, t, "default_model")) continue;
            const q1 = std.mem.findScalar(u8, t, '"') orelse continue;
            const q2 = std.mem.findScalarPos(u8, t, q1 + 1, '"') orelse continue;
            const dm = t[q1 + 1 .. q2]; // "<provider>/<model-id>"
            const slash = std.mem.findScalar(u8, dm, '/');
            const prov = if (slash) |i| dm[0..i] else dm;
            const model_only = if (slash) |i| dm[i + 1 ..] else dm;
            d.provider_name = prov;
            d.provider_label = providerForName(prov) orelse try titleCase(a, prov);
            try applyProviderMeta(a, d, prov);
            // canonical model_name is the bare slug; raw_input preserves the original "provider/model" string from config.toml.
            try applyModel(a, d, model_only, dm);
            // build config_files FileObservation
            var fields = std.ArrayList(FieldObservation).empty;
            defer fields.deinit(a);
            try fields.append(a, .{ .dotted_path = "default_model", .value = dm });
            const fields_slice = try fields.toOwnedSlice(a);
            const obs = try a.alloc(FileObservation, 1);
            obs[0] = .{ .path = path, .fields = fields_slice };
            d.raw.config_files = obs;
            // decision #11: both dims were read from config.toml's `default_model` = "<provider>/<model>" value.
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = path, .field = "default_model", .value = dm });
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = path, .field = "default_model", .value = dm });
            break;
        }
    }
}

fn detectMmx(a: std.mem.Allocator, io: std.Io, home: []const u8, d: *Detection) !void {
    var provider: []const u8 = "minimax"; // mmx-cli is MiniMax's CLI; intrinsic default
    var model: []const u8 = "minimax-m3"; // mmx-cli default when no model configured
    var raw_input: []const u8 = "minimax-m3"; // bundle default
    var config_fields: ?[]const FieldObservation = null;
    var config_path: ?[]const u8 = null;
    var config_value: ?[]const u8 = null;
    if (home.len > 0) {
        const cwd_dir = std.Io.Dir.cwd();
        const path = try std.fmt.allocPrint(a, "{s}/.mmx/config.json", .{home});
        if (cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch null) |cdata| {
            if (std.json.parseFromSlice(std.json.Value, a, cdata, .{}) catch null) |parsed| {
                if (parsed.value == .object) {
                    const o = parsed.value.object;
                    if (jstr(o, "defaultTextModel") orelse jstr(o, "model")) |m| {
                        raw_input = m;
                        config_value = m;
                        // mmx config stores the bare model id; when a "provider/model" prefix is present it is the upstream provider (a "provider/model" form exercises non-minimax combos).
                        // Bare ids keep the intrinsic default.
                        const lower = std.ascii.allocLowerString(a, m) catch m;
                        const slash = std.mem.findScalar(u8, lower, '/');
                        if (slash) |i| {
                            provider = lower[0..i];
                            model = lower[i + 1 ..];
                        } else {
                            model = lower;
                        }
                        // build config_files FileObservation
                        var fields = std.ArrayList(FieldObservation).empty;
                        defer fields.deinit(a);
                        const key = if (o.get("defaultTextModel") != null) "defaultTextModel" else "model";
                        try fields.append(a, .{ .dotted_path = key, .value = m });
                        config_fields = try fields.toOwnedSlice(a);
                        config_path = path;
                    }
                }
            }
        }
    }
    d.provider_name = provider;
    d.provider_label = providerForName(provider) orelse try titleCase(a, provider);
    try applyProviderMeta(a, d, provider);
    try applyModel(a, d, model, raw_input);
    if (config_value) |cv| {
        try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = config_path orelse "", .field = if (config_fields != null) config_fields.?[0].dotted_path else null, .value = cv });
        if (std.mem.indexOfScalar(u8, cv, '/') != null) {
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = config_path orelse "", .field = if (config_fields != null) config_fields.?[0].dotted_path else null, .value = cv });
        }
    }
    if (config_fields) |cf| {
        if (config_path) |cp| {
            const obs = try a.alloc(FileObservation, 1);
            obs[0] = .{ .path = cp, .fields = cf };
            d.raw.config_files = obs;
        }
    }
}

// ---------------------------------------------------------------------------- DeepSeek Harness / CodeWhale / MiniMax Code

/// One authored TOML scalar (`key = "value"`), matched only at the line's start so section tables cannot spoof the top-level key.
fn tomlStringValue(line: []const u8, key: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, line, " \t\r");
    if (!std.mem.startsWith(u8, t, key)) return null;
    var rest = std.mem.trimStart(u8, t[key.len..], " \t");
    if (rest.len == 0 or rest[0] != '=') return null;
    rest = std.mem.trimStart(u8, rest[1..], " \t");
    if (rest.len < 2 or rest[0] != '"') return null;
    const end = std.mem.findScalarPos(u8, rest, 1, '"') orelse return null;
    return rest[1..end];
}

const CodewhaleSession = struct {
    path: []const u8,
    updated_at: []const u8,
    workspace: []const u8,
    provider: ?[]const u8,
    model: []const u8,
};

/// newest CodeWhale session with a model — prefer one whose `metadata.workspace` matches the current cwd, then fall back to the newest session overall.
fn codewhaleNewestSession(a: std.mem.Allocator, io: std.Io, sessions_root: []const u8, cwd: []const u8) ?CodewhaleSession {
    const cwd_dir = std.Io.Dir.cwd();
    var dir = cwd_dir.openDir(io, sessions_root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var best: ?CodewhaleSession = null;
    var best_matches_cwd = false;
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .file) continue;
        if (!std.mem.endsWith(u8, ent.name, ".json")) continue;
        if (std.mem.eql(u8, ent.name, "session_boot_owners.json")) continue;
        const path = std.fmt.allocPrint(a, "{s}/{s}", .{ sessions_root, ent.name }) catch continue;
        const data = cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch continue;
        if (parsed.value != .object) continue;
        const meta = parsed.value.object.get("metadata") orelse continue;
        if (meta != .object) continue;
        const mo = meta.object;
        const model = jstr(mo, "model") orelse continue;
        if (model.len == 0) continue;
        const workspace = jstr(mo, "workspace") orelse "";
        const updated_at = jstr(mo, "updated_at") orelse "";
        const matches_cwd = workspace.len > 0 and cwd.len > 0 and std.mem.eql(u8, workspace, cwd);
        const newer = if (best) |b| std.mem.order(u8, updated_at, b.updated_at) == .gt else true;
        if (best == null or (matches_cwd and !best_matches_cwd) or (matches_cwd == best_matches_cwd and newer)) {
            best = .{ .path = path, .updated_at = updated_at, .workspace = workspace, .provider = jstr(mo, "model_provider"), .model = model };
            best_matches_cwd = matches_cwd;
        }
    }
    return best;
}

fn detectCodewhale(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    var root: []const u8 = "";
    if (env.get("CODEWHALE_HOME")) |h| {
        if (h.len > 0) root = h;
    }
    if (root.len == 0 and home.len > 0) root = try std.fmt.allocPrint(a, "{s}/.codewhale", .{home});
    if (root.len == 0) return;

    // env overrides first (docs/CONFIGURATION.md "Environment variables"); each dim is claimed only when present.
    if (env.get("CODEWHALE_PROVIDER")) |raw| {
        const p = std.mem.trim(u8, raw, " \t\r\n");
        if (p.len > 0) {
            const canon = canonicalIdFor(a, ProviderRule, &rulesForProviders, p) orelse p;
            try setProvider(a, d, canon);
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "CODEWHALE_PROVIDER", .value = p });
        }
    }
    if (env.get("CODEWHALE_MODEL")) |raw| {
        const m = std.mem.trim(u8, raw, " \t\r\n");
        if (m.len > 0) {
            try applyModel(a, d, m, m);
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "CODEWHALE_MODEL", .value = m });
        }
    }

    const cwd = std.process.currentPathAlloc(io, a) catch "";
    const sessions_root = try std.fmt.allocPrint(a, "{s}/sessions", .{root});
    if (codewhaleNewestSession(a, io, sessions_root, cwd)) |s| {
        if (d.provider_name == null) {
            if (s.provider) |p| {
                if (p.len > 0) {
                    const canon = canonicalIdFor(a, ProviderRule, &rulesForProviders, p) orelse p;
                    try setProvider(a, d, canon);
                    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = s.path, .field = "metadata.model_provider", .value = p });
                }
            }
        }
        if (d.model_name == null) {
            try applyModel(a, d, s.model, s.model);
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = s.path, .field = "metadata.model", .value = s.model });
        }
        var fields = std.ArrayList(FieldObservation).empty;
        defer fields.deinit(a);
        try fields.append(a, .{ .dotted_path = "metadata.model", .value = s.model });
        if (s.provider) |p| try fields.append(a, .{ .dotted_path = "metadata.model_provider", .value = p });
        if (s.workspace.len > 0) try fields.append(a, .{ .dotted_path = "metadata.workspace", .value = s.workspace });
        if (s.updated_at.len > 0) try fields.append(a, .{ .dotted_path = "metadata.updated_at", .value = s.updated_at });
        const obs = try a.alloc(FileObservation, 1);
        obs[0] = .{ .path = s.path, .fields = try fields.toOwnedSlice(a) };
        d.raw.session_files = try appendFileObservation(a, d.raw.session_files, obs[0]);
    }

    // committed default: the config file, read only for dims the session/env did not supply.
    if (d.provider_name == null or d.model_name == null) {
        const config_path = if (env.get("CODEWHALE_CONFIG_PATH")) |p| p else try std.fmt.allocPrint(a, "{s}/config.toml", .{root});
        const cwd_dir = std.Io.Dir.cwd();
        if (cwd_dir.readFileAlloc(io, config_path, a, @fromBackingInt(@intCast(1 << 20))) catch null) |data| {
            var fields = std.ArrayList(FieldObservation).empty;
            defer fields.deinit(a);
            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line| {
                if (d.provider_name == null) {
                    if (tomlStringValue(line, "provider")) |p| {
                        const canon = canonicalIdFor(a, ProviderRule, &rulesForProviders, p) orelse p;
                        try setProvider(a, d, canon);
                        try fields.append(a, .{ .dotted_path = "provider", .value = p });
                        try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = config_path, .field = "provider", .value = p });
                    }
                }
                if (d.model_name == null) {
                    if (tomlStringValue(line, "default_text_model")) |m| {
                        try applyModel(a, d, m, m);
                        try fields.append(a, .{ .dotted_path = "default_text_model", .value = m });
                        try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = config_path, .field = "default_text_model", .value = m });
                    }
                }
            }
            if (fields.items.len > 0) {
                const obs = FileObservation{ .path = config_path, .fields = try fields.toOwnedSlice(a) };
                d.raw.config_files = try appendFileObservation(a, d.raw.config_files, obs);
            }
        }
    }
}

fn appendFileObservation(a: std.mem.Allocator, existing: []const FileObservation, obs: FileObservation) ![]const FileObservation {
    const out = try a.alloc(FileObservation, existing.len + 1);
    @memcpy(out[0..existing.len], existing);
    out[existing.len] = obs;
    return out;
}

const DshSessionFile = struct { path: []const u8, gen: u32 };

/// `session.jsonl` (v0) / `session.vN.jsonl` with an optional `.zstd` suffix.
fn dshGeneration(name: []const u8) ?u32 {
    var base = name;
    if (std.mem.endsWith(u8, base, ".zstd")) base = base[0 .. base.len - ".zstd".len];
    if (std.mem.eql(u8, base, "session.jsonl")) return 0;
    if (!std.mem.startsWith(u8, base, "session.v")) return null;
    var rest = base["session.v".len..];
    if (!std.mem.endsWith(u8, rest, ".jsonl")) return null;
    rest = rest[0 .. rest.len - ".jsonl".len];
    if (rest.len == 0) return null;
    return std.fmt.parseInt(u32, rest, 10) catch null;
}

fn dshBestInSessionDir(a: std.mem.Allocator, io: std.Io, dir_path: []const u8) ?DshSessionFile {
    const cwd_dir = std.Io.Dir.cwd();
    var dir = cwd_dir.openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var best: ?DshSessionFile = null;
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .file) continue;
        const gen = dshGeneration(ent.name) orelse continue;
        if (best == null or gen > best.?.gen) {
            const path = std.fmt.allocPrint(a, "{s}/{s}", .{ dir_path, ent.name }) catch continue;
            best = .{ .path = path, .gen = gen };
        }
    }
    return best;
}

const DshProjectBest = struct { file: DshSessionFile, mtime: i96 };

fn dshBestInProjectDir(a: std.mem.Allocator, io: std.Io, project_path: []const u8) ?DshProjectBest {
    const cwd_dir = std.Io.Dir.cwd();
    var dir = cwd_dir.openDir(io, project_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var best: ?DshProjectBest = null;
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .directory) continue;
        const session_dir = std.fmt.allocPrint(a, "{s}/{s}", .{ project_path, ent.name }) catch continue;
        const file = dshBestInSessionDir(a, io, session_dir) orelse continue;
        const st = cwd_dir.statFile(io, file.path, .{}) catch continue;
        if (best == null or st.mtime.nanoseconds > best.?.mtime) best = .{ .file = file, .mtime = st.mtime.nanoseconds };
    }
    return best;
}

/// Resolve the newest dsh session: the cwd-matching project directory first, then every project directory. Sessions live at `$DSH_HOME/sessions/--<cwd>--/<id>/`.
fn dshNewestSession(a: std.mem.Allocator, io: std.Io, root: []const u8, cwd: []const u8) ?DshSessionFile {
    const sessions_root = std.fmt.allocPrint(a, "{s}/sessions", .{root}) catch return null;
    if (cwd.len > 0) {
        var project_name: std.ArrayList(u8) = .empty;
        project_name.appendSlice(a, "--") catch return null;
        const trimmed = std.mem.trimStart(u8, cwd, "/\\");
        for (trimmed) |c| {
            project_name.append(a, if (c == '/' or c == '\\') '-' else c) catch return null;
        }
        project_name.appendSlice(a, "--") catch return null;
        const project_path = std.fmt.allocPrint(a, "{s}/{s}", .{ sessions_root, project_name.items }) catch return null;
        if (dshBestInProjectDir(a, io, project_path)) |b| return b.file;
    }
    const cwd_dir = std.Io.Dir.cwd();
    var dir = cwd_dir.openDir(io, sessions_root, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var best: ?DshProjectBest = null;
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .directory) continue;
        const project_path = std.fmt.allocPrint(a, "{s}/{s}", .{ sessions_root, ent.name }) catch continue;
        const b = dshBestInProjectDir(a, io, project_path) orelse continue;
        if (best == null or b.mtime > best.?.mtime) best = b;
    }
    return if (best) |b| b.file else null;
}

fn dshReadSession(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, @fromBackingInt(@intCast(64 << 20)));
    if (!std.mem.endsWith(u8, path, ".zstd")) return data;
    var in: std.Io.Reader = .fixed(data);
    var z = std.compress.zstd.Decompress.init(&in, &.{}, .{});
    return z.reader.allocRemaining(a, .limited64(64 << 20));
}

fn detectDsh(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    var root: []const u8 = "";
    if (env.get("DSH_HOME")) |h| {
        if (h.len > 0) root = h;
    }
    if (root.len == 0 and home.len > 0) root = try std.fmt.allocPrint(a, "{s}/.dsh", .{home});
    if (root.len == 0) return;

    const cwd = std.process.currentPathAlloc(io, a) catch "";
    const file = dshNewestSession(a, io, root, cwd) orelse return;
    const data = dshReadSession(a, io, file.path) catch return;

    var provider: ?[]const u8 = null;
    var provider_field: []const u8 = "data.header.config.provider";
    var model: ?[]const u8 = null;
    var model_field: []const u8 = "data.header.config.model";
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, t, .{}) catch continue;
        if (parsed.value != .object) continue;
        const typ = jstr(parsed.value.object, "type") orelse continue;
        const payload = parsed.value.object.get("data") orelse continue;
        if (payload != .object) continue;
        if (std.mem.eql(u8, typ, "request/header")) {
            const header = payload.object.get("header") orelse continue;
            if (header != .object) continue;
            const config = header.object.get("config") orelse continue;
            if (config != .object) continue;
            if (jstr(config.object, "provider")) |p| {
                provider = p;
                provider_field = "data.header.config.provider";
            }
            if (jstr(config.object, "model")) |m| {
                model = m;
                model_field = "data.header.config.model";
            }
        } else if (std.mem.eql(u8, typ, "assistant/message")) {
            const message = payload.object.get("message") orelse continue;
            if (message != .object) continue;
            const source = message.object.get("source") orelse continue;
            if (source != .object) continue;
            if (jstr(source.object, "provider")) |p| {
                provider = p;
                provider_field = "data.message.source.provider";
            }
            if (jstr(source.object, "model")) |m| {
                model = m;
                model_field = "data.message.source.model";
            }
        }
    }

    if (provider) |p| {
        if (p.len > 0) {
            const canon = canonicalIdFor(a, ProviderRule, &rulesForProviders, p) orelse p;
            try setProvider(a, d, canon);
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = file.path, .field = provider_field, .value = p });
        }
    }
    if (model) |m| {
        if (m.len > 0) {
            try applyModel(a, d, m, m);
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = file.path, .field = model_field, .value = m });
        }
    }
    if (provider != null or model != null) {
        var fields = std.ArrayList(FieldObservation).empty;
        defer fields.deinit(a);
        if (provider) |p| try fields.append(a, .{ .dotted_path = provider_field, .value = p });
        if (model) |m| try fields.append(a, .{ .dotted_path = model_field, .value = m });
        const obs = try a.alloc(FileObservation, 1);
        obs[0] = .{ .path = file.path, .fields = try fields.toOwnedSlice(a) };
        d.raw.session_files = try appendFileObservation(a, d.raw.session_files, obs[0]);
    }
}

/// Read the first `model {providerId/modelId}` or `defaultModel` value out of a MiniMax Code session record. The record shape is the runtime's LocalSessionRecord; unknown shapes return null rather than guessing.
fn minimaxRecordModel(record: std.json.Value) ?struct { provider: ?[]const u8, model: []const u8, field: []const u8 } {
    if (record != .object) return null;
    const o = record.object;
    if (o.get("model")) |mv| {
        if (mv == .object) {
            const provider = jstr(mv.object, "providerId") orelse jstr(mv.object, "provider");
            const model = jstr(mv.object, "modelId") orelse jstr(mv.object, "model") orelse jstr(mv.object, "id");
            if (model) |m| {
                if (m.len > 0) return .{ .provider = provider, .model = m, .field = "model.modelId" };
            }
        } else if (mv == .string and mv.string.len > 0) {
            return .{ .provider = null, .model = mv.string, .field = "model" };
        }
    }
    if (jstr(o, "defaultModel")) |dm| {
        if (dm.len > 0) {
            const slash = std.mem.findScalar(u8, dm, '/');
            return .{
                .provider = if (slash) |i| dm[0..i] else null,
                .model = if (slash) |i| dm[i + 1 ..] else dm,
                .field = "defaultModel",
            };
        }
    }
    return null;
}

fn detectMinimaxCode(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    var data_dir: []const u8 = "";
    if (env.get("MINIMAX_DATA_DIR")) |v| {
        if (v.len > 0) data_dir = v;
    }
    if (data_dir.len == 0) {
        if (env.get("MAVIS_DATA_DIR")) |v| {
            if (v.len > 0) data_dir = v;
        }
    }
    if (data_dir.len == 0 and home.len > 0) data_dir = try std.fmt.allocPrint(a, "{s}/.minimax", .{home});
    if (data_dir.len == 0) return;

    const config_path = try std.fmt.allocPrint(a, "{s}/config.yaml", .{data_dir});
    const cwd_dir = std.Io.Dir.cwd();
    if (cwd_dir.readFileAlloc(io, config_path, a, @fromBackingInt(@intCast(1 << 20))) catch null) |data| {
        var fields = std.ArrayList(FieldObservation).empty;
        defer fields.deinit(a);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (!std.mem.startsWith(u8, t, "defaultModel")) continue;
            var rest = std.mem.trimStart(u8, t["defaultModel".len..], " \t");
            if (rest.len == 0 or rest[0] != ':') continue;
            rest = std.mem.trimStart(u8, rest[1..], " \t\"'");
            rest = std.mem.trimEnd(u8, rest, " \t\r\"'");
            if (rest.len == 0) break;
            const slash = std.mem.findScalar(u8, rest, '/');
            const provider = if (slash) |i| rest[0..i] else "minimax";
            const model = if (slash) |i| rest[i + 1 ..] else rest;
            const canon = canonicalIdFor(a, ProviderRule, &rulesForProviders, provider) orelse provider;
            try setProvider(a, d, canon);
            try applyModel(a, d, model, rest);
            try fields.append(a, .{ .dotted_path = "defaultModel", .value = rest });
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = config_path, .field = "defaultModel", .value = rest });
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = config_path, .field = "defaultModel", .value = rest });
            break;
        }
        if (fields.items.len > 0) {
            const obs = try a.alloc(FileObservation, 1);
            obs[0] = .{ .path = config_path, .fields = try fields.toOwnedSlice(a) };
            d.raw.config_files = try appendFileObservation(a, d.raw.config_files, obs[0]);
        }
    }

    // session fallback: v2 runtime-state first, then the legacy local-runtime shape.
    if (d.provider_name == null or d.model_name == null) {
        const db_paths = [_][]const u8{
            try std.fmt.allocPrint(a, "{s}/v2/sqlite/runtime-state.sqlite", .{data_dir}),
            try std.fmt.allocPrint(a, "{s}/v2/chats/local-runtime.sqlite", .{data_dir}),
        };
        for (db_paths) |db| {
            if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| continue;
            const out = kiloSqliteJson(a, io, db, "SELECT record_json FROM local_runtime_sessions ORDER BY updated_at_ms DESC LIMIT 1;") catch continue;
            const parsed = std.json.parseFromSlice(std.json.Value, a, out, .{}) catch continue;
            if (parsed.value != .array or parsed.value.array.items.len == 0) continue;
            const row = parsed.value.array.items[0];
            if (row != .object) continue;
            const rec_json = jstr(row.object, "record_json") orelse continue;
            const rec = std.json.parseFromSlice(std.json.Value, a, rec_json, .{}) catch continue;
            const mm = minimaxRecordModel(rec.value) orelse continue;
            if (d.provider_name == null) {
                if (mm.provider) |p| {
                    const canon = canonicalIdFor(a, ProviderRule, &rulesForProviders, p) orelse p;
                    try setProvider(a, d, canon);
                    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = db, .field = "record_json.model.providerId", .value = p });
                }
            }
            if (d.model_name == null) {
                try applyModel(a, d, mm.model, mm.model);
                try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = db, .field = mm.field, .value = mm.model });
            }
            var fields = std.ArrayList(FieldObservation).empty;
            defer fields.deinit(a);
            try fields.append(a, .{ .dotted_path = mm.field, .value = mm.model });
            const obs = try a.alloc(FileObservation, 1);
            obs[0] = .{ .path = db, .fields = try fields.toOwnedSlice(a) };
            d.raw.session_files = try appendFileObservation(a, d.raw.session_files, obs[0]);
            break;
        }
    }
}

// ---------------------------------------------------------------------------- partial-coverage harness detectors — the harnesses in the row of the DESIGN.md harness table that don't have a `detectHarness_<Harness>` function in this file are not real detectors;
// their entries below are deliberately minimal so a fixture can still be captured, but the model detection is a "best effort read of whatever the harness happens to keep on disk", and the capture relies on the daemon's runner (see CONTRIBUTING.md) to have written plausible config files into the harness's data dir when the binary isn't actually running inside that harness.
// Without that bootstrap, these detectors fall through to a documented default and the fixture says so in the raw block (provider-urls empty + model-urls from rulesForModels).
//
// Each function:
//   - reads the harness's fixtures config file (or env var),
//   - extracts provider + model from it (or the documented default),
// - attaches a FileObservation under raw.config_files for the config file it actually read,
// - applies the model + provider metadata (which populates canonical.harness_name / provider_name / model_name / etc).

fn detectQwen(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    _ = env;
    if (home.len == 0) return;
    const cwd_dir = std.Io.Dir.cwd();
    const path = try std.fmt.allocPrint(a, "{s}/.qwen/settings.json", .{home});
    const data = cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch return;
    defer a.free(data);

    // parse top-level JSON: { "model": { "name": "MiniMax-M3" }, "security": { "auth": { "selectedType": "openai" } } }
    const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object;

    const model_obj = root.get("model") orelse return;
    if (model_obj != .object) return;
    const model_name = jstr(model_obj.object, "name") orelse return;
    if (model_name.len == 0) return;

    // qwen's auth.selectedType is the route key, not the underlying provider.
    // Look at modelProviders[<key>][*].baseUrl to find the actual upstream service; the baseUrl host is mapped to the provider id (`providerForBaseUrl`).
    // Never-guess: a missing modelProviders block or an unknown host leaves the provider dim unresolved (partial detection is bad data, not a default provider).
    var provider_name: ?[]const u8 = null;
    var provider_base_url: []const u8 = "";
    if (root.get("modelProviders")) |mps| {
        if (mps == .object) {
            if (mps.object.get("openai")) |entries| {
                if (entries == .array) {
                    for (entries.array.items) |entry| {
                        if (entry != .object) continue;
                        if (jstr(entry.object, "baseUrl")) |bu| {
                            provider_base_url = bu;
                            provider_name = providerForBaseUrl(bu);
                            break;
                        }
                    }
                }
            }
        }
    }

    if (provider_name) |pn| {
        d.provider_name = pn;
        d.provider_label = providerForName(pn) orelse try titleCase(a, pn);
        try applyProviderMeta(a, d, pn);
    }
    try applyModel(a, d, model_name, model_name);

    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "model.name", .value = model_name });
    if (provider_base_url.len > 0) {
        try fields.append(a, .{ .dotted_path = "modelProviders.openai[].baseUrl", .value = provider_base_url });
    }
    if (root.get("security")) |sec| {
        if (sec == .object) {
            if (sec.object.get("auth")) |auth| {
                if (auth == .object) {
                    if (jstr(auth.object, "selectedType")) |st| {
                        try fields.append(a, .{ .dotted_path = "security.auth.selectedType", .value = st });
                    }
                }
            }
        }
    }
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = path, .fields = try fields.toOwnedSlice(a) };
    d.raw.config_files = obs;
    // decision #11: model read from settings.json model.name; provider derived from the modelProviders[].baseUrl host (only when the host mapped to a known provider).
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = path, .field = "model.name", .value = model_name });
    if (provider_name != null and provider_base_url.len > 0) {
        try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = path, .field = "modelProviders.openai[].baseUrl", .value = provider_base_url });
    }
}

fn detectOmp(a: std.mem.Allocator, io: std.Io, home: []const u8, d: *Detection) !void {
    if (home.len == 0) return;
    const cwd_dir = std.Io.Dir.cwd();
    const path = try std.fs.path.join(a, &.{ home, ".omp/agent/config.yml" });
    const data = cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch return;
    defer a.free(data);

    // omp's config is YAML where parent + child key can be on separate lines: modelRoles: default: minimax-code/MiniMax-M3
    // We accept either form: a single line "modelRoles.default: …" or the multi-line YAML continuation, which is what the on-disk file actually uses.
    // To resolve, walk lines, track whether we just saw a `modelRoles:` line without a value, and pick up the next indented `default:`.
    var lines = std.mem.splitScalar(u8, data, '\n');
    var model_default: ?[]const u8 = null;
    var in_model_roles = false;
    while (lines.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        if (t.len == 0) continue;
        // single-line form
        if (std.mem.startsWith(u8, t, "modelRoles.default")) {
            const colon = std.mem.findScalar(u8, t, ':') orelse continue;
            const val = std.mem.trim(u8, t[colon + 1 ..], " \"\t");
            if (val.len > 0) model_default = val;
            break;
        }
        // parent-only "modelRoles:" line opens the block
        if (std.mem.eql(u8, t, "modelRoles:") or std.mem.eql(u8, t, "modelRoles: ")) {
            in_model_roles = true;
            continue;
        }
        if (in_model_roles) {
            if (std.mem.startsWith(u8, t, "default:")) {
                const val = std.mem.trim(u8, t["default:".len..], " \"\t");
                if (val.len > 0) model_default = val;
            }
            // any other key closes the block
            break;
        }
    }
    const dm = model_default orelse return;
    const slash = std.mem.findScalar(u8, dm, '/');
    if (slash) |i| {
        const prov = dm[0..i];
        const model_only = dm[i + 1 ..];
        d.provider_name = prov;
        d.provider_label = providerForName(prov) orelse try titleCase(a, prov);
        try applyProviderMeta(a, d, prov);
        try applyModel(a, d, model_only, dm);
    } else {
        d.provider_name = dm;
        d.provider_label = providerForName(dm) orelse try titleCase(a, dm);
        try applyProviderMeta(a, d, dm);
        try applyModel(a, d, dm, dm);
    }

    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "modelRoles.default", .value = dm });
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = path, .fields = try fields.toOwnedSlice(a) };
    d.raw.config_files = obs;
    // decision #11: both dims read from config.yml's `modelRoles.default` = "<provider>/<model>".
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = path, .field = "modelRoles.default", .value = dm });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = path, .field = "modelRoles.default", .value = dm });
}

fn detectReasonix(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    _ = env;
    if (home.len == 0) return;
    const cwd_dir = std.Io.Dir.cwd();
    const path = try std.fs.path.join(a, &.{ home, ".reasonix/config.toml" });
    const data = cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch return;
    defer a.free(data);

    // Naive parser: scan top-level lines for `default_model = "<value>"`.
    // The provider resolution matches default_model against the [[providers]] entries' `name` field, then reads that entry's `default` (or first `models = [...]` entry) for the actual model id.
    // Keys are matched by the token before `=` so aligned columns (`name        = "..."`) parse the same as single-space ones;
    // when the providers table can't be resolved (e.g. the model id equals the provider name in practice), fall back to using the default_model string as both the provider and model id.
    var lines = std.mem.splitScalar(u8, data, '\n');
    var default_model: ?[]const u8 = null;
    while (lines.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        const eq = std.mem.findScalar(u8, t, '=') orelse continue;
        const key = std.mem.trim(u8, t[0..eq], " \t\r");
        if (!std.mem.eql(u8, key, "default_model")) continue;
        const val = std.mem.trim(u8, t[eq + 1 ..], " \"\t");
        if (val.len == 0) continue;
        default_model = val;
        break;
    }
    const dm = default_model orelse return;

    // walk the `[[providers]]` blocks: find the entry whose `name` equals `dm` and read its `default` (or first `models = [...]` entry) for the model id: [[providers]] name = "deepseek-flash" default = "deepseek-v4-flash" models = ["deepseek-v4-flash"]    (real configs, aligned)
    const provider_name: []const u8 = dm;
    var model_name: []const u8 = dm;
    var model_field: []const u8 = "default_model";
    var in_providers = false;
    var in_dm = false;
    var lines2 = std.mem.splitScalar(u8, data, '\n');
    while (lines2.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, t, "[[providers]]")) {
            in_providers = true;
            in_dm = false;
            continue;
        }
        if (!in_providers) continue;
        const eq = std.mem.findScalar(u8, t, '=') orelse continue;
        const key = std.mem.trim(u8, t[0..eq], " \t\r");
        const val = std.mem.trim(u8, t[eq + 1 ..], " \"\t");
        if (std.mem.eql(u8, key, "name")) {
            in_dm = std.mem.eql(u8, val, dm);
            continue;
        }
        if (in_dm and std.mem.eql(u8, key, "default")) {
            if (val.len > 0) {
                model_name = val;
                model_field = "providers[].default";
            }
            break;
        }
        if (in_dm and std.mem.eql(u8, key, "models")) {
            const q = std.mem.findScalar(u8, t, '"') orelse continue;
            const rest = t[q + 1 ..];
            const q2 = std.mem.findScalar(u8, rest, '"') orelse continue;
            if (q2 > 0) {
                model_name = rest[0..q2];
                model_field = "providers[].models";
            }
            break;
        }
    }

    d.provider_name = provider_name;
    d.provider_label = providerForName(provider_name) orelse try titleCase(a, provider_name);
    try applyProviderMeta(a, d, provider_name);
    try applyModel(a, d, model_name, dm);

    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "default_model", .value = dm });
    if (!std.mem.eql(u8, model_name, dm)) {
        try fields.append(a, .{ .dotted_path = model_field, .value = model_name });
    }
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = path, .fields = try fields.toOwnedSlice(a) };
    d.raw.config_files = obs;
    // decision #11: the provider is `default_model`; the model is the matched [[providers]] entry's `default`/`models` (both from config.toml).
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = path, .field = "default_model", .value = dm });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = path, .field = model_field, .value = model_name });
}

fn detectCrush(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    if (home.len == 0) return;
    // The data directory follows the platform, not HOME: POSIX puts it at ~/.local/share/crush, Windows at %LOCALAPPDATA%\Crush (a stray ~/.local/share/crush may exist on Windows but is empty).
    var base = try std.fs.path.join(a, &.{ home, ".local/share/crush" });
    if (builtin.os.tag == .windows) {
        if (env.get("LOCALAPPDATA")) |lad| {
            const win = try std.fs.path.join(a, &.{ lad, "Crush" });
            a.free(base);
            base = win;
        }
    }
    defer a.free(base);
    // decision #11: the model actually in use is the live session store `<cwd>/.crush/crush.db` —
    // the newest assistant message's model/provider (a `crush run -m <p>/<m>` override is only in memory, so the DB is the only place the launched run's real model is visible).
    // Fall back to crush.json's `models.large` = {provider, model} —
    // the picker's last selection, i.e. what an unpinned `crush run` uses (e.g. chutes' "Qwen/Qwen3.8-27B-TEE").
    // hyper.json's `default_large_model_id` is NOT the active model (it is the hyper-provider catalog's default) and is never read as a model source: a partial chain ends undetected, not guessed.
    if (try detectCrushFromDb(a, io, env, d)) return;
    _ = try detectCrushFromCrushJson(a, io, base, d);
}

/// Read the model + provider from crush's project-local session store `<cwd>/.crush/crush.db` (same per-project layout as the kilo/ opencode stores).
/// The `messages` table carries `model`/`provider` per assistant message (chutes ids arrive namespaced, e.g. "Qwen/Qwen3.8-27B-TEE"; provider ids are bare, e.g. "hyper").
/// The newest assistant message is the model the session is currently serving.
/// Partial/absent → false (the caller falls back to the config files).
fn detectCrushFromDb(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, d: *Detection) !bool {
    const dir = currentDir(a, io, env) orelse return false;
    const db = try std.fs.path.join(a, &.{ dir, ".crush/crush.db" });
    if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| return false;

    const sql =
        \\SELECT model, provider FROM messages
        \\WHERE role = 'assistant' AND model IS NOT NULL AND model != '' AND provider IS NOT NULL AND provider != ''
        \\ORDER BY created_at DESC LIMIT 1
    ;
    const out = kiloSqliteJson(a, io, db, sql) catch |err| {
        if (err == error.SqliteUnavailable) return err; // optional dep missing — surface exit 6, don't misreport exit 8
        return false;
    };
    if (out.len == 0) return false;
    const outer = std.json.parseFromSlice(std.json.Value, a, out, .{}) catch return false;
    defer outer.deinit();
    if (outer.value != .array or outer.value.array.items.len == 0) return false;
    const row = outer.value.array.items[0];
    if (row != .object) return false;
    const model = jstr(row.object, "model") orelse return false;
    const prov = jstr(row.object, "provider") orelse return false;
    if (model.len == 0 or prov.len == 0) return false;

    try setProvider(a, d, prov);
    try applyModel(a, d, model, model);
    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "messages.model", .value = model });
    try fields.append(a, .{ .dotted_path = "messages.provider", .value = prov });
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = db, .fields = try fields.toOwnedSlice(a) };
    d.raw.session_files = obs;
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = db, .field = "messages.provider", .value = prov });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = db, .field = "messages.model", .value = model });
    return true;
}

fn detectCrushFromCrushJson(a: std.mem.Allocator, io: std.Io, base: []const u8, d: *Detection) !bool {
    const cwd_dir = std.Io.Dir.cwd();
    const path = try std.fs.path.join(a, &.{ base, "crush.json" });
    const data = cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch return false;
    defer a.free(data);
    const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const models = parsed.value.object.get("models") orelse return false;
    if (models != .object) return false;
    const large = models.object.get("large") orelse return false;
    if (large != .object) return false;
    const model = jstr(large.object, "model") orelse return false;
    if (model.len == 0) return false;
    var prov: ?[]const u8 = null;
    if (jstr(large.object, "provider")) |pv| {
        if (pv.len > 0) prov = pv;
    }
    // a provider field (or a "provider/model" spelling) names the provider the user engages with; without one, neither dim can be read without guessing — detection ends undetected.
    if (prov) |p| {
        try setProvider(a, d, p);
        try applyModel(a, d, model, model);
    } else if (std.mem.findScalar(u8, model, '/')) |i| {
        try setProvider(a, d, model[0..i]);
        try applyModel(a, d, model[i + 1 ..], model);
    } else {
        return false;
    }

    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "models.large.model", .value = model });
    if (prov) |p| {
        try fields.append(a, .{ .dotted_path = "models.large.provider", .value = p });
    }
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = path, .fields = try fields.toOwnedSlice(a) };
    d.raw.config_files = obs;
    if (prov) |p| {
        try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = path, .field = "models.large.provider", .value = p });
    } else {
        try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = path, .field = "models.large.model", .value = model });
    }
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = path, .field = "models.large.model", .value = model });
    return true;
}

/// Resolve the current working directory for session-store lookups.
/// POSIX shells export `PWD` (the logical cwd) — use it for parity with existing behavior.
/// Windows has no `PWD` (and git-bash's MSYS `/c/...` form would never match the session store), so use the OS current directory via `std.process.currentPathAlloc`.
/// The returned slice is either env-owned or arena-owned; both outlive this call.
fn currentDir(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ?[]const u8 {
    if (builtin.os.tag != .windows) {
        if (env.get("PWD")) |pwd| {
            if (pwd.len > 0) return pwd;
        }
    }
    return std.process.currentPathAlloc(io, a) catch return null;
}

fn detectKilo(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    // Launcher sets KILO_MODEL=<provider>/<model> before capture runs; prefer that (matches the committed-trailer provider naming).
    // Fall back to reading the live Kilo session DB for the `trailer`/`agent` actions run directly under the Kilo CLI, where KILO_MODEL is unset.
    const model_full = env.get("KILO_MODEL") orelse {
        return detectKiloFromDb(a, io, env, home, d);
    };
    if (model_full.len == 0) return detectKiloFromDb(a, io, env, home, d);
    const slash = std.mem.findScalar(u8, model_full, '/');
    if (slash) |i| {
        const prov = model_full[0..i];
        const model_only = model_full[i + 1 ..];
        try setProvider(a, d, prov);
        try applyModel(a, d, model_only, model_full);
    } else {
        try setProvider(a, d, "anthropic");
        try applyModel(a, d, model_full, model_full);
    }
    // kilo has no config file — the KILO_MODEL value lives in raw.env_vars (added by applyModel via the env block), not in a fake config_file entry.
    // Leaving config_files empty keeps the raw block honest.
    // The evidence claims point at the KILO_MODEL env observation, whose value carries "<provider>/<model>".
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "KILO_MODEL", .value = model_full });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "KILO_MODEL", .value = model_full });
}

/// Kilo does not export the active model to child processes, but it records it in the session store `~/.local/share/kilo/kilo.db`.
/// Read that read-only via the `sqlite3` CLI: resolve the *active* session — the non-archived session whose newest message was written in the current working directory —
/// and read the model from that message's data (carried at creation time), not from the session row's `session.model` column (which kilo writes lazily and which `ORDER BY time_updated DESC` can misattribute to a different window's session).
/// Partial/absent → no-op (the caller falls back to leaving detection unresolved).
fn detectKiloFromDb(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    if (home.len == 0) return;
    const dir = currentDir(a, io, env) orelse return;
    const db = try std.fs.path.join(a, &.{ home, ".local/share/kilo/kilo.db" });
    defer a.free(db);
    const mm = (try detectActiveSessionModel(a, io, db, dir)) orelse return;
    try setProvider(a, d, mm.provider_id);
    try applyModel(a, d, stripBuildStamp(a, mm.model_full), mm.model_full);
    // decision #11: the live session store is the source for both dims — record the db read so a real-session fixture's evidence chain is complete (the env path above already claims KILO_MODEL).
    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "session.model.providerID", .value = mm.provider_id });
    try fields.append(a, .{ .dotted_path = "session.model.id", .value = mm.model_full });
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = db, .fields = try fields.toOwnedSlice(a) };
    d.raw.session_files = obs;
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = db, .field = "session.model.providerID", .value = mm.provider_id });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = db, .field = "session.model.id", .value = mm.model_full });
}

/// A provider + model resolved from a kilo/opencode session store.
pub const ActiveSessionModel = struct {
    provider_id: []const u8,
    model_full: []const u8,
};

/// Resolve the *active* session's model from a kilo/opencode-format session store (`~/.local/share/kilo/kilo.db` / `~/.local/share/opencode/opencode.db`).
/// Two shapes: the legacy `session` + `message` pair (kilo; opencode < 2.2), and opencode ≥ 2.2's `session_v2` + `session_message` pair (the legacy pair stays in the file, empty).
/// Both carry `directory` + `time_archived` on the session row and a lazily-written `model` JSON column, and a message table whose `data` JSON carries the model at message-creation time.
///
/// The active session is the non-archived session in `dir` whose newest message is most recent —
/// real conversational activity, not the session row's `time_updated` (which background syncs, title generation, and compaction bump for any session in the directory, including other windows').
/// The message data is preferred over the session model because it is written at creation time (legacy assistant messages carry flat `modelID`/`providerID`; legacy user and v2 messages nest them under `model`), whereas the session model can be null for minutes after a session starts.
/// Falls back to the session row's `model` only when the newest message lacks model info.
/// Partial/absent → null (caller leaves detection unresolved).
fn detectActiveSessionModel(a: std.mem.Allocator, io: std.Io, db: []const u8, dir: []const u8) !?ActiveSessionModel {
    if (db.len == 0 or dir.len == 0) return null;
    if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| return null;

    // quote dir into a SQL string literal (single-quote doubling).
    // Windows stores session directories with forward slashes while `currentPathAlloc` returns backslashes — normalize separators so the exact match finds the active session (POSIX is a no-op).
    var dir_lit: std.ArrayList(u8) = .empty;
    defer dir_lit.deinit(a);
    try dir_lit.append(a, '\'');
    for (dir) |c| {
        if (c == '\'') try dir_lit.append(a, '\'');
        if (builtin.os.tag == .windows and c == '\\') {
            try dir_lit.append(a, '/');
        } else {
            try dir_lit.append(a, c);
        }
    }
    try dir_lit.append(a, '\'');

    // v2 store first (opencode ≥ 2.2), then the legacy pair (kilo; the same file keeps the empty legacy tables).
    // A missing table pair surfaces as a local SqliteError → the next shape is tried (never a hard failure).
    if (try activeSessionModelFrom(a, io, db, dir_lit.items, "session_message", "session_v2")) |mm| return mm;
    if (try activeSessionModelFrom(a, io, db, dir_lit.items, "message", "session")) |mm| return mm;
    return null;
}

/// newest message in a non-archived session for the quoted `dir_lit`, reading the message `data` JSON and the session row's `model` JSON in one row.
/// `msg_table` / `sess_table` select the store shape (`session_message`/`session_v2` or `message`/`session`) — both share the `session_id` join and column names.
fn activeSessionModelFrom(a: std.mem.Allocator, io: std.Io, db: []const u8, dir_lit: []const u8, msg_table: []const u8, sess_table: []const u8) !?ActiveSessionModel {
    const where = try std.fmt.allocPrint(a, "s.directory={s} AND s.time_archived IS NULL", .{dir_lit});
    defer a.free(where);
    return activeSessionModelWhere(a, io, db, msg_table, sess_table, where);
}

/// Resolve the model for an exact session id, regardless of the current directory.
/// The shell's `OPENCODE_SESSION_ID` names the session the command belongs to; the cwd
/// is only a fallback because several sessions can share one directory.
fn activeSessionModelByID(a: std.mem.Allocator, io: std.Io, db: []const u8, session_id: []const u8) !?ActiveSessionModel {
    if (db.len == 0 or session_id.len == 0) return null;
    if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| return null;
    const id_lit = try sqlStringLit(a, session_id);
    defer a.free(id_lit);
    const where = try std.fmt.allocPrint(a, "m.session_id={s} AND s.time_archived IS NULL", .{id_lit});
    defer a.free(where);
    // v2 store first (opencode ≥ 2.2), then the legacy pair (kilo; the same file keeps the empty legacy tables).
    if (try activeSessionModelWhere(a, io, db, "session_message", "session_v2", where)) |mm| return mm;
    if (try activeSessionModelWhere(a, io, db, "message", "session", where)) |mm| return mm;
    return null;
}

/// read the newest row matching `where`, preferring the message `data` JSON over the session row's `model` JSON.
/// `msg_table` / `sess_table` select the store shape; `where` is the complete SQL predicate (caller owns it).
fn activeSessionModelWhere(a: std.mem.Allocator, io: std.Io, db: []const u8, msg_table: []const u8, sess_table: []const u8, where: []const u8) !?ActiveSessionModel {
    const sql = try std.fmt.allocPrint(a,
        \\SELECT m.data, s.model FROM {s} m JOIN {s} s ON s.id = m.session_id
        \\WHERE {s}
        \\ORDER BY m.time_created DESC LIMIT 1
    , .{ msg_table, sess_table, where });
    defer a.free(sql);

    const out = kiloSqliteJson(a, io, db, sql) catch |err| {
        if (err == error.SqliteUnavailable) return err; // optional dep missing — surface exit 6, don't misreport exit 8
        return null; // missing table pair / unreadable store — the caller tries the next shape
    };
    if (out.len == 0) return null;
    const outer = std.json.parseFromSlice(std.json.Value, a, out, .{}) catch return null;
    if (outer.value != .array or outer.value.array.items.len == 0) return null;
    const row = outer.value.array.items[0];
    if (row != .object) return null;

    // message data carries the model at creation time — prefer it.
    // legacy assistant: {"role":"assistant", ..., "modelID":"...", "providerID":"..."}
    // legacy user:      {"role":"user", ..., "model":{"providerID":"...","modelID":"..."}}
    // v2:               {"agent":"build", "model":{"id":"...","providerID":"...","variant":"..."}, ...}
    if (row.object.get("data")) |md| {
        if (md == .string and md.string.len > 0) {
            if (try modelFromMessageData(a, md.string)) |mm| return mm;
        }
    }
    // fallback: the session row's model JSON {"id":"deepseek-v4-flash-0731","providerID":"hyper"}
    if (row.object.get("model")) |sm| {
        if (sm == .string and sm.string.len > 0) {
            if (try modelFromSessionRow(a, sm.string)) |mm| return mm;
        }
    }
    return null;
}

/// Extract `providerID` + `modelID` from a kilo/opencode message `data` JSON string. Returns null when the message carries no model info.
pub fn modelFromMessageData(a: std.mem.Allocator, data: []const u8) !?ActiveSessionModel {
    const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return null;
    const o = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    var provider_id: ?[]const u8 = jstr(o, "providerID");
    var model_full: ?[]const u8 = jstr(o, "modelID");
    // user messages nest the model under `model`; opencode ≥ 2.2's session_message nests `{id, providerID, variant}`
    // (the legacy/user spelling is `{providerID, modelID}`) — accept both within the nested object.
    if (provider_id == null or model_full == null) {
        if (o.get("model")) |mv| {
            if (mv == .object) {
                if (provider_id == null) provider_id = jstr(mv.object, "providerID");
                if (model_full == null) model_full = jstr(mv.object, "modelID") orelse jstr(mv.object, "id");
            }
        }
    }
    if (provider_id == null or model_full == null) return null;
    return .{ .provider_id = provider_id.?, .model_full = model_full.? };
}

/// Extract `providerID` + `id` from a kilo/opencode session-row `model` JSON string (e.g. `{"id":"deepseek-v4-flash-0731","providerID":"hyper"}`).
pub fn modelFromSessionRow(a: std.mem.Allocator, model_str: []const u8) !?ActiveSessionModel {
    const parsed = std.json.parseFromSlice(std.json.Value, a, model_str, .{}) catch return null;
    const o = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const provider_id = jstr(o, "providerID") orelse return null;
    const model_full = jstr(o, "id") orelse return null;
    return .{ .provider_id = provider_id, .model_full = model_full };
}

/// read a spawned child's stdout (`stderr=false`) or stderr (`stderr=true`) to EOF, returning the collected bytes (caller frees).
/// The stderr variant is bounded at 64 KiB — diagnostics are truncated rather than allowed to grow unbounded.
/// The caller still owns `child.wait`.
pub fn readChildOutput(a: std.mem.Allocator, io: std.Io, child: std.process.Child, comptime stderr: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const limit: usize = if (stderr) 1 << 16 else std.math.maxInt(usize);
    var buf: [8192]u8 = undefined;
    var reader = if (stderr) child.stderr.?.reader(io, &buf) else child.stdout.?.reader(io, &buf);
    while (out.items.len < limit) {
        var chunk: [8192]u8 = undefined;
        const n = reader.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        try out.appendSlice(a, chunk[0..@min(n, limit - out.items.len)]);
    }
    return out.toOwnedSlice(a);
}

/// spawn `sqlite3 -json <db> <sql>`; return stdout.
/// Caller owns the returned slice — do NOT free it here: the caller's JSON parse aliases into it, and Zig 0.16's arena free-list would reclaim this most-recent allocation into the parse's own allocations (use-after-free clobbering the bytes mid-parse).
/// The dev fixtures store no longer shells out to sqlite — the released binary's read-only session-store reads (kilo/opencode/ copilot DBs) are the only sqlite use left.
/// `sqlite3` is an OPTIONAL dependency (documented in README.md): a spawn `FileNotFound` (the CLI absent from PATH) returns `error.SqliteUnavailable`, which callers propagate so the binary can exit 6 (incomplete environment) instead of a misleading exit 8 — every other failure stays a local "unreadable store" (detection ends unresolved).
fn kiloSqliteJson(a: std.mem.Allocator, io: std.Io, db: []const u8, sql: []const u8) ![]u8 {
    const db_z = try a.dupeSentinel(u8, db, 0);
    defer a.free(db_z);
    var argv_buf = [_][]const u8{ "sqlite3", "-json", "-batch", db_z, sql };
    var child = std.process.spawn(io, .{
        .argv = &argv_buf,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.SqliteUnavailable,
        else => return error.SqliteSpawnFailed,
    };
    const out = readChildOutput(a, io, child, false) catch {
        // reap the child even when the drain fails — an un-waited child lingers as a zombie.
        _ = child.wait(io) catch {};
        return error.SqliteSpawnFailed;
    };
    const term = child.wait(io) catch return error.SqliteSpawnFailed;
    switch (term) {
        .exited => |code| if (code != 0) return error.SqliteError,
        else => return error.SqliteError,
    }
    return out;
}

/// strip a trailing `-NNN` build stamp (e.g. `deepseek-v4-flash-0731` → `deepseek-v4-flash`) so the id matches the model rule. No-op when the last dash-segment isn't 1+ digits.
fn stripBuildStamp(a: std.mem.Allocator, name: []const u8) []const u8 {
    const dash = std.mem.lastIndexOfScalar(u8, name, '-') orelse return name;
    const stamp = name[dash + 1 ..];
    if (stamp.len == 0) return name;
    for (stamp) |c| {
        if (!std.ascii.isDigit(c)) return name;
    }
    return a.dupe(u8, name[0..dash]) catch name;
}

/// apply an OPENCODE_MODEL="<provider>/<model>" marker (the launcher's requested model).
fn applyOpencodeEnvModel(a: std.mem.Allocator, d: *Detection, model_full: []const u8) !void {
    const slash = std.mem.findScalar(u8, model_full, '/');
    if (slash) |i| {
        const prov = model_full[0..i];
        const model_only = model_full[i + 1 ..];
        d.provider_name = prov;
        d.provider_label = providerForName(prov) orelse try titleCase(a, prov);
        try applyProviderMeta(a, d, prov);
        try applyModel(a, d, model_only, model_full);
    } else {
        d.provider_name = "anthropic";
        d.provider_label = "Anthropic";
        try applyProviderMeta(a, d, "anthropic");
        try applyModel(a, d, model_full, model_full);
    }
    // opencode has no config file — the OPENCODE_MODEL value lives in raw.env_vars, not in a fake config_file entry.
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "OPENCODE_MODEL", .value = model_full });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "OPENCODE_MODEL", .value = model_full });
}

/// apply a provider + model read from the live opencode session store.
fn applyOpencodeSessionModel(a: std.mem.Allocator, d: *Detection, db: []const u8, mm: ActiveSessionModel) !void {
    try setProvider(a, d, mm.provider_id);
    try applyModel(a, d, stripBuildStamp(a, mm.model_full), mm.model_full);
    // decision #11: the live session store is the source for both dims.
    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "session.model.providerID", .value = mm.provider_id });
    try fields.append(a, .{ .dotted_path = "session.model.id", .value = mm.model_full });
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = db, .fields = try fields.toOwnedSlice(a) };
    d.raw.session_files = obs;
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = db, .field = "session.model.providerID", .value = mm.provider_id });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = db, .field = "session.model.id", .value = mm.model_full });
}

fn detectOpencode(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    // opencode doesn't persist current-model in a config file.
    // The exact session named by the shell is authoritative. The cwd is only a
    // fallback: several sessions can share a directory, and the newest message
    // there may belong to a different model.
    if (home.len > 0) {
        const db = try std.fs.path.join(a, &.{ home, ".local/share/opencode/opencode.db" });
        defer a.free(db);
        if (env.get("OPENCODE_SESSION_ID")) |session_id| {
            if (session_id.len > 0) {
                if (try activeSessionModelByID(a, io, db, session_id)) |mm| {
                    try applyOpencodeSessionModel(a, d, db, mm);
                    return;
                }
            }
        }
        // The launcher's requested model is the next-best marker when the
        // session store is absent or has not recorded the session yet.
        if (env.get("OPENCODE_MODEL")) |model_full| {
            if (model_full.len > 0) try applyOpencodeEnvModel(a, d, model_full);
            return;
        }
        // Last resort: the newest message in a non-archived session for the cwd.
        const dir = currentDir(a, io, env) orelse return;
        const mm = (try detectActiveSessionModel(a, io, db, dir)) orelse return;
        try applyOpencodeSessionModel(a, d, db, mm);
        return;
    }
    if (env.get("OPENCODE_MODEL")) |model_full| {
        if (model_full.len > 0) try applyOpencodeEnvModel(a, d, model_full);
    }
}

/// quote a path into a SQL string literal (single-quote doubling; backslashes normalized to forward slashes on Windows, mirroring detectActiveSessionModel). Caller frees.
fn sqlStringLit(a: std.mem.Allocator, dir: []const u8) ![]u8 {
    var lit: std.ArrayList(u8) = .empty;
    try lit.append(a, '\'');
    for (dir) |c| {
        if (c == '\'') try lit.append(a, '\'');
        if (builtin.os.tag == .windows and c == '\\') {
            try lit.append(a, '/');
        } else {
            try lit.append(a, c);
        }
    }
    try lit.append(a, '\'');
    return lit.toOwnedSlice(a);
}

/// Hermes detection. Ladder, most-invasive-last:
/// 1. launcher override — HERMES_MODEL (bare id or "provider/model"; HERMES_PROVIDER pins the provider when the model id is bare);
/// 2. the live sqlite session store (`$HERMES_HOME`/state.db, profile-aware via HERMES_PROFILE) — `session_model_usage` is written per API call, so it reflects `-m`/`--provider` overrides config.yaml never sees; the active session is the non-archived session for the cwd (desktop/gateway sessions record no cwd and fall through to the newest row overall), `task=''` rows (the main agent loop) preferred over background tasks;
/// 3. config.yaml's `model:` block (the committed default) — only reached when neither the env nor the store resolved the combo.
/// Partial detection is honest: a dim that doesn't resolve stays unset.
fn detectHermes(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    // Hermes's own launcher override — HERMES_MODEL carries the model (bare id or "provider/model"); HERMES_PROVIDER pins the provider when the model id is bare.
    // The daemon uses these to capture a chosen combo (`hermes chat --provider P -m M`) without touching the user's config (the global-settings rule).
    if (env.get("HERMES_MODEL")) |model_full| {
        if (model_full.len > 0) {
            const slash = std.mem.findScalar(u8, model_full, '/');
            if (slash) |i| {
                try setProvider(a, d, model_full[0..i]);
                try applyModel(a, d, model_full[i + 1 ..], model_full);
                // both dims read out of the single provider/model value.
                try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "HERMES_MODEL", .value = model_full });
                try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "HERMES_MODEL", .value = model_full });
            } else blk: {
                const prov = env.get("HERMES_PROVIDER") orelse "";
                if (prov.len == 0) return;
                try setProvider(a, d, prov);
                try applyModel(a, d, model_full, model_full);
                // bare model id: the model dim reads HERMES_MODEL, the provider dim the pinning HERMES_PROVIDER.
                try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "HERMES_PROVIDER", .value = prov });
                try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "HERMES_MODEL", .value = model_full });
                break :blk;
            }
            return;
        }
    }

    // Session-store resolution.
    // A real session's truth is the sqlite store (`$HERMES_HOME`/state.db): `session_model_usage` carries the (model, billing_provider) per API call — written per call, so it reflects `-m`/`--provider` overrides that config.yaml never sees.
    // The active session is the non-archived session for the cwd with the newest usage row (cwd-matched first — desktop/gateway sessions record no cwd and fall through to the newest row overall);
    // `task=''` rows (the main agent loop) are preferred over background tasks (title_generation / compression / vision / approval), newest `last_seen` within each class.
    if (home.len > 0) {
        const hermes_home = env.get("HERMES_HOME") orelse try std.fmt.allocPrint(a, "{s}/.hermes", .{home});
        var db: []const u8 = try std.fmt.allocPrint(a, "{s}/state.db", .{hermes_home});
        // profile-aware: HERMES_PROFILE (non-default) moves the store under `<hermes_home>/profiles/<profile>/` (hermes_constants).
        if (env.get("HERMES_PROFILE")) |prof| {
            if (prof.len > 0 and !std.mem.eql(u8, prof, "default")) {
                const prof_db = try std.fmt.allocPrint(a, "{s}/profiles/{s}/state.db", .{ hermes_home, prof });
                if (std.Io.Dir.cwd().statFile(io, prof_db, .{})) |_| {
                    db = prof_db;
                } else |_| {}
            }
        }
        if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| {
            db = "";
        }
        if (db.len > 0) {
            const dir = currentDir(a, io, env) orelse "";
            const dir_lit = try sqlStringLit(a, dir);
            const sql_cwd = try std.fmt.allocPrint(a,
                \\SELECT u.model, u.billing_provider FROM session_model_usage u
                \\JOIN sessions s ON s.id = u.session_id
                \\WHERE s.archived=0 AND s.cwd={s}
                \\ORDER BY (u.task='') DESC, u.last_seen DESC LIMIT 1
            , .{dir_lit});
            const sql_any = try std.fmt.allocPrint(a,
                \\SELECT u.model, u.billing_provider FROM session_model_usage u
                \\JOIN sessions s ON s.id = u.session_id
                \\WHERE s.archived=0
                \\ORDER BY (u.task='') DESC, u.last_seen DESC LIMIT 1
            , .{});
            var out = hermesSqliteJson(a, io, db, sql_cwd) catch |err| switch (err) {
                error.SqliteUnavailable => return err, // optional dep missing — surface exit 6, don't misreport exit 8
                else => "",
            };
            if (out.len == 0) out = hermesSqliteJson(a, io, db, sql_any) catch |err| switch (err) {
                error.SqliteUnavailable => return err,
                else => "",
            };
            if (out.len > 0) {
                if (std.json.parseFromSlice(std.json.Value, a, out, .{}) catch null) |parsed| {
                    if (parsed.value == .array and parsed.value.array.items.len > 0) {
                        const row = parsed.value.array.items[0];
                        if (row == .object) {
                            if (jstr(row.object, "model")) |model_full| {
                                if (model_full.len > 0) {
                                    const prov = jstr(row.object, "billing_provider") orelse "";
                                    if (prov.len > 0) try setProvider(a, d, prov);
                                    try applyModel(a, d, model_full, model_full);
                                    var fields = std.ArrayList(FieldObservation).empty;
                                    try fields.append(a, .{ .dotted_path = "session_model_usage.model", .value = model_full });
                                    if (prov.len > 0) try fields.append(a, .{ .dotted_path = "session_model_usage.billing_provider", .value = prov });
                                    const obs = try a.alloc(FileObservation, 1);
                                    obs[0] = .{ .path = db, .fields = try fields.toOwnedSlice(a) };
                                    d.raw.session_files = obs;
                                    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = db, .field = "session_model_usage.model", .value = model_full });
                                    if (prov.len > 0) {
                                        try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = db, .field = "session_model_usage.billing_provider", .value = prov });
                                    }
                                    return;
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Config fallback — the committed default (config.yaml `model:` block: `default:` + `provider:`). Only reached when neither the launcher env nor the session store resolved the combo.
    if (home.len == 0) return;
    const cfg_home = env.get("HERMES_HOME") orelse try std.fmt.allocPrint(a, "{s}/.hermes", .{home});
    const path = try std.fmt.allocPrint(a, "{s}/config.yaml", .{cfg_home});
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch return;
    var in_model_block = false;
    var model_default: ?[]const u8 = null;
    var model_provider: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        if (t.len == 0 or std.mem.startsWith(u8, t, "#")) continue;
        // top-level key line (column 0, non-comment) switches blocks
        if (!std.mem.startsWith(u8, raw, " ") and !std.mem.startsWith(u8, raw, "\t")) {
            in_model_block = std.mem.startsWith(u8, t, "model:");
            continue;
        }
        if (!in_model_block) continue;
        if (std.mem.startsWith(u8, t, "default:")) {
            model_default = yamlScalar(a, t["default:".len..]);
        } else if (std.mem.startsWith(u8, t, "provider:")) {
            model_provider = yamlScalar(a, t["provider:".len..]);
        }
    }
    if (model_default == null) return;
    const model = model_default.?;
    if (model.len == 0) return;
    const prov = model_provider orelse "";
    if (prov.len > 0) try setProvider(a, d, prov);
    try applyModel(a, d, model, model);
    var fields = std.ArrayList(FieldObservation).empty;
    try fields.append(a, .{ .dotted_path = "model.default", .value = model });
    if (prov.len > 0) try fields.append(a, .{ .dotted_path = "model.provider", .value = prov });
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = path, .fields = try fields.toOwnedSlice(a) };
    d.raw.config_files = obs;
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = path, .field = "model.default", .value = model });
    if (prov.len > 0) {
        try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = path, .field = "model.provider", .value = prov });
    }
}

/// strip quotes/whitespace from a YAML scalar value ("x" / 'x' / x).
fn yamlScalar(a: std.mem.Allocator, v: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, v, " \t\r");
    if (t.len == 0) return null;
    if (t.len >= 2 and ((t[0] == '"' and t[t.len - 1] == '"') or (t[0] == '\'' and t[t.len - 1] == '\'')))
        return a.dupe(u8, t[1 .. t.len - 1]) catch null;
    return a.dupe(u8, t) catch null;
}

/// spawn `sqlite3 -json <db> <sql>` for the Hermes session store — a thin alias over kiloSqliteJson (the spawned-sqlite3 reader is shared).
fn hermesSqliteJson(a: std.mem.Allocator, io: std.Io, db: []const u8, sql: []const u8) ![]u8 {
    return kiloSqliteJson(a, io, db, sql);
}

fn detectVibe(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    // vibe's documented override: VIBE_ACTIVE_MODEL=<name> sets the active model without going through the config.
    // Launcher uses this to capture whatever model the user is currently running.
    // Mistral Vibe is a Mistral product, so the underlying provider is Mistral unless the launcher overrides it (VIBE_ACTIVE_PROVIDER).
    if (env.get("VIBE_ACTIVE_MODEL")) |model_name| {
        if (model_name.len > 0) {
            const provider_id = env.get("VIBE_ACTIVE_PROVIDER") orelse "mistral";
            d.provider_name = provider_id;
            d.provider_label = providerForName(provider_id) orelse "Mistral";
            try applyProviderMeta(a, d, provider_id);
            try applyModel(a, d, model_name, model_name);

            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "VIBE_ACTIVE_PROVIDER", .value = provider_id });
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "VIBE_ACTIVE_MODEL", .value = model_name });

            var fields = std.ArrayList(FieldObservation).empty;
            defer fields.deinit(a);
            try fields.append(a, .{ .dotted_path = "VIBE_ACTIVE_MODEL", .value = model_name });
            if (home.len > 0) {
                const path = try std.fs.path.join(a, &.{ home, ".vibe/config.toml" });
                const obs = try a.alloc(FileObservation, 1);
                obs[0] = .{ .path = path, .fields = try fields.toOwnedSlice(a) };
                d.raw.config_files = obs;
            }
            return;
        }
    }
    // Desktop sessions carry no launcher vars (VIBE_SESSION is just an in-Vibe flag): resolve from the live desktop session store instead.
    try detectVibeFromSessions(a, io, env, home, d);
}

/// A Vibe Desktop session resolved from the live session store.
const VibeSessionModel = struct {
    model: []const u8,
    /// the meta.json path the model was read from — the evidence claim's source.
    meta_path: []const u8,
    cwd_match: bool,
    mtime: i128,
};

/// The active model from a unified session meta.json: `config.active_model`, falling back to `config.model_name`; absent/non-string/empty → null.
fn vibeModelFromMeta(root: std.json.Value) ?[]const u8 {
    if (root != .object) return null;
    const config = root.object.get("config") orelse return null;
    if (config != .object) return null;
    for ([_][]const u8{ "active_model", "model_name" }) |key| {
        const v = config.object.get(key) orelse continue;
        if (v != .string) continue;
        if (v.string.len == 0) continue;
        return v.string;
    }
    return null;
}

/// The session's working directory from a unified session meta.json: `environment.working_directory`, falling back to `origin_directory`; absent/non-string/empty → null.
fn vibeWorkingDirFromMeta(root: std.json.Value) ?[]const u8 {
    if (root != .object) return null;
    for ([_][]const u8{ "environment.working_directory", "origin_directory" }) |dotted| {
        var node = root;
        var found = true;
        var it = std.mem.splitScalar(u8, dotted, '.');
        while (it.next()) |key| {
            if (node != .object or node.object.get(key) == null) {
                found = false;
                break;
            }
            node = node.object.get(key).?;
        }
        if (found and node == .string and node.string.len > 0) return node.string;
    }
    return null;
}

/// `<session-id>.lock.json` → the session id; anything else (directories like `left-turns`, bare locks, foreign names) → null.
fn vibeSessionIdFromLockName(name: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, name, ".lock.json")) return null;
    const id = name[0 .. name.len - ".lock.json".len];
    if (id.len == 0) return null;
    if (std.mem.indexOfAny(u8, id, "/\\") != null) return null;
    return id;
}

/// Resolve the model from Vibe Desktop's live session store, read-only.
/// Ladder (per active-session lock at `~/.vibe/logs/session/active/<id>.lock.json`):
/// 1. the session whose meta.json working directory matches the current cwd — several desktop windows can be active at once, and the newest message elsewhere may belong to a different model;
/// 2. otherwise the newest lock by mtime (same convention as the dsh resolver).
/// The meta.json `config.active_model` is the session's model (falling back to `config.model_name`).
/// Mistral Vibe is a Mistral product, so the underlying provider is Mistral unless the launcher override (VIBE_ACTIVE_PROVIDER) pins another.
/// Partial/absent → the caller leaves the dims unresolved (never-guess).
fn detectVibeFromSessions(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    if (home.len == 0) return;
    const active_dir = try std.fs.path.join(a, &.{ home, ".vibe/logs/session/active" });
    const cwd_dir = std.Io.Dir.cwd();
    var dir = cwd_dir.openDir(io, active_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    const cwd = currentDir(a, io, env);
    var best: ?VibeSessionModel = null;
    var it = dir.iterate();
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .file) continue;
        const session_id = vibeSessionIdFromLockName(ent.name) orelse continue;
        const meta_path = try std.fmt.allocPrint(a, "{s}/.vibe/logs/session/unified/{s}/meta.json", .{ home, session_id });
        const data = cwd_dir.readFileAlloc(io, meta_path, a, @fromBackingInt(@intCast(1 << 20))) catch continue;
        defer a.free(data);
        const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch continue;
        defer parsed.deinit();
        const model = vibeModelFromMeta(parsed.value) orelse continue;
        const working = vibeWorkingDirFromMeta(parsed.value);
        const cwd_match = cwd != null and working != null and std.mem.eql(u8, cwd.?, working.?);
        const lock_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ active_dir, ent.name });
        const mtime: i128 = if (cwd_dir.statFile(io, lock_path, .{})) |st| st.mtime.nanoseconds else |_| 0;
        const wins = best == null or
            (cwd_match and !best.?.cwd_match) or
            (cwd_match == best.?.cwd_match and mtime > best.?.mtime);
        if (wins) {
            best = .{ .model = model, .meta_path = meta_path, .cwd_match = cwd_match, .mtime = mtime };
        }
    }
    const session = best orelse return;

    const provider_id = env.get("VIBE_ACTIVE_PROVIDER") orelse "mistral";
    d.provider_name = provider_id;
    d.provider_label = providerForName(provider_id) orelse "Mistral";
    try applyProviderMeta(a, d, provider_id);
    try applyModel(a, d, session.model, session.model);

    if (env.get("VIBE_ACTIVE_PROVIDER")) |p| {
        try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "VIBE_ACTIVE_PROVIDER", .value = p });
    }
    // decision #11: the live session store is the source for both dims — the model is read from meta.json, the provider is the Mistral-product default derived from that same read (the store carries no provider field of its own).
    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "config.active_model", .value = session.model });
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = session.meta_path, .fields = try fields.toOwnedSlice(a) };
    d.raw.session_files = obs;
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = session.meta_path, .field = "config.active_model", .value = provider_id });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = session.meta_path, .field = "config.active_model", .value = session.model });
}

fn detectPi(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    // pi: harness-only by design for the env path;
    // real pi sessions set no PI_* env vars, so when both are unset we read the real defaults from `~/.pi/agent/settings.json` (`defaultProvider` / `defaultModel`).
    // The env path (both set) is the launcher stand-in and stays unchanged —
    // its evidence claims record exactly what was used, and the raw.env observation shows `present` so a reviewer can tell a launcher-set value from a default.
    const provider_env = env.get("PI_PROVIDER");
    const model_env = env.get("PI_MODEL");
    if (provider_env != null and model_env != null) {
        const provider = provider_env.?;
        const model = model_env.?;
        d.provider_name = provider;
        d.provider_label = providerForName(provider) orelse try titleCase(a, provider);
        try applyProviderMeta(a, d, provider);
        try applyModel(a, d, model, model);
        try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "PI_PROVIDER", .value = provider });
        try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "PI_MODEL", .value = model });
        return;
    }

    if (home.len == 0) return;
    const cwd_dir = std.Io.Dir.cwd();
    const path = try std.fmt.allocPrint(a, "{s}/.pi/agent/settings.json", .{home});
    const data = cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 20))) catch return;
    defer a.free(data);

    const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object;
    const provider = switch (root.get("defaultProvider") orelse return) {
        .string => |s| s,
        else => return,
    };
    const model = switch (root.get("defaultModel") orelse return) {
        .string => |s| s,
        else => return,
    };
    if (provider.len == 0 or model.len == 0) return;

    d.provider_name = provider;
    d.provider_label = providerForName(provider) orelse try titleCase(a, provider);
    try applyProviderMeta(a, d, provider);
    try applyModel(a, d, model, model);

    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "defaultProvider", .value = provider });
    try fields.append(a, .{ .dotted_path = "defaultModel", .value = model });
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = path, .fields = try fields.toOwnedSlice(a) };
    d.raw.config_files = obs;
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = path, .field = "defaultProvider", .value = provider });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = path, .field = "defaultModel", .value = model });
}

/// map ZCode's provider keys onto agent-detect's canonical provider ids.
/// The app's bundled coding plan records providerId `builtin:zai-start-plan` (agent-detect calls that surface `zcode`, mirroring `zai`); zcode 3.14 renamed the surface's keys — the settings' selected key is `coding-plan:builtin:zai-coding-plan` and the rollout providerId is `account:zai-individual-coding-plan` (observed 2026-09-20) — same bundled zai coding plan.
/// Custom providers (source: "custom") carry opaque per-install keys — their human name lives in `~/.zcode/v2/config.json` under `provider.<key>.name`, read by the caller.
/// Unknown keys pass through (never-guess).
pub fn zcodeProviderCanonical(a: std.mem.Allocator, provider: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, provider, "zai-start-plan") != null) return a.dupe(u8, "zcode");
    if (std.mem.indexOf(u8, provider, "zai") != null and std.mem.indexOf(u8, provider, "coding-plan") != null) return a.dupe(u8, "zcode");
    return provider;
}

/// the human name ZCode's config records for a provider key, or null.
/// `~/.zcode/v2/config.json` → `provider.<key>.name` (e.g. the custom ollama provider's `name: "ollama"`).
/// The caller records the config observation; this returns just the display name.
/// a custom provider key's configured identity from `~/.zcode/v2/config.json` — the display name (`provider.<key>.name`) and the endpoint (`provider.<key>.options.baseURL`), one file read for both.
/// Empty fields mean the entry (or the whole file) is absent.
const ZcodeCustomProvider = struct { name: []const u8 = "", base_url: []const u8 = "" };
fn zcodeCustomProviderFromConfig(a: std.mem.Allocator, io: std.Io, home: []const u8, key: []const u8) ?ZcodeCustomProvider {
    if (key.len == 0) return null;
    const cwd_dir = std.Io.Dir.cwd();
    const path = std.fmt.allocPrint(a, "{s}/.zcode/v2/config.json", .{home}) catch return null;
    const data = cwd_dir.readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 22))) catch return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const providers = parsed.value.object.get("provider") orelse return null;
    if (providers != .object) return null;
    const entry = providers.object.get(key) orelse return null;
    if (entry != .object) return null;
    var out = ZcodeCustomProvider{};
    if (jstr(entry.object, "name")) |name| {
        if (name.len > 0) out.name = a.dupe(u8, name) catch "";
    }
    if (entry.object.get("options")) |options| {
        if (options == .object) {
            if (jstr(options.object, "baseURL")) |base_url| {
                if (base_url.len > 0) out.base_url = a.dupe(u8, base_url) catch "";
            }
        }
    }
    return out;
}

/// fold a custom provider's endpoint host onto the canonical provider id it actually names — the URL is the identity of the real surface, stronger than the user-chosen display name (the detectAutoClaw baseUrl-fold precedent).
/// Known hosts only; anything else returns null and the name path decides (never-guess).
/// This is one of the two ollama local/cloud discriminators (DESIGN.md decision #15, executed 2026-09-20): ollama.com is the cloud API, while local runtimes (localhost/LAN) stay on the name path.
fn providerHostFold(base_url: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, base_url, "inference.phala.com") != null) return "phala";
    if (std.mem.indexOf(u8, base_url, "ollama.com") != null) return "ollama-cloud";
    if (std.mem.indexOf(u8, base_url, "qwencloudapi.com") != null) return "qwencloud";
    return null;
}

/// the newest main-role record across a rollout directory's `model-io-sess_*.jsonl` (3.16: `model-io-session_*.jsonl`) files, or null when none parses.
/// zcode 3.16 renamed the files to `model-io-session_*.jsonl` — both spellings stay in the race (DESIGN decision #17: a drift repair extends parsing, never drops an in-window format).
/// Records append chronologically per file, so each file is read from its tail only — a bounded window that keeps a huge or still-growing session file in the race (the whole-file read it replaces died with StreamTooLong at the 64 MiB cap, silently dropping exactly the longest — often the current — session).
/// The window must contain the newline before the newest record. A record larger than the starting window (zcode 3.16 writes full model-IO records, around 270 KiB in a short session, so this is the normal case) has no separator in that window, so the window widens in steps until the record's start is included; a record past the ceiling is unparseable and the file drops out.
/// A window that starts mid-line discards the partial head record; the rest parses as before (the caller-owned parse semantics are unchanged).
/// The cumulative read budget is a circuit breaker for pathological stores: with 256 KiB starting windows it only bites past ~256 session files, where directory order would decide which files get read (accepted — the winner is still whichever read record carries the newest completedAt).
pub fn zcodeRolloutNewestMainRecord(a: std.mem.Allocator, io: std.Io, rollout_dir_path: []const u8) !?struct { completed_at: []const u8, provider: []const u8, model: []const u8, path: []const u8 } {
    const tail_window: u64 = 1 << 18; // 256 KiB — the starting window, not the ceiling
    const max_tail_window: u64 = 1 << 24; // 16 MiB — a single record beyond this is outside any live context
    const cwd_dir = std.Io.Dir.cwd();
    var dir = cwd_dir.openDir(io, rollout_dir_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var total_read: usize = 0;
    var best_completed: []const u8 = "";
    var best_provider: []const u8 = "";
    var best_model: []const u8 = "";
    var best_path: []const u8 = "";
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .file) continue;
        if (!std.mem.startsWith(u8, ent.name, "model-io-sess_") and !std.mem.startsWith(u8, ent.name, "model-io-session_")) continue;
        if (!std.mem.endsWith(u8, ent.name, ".jsonl")) continue;
        if (std.mem.indexOf(u8, ent.name, "_subagent_") != null) continue; // subagent sessions get their own files — outside the main session's scope
        if (total_read > (1 << 26)) break; // 64 MiB cumulative tail budget
        const path = std.fmt.allocPrint(a, "{s}/{s}", .{ rollout_dir_path, ent.name }) catch continue;
        var file = cwd_dir.openFile(io, path, .{}) catch continue;
        defer file.close(io);
        var read_buf: [4096]u8 = undefined;
        var file_reader = file.reader(io, &read_buf);
        const size = file_reader.getSize() catch continue;
        var window: u64 = @min(size, tail_window);
        var data: []u8 = &.{};
        var view: []const u8 = "";
        while (true) {
            file_reader.seekTo(size - window) catch break;
            // the limit must exceed the bytes that remain (window) — a reached-or-exceeded limit fails the read with StreamTooLong
            data = file_reader.interface.allocRemaining(a, .limited64(window + 1)) catch break;
            total_read += data.len;
            if (window >= size) {
                view = data;
                break;
            }
            // the window may open mid-record — everything before its first newline is a partial line, not parseable.
            // If it has no separator newline at all, it sits wholly inside the newest record: widen and read again.
            const trimmed_len = std.mem.trimEnd(u8, data, "\r\n").len;
            if (std.mem.indexOfScalar(u8, data[0..trimmed_len], '\n')) |nl| {
                view = data[nl + 1 ..];
                break;
            }
            if (window >= max_tail_window) {
                view = data;
                break;
            }
            a.free(data);
            data = &.{};
            window = @min(size, window * 2);
        }
        if (data.len == 0) continue;
        var lines = std.mem.splitBackwardsScalar(u8, view, '\n');
        var scanned: usize = 0;
        while (lines.next()) |line| {
            if (scanned >= 200) break; // the newest main record sits at the tail
            scanned += 1;
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const mv = parsed.value.object.get("model") orelse continue;
            if (mv != .object) continue;
            const mo = mv.object;
            const role = jstr(mo, "role") orelse ""; // zcode 3.14 dropped the role field — every record in a main-session file is a main record (subagents get their own files)
            if (role.len > 0 and !std.mem.eql(u8, role, "main")) continue;
            const model_id = jstr(mo, "modelId") orelse continue;
            const provider_id = jstr(mo, "providerId") orelse "";
            const completed = jstr(parsed.value.object, "completedAt") orelse "";
            if (best_path.len == 0 or (completed.len > 0 and std.mem.order(u8, completed, best_completed) == .gt)) {
                best_completed = a.dupe(u8, completed) catch continue;
                best_provider = a.dupe(u8, provider_id) catch continue;
                best_model = a.dupe(u8, model_id) catch continue;
                best_path = a.dupe(u8, path) catch continue;
            }
            break; // first (newest) main record of this file is enough
        }
        a.free(data);
    }
    if (best_path.len == 0) return null;
    return .{ .completed_at = best_completed, .provider = best_provider, .model = best_model, .path = best_path };
}

/// ZCode desktop-app detection. Ladder, most-invasive-last:
/// 1. harness version — the ZCODE_APP_VERSION marker rides into every child session's env;
/// 2. the session stores under ~/.zcode — the per-session model-io rollout JSONL files, whose newest `main`-role record carries the exact providerId/modelId the session is running (provider keys resolve via `zcodeProviderCanonical`: bundled-plan keys → `zcode`, custom keys via `~/.zcode/v2/config.json` — the endpoint host first, `providerHostFold`, else the display name);
/// 3. `~/.zcode/v2/setting.json` — `modelProviderFamilySelectedKeys` is the provider fallback when no rollout record resolved one, and `optimizeAgentExperienceEnabled` is the training-toggle instance read (see the harness-training policy in DESIGN.md).
/// Partial detection is honest: a dim that doesn't resolve stays unset.
fn detectZcode(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    // ZCode desktop app: the app version rides the ZCODE_APP_VERSION marker into every child session's env.
    // The active provider/model pair comes from the session stores under ~/.zcode —
    // the per-session model-io rollout files (whose newest `main`-role record carries the exact providerId/modelId the session is running), cross-referenced by the v2 settings' selected provider family when no rollout has been written yet.
    if (env.get("ZCODE_APP_VERSION")) |v| {
        if (v.len > 0) d.harness_version = try a.dupe(u8, v);
    }
    if (home.len == 0) return;
    const cwd_dir = std.Io.Dir.cwd();

    // session side: ~/.zcode/cli/rollout/model-io-sess*.jsonl (3.16: `model-io-session_*`) — one append-only JSONL per session; records carry completedAt (ISO-8601, lexicographic order = chronological) and model {providerId, modelId, role}.
    // The global winner is the main-role record with the newest completedAt across files (read tail-only per file — see the helper).
    const rollout_dir_path = try std.fmt.allocPrint(a, "{s}/.zcode/cli/rollout", .{home});
    const best = try zcodeRolloutNewestMainRecord(a, io, rollout_dir_path);

    if (best) |b| {
        if (b.model.len > 0) {
            if (b.provider.len > 0) {
                // bundled-plan keys map to `zcode` directly;
                // custom keys are opaque per-install ids —
                // their identity comes from `~/.zcode/v2/config.json` (one read for both fields): the endpoint host (`provider.<key>.options.baseURL`, the stronger signal — folded via providerHostFold, e.g. inference.phala.com → `phala`) and, failing that, the display name (`provider.<key>.name`, e.g. the custom "ollama" local runtime on localhost:11434 — observed 2026-09-06, and the phala custom provider observed 2026-09-07).
                var canon = try zcodeProviderCanonical(a, b.provider);
                var config_obs: ?FileObservation = null;
                if (std.mem.eql(u8, canon, b.provider)) {
                    if (zcodeCustomProviderFromConfig(a, io, home, b.provider)) |custom| {
                        var folded = false;
                        if (custom.base_url.len > 0) {
                            if (providerHostFold(custom.base_url)) |host_canon| {
                                var fields = std.ArrayList(FieldObservation).empty;
                                defer fields.deinit(a);
                                const dotted = try std.fmt.allocPrint(a, "provider.{s}.options.baseURL", .{b.provider});
                                try fields.append(a, .{ .dotted_path = dotted, .value = custom.base_url });
                                const cpath = try std.fmt.allocPrint(a, "{s}/.zcode/v2/config.json", .{home});
                                config_obs = .{ .path = cpath, .fields = try fields.toOwnedSlice(a) };
                                try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = cpath, .field = dotted, .value = custom.base_url });
                                canon = host_canon;
                                folded = true;
                            }
                        }
                        if (!folded and custom.name.len > 0) {
                            var fields = std.ArrayList(FieldObservation).empty;
                            defer fields.deinit(a);
                            const dotted = try std.fmt.allocPrint(a, "provider.{s}.name", .{b.provider});
                            try fields.append(a, .{ .dotted_path = dotted, .value = custom.name });
                            const cpath = try std.fmt.allocPrint(a, "{s}/.zcode/v2/config.json", .{home});
                            config_obs = .{ .path = cpath, .fields = try fields.toOwnedSlice(a) };
                            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = cpath, .field = dotted, .value = custom.name });
                            canon = custom.name;
                        }
                    }
                }
                try setProvider(a, d, canon);
                try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = b.path, .field = "model.providerId", .value = b.provider });
                if (config_obs) |obs| {
                    // merge the rollout + config observations
                    var obs_list = std.ArrayList(FileObservation).empty;
                    try obs_list.append(a, obs);
                    try obs_list.appendSlice(a, d.raw.config_files);
                    d.raw.config_files = try obs_list.toOwnedSlice(a);
                }
            }
            try applyModel(a, d, b.model, b.model);
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = b.path, .field = "model.modelId", .value = b.model });
            var fields = std.ArrayList(FieldObservation).empty;
            defer fields.deinit(a);
            try fields.append(a, .{ .dotted_path = "model.providerId", .value = b.provider });
            try fields.append(a, .{ .dotted_path = "model.modelId", .value = b.model });
            if (b.completed_at.len > 0) {
                try fields.append(a, .{ .dotted_path = "completedAt", .value = b.completed_at });
            }
            const obs = try a.alloc(FileObservation, 1);
            obs[0] = .{ .path = b.path, .fields = try fields.toOwnedSlice(a) };
            d.raw.session_files = obs;
        }
    }

    // config side: ~/.zcode/v2/setting.json — the selected provider family and the training toggle.
    // Family is the fallback for the provider dim when no rollout record resolved one; both are recorded as observations either way.
    const settings_path = try std.fmt.allocPrint(a, "{s}/.zcode/v2/setting.json", .{home});
    var config_fields = std.ArrayList(FieldObservation).empty;
    defer config_fields.deinit(a);
    if (cwd_dir.readFileAlloc(io, settings_path, a, @fromBackingInt(@intCast(1 << 20))) catch null) |sdata| {
        if (std.json.parseFromSlice(std.json.Value, a, sdata, .{}) catch null) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                // setting side: `optimizeAgentExperienceEnabled` is the persisted "Improve experience" toggle ("Allow us to use your conversations to improve the Agent experience") —
                // the harness setting instance state: true → the artifact explicitly configures the data use → enabled/enabled; false → explicitly against → disabled/disabled;
                // present-but-non-bool → an artifact exists but its meaning cannot be mapped → NOASSERTION/NOASSERTION;
                // key absent → nothing readable → null/null (the default state; the rule's training values govern);
                // file missing → untouched (null). The ladder resolves the setting with the training values; the fail-safe for a present toggle is rung 2 (enabled → active).
                if (parsed.value.object.get("optimizeAgentExperienceEnabled")) |oe| {
                    if (oe == .bool) {
                        const raw: []const u8 = if (oe.bool) "true" else "false";
                        if (oe.bool) {
                            d.harness_open_setting = "enabled";
                            d.harness_closed_setting = "enabled";
                        } else {
                            d.harness_open_setting = "disabled";
                            d.harness_closed_setting = "disabled";
                        }
                        try config_fields.append(a, .{ .dotted_path = "optimizeAgentExperienceEnabled", .value = raw });
                        try addEvidenceClaim(a, d, .{ .dim = "harness", .source = "config", .name = settings_path, .field = "optimizeAgentExperienceEnabled", .value = raw });
                    } else {
                        d.harness_open_setting = "NOASSERTION";
                        d.harness_closed_setting = "NOASSERTION";
                    }
                }
                if (parsed.value.object.get("modelProviderFamilySelectedKeys")) |fam| {
                    if (fam == .object) {
                        var fit = fam.object.iterator();
                        while (fit.next()) |kv| {
                            if (kv.value_ptr.* != .string) continue;
                            const selected = kv.value_ptr.string;
                            const dotted = try std.fmt.allocPrint(a, "modelProviderFamilySelectedKeys.{s}", .{kv.key_ptr.*});
                            try config_fields.append(a, .{ .dotted_path = dotted, .value = selected });
                            if (d.provider_name == null) {
                                var canon = try zcodeProviderCanonical(a, selected);
                                if (std.mem.eql(u8, canon, selected)) blk: {
                                    // custom keys resolve through the config — endpoint host first, display name second — the same layering as the rollout path
                                    if (zcodeCustomProviderFromConfig(a, io, home, selected)) |custom| {
                                        if (custom.base_url.len > 0) {
                                            if (providerHostFold(custom.base_url)) |host_canon| {
                                                canon = host_canon;
                                                break :blk;
                                            }
                                        }
                                        if (custom.name.len > 0) canon = custom.name;
                                    }
                                }
                                if (canon.len > 0) {
                                    try setProvider(a, d, canon);
                                    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = settings_path, .field = dotted, .value = selected });
                                }
                            }
                        }
                    }
                }
            }
        }
        if (config_fields.items.len > 0) {
            const fields_slice = try config_fields.toOwnedSlice(a);
            const obs_slice = try a.alloc(FileObservation, 1);
            obs_slice[0] = .{ .path = settings_path, .fields = fields_slice };
            // append after any session-branch observations (rollout + provider-config), never overwrite them.
            var obs_list = std.ArrayList(FileObservation).empty;
            try obs_list.appendSlice(a, d.raw.config_files);
            try obs_list.append(a, obs_slice[0]);
            d.raw.config_files = try obs_list.toOwnedSlice(a);
        }
    }
}

/// AutoClaw detection — the OpenClaw gateway packaged as Zhipu's desktop app.
/// Ladder (the why lives in the rule comments): state dir (OPENCLAW_STATE_DIR, else ~/.openclaw-autoclaw) → session store (OPENCLAW_AGENT_SESSION_KEY → sessions.json → the newest assistant record's message.provider/message.model) → runtime-config fallback (.agents pinned/primary model), with the provider surface folded via models.providers[key].baseUrl (the bundled autoclaw-proxy channel vs a user-configured direct upstream).
/// Partial detection is honest: a dim that doesn't resolve stays unset.
fn detectAutoClaw(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    const cwd_dir = std.Io.Dir.cwd();
    // 1. state dir: the gateway's OPENCLAW_STATE_DIR, else the AutoClaw
    // app's default store.
    var state: []const u8 = if (env.get("OPENCLAW_STATE_DIR")) |v| v else "";
    if (state.len == 0) {
        if (home.len == 0) return;
        state = try std.fmt.allocPrint(a, "{s}/.openclaw-autoclaw", .{home});
    }

    // 2. session store (primary): OPENCLAW_AGENT_SESSION_KEY spells
    // "agent:<agentId>:<sessionId>"; sessions.json keys the ORIGINAL full key to the sessionFile transcript, whose newest assistant record carries message.provider/message.model.
    // Values are duped before each buffer/parse is freed (never free a slice the result aliases).
    var agent_id: []const u8 = "";
    var session_file: ?[]const u8 = null;
    var session_provider: ?[]const u8 = null;
    var session_model: ?[]const u8 = null;
    if (env.get("OPENCLAW_AGENT_SESSION_KEY")) |raw_key| {
        const full_key = std.mem.trim(u8, raw_key, " \t\r\n");
        var rest = full_key;
        if (std.mem.startsWith(u8, rest, "agent:")) rest = rest["agent:".len..];
        // "agent:<agentId>:<sessionId>" — the agent id is the MIDDLE segment (observed: "agent:auto-coder:67a129d6", store at agents/auto-coder/sessions/); the trailing segment is the session id.
        agent_id = if (std.mem.findScalar(u8, rest, ':')) |i| rest[0..i] else rest;
        if (full_key.len > 0 and agent_id.len > 0) {
            const store_path = try std.fmt.allocPrint(a, "{s}/agents/{s}/sessions/sessions.json", .{ state, agent_id });
            if (cwd_dir.readFileAlloc(io, store_path, a, @fromBackingInt(@intCast(1 << 20))) catch null) |sdata| {
                defer a.free(sdata);
                if (std.json.parseFromSlice(std.json.Value, a, sdata, .{}) catch null) |parsed| {
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get(full_key)) |entry| {
                            if (entry == .object) {
                                if (jstr(entry.object, "sessionFile")) |sf| {
                                    if (sf.len > 0) session_file = a.dupe(u8, sf) catch null;
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if (session_file) |sf| {
        if (cwd_dir.readFileAlloc(io, sf, a, @fromBackingInt(@intCast(1 << 25))) catch null) |data| {
            defer a.free(data);
            // scan BACKWARDS — the newest assistant record sits at the tail of the append-only transcript (the detectZcode idiom).
            var lines = std.mem.splitBackwardsScalar(u8, data, '\n');
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;
                const parsed = std.json.parseFromSlice(std.json.Value, a, trimmed, .{}) catch continue;
                defer parsed.deinit();
                if (parsed.value != .object) continue;
                const mv = parsed.value.object.get("message") orelse continue;
                if (mv != .object) continue;
                const mo = mv.object;
                const role = jstr(mo, "role") orelse continue;
                if (!std.mem.eql(u8, role, "assistant")) continue;
                const model_id = jstr(mo, "model") orelse continue;
                if (model_id.len == 0) continue;
                session_model = a.dupe(u8, model_id) catch continue;
                if (jstr(mo, "provider")) |pv| {
                    if (pv.len > 0) session_provider = a.dupe(u8, pv) catch null;
                }
                break; // the first assistant record scanning backwards wins
            }
        }
    }
    if (session_model) |sm| {
        if (session_file) |sf| {
            var fields = std.ArrayList(FieldObservation).empty;
            defer fields.deinit(a);
            if (session_provider) |pv| {
                try fields.append(a, .{ .dotted_path = "message.provider", .value = pv });
            }
            try fields.append(a, .{ .dotted_path = "message.model", .value = sm });
            const obs = try a.alloc(FileObservation, 1);
            obs[0] = .{ .path = sf, .fields = try fields.toOwnedSlice(a) };
            d.raw.session_files = obs;
            if (session_provider) |pv| {
                try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = sf, .field = "message.provider", .value = pv });
            }
            try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = sf, .field = "message.model", .value = sm });
        }
    }

    // 3./4. runtime config — the model fallback (.agents.list pin, else the defaults' primary, spelled "<providerKey>/<modelId>") and the provider-surface fold (models.providers[<key>].baseUrl).
    const cfg_path = blk: {
        if (env.get("OPENCLAW_CONFIG_PATH")) |p| {
            if (p.len > 0) break :blk p;
        }
        break :blk try std.fmt.allocPrint(a, "{s}/openclaw.runtime.json", .{state});
    };
    var config_model_str: ?[]const u8 = null; // raw "<providerKey>/<modelId>"
    var config_model_field: ?[]const u8 = null; // dotted path it was read from
    var config_provider_seg: []const u8 = "";
    var config_model_id: []const u8 = "";
    var surface_key: []const u8 = if (session_provider) |pv| pv else "";
    var base_url: ?[]const u8 = null;
    var base_url_field: ?[]const u8 = null;
    var config_fields = std.ArrayList(FieldObservation).empty;
    defer config_fields.deinit(a);
    if (cwd_dir.readFileAlloc(io, cfg_path, a, @fromBackingInt(@intCast(1 << 20))) catch null) |cdata| {
        defer a.free(cdata);
        if (std.json.parseFromSlice(std.json.Value, a, cdata, .{}) catch null) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                const root = parsed.value.object;
                // model fallback: the agent's pinned model, else the defaults' primary (both "<providerKey>/<modelId>").
                if (session_model == null) {
                    if (root.get("agents")) |ag| {
                        if (ag == .object) {
                            if (ag.object.get("list")) |lst| {
                                if (lst == .array) {
                                    for (lst.array.items) |item| {
                                        if (item != .object) continue;
                                        const id = jstr(item.object, "id") orelse continue;
                                        if (!std.mem.eql(u8, id, agent_id)) continue;
                                        if (jstr(item.object, "model")) |m| {
                                            if (m.len > 0) {
                                                config_model_str = try a.dupe(u8, m);
                                                config_model_field = try std.fmt.allocPrint(a, "agents.list[{s}].model", .{agent_id});
                                            }
                                        }
                                        break; // the matching list entry decided
                                    }
                                }
                            }
                            if (config_model_str == null) {
                                if (ag.object.get("defaults")) |defs| {
                                    if (defs == .object) {
                                        if (defs.object.get("model")) |mo| {
                                            if (mo == .object) {
                                                if (jstr(mo.object, "primary")) |p| {
                                                    if (p.len > 0) {
                                                        config_model_str = a.dupe(u8, p) catch null;
                                                        config_model_field = "agents.defaults.model.primary";
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                // split "<providerKey>/<modelId>" at the LAST '/' — no '/' means a bare model id with the provider segment unset.
                if (config_model_str) |ms| {
                    if (std.mem.findScalarLast(u8, ms, '/')) |i| {
                        config_provider_seg = ms[0..i];
                        config_model_id = ms[i + 1 ..];
                    } else {
                        config_model_id = ms;
                    }
                    if (surface_key.len == 0) surface_key = config_provider_seg;
                    try config_fields.append(a, .{ .dotted_path = config_model_field.?, .value = ms });
                }
                // provider surface: models.providers[<key>].baseUrl — recorded whenever read; the fold decision happens below.
                if (surface_key.len > 0) {
                    if (root.get("models")) |mos| {
                        if (mos == .object) {
                            if (mos.object.get("providers")) |ps| {
                                if (ps == .object) {
                                    if (ps.object.get(surface_key)) |pv| {
                                        if (pv == .object) {
                                            if (jstr(pv.object, "baseUrl")) |bu| {
                                                if (bu.len > 0) {
                                                    if (a.dupe(u8, bu) catch null) |duped| {
                                                        base_url = duped;
                                                        base_url_field = try std.fmt.allocPrint(a, "models.providers.{s}.baseUrl", .{surface_key});
                                                        try config_fields.append(a, .{ .dotted_path = base_url_field.?, .value = duped });
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    // 4. provider surface resolution: the bundled channel's
    // autoclaw-proxy/autoglm.ai baseUrl folds to `autoclaw`; anything else passes the raw key through (canonicalIdFor folds known keys; unknown ids stay raw — never-guess).
    // No key → the dim stays unset (partial detection is honest).
    if (surface_key.len > 0) {
        var folded = false;
        if (base_url) |bu| {
            if (std.mem.indexOf(u8, bu, "autoglm.ai") != null or std.mem.indexOf(u8, bu, "autoclaw-proxy") != null) {
                try setProvider(a, d, "autoclaw");
                try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = cfg_path, .field = base_url_field.?, .value = bu });
                folded = true;
            }
        }
        if (!folded) {
            try setProvider(a, d, surface_key);
            // the config model string is the provider evidence when the session store didn't carry one.
            if (session_provider == null and config_model_str != null) {
                try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = cfg_path, .field = config_model_field.?, .value = config_model_str.? });
            }
        }
    }
    // 5. model — pinned ids fold through the rule's variations; the Auto
    // router aliases (zai_auto / zai_auto-fast) pass through unruled via applyModel's unknown-id passthrough (the accepted limitation — never special-cased).
    if (session_model) |sm| {
        try applyModel(a, d, sm, sm);
    } else if (config_model_id.len > 0) {
        try applyModel(a, d, config_model_id, config_model_str.?);
        try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = cfg_path, .field = config_model_field.?, .value = config_model_str.? });
    }
    // config_files observation — assembled from the fields the config actually yielded (model fallback + provider baseUrl), appended after any session-branch observation, never overwriting it.
    if (config_fields.items.len > 0) {
        const fields_slice = try config_fields.toOwnedSlice(a);
        const obs_slice = try a.alloc(FileObservation, 1);
        obs_slice[0] = .{ .path = cfg_path, .fields = fields_slice };
        var obs_list = std.ArrayList(FileObservation).empty;
        try obs_list.appendSlice(a, d.raw.config_files);
        try obs_list.append(a, obs_slice[0]);
        d.raw.config_files = try obs_list.toOwnedSlice(a);
    }
}

fn detectCursor(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    _ = io;
    _ = home;
    // cursor does not persist the current model in a config file — the CLI takes `--model` per run (default `auto`).
    // The launcher sets CURSOR_MODEL="<provider>/<model>" (provider is cursor's first-party router); when unset, detection stays unresolved (no real-session on-disk source yet — a cursor session fixture can be added once a live session records its model).
    const model_full = env.get("CURSOR_MODEL") orelse return;
    if (model_full.len == 0) return;
    const slash = std.mem.findScalar(u8, model_full, '/');
    if (slash) |i| {
        const prov = model_full[0..i];
        const model_only = model_full[i + 1 ..];
        try setProvider(a, d, prov);
        try applyModel(a, d, model_only, model_full);
    } else {
        try setProvider(a, d, "cursor");
        try applyModel(a, d, model_full, model_full);
    }
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "CURSOR_MODEL", .value = model_full });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "CURSOR_MODEL", .value = model_full });
}

/// GitHub Copilot records its Copilot Fusion selection as the generic selector `auto`.
/// Fold that spelling to the canonical model rule here — inside Copilot sessions only — because a global `auto` model rule (or variation alias) would claim every other harness's own auto selector as Copilot Fusion.
fn copilotFusionModelId(name: []const u8) []const u8 {
    return if (std.ascii.eqlIgnoreCase(name, "auto")) "copilotfusion" else name;
}

fn detectCopilot(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    const model_full = env.get("COPILOT_MODEL") orelse {
        return detectCopilotFromDb(a, io, home, d);
    };
    if (model_full.len == 0) return detectCopilotFromDb(a, io, home, d);
    const slash = std.mem.findScalar(u8, model_full, '/');
    if (slash) |i| {
        const prov = model_full[0..i];
        const model_only = model_full[i + 1 ..];
        try setProvider(a, d, prov);
        try applyModel(a, d, copilotFusionModelId(model_only), model_full);
    } else {
        try setProvider(a, d, "github-copilot");
        try applyModel(a, d, copilotFusionModelId(model_full), model_full);
    }
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "COPILOT_MODEL", .value = model_full });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "env", .name = "COPILOT_MODEL", .value = model_full });
}

/// Copilot does not export the active model to child processes, but it records it in the session store `~/.copilot/data.db` (`sessions.model`, `sessions.provider_id` referencing `model_providers`).
/// Read that read-only via the `sqlite3` CLI: the newest session row.
/// Partial/absent → no-op (the caller falls back to leaving detection unresolved).
fn detectCopilotFromDb(a: std.mem.Allocator, io: std.Io, home: []const u8, d: *Detection) !void {
    if (home.len == 0) return;
    const db = try std.fs.path.join(a, &.{ home, ".copilot/data.db" });
    defer a.free(db);
    if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| return;
    // Copilot's sessions have no cwd column, so "active" means: not archived and (prefer) currently running — never a closed session that merely updated last.
    // `is_running DESC` keeps the live session ahead of a finished one with a newer updated_at.
    const sql = "SELECT model, provider_id FROM sessions WHERE archived_at IS NULL ORDER BY is_running DESC, updated_at DESC LIMIT 1";
    const out = kiloSqliteJson(a, io, db, sql) catch |err| {
        if (err == error.SqliteUnavailable) return err; // optional dep missing — surface exit 6, don't misreport exit 8
        return;
    };
    defer a.free(out);
    if (out.len == 0) return;
    const outer = std.json.parseFromSlice(std.json.Value, a, out, .{}) catch return;
    if (outer.value != .array or outer.value.array.items.len == 0) return;
    const row = outer.value.array.items[0];
    if (row != .object) return;
    const model_str = switch (row.object.get("model") orelse return) {
        .string => |s| s,
        else => return,
    };
    if (model_str.len == 0) return;
    // provider: the sessions.provider_id FK (a `model_providers` id), or the first-party GitHub route when absent/unknown.
    var provider_id: []const u8 = "github-copilot";
    if (row.object.get("provider_id")) |pid| {
        if (pid == .string and pid.string.len > 0 and providerMetaForName(pid.string) != null) {
            provider_id = pid.string;
        }
    }
    try setProvider(a, d, provider_id);
    try applyModel(a, d, copilotFusionModelId(model_str), model_str);
    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "session.model", .value = model_str });
    try fields.append(a, .{ .dotted_path = "session.provider_id", .value = provider_id });
    const obs = try a.alloc(FileObservation, 1);
    obs[0] = .{ .path = db, .fields = try fields.toOwnedSlice(a) };
    d.raw.session_files = obs;
    try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = db, .field = "session.provider_id", .value = provider_id });
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = db, .field = "session.model", .value = model_str });
}

/// Zed desktop-editor detection — the agent panel's active model. Ladder:
/// 1. the per-thread store (`threads/threads.db`, a zstd-compressed JSON blob per thread): the newest thread whose `folder_paths` name the cwd is the active session, and its `model.provider`/`model.model` are the exact pair the session runs;
/// 2. the user settings' `agent.default_model` (`~/.config/zed/settings.json`, JSONC — comments and trailing commas are legal), the configured default when no thread record resolves a dim;
/// 3. the newest thread in the store when neither a cwd match nor the settings default resolved the dim.
/// The thread store needs the optional `sqlite3` CLI; unlike the other sqlite-backed harnesses, its absence is not fatal here — the settings file alone is a complete source, so the DB read simply yields nothing.
/// Partial detection is honest: a dim that doesn't resolve stays unset.
const ZedThreadModel = struct {
    provider: []const u8,
    model: []const u8,
    path: []const u8,
};

const ZedThreadModels = struct {
    matched: ?ZedThreadModel = null,
    newest: ?ZedThreadModel = null,
};

const ZedSettings = struct {
    path: []const u8,
    provider: []const u8 = "",
    model: []const u8 = "",
    /// `edit_predictions.allow_data_collection` — the persisted training-data toggle.
    /// `null` when the key is absent (nothing explicit to cite; the documented opt-in default still resolves the instance state),
    /// `data_collection_ambiguous` when it is present but not a bool (an artifact whose meaning cannot be mapped).
    data_collection: ?bool = null,
    data_collection_present: bool = false,
    data_collection_ambiguous: bool = false,
};

/// Zed's config dir: `%APPDATA%\Zed` on Windows, XDG first elsewhere (`~/.config/zed` on macOS/Linux).
fn zedConfigDir(a: std.mem.Allocator, env: *const std.process.Environ.Map, home: []const u8) !?[]const u8 {
    if (builtin.os.tag == .windows) {
        if (env.get("APPDATA")) |ad| {
            if (ad.len > 0) return try std.fmt.allocPrint(a, "{s}/Zed", .{ad});
        }
    }
    if (env.get("XDG_CONFIG_HOME")) |x| {
        if (x.len > 0) return try std.fmt.allocPrint(a, "{s}/zed", .{x});
    }
    if (home.len > 0) return try std.fmt.allocPrint(a, "{s}/.config/zed", .{home});
    return null;
}

/// Zed's data dir's thread store.
/// macOS uses Application Support even when XDG_DATA_HOME is exported (observed 2026-11-11: XDG_DATA_HOME pointed at ~/.local/share, but Zed wrote only ~/Library/Application Support/Zed),
/// so the platform-native location is tried before the XDG fallback; Windows uses `%LOCALAPPDATA%\Zed`, Linux the XDG data dir.
fn zedThreadsDbPath(a: std.mem.Allocator, env: *const std.process.Environ.Map, home: []const u8) !?[]const u8 {
    if (builtin.os.tag == .windows) {
        if (env.get("LOCALAPPDATA")) |la| {
            if (la.len > 0) return try std.fmt.allocPrint(a, "{s}/Zed/threads/threads.db", .{la});
        }
    }
    if (builtin.os.tag == .macos and home.len > 0) return try std.fmt.allocPrint(a, "{s}/Library/Application Support/Zed/threads/threads.db", .{home});
    if (env.get("XDG_DATA_HOME")) |xd| {
        if (xd.len > 0) return try std.fmt.allocPrint(a, "{s}/zed/threads/threads.db", .{xd});
    }
    if (home.len > 0) return try std.fmt.allocPrint(a, "{s}/.local/share/zed/threads/threads.db", .{home});
    return null;
}

/// strip `//` and `/* */` comments outside JSON strings (Zed's settings.json is JSONC).
fn zedStripComments(a: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_string = false;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (in_string) {
            try out.append(a, c);
            if (c == '\\' and i + 1 < data.len) {
                i += 1;
                try out.append(a, data[i]);
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
            try out.append(a, c);
            continue;
        }
        if (c == '/' and i + 1 < data.len) {
            if (data[i + 1] == '/') {
                i += 2;
                while (i < data.len and data[i] != '\n') : (i += 1) {}
                try out.append(a, '\n');
                continue;
            }
            if (data[i + 1] == '*') {
                i += 2;
                while (i + 1 < data.len and !(data[i] == '*' and data[i + 1] == '/')) : (i += 1) {}
                i += 1;
                continue;
            }
        }
        try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

/// drop trailing commas before `}`/`]` outside JSON strings (the other JSONC extension Zed's settings use).
fn zedStripTrailingCommas(a: std.mem.Allocator, data: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_string = false;
    var i: usize = 0;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (in_string) {
            try out.append(a, c);
            if (c == '\\' and i + 1 < data.len) {
                i += 1;
                try out.append(a, data[i]);
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
            try out.append(a, c);
            continue;
        }
        if (c == ',') {
            var j = i + 1;
            while (j < data.len and std.ascii.isWhitespace(data[j])) : (j += 1) {}
            if (j < data.len and (data[j] == '}' or data[j] == ']')) continue;
        }
        try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

fn zedParseJsonc(a: std.mem.Allocator, data: []const u8) ?std.json.Value {
    const no_comments = zedStripComments(a, data) catch return null;
    const clean = zedStripTrailingCommas(a, no_comments) catch return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, clean, .{}) catch return null;
    return parsed.value;
}

/// normalize path separators for comparison (Windows stores `\`, Zed may store either).
fn zedNormalizeSlashes(a: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try a.dupe(u8, s);
    for (out) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return out;
}

/// does `folders` (a bare path or a JSON array of paths) contain `cwd` as a whole path?
fn zedFolderMatches(a: std.mem.Allocator, cwd: []const u8, folders: []const u8) bool {
    if (cwd.len == 0 or folders.len == 0) return false;
    const cwd_n = zedNormalizeSlashes(a, cwd) catch return false;
    const folders_n = zedNormalizeSlashes(a, folders) catch return false;
    var from: usize = 0;
    while (std.mem.findPos(u8, folders_n, from, cwd_n)) |pos| {
        const end = pos + cwd_n.len;
        const before_ok = pos == 0 or folders_n[pos - 1] == '"' or folders_n[pos - 1] == '[' or folders_n[pos - 1] == ',' or std.ascii.isWhitespace(folders_n[pos - 1]);
        const after_ok = end == folders_n.len or folders_n[end] == '"' or folders_n[end] == ']' or folders_n[end] == ',' or std.ascii.isWhitespace(folders_n[end]);
        if (before_ok and after_ok) return true;
        from = pos + 1;
    }
    return false;
}

/// the active thread's model pair, plus the newest thread's as a last-resort fallback.
/// The metadata pass reads only ids + folder paths, so exactly the two candidate rows' data BLOBs are decompressed
/// (the `data` column is zstd-compressed JSON — `data_type = "zstd"` — read as hex so no binary passes through the text pipe).
fn zedThreadModels(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8) !ZedThreadModels {
    var result = ZedThreadModels{};
    const db = (try zedThreadsDbPath(a, env, home)) orelse return result;
    if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| return result;
    const meta_sql = "SELECT id, folder_paths FROM threads ORDER BY updated_at DESC LIMIT 64";
    const meta_out = kiloSqliteJson(a, io, db, meta_sql) catch return result; // sqlite3 absent/unreadable: the settings path still resolves the dims
    const parsed = std.json.parseFromSlice(std.json.Value, a, meta_out, .{}) catch return result;
    if (parsed.value != .array) return result;
    const cwd = std.process.currentPathAlloc(io, a) catch "";
    var matched_id: []const u8 = "";
    var newest_id: []const u8 = "";
    for (parsed.value.array.items) |row| {
        if (row != .object) continue;
        const id = jstr(row.object, "id") orelse continue;
        if (newest_id.len == 0) newest_id = id;
        if (matched_id.len == 0 and zedFolderMatches(a, cwd, jstr(row.object, "folder_paths") orelse "")) matched_id = id;
    }
    if (matched_id.len > 0) result.matched = try zedThreadBlobModel(a, io, db, matched_id);
    if (newest_id.len > 0 and !std.mem.eql(u8, newest_id, matched_id)) result.newest = try zedThreadBlobModel(a, io, db, newest_id);
    return result;
}

/// decode one thread row's model pair (null when the row/blob is absent or unparseable).
fn zedThreadBlobModel(a: std.mem.Allocator, io: std.Io, db: []const u8, id: []const u8) !?ZedThreadModel {
    const lit = try sqlStringLit(a, id);
    const sql = try std.fmt.allocPrint(a, "SELECT data_type, hex(data) FROM threads WHERE id = {s} LIMIT 1", .{lit});
    const out = kiloSqliteJson(a, io, db, sql) catch return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, out, .{}) catch return null;
    if (parsed.value != .array or parsed.value.array.items.len == 0) return null;
    const row = parsed.value.array.items[0];
    if (row != .object) return null;
    const data_type = jstr(row.object, "data_type") orelse "";
    const hex_data = jstr(row.object, "hex(data)") orelse return null;
    const bytes = try a.alloc(u8, hex_data.len / 2);
    const decoded = std.fmt.hexToBytes(bytes, hex_data) catch return null;
    const json_bytes: []const u8 = if (std.mem.eql(u8, data_type, "zstd")) blk: {
        var input: std.Io.Reader = .fixed(decoded);
        var z = std.compress.zstd.Decompress.init(&input, &.{}, .{});
        break :blk z.reader.allocRemaining(a, .limited64(64 << 20)) catch return null;
    } else if (std.mem.eql(u8, data_type, "json")) decoded else return null;
    const thread = std.json.parseFromSlice(std.json.Value, a, json_bytes, .{}) catch return null;
    if (thread.value != .object) return null;
    const model_obj = thread.value.object.get("model") orelse return null;
    if (model_obj != .object) return null;
    const model = jstr(model_obj.object, "model") orelse return null;
    if (model.len == 0) return null;
    return .{
        .provider = jstr(model_obj.object, "provider") orelse "",
        .model = model,
        .path = db,
    };
}

/// Zed's JSONC settings: the configured default agent model plus the edit-prediction training-data toggle.
/// `null` only when no settings file exists/parses; a file without `agent.default_model` still carries the training setting.
fn zedReadSettings(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8) !?ZedSettings {
    const dir = (try zedConfigDir(a, env, home)) orelse return null;
    const path = try std.fmt.allocPrint(a, "{s}/settings.json", .{dir});
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 22))) catch return null;
    const root = zedParseJsonc(a, data) orelse return null;
    if (root != .object) return null;
    var settings = ZedSettings{ .path = path };
    if (root.object.get("agent")) |agent| {
        if (agent == .object) {
            if (agent.object.get("default_model")) |dm| {
                if (dm == .object) {
                    if (jstr(dm.object, "provider")) |provider| settings.provider = provider;
                    if (jstr(dm.object, "model")) |model| settings.model = model;
                }
            }
        }
    }
    if (root.object.get("edit_predictions")) |ep| {
        if (ep == .object) {
            if (ep.object.get("allow_data_collection")) |adc| {
                settings.data_collection_present = true;
                if (adc == .bool) {
                    settings.data_collection = adc.bool;
                } else {
                    settings.data_collection_ambiguous = true;
                }
            }
        }
    }
    return settings;
}

fn detectZed(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    // 1. the active thread in the session store (a cwd-matched thread).
    const threads = try zedThreadModels(a, io, env, home);
    if (threads.matched) |sm| {
        if (sm.provider.len > 0) {
            try setProvider(a, d, sm.provider);
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = sm.path, .field = "model.provider", .value = sm.provider });
        }
        try applyModel(a, d, sm.model, sm.model);
        try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = sm.path, .field = "model.model", .value = sm.model });
        try appendZedFileObservation(a, d, sm.path, sm.provider, sm.model);
    }
    // 2. the settings default fills either dim the thread record left unset (and is the whole source when the thread store is unreadable),
    // plus the edit-prediction training-data toggle (the harness instance read).
    if (try zedReadSettings(a, io, env, home)) |settings| {
        var config_fields = std.ArrayList(FieldObservation).empty;
        if (settings.model.len > 0) {
            if (settings.provider.len > 0) try config_fields.append(a, .{ .dotted_path = "agent.default_model.provider", .value = settings.provider });
            try config_fields.append(a, .{ .dotted_path = "agent.default_model.model", .value = settings.model });
            if (d.provider_name == null and settings.provider.len > 0) {
                try setProvider(a, d, settings.provider);
                try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "config", .name = settings.path, .field = "agent.default_model.provider", .value = settings.provider });
            }
            if (d.model_name == null) {
                try applyModel(a, d, settings.model, settings.model);
                try addEvidenceClaim(a, d, .{ .dim = "model", .source = "config", .name = settings.path, .field = "agent.default_model.model", .value = settings.model });
            }
        }
        if (settings.data_collection) |allowed| {
            const raw: []const u8 = if (allowed) "true" else "false";
            // The toggle covers data collection for model training; the policy does not distinguish model types, so it mirrors across both axes.
            if (allowed) {
                d.harness_open_setting = "enabled";
                d.harness_closed_setting = "enabled";
            } else {
                d.harness_open_setting = "disabled";
                d.harness_closed_setting = "disabled";
            }
            try config_fields.append(a, .{ .dotted_path = "edit_predictions.allow_data_collection", .value = raw });
            try addEvidenceClaim(a, d, .{ .dim = "harness", .source = "config", .name = settings.path, .field = "edit_predictions.allow_data_collection", .value = raw });
        } else if (settings.data_collection_ambiguous) {
            // present but not a bool: an artifact exists whose meaning cannot be mapped (the zcode NOASSERTION precedent).
            d.harness_open_setting = "NOASSERTION";
            d.harness_closed_setting = "NOASSERTION";
        } else if (!settings.data_collection_present) {
            // Absent: the documented default is an opt-in toggle that is off, so no training-data collection is configured.
            // This is a read of the default, not a guess — the AI Privacy page says collection happens only after an explicit opt-in.
            d.harness_open_setting = "disabled";
            d.harness_closed_setting = "disabled";
        }
        if (config_fields.items.len > 0) try appendZedConfigObservation(a, d, settings.path, try config_fields.toOwnedSlice(a));
    }
    // 3. the newest thread overall when neither a cwd match nor the configured default resolved the pair.
    if (d.provider_name == null or d.model_name == null) {
        if (threads.newest) |sm| {
            if (d.provider_name == null and sm.provider.len > 0) {
                try setProvider(a, d, sm.provider);
                try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "session", .name = sm.path, .field = "model.provider", .value = sm.provider });
            }
            if (d.model_name == null) {
                try applyModel(a, d, sm.model, sm.model);
                try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = sm.path, .field = "model.model", .value = sm.model });
            }
            try appendZedFileObservation(a, d, sm.path, sm.provider, sm.model);
        }
    }
}

/// append a thread-store observation to raw.session_files (the copilot/session precedent).
fn appendZedFileObservation(a: std.mem.Allocator, d: *Detection, path: []const u8, provider: []const u8, model: []const u8) !void {
    var fields = std.ArrayList(FieldObservation).empty;
    if (provider.len > 0) try fields.append(a, .{ .dotted_path = "model.provider", .value = provider });
    try fields.append(a, .{ .dotted_path = "model.model", .value = model });
    const obs_slice = try a.alloc(FileObservation, 1);
    obs_slice[0] = .{ .path = path, .fields = try fields.toOwnedSlice(a) };
    var obs_list = std.ArrayList(FileObservation).empty;
    try obs_list.appendSlice(a, d.raw.session_files);
    try obs_list.append(a, obs_slice[0]);
    d.raw.session_files = try obs_list.toOwnedSlice(a);
}

/// append a settings-file observation to raw.config_files.
fn appendZedConfigObservation(a: std.mem.Allocator, d: *Detection, path: []const u8, fields: []const FieldObservation) !void {
    const obs_slice = try a.alloc(FileObservation, 1);
    obs_slice[0] = .{ .path = path, .fields = fields };
    var obs_list = std.ArrayList(FileObservation).empty;
    try obs_list.appendSlice(a, d.raw.config_files);
    try obs_list.append(a, obs_slice[0]);
    d.raw.config_files = try obs_list.toOwnedSlice(a);
}

/// fold a Freehand session config's transport field + `api_base` onto the canonical provider id it actually names.
/// `provider` is the transport (`openai-responses` | `openai-chat` | `anthropic` | `copilot`), not the provider: the endpoint
/// host is the identity (the providerForBaseUrl precedent — an OpenRouter preset records provider `openai-chat` with an
/// `openrouter.ai` base, a Gemini preset the same transport with `generativelanguage.googleapis.com`), so a known host wins.
/// A host no fold names falls back to the transport's own provider (`anthropic` → anthropic, `openai-responses` → openai,
/// `copilot` → github-copilot); `openai-chat` alone names no provider and resolves null (never-guess).
fn freehandProviderId(provider_field: []const u8, api_base: []const u8) ?[]const u8 {
    if (api_base.len > 0) {
        if (providerForBaseUrl(api_base)) |found| return found;
        if (std.mem.indexOf(u8, api_base, "generativelanguage.googleapis.com") != null) return "google";
        if (std.mem.indexOf(u8, api_base, "aiplatform.googleapis.com") != null) return "google-vertex";
        if (std.mem.indexOf(u8, api_base, "amazonaws.com") != null) return "amazon-bedrock";
        if (std.mem.indexOf(u8, api_base, ".ai.azure.com") != null) return "azure-foundry";
    }
    if (std.mem.eql(u8, provider_field, "anthropic")) return "anthropic";
    if (std.mem.eql(u8, provider_field, "openai-responses")) return "openai";
    if (std.mem.eql(u8, provider_field, "copilot")) return "github-copilot";
    return null;
}

/// Freehand detection (read-only). Ladder, most-specific first:
/// 1. `$FREEHAND_SESSION/config.json` — the running session's own config (`provider` transport, `model`, `api_base`), written
///    into the session directory at creation and reloaded per turn; FREEHAND_SESSION is set into every bash tool's env by the
///    runtime, so a live `identify` always finds it. The service-facing keys (`auth`, `api_key_env`) are never read or recorded.
/// 2. `$FREEHAND_HOME/config.json` (or `~/.freehand/config.json`) — the top-level `provider`/`model`/`api_base` mirror the
///    defaults new sessions copy, so an ancestry-only match (env stripped) still resolves the configured pair.
/// The provider dim folds via `freehandProviderId` (endpoint host first, then the transport); the Copilot transport's generic
/// `auto` selector folds to copilotfusion inside this session only (the detectCopilot precedent).
/// A missing/unreadable file or a null model leaves the dims unresolved (never-guess) — detection stays honest partial.
fn detectFreehand(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    const cwd_dir = std.Io.Dir.cwd();
    var path: ?[]const u8 = null;
    var from_session = false;
    if (env.get("FREEHAND_SESSION")) |sd| {
        if (sd.len > 0) {
            path = try std.fs.path.join(a, &.{ sd, "config.json" });
            from_session = true;
        }
    }
    if (path == null) {
        const fh_home = env.get("FREEHAND_HOME") orelse (if (home.len > 0) try std.fmt.allocPrint(a, "{s}/.freehand", .{home}) else return);
        if (fh_home.len == 0) return;
        path = try std.fs.path.join(a, &.{ fh_home, "config.json" });
    }
    const cfg_path = path.?;
    const data = cwd_dir.readFileAlloc(io, cfg_path, a, @fromBackingInt(@intCast(1 << 20))) catch return;
    defer a.free(data);
    const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object;

    const model = jstr(root, "model") orelse return;
    if (model.len == 0) return;
    const provider_field = jstr(root, "provider") orelse "";
    const api_base = jstr(root, "api_base") orelse "";

    var fields = std.ArrayList(FieldObservation).empty;
    defer fields.deinit(a);
    try fields.append(a, .{ .dotted_path = "model", .value = model });
    if (provider_field.len > 0) try fields.append(a, .{ .dotted_path = "provider", .value = provider_field });
    if (api_base.len > 0) try fields.append(a, .{ .dotted_path = "api_base", .value = api_base });
    const fields_slice = try fields.toOwnedSlice(a);
    if (from_session) {
        const obs = try a.alloc(FileObservation, 1);
        obs[0] = .{ .path = cfg_path, .fields = fields_slice };
        d.raw.session_files = obs;
    } else {
        const obs = try a.alloc(FileObservation, 1);
        obs[0] = .{ .path = cfg_path, .fields = fields_slice };
        d.raw.config_files = obs;
    }

    const prov = freehandProviderId(provider_field, api_base);
    if (prov) |pn| {
        try setProvider(a, d, pn);
        // the evidence value is the endpoint the provider was folded from when the host decided it, else the transport field itself.
        const host_decided = freehandProviderId("", api_base) != null;
        const ev_field: []const u8 = if (host_decided) "api_base" else "provider";
        const ev_value: []const u8 = if (host_decided) api_base else provider_field;
        if (ev_value.len > 0) {
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = if (from_session) "session" else "config", .name = cfg_path, .field = ev_field, .value = ev_value });
        }
    }
    const model_id = if (prov != null and std.mem.eql(u8, prov.?, "github-copilot")) copilotFusionModelId(model) else model;
    try applyModel(a, d, model_id, model);
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = if (from_session) "session" else "config", .name = cfg_path, .field = "model", .value = model });
}

/// the ladder: resolve one closed axis from its training value and its setting value.
/// Returns true (inactive — the conjunct passes), false (active — the conjunct fails), or null (undeterminable → the exit-9 nudge).
/// The worst case wins (maintainer rulings, 2026-09-09 and 2026-09-10): enforced outranks the setting (a settings artifact may only steer telemetry, so it cannot prove the training stopped); an enabled setting outranks every remaining training value (hard evidence beats a claim, including a false never); disabled passes below enforced; opt-in/opt-out with nothing readable resolve active (assume the toggle sits in the training branch); NOASSERTION or null resolve undeterminable.
fn resolveAxisClosed(training: ?[]const u8, setting: ?[]const u8) ?bool {
    if (training) |t| {
        if (std.mem.eql(u8, t, "enforced")) return false; // rung 1
    }
    if (setting) |s| {
        if (std.mem.eql(u8, s, "enabled")) return false; // rung 2
        if (std.mem.eql(u8, s, "disabled")) return true; // rung 3
        // NOASSERTION setting: an artifact exists but its meaning cannot be mapped — nothing readable; fall through to the training value
    }
    if (training) |t| {
        if (std.mem.eql(u8, t, "never")) return true; // rung 4
        if (std.mem.eql(u8, t, "opt-in") or std.mem.eql(u8, t, "opt-out")) return false; // rung 5
        // NOASSERTION training: researched, inconclusive → rung 6
    }
    return null; // rung 6: null training, or NOASSERTION training, with nothing readable
}

/// the per-entity deduction for the harness: a scandal fails first; else the ladder over the closed training and the closed setting.
/// The licence does NOT gate (ruling, 2026-09-10 — Grok Build is open licensed and still uploaded whole repositories): training, setting, and licence do not relate to each other, and `harness_license` is information only.
pub fn harnessReciprocityOf(d: *const Detection) ?bool {
    if (d.harness_reciprocity_scandal) return false;
    return resolveAxisClosed(d.harness_closed_training, d.harness_closed_setting);
}

/// the per-entity deduction for the provider: a scandal fails first; else the closed training alone.
/// A provider has NO readable setting (the shortcoming: provider toggles are server-enforced account state, and no harness mirrors them locally — the `--query-remote` future flag), so "nothing readable" is its permanent state and opt-in/opt-out resolve active.
pub fn providerReciprocityOf(d: *const Detection) ?bool {
    if (d.provider_reciprocity_scandal) return false;
    return resolveAxisClosed(d.provider_closed_training, null);
}

/// the per-entity deduction for the model: the openness of the weights gates first; an open model then resolves its closed training pair (a model has no setting, so its training pair resolves directly: enforced/opt-in/opt-out → active; never → inactive; NOASSERTION → undeterminable; null records no exception and does not block).
pub fn modelReciprocityOf(d: *const Detection) ?bool {
    const openness = d.model_openness orelse return null;
    if (std.mem.eql(u8, openness, "closed")) return false;
    // open-source | open-weight
    if (d.model_closed_training) |t| {
        if (std.mem.eql(u8, t, "enforced") or std.mem.eql(u8, t, "opt-in") or std.mem.eql(u8, t, "opt-out")) return false;
        if (std.mem.eql(u8, t, "NOASSERTION")) return null;
        // "never" → inactive (fall through to true)
    }
    return true;
}

/// tri-state determination for `d`, from the three per-entity deductions:
/// - any `false` → `.not_reciprocal` (exit 10 — a definitive fail outranks an unknown);
/// - else any `null` → `.unknown` (exit 9 — the data-incomplete nudge: get the value sourced);
/// - else `.reciprocal` (exit 0).
pub const Reciprocity = enum { reciprocal, not_reciprocal, unknown };

pub fn reciprocityOf(d: *const Detection) Reciprocity {
    const hr = harnessReciprocityOf(d);
    const pr = providerReciprocityOf(d);
    const mr = modelReciprocityOf(d);
    if (hr == false or pr == false or mr == false) return .not_reciprocal;
    if (hr == null or pr == null or mr == null) return .unknown;
    return .reciprocal;
}

/// Resolve the instance training states from the matched rule's static values when no per-harness instance read populated them —
/// per field, so a harness that reads only one dim still sources the other from its rule value.
/// The vocabulary is shared (`enforced | opt-in | opt-out | never | NOASSERTION | null`), so the static values copy verbatim;
/// the instance read wins because it was written first.
pub fn applyHarnessTraining(d: *Detection, rule: HarnessRule) void {
    if (d.harness_open_training == null) d.harness_open_training = rule.open_training;
    if (d.harness_closed_training == null) d.harness_closed_training = rule.closed_training;
}

/// the conservative boolean: all three per-entity deductions must be true; an undeterminable entity cannot be assumed reciprocal, so it yields false (the tri-state lives in the exit code and the three computed fields).
pub fn computeReciprocal(d: *const Detection) bool {
    return reciprocityOf(d) == .reciprocal;
}

// ============================================================================ reasons + remediation — the interpretation layer over the ladder

/// the canonical URLs the remediation actions refer to.
pub const contributing_url = "https://github.com/bevry-vibes/agent-detect/blob/main/CONTRIBUTING.md";
pub const policy_url = "https://github.com/bevry-vibes/skills/blob/main/policy.md";

/// the entity a reason is about.
pub const ReasonEntity = enum { harness, provider, model };

/// the reason registry — one code per distinct way a determination can fail or stall.
/// The exit-10 family (a definitive fail) classifies in the ladder's own rung order — scandal first, enforced outranking the setting, an enabled setting outranking every remaining training value, opt-in/opt-out with nothing readable resolving active (see `resolveAxisClosed`);
/// the exit-9 family (undeterminable — the value is unsourced, the nudge); the exit-8 family (the dim never resolved).
pub const ReasonCode = enum {
    // exit 10 — definitive fail
    harness_scandal,
    harness_closed_enforced,
    harness_setting_enabled,
    harness_closed_opt,
    provider_scandal,
    provider_closed_enforced,
    provider_closed_opt,
    model_closed,
    model_closed_enforced,
    model_closed_opt,
    // exit 9 — undeterminable
    harness_training_unsourced,
    provider_training_unsourced,
    model_openness_unknown,
    model_training_unsourced,
    // exit 8 — identity gap
    harness_unmatched,
    provider_unreadable,
    model_unreadable,
};

/// what a remediation action tells the consumer to do — the kinds are the contract (rendered kebab-case in JSON); the instruction prose is advisory.
pub const ActionKind = enum { fix_setting, switch_entity, preflight_combo, contribute_data, read_policy };

/// one remediation action: an imperative instruction, plus the runnable command and/or the canonical URL where either applies.
pub const Action = struct {
    kind: ActionKind,
    instruction: []const u8,
    command: ?[]const u8 = null,
    url: ?[]const u8 = null,
};

/// one judged value pair — carried inline in the reason so it reads self-contained without the raw block (`agent-detect found` owns the observation trail).
pub const ValuePair = struct { name: []const u8, value: []const u8 };

/// one reason: which entity, which code, the judged values, a one-sentence summary, the citable sources, and the remediation actions.
pub const Reason = struct {
    entity: ReasonEntity,
    code: ReasonCode,
    values: []const ValuePair = &.{},
    summary: []const u8,
    sources: []const []const u8 = &.{},
    actions: []const Action = &.{},
};

/// the shared preflight action — recipe mode is how a candidate combo is verified before any switch.
fn preflightAction() Action {
    return .{
        .kind = .preflight_combo,
        .instruction = "verify a candidate combo resolves reciprocal before switching",
        .command = "agent-detect check-reciprocal --harness=<id> --provider=<id> --model=<id>",
    };
}

/// the policy-reading action scandal reasons point at.
fn readPolicyAction() Action {
    return .{ .kind = .read_policy, .instruction = "read the policy for what reciprocity requires", .url = policy_url };
}

/// the canonical ids of same-dim rules whose own static reciprocity resolves true — never null/unknown (a suggestion is a claim), capped at five, stable table order.
/// Harness alternatives evaluate static rule values only (no instance setting is readable cross-harness) — the same semantics recipe mode applies.
pub fn reciprocalAlternativesFor(a: std.mem.Allocator, comptime entity: ReasonEntity, exclude: ?[]const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    switch (entity) {
        .harness => for (rulesForHarnesses) |r| {
            if (exclude != null and std.mem.eql(u8, r.name, exclude.?)) continue;
            var scratch = Detection{};
            scratch.harness_closed_training = r.closed_training;
            scratch.harness_reciprocity_scandal = r.reciprocity_scandal;
            if (harnessReciprocityOf(&scratch) == true and list.items.len < 5) try list.append(a, r.name);
        },
        .provider => for (rulesForProviders) |r| {
            if (exclude != null and std.mem.eql(u8, r.name, exclude.?)) continue;
            var scratch = Detection{};
            scratch.provider_closed_training = r.closed_training;
            scratch.provider_reciprocity_scandal = r.reciprocity_scandal;
            if (providerReciprocityOf(&scratch) == true and list.items.len < 5) try list.append(a, r.name);
        },
        .model => for (rulesForModels) |r| {
            if (exclude != null and std.mem.eql(u8, r.name, exclude.?)) continue;
            var scratch = Detection{};
            scratch.model_openness = r.openness;
            scratch.model_closed_training = r.closed_training;
            if (modelReciprocityOf(&scratch) == true and list.items.len < 5) try list.append(a, r.name);
        },
    }
    return list.toOwnedSlice(a);
}

/// the switch action for an entity that definitively fails — switching is the compliance path when no setting can fix it.
/// Alternatives, when available, ride the instruction as e.g. candidates (capped, rule-table-derived).
fn switchAction(a: std.mem.Allocator, subject: []const u8, alternatives: []const []const u8) !Action {
    const instruction = if (alternatives.len > 0)
        try std.fmt.allocPrint(a, "switch {s} to a reciprocal one to comply with the policy (e.g. {s})", .{ subject, try commaJoin(a, alternatives) })
    else
        try std.fmt.allocPrint(a, "switch {s} to a reciprocal one to comply with the policy", .{subject});
    return .{
        .kind = .switch_entity,
        .instruction = instruction,
    };
}

/// join with ", " — the alternatives render inside an instruction sentence.
fn commaJoin(a: std.mem.Allocator, items: []const []const u8) ![]u8 {
    return std.mem.join(a, ", ", items);
}

/// the shared contribute action — the dual reference is deliberate: `agent-detect found` gathers the evidence now (immediately runnable), CONTRIBUTING.md carries the submission workflow.
fn contributeAction(a: std.mem.Allocator, subject: []const u8) !Action {
    return .{
        .kind = .contribute_data,
        .instruction = try std.fmt.allocPrint(a, "{s} — gather evidence with `agent-detect found`, then open an issue or PR adding the sourced value", .{subject}),
        .command = "agent-detect found",
        .url = contributing_url,
    };
}

/// a one-pair `values` slice.
fn oneValuePair(a: std.mem.Allocator, name: []const u8, value: []const u8) ![]const ValuePair {
    const arr = try a.alloc(ValuePair, 1);
    arr[0] = .{ .name = name, .value = value };
    return arr;
}

/// a two-action `actions` slice.
fn twoActions(a: std.mem.Allocator, x: Action, y: Action) ![]const Action {
    const arr = try a.alloc(Action, 2);
    arr[0] = x;
    arr[1] = y;
    return arr;
}

/// the harness's policy reasons, in rung order — an entity that passes contributes nothing.
fn harnessReasons(a: std.mem.Allocator, d: *const Detection, list: *std.ArrayList(Reason)) !void {
    const label = d.harness_label orelse return;
    // the per-harness setting pointer when the rule carries one; otherwise the generic "in its settings" phrasing.
    const setting_hint: []const u8 = if (d.matched_rule) |r| (r.closed_setting_hint orelse "") else "";
    const setting_hint_with_lead: []const u8 = if (setting_hint.len > 0) try std.fmt.allocPrint(a, " — {s}", .{setting_hint}) else "";
    const t = d.harness_closed_training;
    const s = d.harness_closed_setting;
    const training_sources: []const []const u8 = if (d.matched_rule) |r| r.training_sources else &.{};
    if (d.harness_reciprocity_scandal) {
        try list.append(a, .{
            .entity = .harness,
            .code = .harness_scandal,
            .summary = try std.fmt.allocPrint(a, "the {s} harness is flagged with a reciprocity scandal (verified misconduct)", .{label}),
            .sources = if (d.matched_rule) |r| r.reciprocity_scandal_sources else d.raw.scandal_urls,
            .actions = try twoActions(a, try switchAction(a, "the harness", try reciprocalAlternativesFor(a, .harness, d.harness_name)), readPolicyAction()),
        });
        return;
    }
    if (t != null and std.mem.eql(u8, t.?, "enforced")) {
        try list.append(a, .{
            .entity = .harness,
            .code = .harness_closed_enforced,
            .values = try oneValuePair(a, "closed_training", t.?),
            .summary = try std.fmt.allocPrint(a, "the {s} harness trains on user data by default (closed_training = enforced)", .{label}),
            .sources = training_sources,
            .actions = try twoActions(a, try switchAction(a, "the harness", try reciprocalAlternativesFor(a, .harness, d.harness_name)), preflightAction()),
        });
        return;
    }
    if (s != null and std.mem.eql(u8, s.?, "enabled")) {
        try list.append(a, .{
            .entity = .harness,
            .code = .harness_setting_enabled,
            .values = try oneValuePair(a, "closed_setting", s.?),
            .summary = try std.fmt.allocPrint(a, "the {s} harness's data-sharing setting is enabled (closed_setting = enabled)", .{label}),
            .sources = training_sources,
            .actions = try twoActions(a, .{
                .kind = .fix_setting,
                .instruction = try std.fmt.allocPrint(a, "set the {s} harness's data-sharing/training setting to disabled (or never){s}, then re-run", .{ label, setting_hint_with_lead }),
            }, preflightAction()),
        });
        return;
    }
    if (s != null and std.mem.eql(u8, s.?, "disabled")) return; // rung 3 — the artifact turns the data use off; passes
    if (t != null and std.mem.eql(u8, t.?, "never")) return; // rung 4 — the verified claim stands
    if (t != null and (std.mem.eql(u8, t.?, "opt-in") or std.mem.eql(u8, t.?, "opt-out"))) {
        try list.append(a, .{
            .entity = .harness,
            .code = .harness_closed_opt,
            .values = try oneValuePair(a, "closed_training", t.?),
            .summary = try std.fmt.allocPrint(a, "the {s} harness may train on user data (closed_training = {s}) with no readable opt-out", .{ label, t.? }),
            .sources = training_sources,
            .actions = try twoActions(a, try switchAction(a, "the harness", try reciprocalAlternativesFor(a, .harness, d.harness_name)), preflightAction()),
        });
        return;
    }
    // rung 6 — NOASSERTION or null training with nothing readable: unsourced.
    try list.append(a, .{
        .entity = .harness,
        .code = .harness_training_unsourced,
        .values = if (t) |v| try oneValuePair(a, "closed_training", v) else &.{},
        .summary = try std.fmt.allocPrint(a, "the {s} harness's training posture is unsourced — the determination cannot be made", .{label}),
        .sources = training_sources,
        .actions = try twoActions(a, try contributeAction(a, try std.fmt.allocPrint(a, "the {s} harness rule lacks a sourced training posture", .{label})), preflightAction()),
    });
}

/// the provider's policy reasons, in rung order — a provider has no readable setting (see `providerReciprocityOf`), so the training value alone classifies.
fn providerReasons(a: std.mem.Allocator, d: *const Detection, list: *std.ArrayList(Reason)) !void {
    const label = d.provider_label orelse return;
    const t = d.provider_closed_training;
    if (d.provider_reciprocity_scandal) {
        try list.append(a, .{
            .entity = .provider,
            .code = .provider_scandal,
            .summary = try std.fmt.allocPrint(a, "the {s} provider is flagged with a reciprocity scandal (verified misconduct)", .{label}),
            .sources = d.raw.scandal_urls,
            .actions = try twoActions(a, try switchAction(a, "the provider", try reciprocalAlternativesFor(a, .provider, d.provider_name)), readPolicyAction()),
        });
        return;
    }
    if (t != null and std.mem.eql(u8, t.?, "enforced")) {
        try list.append(a, .{
            .entity = .provider,
            .code = .provider_closed_enforced,
            .values = try oneValuePair(a, "closed_training", t.?),
            .summary = try std.fmt.allocPrint(a, "the {s} provider trains on user data by default (closed_training = enforced)", .{label}),
            .sources = d.raw.provider_urls,
            .actions = try twoActions(a, try switchAction(a, "the provider", try reciprocalAlternativesFor(a, .provider, d.provider_name)), preflightAction()),
        });
        return;
    }
    if (t != null and std.mem.eql(u8, t.?, "never")) return;
    if (t != null and (std.mem.eql(u8, t.?, "opt-in") or std.mem.eql(u8, t.?, "opt-out"))) {
        try list.append(a, .{
            .entity = .provider,
            .code = .provider_closed_opt,
            .values = try oneValuePair(a, "closed_training", t.?),
            .summary = try std.fmt.allocPrint(a, "the {s} provider may train on user data (closed_training = {s}) with no readable opt-out", .{ label, t.? }),
            .sources = d.raw.provider_urls,
            .actions = try twoActions(a, try switchAction(a, "the provider", try reciprocalAlternativesFor(a, .provider, d.provider_name)), preflightAction()),
        });
        return;
    }
    try list.append(a, .{
        .entity = .provider,
        .code = .provider_training_unsourced,
        .values = if (t) |v| try oneValuePair(a, "closed_training", v) else &.{},
        .summary = try std.fmt.allocPrint(a, "the {s} provider's training posture is unsourced — the determination cannot be made", .{label}),
        .sources = d.raw.provider_urls,
        .actions = try twoActions(a, try contributeAction(a, try std.fmt.allocPrint(a, "the {s} provider rule lacks a sourced training posture", .{label})), preflightAction()),
    });
}

/// the model's policy reasons, in `modelReciprocityOf` order — the openness of the weights gates first.
fn modelReasons(a: std.mem.Allocator, d: *const Detection, list: *std.ArrayList(Reason)) !void {
    const label = d.model_label orelse return;
    const openness = d.model_openness orelse {
        const has_rule = if (d.model_name) |name| modelRuleForName(name) != null else false;
        const summary = if (has_rule)
            try std.fmt.allocPrint(a, "the {s} model's openness is unknown (its rule does not assert an openness)", .{label})
        else
            try std.fmt.allocPrint(a, "the {s} model is absent from the model rules — its openness is unknown", .{label});
        const contribution = if (has_rule)
            try std.fmt.allocPrint(a, "the {s} model rule does not assert an openness", .{label})
        else
            try std.fmt.allocPrint(a, "the {s} model is absent from the rule tables", .{label});
        try list.append(a, .{
            .entity = .model,
            .code = .model_openness_unknown,
            .summary = summary,
            .sources = d.raw.model_urls,
            .actions = try twoActions(a, try contributeAction(a, contribution), preflightAction()),
        });
        return;
    };
    if (std.mem.eql(u8, openness, "closed")) {
        try list.append(a, .{
            .entity = .model,
            .code = .model_closed,
            .values = try oneValuePair(a, "openness", openness),
            .summary = try std.fmt.allocPrint(a, "the {s} model has closed weights (openness = closed)", .{label}),
            .sources = d.raw.model_urls,
            .actions = try twoActions(a, try switchAction(a, "the model", try reciprocalAlternativesFor(a, .model, d.model_name)), preflightAction()),
        });
        return;
    }
    const t = d.model_closed_training;
    if (t != null and std.mem.eql(u8, t.?, "enforced")) {
        try list.append(a, .{
            .entity = .model,
            .code = .model_closed_enforced,
            .values = try oneValuePair(a, "closed_training", t.?),
            .summary = try std.fmt.allocPrint(a, "the {s} model's arrangement trains on user data by default (closed_training = enforced)", .{label}),
            .sources = d.raw.model_urls,
            .actions = try twoActions(a, try switchAction(a, "the model", try reciprocalAlternativesFor(a, .model, d.model_name)), preflightAction()),
        });
        return;
    }
    if (t != null and (std.mem.eql(u8, t.?, "opt-in") or std.mem.eql(u8, t.?, "opt-out"))) {
        try list.append(a, .{
            .entity = .model,
            .code = .model_closed_opt,
            .values = try oneValuePair(a, "closed_training", t.?),
            .summary = try std.fmt.allocPrint(a, "the {s} model's arrangement may train on user data (closed_training = {s}) with no readable opt-out", .{ label, t.? }),
            .sources = d.raw.model_urls,
            .actions = try twoActions(a, try switchAction(a, "the model", try reciprocalAlternativesFor(a, .model, d.model_name)), preflightAction()),
        });
        return;
    }
    if (t != null and std.mem.eql(u8, t.?, "NOASSERTION")) {
        try list.append(a, .{
            .entity = .model,
            .code = .model_training_unsourced,
            .values = try oneValuePair(a, "closed_training", t.?),
            .summary = try std.fmt.allocPrint(a, "the {s} model's training arrangement is unsourced — the determination cannot be made", .{label}),
            .sources = d.raw.model_urls,
            .actions = try twoActions(a, try contributeAction(a, try std.fmt.allocPrint(a, "the {s} model rule lacks a sourced training posture", .{label})), preflightAction()),
        });
        return;
    }
    // "never" or absent — no exception recorded; passes.
}

/// Derive the reasons for `d`'s determination state — pure, no I/O, one source of truth for the explain JSON and the compact stderr layer alike.
/// Identity gaps contribute the first unresolved dim only (the ladder is sequential — a later dim could not be attempted meaningfully before the earlier one resolved);
/// once identity is complete each entity contributes at most one policy reason, in harness → provider → model order.
pub fn reasonsFor(a: std.mem.Allocator, d: *const Detection) ![]Reason {
    var list: std.ArrayList(Reason) = .empty;
    if (d.harness_label == null) {
        try list.append(a, .{
            .entity = .harness,
            .code = .harness_unmatched,
            .summary = "no harness rule matched this session",
            .actions = try twoActions(a, preflightAction(), try contributeAction(a, "this harness is absent from the rule tables")),
        });
        return list.toOwnedSlice(a);
    }
    if (d.provider_label == null) {
        try list.append(a, .{
            .entity = .provider,
            .code = .provider_unreadable,
            .summary = try std.fmt.allocPrint(a, "the {s} harness matched but its provider dim did not resolve (no config or session read landed)", .{d.harness_label.?}),
            .actions = try twoActions(a, preflightAction(), try contributeAction(a, "this harness's provider is not being read correctly")),
        });
        return list.toOwnedSlice(a);
    }
    if (d.model_label == null) {
        try list.append(a, .{
            .entity = .model,
            .code = .model_unreadable,
            .summary = try std.fmt.allocPrint(a, "the {s} harness matched but its model dim did not resolve (no config or session read landed)", .{d.harness_label.?}),
            .actions = try twoActions(a, preflightAction(), try contributeAction(a, "this harness's model is not being read correctly")),
        });
        return list.toOwnedSlice(a);
    }
    try harnessReasons(a, d, &list);
    try providerReasons(a, d, &list);
    try modelReasons(a, d, &list);
    return list.toOwnedSlice(a);
}

/// one compact reason line (sans trailing newline): `  - {entity}: {summary} (see: agent-detect explain)`.
fn reasonCompactLine(a: std.mem.Allocator, r: Reason) ![]u8 {
    return std.fmt.allocPrint(a, "  - {s}: {s} (see: agent-detect explain)", .{ @tagName(r.entity), r.summary });
}

/// render the compact stderr layer — one line per reason, appended AFTER the byte-stable registry first line (never before it; the registry messages are the contract).
/// No action prose, no URLs here — the full remediation lives in `agent-detect explain`.
pub fn writeReasonsCompact(a: std.mem.Allocator, io: std.Io, reasons: []const Reason) !void {
    for (reasons) |r| {
        const line = try reasonCompactLine(a, r);
        writeErr(io, line);
        writeErr(io, "\n");
    }
}

/// the stderr an action would print for `d`'s state, as newline-split lines (trailing empty element dropped) — the fixture `.stderr` channels carry line arrays, never multiline strings.
/// `identify` stderr exists only on the exit-9 state (registry line + compact reason lines); `explain` stderr only on the non-reciprocal/non-unknown states (registry line alone — its stdout already carries the reasons);
/// `check_reciprocal` stderr on every state that prints stderr (8/9/10: registry line + compact reason lines — exactly what runAction prints), null on the clean reciprocal state.
pub fn stderrLinesFor(a: std.mem.Allocator, d: *const Detection, comptime which: enum { identify, explain, check_reciprocal }) !?[]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    switch (which) {
        .identify => {
            if (d.harness_label == null or d.provider_label == null or d.model_label == null) {
                // the data action's exit-8 shape: registry line + compact reasons (the gate order in runAction).
                try lines.append(a, try unableToDetectLine(a, d.harness_id, d.provider_id, d.model_id));
                for (try reasonsFor(a, d)) |r| try lines.append(a, try reasonCompactLine(a, r));
            } else if (reciprocityOf(d) == .unknown) {
                try lines.append(a, std.mem.trimEnd(u8, MSG_AGENT_DATA_INCOMPLETE, "\n"));
                for (try reasonsFor(a, d)) |r| try lines.append(a, try reasonCompactLine(a, r));
            } else return null;
        },
        .explain => {
            switch (explainStateOf(d)) {
                .reciprocal => return null,
                .unknown => try lines.append(a, std.mem.trimEnd(u8, MSG_AGENT_DATA_INCOMPLETE, "\n")),
                .not_reciprocal => try lines.append(a, std.mem.trimEnd(u8, MSG_REQUIREMENT_FAILED, "\n")),
                .undetectable => {
                    try lines.append(a, try unableToDetectLine(a, d.harness_id, d.provider_id, d.model_id));
                },
            }
        },
        .check_reciprocal => {
            if (d.harness_label == null or d.provider_label == null or d.model_label == null) {
                // the shared identity gate fires before the verdict (runAction's gate order) — the exit-8 shape: registry line + compact reasons.
                try lines.append(a, try unableToDetectLine(a, d.harness_id, d.provider_id, d.model_id));
                for (try reasonsFor(a, d)) |r| try lines.append(a, try reasonCompactLine(a, r));
            } else switch (reciprocityOf(d)) {
                .reciprocal => return null,
                .unknown => {
                    try lines.append(a, std.mem.trimEnd(u8, MSG_AGENT_DATA_INCOMPLETE, "\n"));
                    for (try reasonsFor(a, d)) |r| try lines.append(a, try reasonCompactLine(a, r));
                },
                .not_reciprocal => {
                    try lines.append(a, std.mem.trimEnd(u8, MSG_REQUIREMENT_FAILED, "\n"));
                    for (try reasonsFor(a, d)) |r| try lines.append(a, try reasonCompactLine(a, r));
                },
            }
        },
    }
    return try lines.toOwnedSlice(a);
}

/// the stdout verdict the `check-reciprocal` action prints for `d`'s determination — `"is reciprocal"` / `"not reciprocal"`;
/// null on the stderr-only states (identity-incomplete/exit 8 and unknown/exit 9 print no stdout).
pub fn checkReciprocalVerdict(d: *const Detection) ?[]const u8 {
    if (d.harness_label == null or d.provider_label == null or d.model_label == null) return null;
    return switch (reciprocityOf(d)) {
        .reciprocal => "is reciprocal",
        .not_reciprocal => "not reciprocal",
        .unknown => null,
    };
}

/// the exit-8 registry line as an owned string (sans trailing newline): `unable to detect unspecified agent (harness = "<id>", provider = null, model = null)`.
fn unableToDetectLine(a: std.mem.Allocator, h: ?[]const u8, p: ?[]const u8, m: ?[]const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, MSG_UNABLE_TO_DETECT_PREFIX);
    try buf.appendSlice(a, "(harness = ");
    try appendIdOrNull(a, &buf, h);
    try buf.appendSlice(a, ", provider = ");
    try appendIdOrNull(a, &buf, p);
    try buf.appendSlice(a, ", model = ");
    try appendIdOrNull(a, &buf, m);
    try buf.appendSlice(a, ")");
    return buf.toOwnedSlice(a);
}

/// append `"<id>"` or bare `null` to `buf`.
fn appendIdOrNull(a: std.mem.Allocator, buf: *std.ArrayList(u8), id: ?[]const u8) !void {
    if (id) |s| {
        try buf.append(a, '"');
        try buf.appendSlice(a, s);
        try buf.append(a, '"');
    } else {
        try buf.appendSlice(a, "null");
    }
}

/// the explain state — the tri-state determination plus the identity-gap state the data actions gate on.
pub const ExplainState = enum { reciprocal, not_reciprocal, unknown, undetectable };

/// the determination state for `explain`: identity incomplete → `.undetectable`; else the tri-state `reciprocityOf`.
pub fn explainStateOf(d: *const Detection) ExplainState {
    if (d.harness_label == null or d.provider_label == null or d.model_label == null) return .undetectable;
    return switch (reciprocityOf(d)) {
        .reciprocal => .reciprocal,
        .not_reciprocal => .not_reciprocal,
        .unknown => .unknown,
    };
}

/// kebab-case a zig enum tag name for the JSON surface (`not_reciprocal` → `not-reciprocal`).
fn tagKebab(a: std.mem.Allocator, tag: []const u8) ![]const u8 {
    const out = try a.dupe(u8, tag);
    for (out) |*c| {
        if (c.* == '_') c.* = '-';
    }
    return out;
}

/// build the explain report — `{state, identity:{harness,provider,model}, reasons[]}` (identity carries the canonical ids only, no agent_id — it stays derivable from the trio).
/// The reasons layer is the same `reasonsFor` output the compact stderr renderer uses; actions carry kind/instruction plus the runnable command and/or canonical url.
pub fn buildExplain(a: std.mem.Allocator, d: *const Detection, reasons: []const Reason) !std.json.Value {
    const V = std.json.Value;
    var root: V = .{ .object = .empty };
    try root.object.put(a, "state", .{ .string = try tagKebab(a, @tagName(explainStateOf(d))) });
    var identity: V = .{ .object = .empty };
    try identity.object.put(a, "harness", optStringValue(a, d.harness_id));
    try identity.object.put(a, "provider", optStringValue(a, d.provider_id));
    try identity.object.put(a, "model", optStringValue(a, d.model_id));
    try root.object.put(a, "identity", identity);
    var r_arr: V = .{ .array = std.json.Array.init(a) };
    for (reasons) |r| {
        var r_obj: V = .{ .object = .empty };
        try r_obj.object.put(a, "entity", .{ .string = try tagKebab(a, @tagName(r.entity)) });
        try r_obj.object.put(a, "code", .{ .string = try tagKebab(a, @tagName(r.code)) });
        if (r.values.len > 0) {
            var v_arr: V = .{ .array = std.json.Array.init(a) };
            for (r.values) |vp| {
                var v_obj: V = .{ .object = .empty };
                try v_obj.object.put(a, "name", .{ .string = vp.name });
                try v_obj.object.put(a, "value", .{ .string = vp.value });
                try v_arr.array.append(v_obj);
            }
            try r_obj.object.put(a, "values", v_arr);
        }
        try r_obj.object.put(a, "summary", .{ .string = r.summary });
        if (r.sources.len > 0) try r_obj.object.put(a, "sources", stringListValue(a, r.sources));
        if (r.actions.len > 0) {
            var a_arr: V = .{ .array = std.json.Array.init(a) };
            for (r.actions) |act| {
                var a_obj: V = .{ .object = .empty };
                try a_obj.object.put(a, "kind", .{ .string = try tagKebab(a, @tagName(act.kind)) });
                try a_obj.object.put(a, "instruction", .{ .string = act.instruction });
                if (act.command) |cmd| try a_obj.object.put(a, "command", .{ .string = cmd });
                if (act.url) |u| try a_obj.object.put(a, "url", .{ .string = u });
                try a_arr.array.append(a_obj);
            }
            try r_obj.object.put(a, "actions", a_arr);
        }
        try r_arr.array.append(r_obj);
    }
    try root.object.put(a, "reasons", r_arr);
    return root;
}

/// The detection report is a JSON object assembled from:
/// - `buildCooked` — the shape-stable 29-field canonical object, grouped by entity (harness / provider / model / agent).
/// The `trailer` field was removed so the identify output no longer carries it (fixture channels persist both trailer variants as separate keys).
/// - `buildRaw` — the shapeless raw observations object (dev binary only), whose top-level keys identify source evidence.
/// The released binary's `identify` action serializes `buildCooked` at the root; the dev binary's fixture files embed it as `outputs.identify` alongside the trailer variants and (for captures) the raw block.
/// Extract the user's home directory once so we can redact it from every emitted string — fixtures must be portable across machines.
/// `home` is empty when neither USERPROFILE nor HOME is set, in which case redactHome is a no-op for the literal-path branch.
pub fn reporterHome(env: *const std.process.Environ.Map) []const u8 {
    return env.get("USERPROFILE") orelse (env.get("HOME") orelse "");
}

/// Build the canonical identification object (29 fields, grouped by entity). Returns a heap-allocated `std.json.Value` the caller owns.
/// The setting fields (`*_setting`) are null-as-absent: absent when unset. The scandal flags (`*_reciprocity_scandal`) emit explicit booleans — the false state must be visible, not inferred from absence (ruling, 2026-09-21). The computed `*_reciprocity` fields emit true, false, or null.
pub fn buildCooked(a: std.mem.Allocator, d: *const Detection) !std.json.Value {
    const V = std.json.Value;
    // Each canonical field is `?[]const u8` (or `?bool`).
    // Use a small helper to emit `null` when absent so partial-detection fixtures read as `null`, not `""`.
    // The previous shape serialized nulls as empty strings, which made `harness_license: ""` indistinguishable from a project that actually has an empty-string SPDX license.
    var canonical: V = .{ .object = .empty };
    try canonical.object.put(a, "harness_label", optStringValue(a, d.harness_label));
    try canonical.object.put(a, "harness_short_title", optStringValue(a, d.harness_short_title));
    try canonical.object.put(a, "harness_name", optStringValue(a, d.harness_name));
    try canonical.object.put(a, "harness_id", optStringValue(a, d.harness_id));
    try canonical.object.put(a, "harness_license", optStringValue(a, d.harness_license));
    try canonical.object.put(a, "harness_open_training", optStringValue(a, d.harness_open_training));
    try canonical.object.put(a, "harness_closed_training", optStringValue(a, d.harness_closed_training));
    if (d.harness_open_setting) |v| try canonical.object.put(a, "harness_open_setting", .{ .string = v });
    if (d.harness_closed_setting) |v| try canonical.object.put(a, "harness_closed_setting", .{ .string = v });
    try canonical.object.put(a, "harness_reciprocity_scandal", .{ .bool = d.harness_reciprocity_scandal });
    try canonical.object.put(a, "harness_reciprocity", optBoolValue(d.harness_reciprocity));
    try canonical.object.put(a, "provider_label", optStringValue(a, d.provider_label));
    try canonical.object.put(a, "provider_name", optStringValue(a, d.provider_name));
    try canonical.object.put(a, "provider_id", optStringValue(a, d.provider_id));
    try canonical.object.put(a, "provider_closed_training", optStringValue(a, d.provider_closed_training));
    try canonical.object.put(a, "provider_open_training", optStringValue(a, d.provider_open_training));
    try canonical.object.put(a, "provider_reciprocity_scandal", .{ .bool = d.provider_reciprocity_scandal });
    try canonical.object.put(a, "provider_reciprocity", optBoolValue(d.provider_reciprocity));
    try canonical.object.put(a, "model_label", optStringValue(a, d.model_label));
    try canonical.object.put(a, "model_short_title", optStringValue(a, d.model_short_title));
    try canonical.object.put(a, "model_name", optStringValue(a, d.model_name));
    try canonical.object.put(a, "model_id", optStringValue(a, d.model_id));
    try canonical.object.put(a, "model_openness", optStringValue(a, d.model_openness));
    try canonical.object.put(a, "model_open_training", optStringValue(a, d.model_open_training));
    try canonical.object.put(a, "model_closed_training", optStringValue(a, d.model_closed_training));
    try canonical.object.put(a, "model_license", optStringValue(a, d.model_license));
    try canonical.object.put(a, "model_reciprocity", optBoolValue(d.model_reciprocity));
    // agent id is composed of the three sub-ids above; emitted in the model block (after model_reciprocity) so the canonical block reads harness → provider → model → agent.
    try canonical.object.put(a, "agent_id", optStringValue(a, d.agent_id));
    // `reciprocal` is `?bool` in Detection but the JSON output uses `null` for "not computed" — V has no `?bool` so we unbox manually.
    if (d.reciprocal) |r| {
        try canonical.object.put(a, "reciprocal", .{ .bool = r });
    } else {
        try canonical.object.put(a, "reciprocal", .null);
    }
    return canonical;
}

/// Build a commit-trailer line for `d` with the given keyword (e.g. `Co-authored-by` / `Assisted-by`), or `null` when the identity is incomplete (any of harness_label / model_label / agent_id null).
/// Output format: `{keyword}: {harness_label} · {model_label} <{agent_id}@local>` — the `·` is a middle-dot separator, not a hyphen; the email local (machine-readable side) uses `-`.
pub fn buildTrailerLine(a: std.mem.Allocator, d: *const Detection, keyword: []const u8) !?[]u8 {
    if (d.harness_label == null or d.model_label == null or d.agent_id == null) return null;
    return @as(?[]u8, try std.fmt.allocPrint(
        a,
        "{s}: {s} · {s} <{s}@local>",
        .{ keyword, d.harness_label.?, d.model_label.?, d.agent_id.? },
    ));
}

/// emit the slim released JSON report (canonical fields at the root, no `raw` block) into `buf`. The `identify` action uses this directly.
pub fn buildJson(a: std.mem.Allocator, d: *const Detection, buf: *std.ArrayList(u8)) !void {
    const cooked = try buildCooked(a, d);
    const json_bytes = try std.json.Stringify.valueAlloc(a, cooked, .{ .whitespace = .indent_2 });
    defer a.free(json_bytes);
    try buf.appendSlice(a, json_bytes);
    try buf.appendSlice(a, "\n");
}

/// emit one compact canonical JSON object per line, for the multi-agent modes.
pub fn buildJsonLine(a: std.mem.Allocator, d: *const Detection, buf: *std.ArrayList(u8)) !void {
    const cooked = try buildCooked(a, d);
    const json_bytes = try std.json.Stringify.valueAlloc(a, cooked, .{});
    defer a.free(json_bytes);
    try buf.appendSlice(a, json_bytes);
    try buf.append(a, '\n');
}

/// convert `[]const []const u8` into a `std.json.Value` array of strings.
pub fn stringListValue(a: std.mem.Allocator, items: []const []const u8) std.json.Value {
    var arr: std.json.Value = .{ .array = std.json.Array.init(a) };
    errdefer arr.array.deinit();
    for (items) |s| {
        arr.array.append(.{ .string = s }) catch return arr;
    }
    return arr;
}

/// convert `?[]const u8` into a JSON `null` or string.
/// Heap-allocates the inner buffer only when the value is present (null leaves the arena untouched).
/// On out-of-memory, falls back to JSON `null`.
pub fn optStringValue(a: std.mem.Allocator, opt: ?[]const u8) std.json.Value {
    if (opt) |v| {
        if (v.len == 0) return .{ .string = "" };
        const copy = a.dupe(u8, v) catch return .null;
        return .{ .string = copy };
    }
    return .null;
}

/// convert `?bool` into a JSON `null`, `true`, or `false` (the computed per-entity reciprocity fields).
pub fn optBoolValue(opt: ?bool) std.json.Value {
    return if (opt) |b| .{ .bool = b } else .null;
}

/// strictly alphanumeric form of the current platform — just the OS name, no arch (e.g. `darwin`, `linux`, `windows`).
/// Computed at compile time from `builtin.target` so it's free.
/// macOS is remapped to `darwin` to match the conventional platform name (the `builtin.target.os.tag` is `.macos` but the conventional name is "darwin" — we want one canonical name for fixtures).
/// Arch is dropped because the same fixture JSON is valid on all archs of a given OS; the platform id only differentiates OS.
pub fn platformId() []const u8 {
    return switch (builtin.target.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => "darwin",
        else => @tagName(builtin.target.os.tag),
    };
}

/// which of the three detection dims actually populated `d`'s canonical fields (harness_id / provider_id / model_id non-null).
pub fn detectedDims(a: std.mem.Allocator, d: *const Detection) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (d.harness_id != null) try list.append(a, "harness");
    if (d.provider_id != null) try list.append(a, "provider");
    if (d.model_id != null) try list.append(a, "model");
    return list.toOwnedSlice(a);
}

/// build the DECLARED raw object — the from-identity channel's declared channel (ruling, 2026-09-21).
/// A declared fixture observed nothing, so the instance-only fields (platform_id, harness_version, process_lineage, evidence) stay absent — the worker's own lineage would be fiction.
/// What the rules assert is exactly what ships: `detectable`/`detected` plus the four source arrays backing every rule-derived identify field (resolveRecipe populates all six).
pub fn buildDeclaredRaw(a: std.mem.Allocator, d: *const Detection) !std.json.Value {
    const V = std.json.Value;
    var raw: V = .{ .object = .empty };
    try raw.object.put(a, "detectable", stringListValue(a, d.detectable));
    try raw.object.put(a, "detected", stringListValue(a, try detectedDims(a, d)));
    try raw.object.put(a, "harness-urls", stringListValue(a, d.raw.harness_urls));
    try raw.object.put(a, "provider-urls", stringListValue(a, d.raw.provider_urls));
    try raw.object.put(a, "model-urls", stringListValue(a, d.raw.model_urls));
    try raw.object.put(a, "scandal-urls", stringListValue(a, d.raw.scandal_urls));
    return raw;
}

/// build the raw observations object (the `found` action's payload; the dev fixture channels embed it under the legacy `raw` key).
/// Top-level keys: `platform_id`, then `harness_version` (the live version snapshot — null when not yet knowable; only emitted for the capture path or when a value is present), then the `detectable` + `detected` dimension arrays adjacent to it, then the shapeless runtime observations.
/// Returns a heap-allocated `std.json.Value`; the caller owns it.
pub fn buildRaw(a: std.mem.Allocator, io: std.Io, d: *const Detection, env: *const std.process.Environ.Map, hver: ?[]const u8, comptime emit_hver_always: bool) !std.json.Value {
    const V = std.json.Value;
    const home = reporterHome(env);
    // the agent's project dir — its cwd/pwd. Evidence paths rooted there (project-local session stores, per-project config) are redacted to `<project>` so fixtures stay portable.
    const project = std.process.currentPathAlloc(io, a) catch "";
    var raw: V = .{ .object = .empty };
    // platform id (compile-time constant) is emitted as a top-level raw key so a maintainer reading a fixture knows which platform it was captured on, even before they read the canonical `agent_id` (which is also platform-tagged via the `fixture_id` filename).
    try raw.object.put(a, "platform_id", .{ .string = platformId() });
    // harness_version — the live version snapshot of the agent, right after platform_id.
    // The capture path always emits it (null when the agent's version is not yet knowable); the standalone `found` action only emits it when a value is present.
    if (emit_hver_always or hver != null) {
        try raw.object.put(a, "harness_version", optStringValue(a, hver));
    }
    // `detectable` — the dims this run's ladder/recipe *could* resolve; `detected` — the subset that actually landed in the canonical fields.
    // Emitted adjacent to each other so a reader instantly sees what the fixture claims without scanning the canonical fields.
    try raw.object.put(a, "detectable", stringListValue(a, d.detectable));
    try raw.object.put(a, "detected", stringListValue(a, try detectedDims(a, d)));
    // The `env` object and per-file config/session objects were dropped from the raw block (decision #4 — raw slimming): the evidence section below documents the sources that informed each canonical deduction, so the raw observations are not duplicated verbatim.
    // `RawObservation.env_vars` / `config_files` / `session_files` are still populated internally (detection + the redaction decision in the evidence block rely on them); they just never reach the JSON.

    // process_lineage — always present so a maintainer reading the fixture sees "no process info" rather than absence.
    // The array is ordered most-immediate first (index 0 = the running agent-detect, index 1 = its parent, etc.).
    {
        var lineage: V = .{ .array = std.json.Array.init(a) };
        for (d.raw.process_lineage) |entry_obs| {
            var entry: V = .{ .object = .empty };
            try entry.object.put(a, "pid", .{ .integer = entry_obs.pid });
            try entry.object.put(a, "name", .{ .string = entry_obs.name });
            try lineage.array.append(entry);
        }
        try raw.object.put(a, "process_lineage", lineage);
    }

    // *-urls arrays + static rule declarations
    try raw.object.put(a, "harness-urls", stringListValue(a, d.raw.harness_urls));
    try raw.object.put(a, "provider-urls", stringListValue(a, d.raw.provider_urls));
    try raw.object.put(a, "model-urls", stringListValue(a, d.raw.model_urls));
    // the scandal citations of the matched rules — the "like licences" convention (a flagged rule always carries its sources).
    try raw.object.put(a, "scandal-urls", stringListValue(a, d.raw.scandal_urls));
    // decision #11 — evidence claims, one per detected dim, pinning the attribution chain (source present in raw + value matching the canonical dim).
    // `from-identity` fixtures carry an empty array.
    // Env-source claims on non-allowlisted env vars emit the literal `"<redacted>"` for `value` (decision #3) — the value the detector read was secret-shaped and must not be written to disk;
    // the claim still records the dim/source/name so the attribution chain stays audit-trailable.
    {
        var ev_arr: V = .{ .array = std.json.Array.init(a) };
        for (d.raw.evidence) |claim| {
            var c_obj: V = .{ .object = .empty };
            try c_obj.object.put(a, "dim", .{ .string = claim.dim });
            try c_obj.object.put(a, "source", .{ .string = claim.source });
            try c_obj.object.put(a, "name", .{ .string = try redactPaths(a, claim.name, project, home) });
            if (claim.field) |fld| {
                try c_obj.object.put(a, "field", .{ .string = fld });
            }
            if (claim.value) |val| {
                const emitted = if (std.mem.eql(u8, claim.source, "env") and !envValueAllowed(claim.name))
                    "<redacted>"
                else
                    try redactPaths(a, val, project, home);
                try c_obj.object.put(a, "value", .{ .string = emitted });
            }
            try ev_arr.array.append(c_obj);
        }
        try raw.object.put(a, "evidence", ev_arr);
    }
    return raw;
}

/// substitute a literal path prefix with a replacement token.
/// A match is only honored when the prefix is followed by a path separator (`/` or `\`) or end-of-string, so a project at `/Users/foo/proj` never matches `/Users/foo/proj2`.
/// A backslash boundary is consumed and re-emitted as `/` so the token joins the remainder with a forward slash.
/// The input string is returned untouched when nothing matches; otherwise a fresh allocation is returned.
fn redactPathPrefix(a: std.mem.Allocator, s: []const u8, prefix: []const u8, replacement: []const u8) ![]const u8 {
    if (s.len == 0 or prefix.len == 0) return s;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    var found = false;
    while (i < s.len) {
        if (i + prefix.len <= s.len and
            std.mem.eql(u8, s[i..][0..prefix.len], prefix))
        {
            const after = i + prefix.len;
            const boundary = after == s.len or s[after] == '/' or s[after] == '\\';
            if (boundary) {
                try out.appendSlice(a, replacement);
                if (after < s.len and s[after] == '\\') {
                    try out.append(a, '/');
                    i = after + 1;
                } else {
                    i = after;
                }
                found = true;
                continue;
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    if (!found) {
        out.deinit(a);
        return s;
    }
    return out.toOwnedSlice(a);
}

/// replace the user's home directory and shell interpolations with `<home>` in a string so fixture output is portable across machines. Handles:
///   - `$HOME` and `${HOME}` (must be followed by non-identifier char)
///   - `~/` and `~` (only at start of string)
/// - the literal home path (`/Users/foo`, `C:\Users\foo` etc., only when followed by a path separator (`/` or `\`) or end-of-string to avoid matching `/Users/fooella`)
/// The input string is left untouched when it contains no home references; otherwise a fresh allocation is returned.
pub fn redactHome(a: std.mem.Allocator, s: []const u8, home: []const u8) ![]const u8 {
    if (s.len == 0) return s;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        // ${HOME} interpolation
        if (i + 7 <= s.len and std.mem.eql(u8, s[i..][0..7], "${HOME}")) {
            try out.appendSlice(a, "<home>");
            i += 7;
            continue;
        }
        // $HOME interpolation — must be followed by non-identifier char (avoids matching $HOMEBREW_REPOSITORY etc.)
        if (i + 5 <= s.len and std.mem.eql(u8, s[i..][0..5], "$HOME")) {
            const after = i + 5;
            const next = if (after < s.len) s[after] else 0;
            const word_boundary = after == s.len or
                (!std.ascii.isAlphanumeric(next) and next != '_');
            if (word_boundary) {
                try out.appendSlice(a, "<home>");
                i = after;
                continue;
            }
        }
        // ~/ at start of string (tilde expansion)
        if (i == 0 and s.len >= 2 and s[0] == '~' and s[1] == '/') {
            try out.appendSlice(a, "<home>");
            i += 1; // consume `~`; the `/` is appended in the next iteration
            continue;
        }
        // ~ alone at start
        if (i == 0 and s.len == 1 and s[0] == '~') {
            try out.appendSlice(a, "<home>");
            i += 1;
            continue;
        }
        // literal home path — followed by `/`, `\`, or end of string (a backslash boundary is consumed and re-emitted as `/`)
        if (home.len > 0 and i + home.len <= s.len and
            std.mem.eql(u8, s[i..][0..home.len], home))
        {
            const after = i + home.len;
            const boundary = after == s.len or s[after] == '/' or s[after] == '\\';
            if (boundary) {
                try out.appendSlice(a, "<home>");
                if (after < s.len and s[after] == '\\') {
                    try out.append(a, '/');
                    i = after + 1;
                } else {
                    i = after;
                }
                continue;
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// re-emit a string with every `\` as `/` (Windows path separators in fixture evidence read consistently as forward slashes).
/// Takes ownership of `s` (a heap allocation): it is released when a new string is built, and ownership of `s` itself is returned when it holds no backslashes.
fn slashifyOwned(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (s.len == 0 or std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (s) |c| try out.append(a, if (c == '\\') '/' else c);
    a.free(s);
    return out.toOwnedSlice(a);
}

/// redact the agent's project directory (its cwd/pwd) with `<project>`, then apply the `redactHome` home rules, so fixture evidence is portable across machines.
/// The project path is substituted first — project paths usually sit under the home dir, so a home pass first would leave `<home>/Projects/...` behind.
/// Remaining Windows separators are normalized to `/`.
/// An empty `project` skips the project pass.
pub fn redactPaths(a: std.mem.Allocator, s: []const u8, project: []const u8, home: []const u8) ![]const u8 {
    var p: []const u8 = s;
    if (project.len > 0) {
        const pp = try redactPathPrefix(a, s, project, "<project>");
        if (pp.ptr != s.ptr) {
            p = pp;
            const h = try redactHome(a, pp, home);
            a.free(pp);
            return slashifyOwned(a, h);
        }
    }
    const h = try redactHome(a, p, home);
    return slashifyOwned(a, h);
}

// ============================================================================ output

pub const aboutHelp =
    \\ABOUT:
    \\Infer the harness, provider, and model of the current agent session, and query the rule registry that decides identity and reciprocity.
    \\
    \\
;

pub const usageHelp =
    \\USAGE:
    \\`agent-detect [...options] <action> [...arguments]`
    \\
    \\
;

pub const optionsHelp =
    \\OPTIONS:
    \\--help | -h | help
    \\    Show this help information.
    \\--version | -V | version
    \\    Print the agent-detect version.
    \\
    \\ACTIONS:
    \\
;

pub const identifyAction =
    \\& identify [...dims] [...modes]
    \\    Print the canonical detection report as JSON: harness, provider, model, policy fields, and the resolved agent id.
    \\
    \\
;

pub const foundAction =
    \\& found [...dims]
    \\    Print what the detection ladder observed, as JSON. Emits the observation trail even when identity is incomplete (the exit status mirrors the state).
    \\
    \\
;

pub const explainAction =
    \\& explain [...dims]
    \\    Print why the determination resolved as it did: per-entity reasons, judged values, sources, and remediation actions, as JSON.
    \\
    \\
;

pub const trailerAction =
    \\& trailer <type:co-author|assisted-by> [...dims] [...modes]
    \\    Print a commit or post trailer for the detected agent, requires a type:
    \\    co-author
    \\        Outputs: `Co-authored-by: ...` for git commits (e.g. `bevry-vibes/skills#commits.md`).
    \\    assisted-by
    \\        Outputs: `Assisted-by: ...` for issue-tracker posts: issues, pull requests, discussions, and comments (e.g. the GCC AI policy).
    \\
    \\
;

pub const checkReciprocalAction =
    \\& check-reciprocal [...dims]
    \\    Check reciprocity compliance with Bevry's AI policy. Prints "is reciprocal" (exit [0]) or "not reciprocal" (exit [10]).
    \\
    \\
;

pub const indexAction =
    \\& index|registry|web [...dims] [...arguments]
    \\    Output the rule index, or the rule for the selected entity and the ids of its associated dims.
    \\
    \\    agent <agent> | --agent=<agent> | harness <harness> | provider <provider> | model <model>
    \\        Output for this specific entity (one dim).
    \\    --harness=<harness> | --provider=<provider> | --model=<model>
    \\        Output for this specific entity (one dim), or its agent combination (three dims).
    \\        ! Two dims are a conflict.
    \\
    \\    These filters narrow the search view; on an entity view they gate it, and a filtered-out entity fails with exit [14].
    \\    --[no-]free
    \\        If enabled, require membership in the free axis (<provider_map_to_free_models>).
    \\        If disabled, require non-membership.
    \\        If omitted, do not filter.
    \\    --[no-]reciprocal
    \\        If enabled, require the reciprocity of record.
    \\        If disabled, require non-reciprocity.
    \\        If omitted, do not filter.
    \\    --platform=<platform:darwin|macos|linux|windows>
    \\        Captured on that platform. Aliases normalise like the site's `?platform=`.
    \\    --email=<email>
    \\        The trailer email of record (an agent's is its `id@local`).
    \\    --search=<query>
    \\        Site-side free text; passed through to the deep link.
    \\
    \\    Index prints JSON by default.
    \\    --[no-]web
    \\        If enabled, also open the equivalent site route.
    \\        If disabled or omitted, do not open.
    \\    --[no-]json
    \\        If enabled or omitted, print JSON.
    \\        If disabled, print nothing: exit status only. A filtered-out entity's STDERR explanation always prints.
    \\
    \\
;

pub const dimsHelp =
    \\DIMS OPTIONS:
    \\Name a harness, provider, or model. Each accepts its canonical id, name, or label; case and punctuation are normalised, so `kimicode`, `Kimi Code`, and `kimi-code` resolve alike. Model names may carry a provider namespace.
    \\
    \\--harness=<harness>
    \\    Harness id, name, or label.
    \\--provider=<provider>
    \\    Provider id, name, or label.
    \\--model=<model>
    \\    Model id, name, or label.
    \\
    \\For identify, found, explain, trailer, and check-reciprocal, supply all three together to resolve that agent from the rule tables instead of live detection, or supply none for live detection. One or two are incomplete and fail (exit [4]). On index, dims name entities or act as filters; see index.
    \\
    \\
;

pub const modesHelp =
    \\MODES OPTIONS:
    \\Identify and trailer only. They control which agents the action reports.
    \\
    \\--latest
    \\    The agent of the latest message in the current session. The default when no mode flag is given.
    \\--all
    \\    Every agent observed in the current session, in first-observed order. Distinct agents only; duplicates collapse.
    \\--agents=...<agent-id>
    \\    An explicit ordered list of agent ids, split on commas. Order is preserved, duplicates are repeated, and the session is not read. Each id is `<harness>-<provider>-<model>`; the trailer-email form `id@local` is accepted. Repeat the flag to append more ids. With <all> or <agents>, identify prints JSONL (one compact JSON object per line) and trailer prints one line per agent. <agents> processes left to right, keeps the successful prefix, and exits with the first failure.
    \\! [...dims], <agents>, <all> and <latest> are mutually exclusive.
    \\
    \\
;

pub const exitStatusesHelp =
    \\EXIT STATUSES:
    \\[0]  success
    \\[1]  unrecognised error (unexpected/unclassified)
    \\[2]  unrecognised argument (unknown action, flag, or token for the selected action)
    \\[3]  conflicting argument (two recognised tokens that cannot be combined)
    \\[4]  missing required arguments
    \\[5]  incompatible environment refusing run
    \\[6]  incomplete environment preventing run (e.g. missing sqlite3)
    \\[7]  missing specified agent (unknown dims or agent id)
    \\[8]  unable to detect unspecified agent (live detection incomplete)
    \\[9]  agent data incomplete to make a determination
    \\[10] agent data complete and requirement failed
    \\[11] out of memory
    \\[12] index store error (maintainer build)
    \\[13] filesystem I/O error (maintainer build)
    \\[14] found, filtered out (index entity view)
    \\
    \\Full registry under `exit status registry` inside `DESIGN.md`
    \\
    \\
;

pub const examplesHelp =
    \\EXAMPLES:
    \\`agent-detect identify`
    \\    Identify the agent of the current session from live detection.
    \\`agent-detect identify --harness=opencode --provider=opencode-go --model=glm-5.3-flash`
    \\    Resolve that agent from the rule tables.
    \\`agent-detect identify --all`
    \\    List every agent observed in the current session.
    \\`agent-detect trailer co-author`
    \\    Print the Co-authored-by trailer for the current agent.
    \\`agent-detect trailer assisted-by --all`
    \\    Print one Assisted-by line for every agent in the current session.
    \\`agent-detect check-reciprocal`
    \\    Check the current agent against Bevry's AI policy.
    \\`agent-detect index`
    \\    Print the rule index.
    \\`agent-detect index --harness=opencode --provider=opencode-go --model=glm-5.3-flash`
    \\    Print the rule for that agent.
    \\
;

pub const usage = aboutHelp ++ usageHelp ++ optionsHelp ++ identifyAction ++ foundAction ++ explainAction ++ trailerAction ++ checkReciprocalAction ++ indexAction ++ dimsHelp ++ modesHelp ++ exitStatusesHelp ++ examplesHelp;

pub const trailerUsage =
    \\agent-detect trailer — print a commit trailer for the detected agent
    \\
    \\usage:
    \\  agent-detect trailer <type> [--harness=H --provider=P --model=M]
    \\
    \\types:
    \\  co-author      print the Co-authored-by: trailer (Bevry's commits.md)
    \\  assisted-by    print the Assisted-by: trailer (e.g. GCC AI policy)
    \\
    \\choosing — exactly one trailer per artifact, never both:
    \\  git commits                                  → co-author
    \\  issue-tracker posts (issues, PRs, discussions,
    \\  comments)                                    → assisted-by
    \\  your org's or harness's instructions take precedence when they name one
    \\
    \\examples:
    \\  git commit --trailer "$(agent-detect trailer co-author)"
    \\  git commit --trailer "$(agent-detect trailer assisted-by)"
    \\
;

pub const indexUsage =
    \\agent-detect index — the rule index and the entity views: the search view
    \\maps onto the site's `/`, the entity views onto its /agent, /harness,
    \\provider, and /model routes. `registry` and `web` are aliases — the same
    \\command, kept for older fingers. Facts come from the embedded index —
    \\regenerated by `agent-detect-dev fixtures index`; a stale index is stale
    \\facts.
    \\
    \\usage:
    \\  agent-detect index [filters] [--web] [--no-json]
    \\  agent-detect index {agent|harness|provider|model} <id> [filters] [--web] [--no-json]
    \\
    \\views:
    \\  no entity      the search view (≡ `/?<filters>`): prints the filtered
    \\                 rule index — every harness, provider, and model with its
    \\                 canonical id, properties, and associations
    \\  agent <id>     the agent view (≡ /agent/<id>): an agent IS the resolved
    \\                 harness×provider×model triple; the id accepts the trailer
    \\                 email form (`<id>@local` — the @local strips)
    \\  harness <id> · provider <id> · model <id>
    \\                 the dim entity views (≡ /harness/<id> et al)
    \\  --agent=ID     the agent view by flag; --harness=/--provider=/--model=
    \\                 likewise name their entity — one dim flag names that
    \\                 entity, all three name the agent, two conflict (exit 3)
    \\
    \\<id> is an INPUT, normalised into the canonical id exactly like the site's
    \\routes: names, labels, and aliases resolve (Kimi Code → kimicode); agent
    \\ids are matched exactly after trim + lowercase + the @local strip.
    \\
    \\filters — on the search view they narrow; on an entity view they are
    \\PREDICATES, never slices: the data is unchanged, the entity either passes
    \\them all or the command fails listing each filter's match state
    \\(exit 14; the match report still prints unless --no-json):
    \\  --free / --no-free
    \\                 membership in the free axis (provider_map_to_free_models)
    \\  --reciprocal / --no-reciprocal
    \\                 the reciprocity of record
    \\  --platform=PL  captured on that platform (darwin/macos, linux, windows —
    \\                 the aliases normalise exactly like the site's ?platform=);
    \\                 a platforms array always means platforms with captures
    \\  --email=E      the trailer email of record (an agent's is its id @local)
    \\  --search=S     site-side free-text — passed through to the deep link
    \\  --harness=H --provider=P --model=M
    \\                 on an agent view, dim equality; on a dim view,
    \\                 participation in ≥1 combo with that dim
    \\
    \\output:
    \\  JSON by default: the search view prints the filtered index
    \\  {harnesses, providers, models, provider_map_to_free_models,
    \\  agent_map_to_platforms_reciprocal}; an agent view prints that agent's
    \\  facts; a dim view prints the entity's index entry. --web opens the
    \\  equivalent site route; --no-json prints nothing — exit status only
    \\  (a filtered-out entity's stderr explanation always prints).
    \\
    \\examples:
    \\  agent-detect index
    \\  agent-detect index --free --platform=linux
    \\  agent-detect index agent cline-chutes-glm51
    \\  agent-detect index agent cline-chutes-glm51@local --reciprocal
    \\  agent-detect index harness cline --free
    \\  agent-detect index --harness=kimi-code --provider=chutes --model=glm-5.2 --web
    \\
    \\exit codes:
    \\  0 ok · 2 unrecognised argument (a bad --platform= value) · 3 conflicting
    \\  argument (two dim flags; --agent= with a positional entity) · 4 missing
    \\  required arguments (an entity kind with no id) · 6 the platform url
    \\  opener is absent or failed · 7 unknown agent or dim · 14 the entity
    \\  resolved but a filter excluded it.
    \\
;

/// the registry website's base url — the sole coupling between the CLI's `registry`/`index` actions and the `site/` deployment (see DESIGN.md "the website").
pub const siteUrl = "https://agent-detect.bevry.me";

/// the registry action's canonicalized query — every value as it lands in the url and the JSON report (empty/unset for absent filters). the filters both index views carry in their deep links — the site evaluates the same set (on entity routes they gate: a mismatching entity 422s with the per-filter match states and a link to the view without the violating ones).
pub const IndexQuery = struct {
    harness: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    email: []const u8 = "",
    platform: []const u8 = "",
    search: []const u8 = "",
    free: ?bool = null,
    reciprocal: ?bool = null,
};

/// compose the search view's url: any filter → the filtered registry at the `#registry` anchor (it is what scrolls the results into view); none → the homepage.
pub fn buildIndexSearchUrl(a: std.mem.Allocator, q: IndexQuery) ![]u8 {
    var qs: std.ArrayList(u8) = .empty;
    try appendParam(a, &qs, "email", q.email);
    try appendParam(a, &qs, "platform", q.platform);
    try appendParam(a, &qs, "search", q.search);
    if (q.free) |b| try appendParam(a, &qs, "free", if (b) "true" else "false");
    if (q.reciprocal) |b| try appendParam(a, &qs, "reciprocal", if (b) "true" else "false");
    if (qs.items.len == 0) return a.dupe(u8, siteUrl ++ "/");
    return std.fmt.allocPrint(a, siteUrl ++ "/?{s}#registry", .{qs.items});
}

/// compose an entity view's url — the site route the view maps onto (`/{kind}/{id}`), carrying the filters that gate it.
pub fn buildEntityUrl(a: std.mem.Allocator, kind: []const u8, id: []const u8, q: IndexQuery) ![]u8 {
    var qs: std.ArrayList(u8) = .empty;
    try appendParam(a, &qs, "harness", q.harness);
    try appendParam(a, &qs, "provider", q.provider);
    try appendParam(a, &qs, "model", q.model);
    try appendParam(a, &qs, "email", q.email);
    try appendParam(a, &qs, "platform", q.platform);
    try appendParam(a, &qs, "search", q.search);
    if (q.free) |b| try appendParam(a, &qs, "free", if (b) "true" else "false");
    if (q.reciprocal) |b| try appendParam(a, &qs, "reciprocal", if (b) "true" else "false");
    if (qs.items.len == 0) return std.fmt.allocPrint(a, siteUrl ++ "/{s}/{s}", .{ kind, id });
    return std.fmt.allocPrint(a, siteUrl ++ "/{s}/{s}?{s}", .{ kind, id, qs.items });
}

fn appendParam(a: std.mem.Allocator, qs: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    if (value.len == 0) return;
    if (qs.items.len > 0) try qs.append(a, '&');
    try qs.appendSlice(a, key);
    try qs.append(a, '=');
    try qs.appendSlice(a, value);
}

/// open `url` in the platform's default browser — linux `xdg-open`, macOS `open`, Windows `cmd /c start`. The child's output is ignored; the caller maps every failure (the opener absent from PATH, or a failed exit) to the exit-6 "incomplete environment" case with the `--no-open` hint.
pub fn openURL(a: std.mem.Allocator, io: std.Io, url: []const u8) !void {
    const url_z = try a.dupeSentinel(u8, url, 0);
    defer a.free(url_z);
    var argv_buf: [5][]const u8 = undefined;
    const argv: []const []const u8 = switch (@import("builtin").os.tag) {
        .windows => blk: {
            // `start` eats a quoted first argument as the window title — the empty title arg keeps the url itself out of that slot.
            argv_buf[0] = "cmd";
            argv_buf[1] = "/c";
            argv_buf[2] = "start";
            argv_buf[3] = "";
            argv_buf[4] = url_z;
            break :blk argv_buf[0..5];
        },
        .macos => blk: {
            argv_buf[0] = "open";
            argv_buf[1] = url_z;
            break :blk argv_buf[0..2];
        },
        else => blk: {
            argv_buf[0] = "xdg-open";
            argv_buf[1] = url_z;
            break :blk argv_buf[0..2];
        },
    };
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.OpenerUnavailable,
        else => return error.OpenerUnavailable,
    };
    const term = child.wait(io) catch return error.OpenerUnavailable;
    switch (term) {
        .exited => |code| if (code != 0) return error.OpenerUnavailable,
        else => return error.OpenerUnavailable,
    }
}

// ============================================================================ detection ladder — single source of truth for what `agent-detect` observes in the current session.
// Called by the `identify` action (both the released JSON report and the dev fixture capture).
//
// Fixtures are real-agent captures, not synthetic assemblies: every step reads the actual env / process tree / config files at the current instant.
//
// Returns `true` when `harness`, `provider`, and `model` all resolved (caller can emit a `trailer`); `false` otherwise.

// Recipe-mode resolution — produce a fully-shaped `Detection` for a known `(harness, provider, model)` combo WITHOUT running the live detection ladder.
// Used by `identify --harness=H --provider=P --model=M` and `trailer --harness=H --provider=P --model=M`, which must emit output for hard-to-detect agents purely from the rule tables (no env markers / config files needed).
//
// Returns `null` when any of the three ids is not a known harness / provider / model rule — the combo is not a valid recipe and the caller exits 7.
// The `detectable` list is fully populated (a full known combo implies all three dims are resolvable); `detected` is derived in buildRaw from whatever landed in the canonical fields.
pub fn resolveRecipe(a: std.mem.Allocator, h: []const u8, p: []const u8, m: []const u8) !?Detection {
    // All three ids must be known rules — an unknown dim is an invalid combo (caller exits 7).
    // Combos may be given in the canonical spelling, the strict slug form (`cline-pass` vs `clinepass`), a label (`Cline Pass`), or any explicit `variations` alias — `canonicalIdFor` normalizes the input and matches the rule's normalized alias set (name, label, short_title, variations).
    const harness_name = canonicalIdFor(a, HarnessRule, &rulesForHarnesses, h) orelse return null;
    const provider_name = canonicalIdFor(a, ProviderRule, &rulesForProviders, p) orelse return null;
    const model_name = canonicalIdFor(a, ModelRule, &rulesForModels, m) orelse return null;
    const harness = harnessRuleForName(harness_name) orelse return null;
    const provider = providerMetaForName(provider_name) orelse return null;
    const model = modelRuleForName(model_name) orelse return null;

    var d = Detection{};
    d.harness_label = try a.dupe(u8, harness.label);
    if (harness.short_title) |st| d.harness_short_title = try a.dupe(u8, st);
    d.harness_name = harness.name;
    d.harness_id = try slugId(a, harness.name);
    if (harness.version) |v| d.harness_version = try a.dupe(u8, v);
    d.harness_license = harness.license;
    d.raw.harness_urls = harness.license_sources;
    d.harness_reciprocity_scandal = harness.reciprocity_scandal;
    d.raw.scandal_urls = appendScandalUrls(a, &.{}, harness.reciprocity_scandal_sources) catch &.{};
    // no instance read exists in recipe mode — the rule's static training values are the only source (copied verbatim per field), and the settings stay null.
    applyHarnessTraining(&d, harness);
    d.matched_rule = harness;
    // A full known recipe implies all three dims are resolvable.
    d.detectable = &.{ "harness", "provider", "model" };
    d.provider_name = provider.name;
    d.provider_label = provider.label;
    d.provider_id = try slugId(a, provider.name);
    d.provider_closed_training = provider.closed_training;
    d.provider_open_training = provider.open_training;
    d.provider_reciprocity_scandal = provider.reciprocity_scandal;
    d.raw.provider_urls = provider.sources;
    d.raw.scandal_urls = appendScandalUrls(a, d.raw.scandal_urls, provider.reciprocity_scandal_sources) catch d.raw.scandal_urls;
    d.model_label = try a.dupe(u8, model.label);
    if (model.short_title) |st| d.model_short_title = try a.dupe(u8, st);
    d.model_name = model.name;
    d.model_id = try slugId(a, model.name);
    d.model_openness = model.openness;
    d.model_license = model.license;
    d.model_open_training = model.open_training;
    d.model_closed_training = model.closed_training;
    d.raw.model_urls = model.sources;
    try setAgentId(a, &d);
    d.harness_reciprocity = harnessReciprocityOf(&d);
    d.provider_reciprocity = providerReciprocityOf(&d);
    d.model_reciprocity = modelReciprocityOf(&d);
    d.reciprocal = computeReciprocal(&d);
    d.trailer = try buildTrailerLine(a, &d, "Co-authored-by");
    return d;
}

/// the model of the newest main-thread reply in a Claude Code transcript.
/// Subagent replies carry `isSidechain: true`, and `<synthetic>` marks records Claude Code writes itself, so both are skipped.
pub fn claudeCodeLastModel(a: std.mem.Allocator, data: []const u8) ?[]const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.indexOf(u8, trimmed, "\"assistant\"") == null) continue;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{}) catch continue;
        if (parsed != .object) continue;
        const o = parsed.object;
        if (!std.mem.eql(u8, jstr(o, "type") orelse "", "assistant")) continue;
        if (o.get("isSidechain")) |s| {
            if (s == .bool and s.bool) continue;
        }
        const msg = o.get("message") orelse continue;
        if (msg != .object) continue;
        const model = jstr(msg.object, "model") orelse continue;
        if (model.len == 0 or std.mem.eql(u8, model, "<synthetic>")) continue;
        return a.dupe(u8, model) catch null;
    }
    return null;
}

/// fold the API id a transcript records onto the undated rule name.
/// Claude Code stores the raw API id: Anthropic dates most ids (`claude-sonnet-4-20250514`), Vertex stamps them (`claude-sonnet-4-5@20250929`),
/// and Bedrock prepends the vendor/region and appends the model version (`us.anthropic.claude-sonnet-4-20250514-v1:0`).
/// This is Claude-scoped: other providers' release stamps are folded as rule variations per DESIGN #13.
fn claudeModelRuleName(a: std.mem.Allocator, raw: []const u8) []const u8 {
    var name = raw;
    name = stripClaudeVersionSuffix(name);
    name = stripClaudeDateSuffix(name);
    if (std.mem.indexOf(u8, name, "anthropic.")) |i| name = name[i + "anthropic.".len ..];
    name = stripClaudeDateSuffix(name);
    return a.dupe(u8, name) catch raw;
}

/// `-v<digits>:<digits>` (Bedrock's model version suffix).
fn stripClaudeVersionSuffix(name: []const u8) []const u8 {
    var end = name.len;
    while (end > 0 and std.ascii.isDigit(name[end - 1])) end -= 1;
    if (end == name.len or end == 0 or name[end - 1] != ':') return name;
    const colon = end - 1;
    var digits = colon;
    while (digits > 0 and std.ascii.isDigit(name[digits - 1])) digits -= 1;
    if (digits == colon or digits < 2) return name;
    if (name[digits - 2] != '-' or name[digits - 1] != 'v') return name;
    return name[0 .. digits - 2];
}

/// a trailing `-YYYYMMDD` (Anthropic) or `@YYYYMMDD` (Vertex) release stamp.
fn stripClaudeDateSuffix(name: []const u8) []const u8 {
    if (name.len <= 9) return name;
    const sep = name[name.len - 9];
    if (sep != '-' and sep != '@') return name;
    for (name[name.len - 8 ..]) |c| {
        if (!std.ascii.isDigit(c)) return name;
    }
    return name[0 .. name.len - 9];
}

/// read a transcript from its tail, widening the window until it holds a model record or the whole file.
fn claudeCodeTranscriptModel(a: std.mem.Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var read_buf: [4096]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    const size = file_reader.getSize() catch return null;
    var window: u64 = @min(size, 1 << 18);
    while (true) {
        file_reader.seekTo(size - window) catch return null;
        // the limit must exceed the bytes that remain, or the read fails with StreamTooLong
        const data = file_reader.interface.allocRemaining(a, .limited64(window + 1)) catch return null;
        const view = if (window >= size) data else if (std.mem.indexOfScalar(u8, data, '\n')) |nl| data[nl + 1 ..] else data[data.len..];
        if (claudeCodeLastModel(a, view)) |m| return m;
        if (window >= size or window >= (1 << 26)) return null;
        window = @min(size, window * 2);
    }
}

/// Claude Code's project folder name for a directory. Observed: `/` and `.` become `-`. This maps every other non-alphanumeric byte the same way.
fn claudeCodeProjectName(a: std.mem.Allocator, dir: []const u8) ![]const u8 {
    const out = try a.dupe(u8, dir);
    for (out) |*c| {
        if (!std.ascii.isAlphanumeric(c.*)) c.* = '-';
    }
    return out;
}

/// the host of a URL, without scheme, credentials, port, or path.
fn urlHost(url: []const u8) []const u8 {
    var rest = url;
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    if (std.mem.indexOfAny(u8, rest, "/?#")) |i| rest = rest[0..i];
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |i| rest = rest[i + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, ':')) |i| rest = rest[0..i];
    return rest;
}

fn claudeCodeFlagOn(env: *const std.process.Environ.Map, name: []const u8) bool {
    const v = env.get(name) orelse return false;
    return v.len > 0 and !std.mem.eql(u8, v, "0") and !std.ascii.eqlIgnoreCase(v, "false");
}

/// the session transcript: `<config>/projects/<project>/<session id>.jsonl`, found by the session id because the agent's cwd may have left the session's project.
/// Without a session id, the newest transcript in the cwd's project folder.
/// A session id that has no transcript yet resolves nothing: the newest file in the folder can belong to a different session.
fn claudeCodeTranscript(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, projects: []const u8) ?[]const u8 {
    const cwd_dir = std.Io.Dir.cwd();
    if (env.get("CLAUDE_CODE_SESSION_ID")) |sid| {
        const valid = sid.len > 0 and for (sid) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') break false;
        } else true;
        if (valid) {
            var dir = cwd_dir.openDir(io, projects, .{ .iterate = true }) catch return null;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |ent| {
                if (ent.kind != .directory) continue;
                const path = std.fmt.allocPrint(a, "{s}/{s}/{s}.jsonl", .{ projects, ent.name, sid }) catch continue;
                if (cwd_dir.statFile(io, path, .{})) |_| return path else |_| {}
            }
        }
        // Stop here, and do not fall through to the newest-file lookup below.
        // Claude Code can run a command before it writes the transcript, and the newest file can then be a different session.
        if (sid.len > 0) return null;
    }
    const cwd = std.process.currentPathAlloc(io, a) catch return null;
    const name = claudeCodeProjectName(a, cwd) catch return null;
    const project_path = std.fmt.allocPrint(a, "{s}/{s}", .{ projects, name }) catch return null;
    var dir = cwd_dir.openDir(io, project_path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var best: ?[]const u8 = null;
    var best_mtime: i96 = 0;
    while (it.next(io) catch null) |ent| {
        if (ent.kind != .file or !std.mem.endsWith(u8, ent.name, ".jsonl")) continue;
        const path = std.fmt.allocPrint(a, "{s}/{s}", .{ project_path, ent.name }) catch continue;
        const st = cwd_dir.statFile(io, path, .{}) catch continue;
        if (best == null or st.mtime.nanoseconds > best_mtime) {
            best = path;
            best_mtime = st.mtime.nanoseconds;
        }
    }
    return best;
}

/// A Bedrock ARN can carry the AWS account number, so the full value must not reach any output.
fn claudeModelIsArn(raw: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(raw, "arn:");
}

/// The Bedrock model id at the end of an ARN, or null when the ARN does not name a Claude model.
///
///     arn:<partition>:bedrock:<region>:<account>:<type>/<id>
///
/// Only two types end in the id of the model itself (the account field of a foundation model is empty):
///
///     arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-sonnet-4-5-20250929-v1:0
///     arn:aws:bedrock:us-east-1:<account>:inference-profile/us.anthropic.claude-sonnet-4-5-20250929-v1:0
///
/// The other types (application-inference-profile, provisioned-model, custom-model, prompt-router, ...) end in an id that the account owner or AWS assigned.
/// Such an id is never used, even if it looks like a model name: `opus-prod` can point to any model.
/// Source: https://docs.aws.amazon.com/service-authorization/latest/reference/list_amazonbedrock.html
fn claudeModelIdFromArn(arn: []const u8) ?[]const u8 {
    // The model id can contain colons (`-v1:0`), so split only the five fixed fields and keep the rest whole.
    var rest = arn;
    for (0..5) |field| {
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
        if (field == 2 and !std.mem.eql(u8, rest[0..colon], "bedrock")) return null;
        rest = rest[colon + 1 ..];
    }
    const id = for ([_][]const u8{ "foundation-model/", "inference-profile/" }) |kind| {
        if (std.mem.startsWith(u8, rest, kind)) break rest[kind.len..];
    } else return null;

    // Before `anthropic.`, accept only nothing or one region group (`us.`, `global.`).
    const vendor = std.mem.indexOf(u8, id, "anthropic.claude-") orelse return null;
    if (vendor > 0 and std.mem.indexOfScalar(u8, id, '.') != vendor - 1) return null;
    // The id goes into the output, so refuse a character that a model id does not use.
    for (id) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '.' and c != ':') return null;
    }
    // A colon that is not part of the version suffix (`-v1:0:200k`) would stay in the model name.
    if (std.mem.indexOfScalar(u8, stripClaudeVersionSuffix(id), ':') != null) return null;
    return id;
}

/// the transcript layout that the evidence claim names. The real path carries the encoded project path and the session id.
/// A custom CLAUDE_CONFIG_DIR can be outside the home directory, where the home redaction does not reach it, so a placeholder replaces it.
fn claudeCodeTranscriptClaimName(a: std.mem.Allocator, config: []const u8, custom: bool) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/projects/<project>/<session>.jsonl", .{if (custom) "<claude-config-dir>" else config});
}

/// Claude Code, CLI and desktop app. The provider follows Claude Code's own switches: a cloud flag, else the ANTHROPIC_BASE_URL host, else the Anthropic API it defaults to.
/// The model is the one the session transcript recorded for the newest reply.
fn detectClaudeCode(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, d: *Detection) !void {
    // Claude Platform on AWS has no provider rule, so its flag leaves the provider unresolved.
    const cloud_flags = [_][2][]const u8{
        .{ "CLAUDE_CODE_USE_BEDROCK", "amazon-bedrock" },
        .{ "CLAUDE_CODE_USE_VERTEX", "google-vertex" },
        .{ "CLAUDE_CODE_USE_FOUNDRY", "azure-foundry" },
        .{ "CLAUDE_CODE_USE_ANTHROPIC_AWS", "" },
    };
    var cloud = false;
    for (cloud_flags) |f| {
        if (!claudeCodeFlagOn(env, f[0])) continue;
        cloud = true;
        if (f[1].len > 0) {
            try setProvider(a, d, f[1]);
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = f[0], .value = env.get(f[0]) });
        }
        break;
    }
    if (!cloud) {
        const base_url = env.get("ANTHROPIC_BASE_URL") orelse "";
        if (base_url.len == 0) {
            try setProvider(a, d, "anthropic");
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "ANTHROPIC_BASE_URL" });
        } else if (providerForBaseUrl(urlHost(base_url))) |p| {
            try setProvider(a, d, p);
            try addEvidenceClaim(a, d, .{ .dim = "provider", .source = "env", .name = "ANTHROPIC_BASE_URL", .value = base_url });
        }
    }

    const default_config: []const u8 = if (home.len > 0) try std.fmt.allocPrint(a, "{s}/.claude", .{home}) else "";
    const config = env.get("CLAUDE_CONFIG_DIR") orelse default_config;
    if (config.len == 0) return;
    // Compare the values, not only whether the variable is set: CLAUDE_CONFIG_DIR can name the default directory, which the home redaction covers.
    const custom_config = !std.mem.eql(u8, config, default_config);
    const projects = try std.fmt.allocPrint(a, "{s}/projects", .{config});
    const path = claudeCodeTranscript(a, io, env, projects) orelse return;
    const recorded = claudeCodeTranscriptModel(a, io, path) orelse return;
    // Use only `model` below this line. applyModel, addEvidenceClaim, and session_files copy their value into the output, and `recorded` can contain an AWS account number.
    const model = if (claudeModelIsArn(recorded)) claudeModelIdFromArn(recorded) orelse return else recorded;
    try applyModel(a, d, claudeModelRuleName(a, model), model);
    try addEvidenceClaim(a, d, .{ .dim = "model", .source = "session", .name = try claudeCodeTranscriptClaimName(a, config, custom_config), .field = "message.model", .value = model });
    const fields = try a.alloc(FieldObservation, 1);
    fields[0] = .{ .dotted_path = "message.model", .value = model };
    d.raw.session_files = try appendFileObservation(a, d.raw.session_files, .{ .path = path, .fields = fields });
}

const AgentPair = struct {
    provider: []const u8,
    model: []const u8,
    first: i64 = 0, // first-observed timestamp from the session store (ties sort by agent_id)
};

/// Resolve one explicit `<harness>-<provider>-<model>` agent id, accepting the trailer-email `@local` form.
pub fn resolveAgentId(a: std.mem.Allocator, raw: []const u8) !?Detection {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const lower = try std.ascii.allocLowerString(a, trimmed);
    const id = if (std.mem.endsWith(u8, lower, "@local")) lower[0 .. lower.len - "@local".len] else lower;
    var segs: [3][]const u8 = undefined;
    var count: usize = 0;
    var start: usize = 0;
    for (id, 0..) |c, i| {
        if (c == '-') {
            if (i == start or count >= 2) return null;
            segs[count] = id[start..i];
            count += 1;
            start = i + 1;
        } else if (!std.ascii.isAlphanumeric(c)) {
            return null;
        }
    }
    if (start >= id.len or count != 2) return null;
    segs[2] = id[start..];
    return resolveRecipe(a, segs[0], segs[1], segs[2]);
}

fn oneDetection(a: std.mem.Allocator, base: *const Detection) ![]Detection {
    const out = try a.alloc(Detection, 1);
    out[0] = base.*;
    return out;
}

/// Copy the base detection's harness/instance fields and apply one observed provider/model pair.
pub fn detectionForPair(a: std.mem.Allocator, base: *const Detection, provider: []const u8, model_raw: []const u8) !Detection {
    var d = base.*;
    d.provider_name = null;
    d.provider_label = null;
    d.provider_id = null;
    d.provider_closed_training = null;
    d.provider_open_training = null;
    d.provider_reciprocity_scandal = false;
    d.provider_reciprocity = null;
    d.model_name = null;
    d.model_label = null;
    d.model_short_title = null;
    d.model_id = null;
    d.model_openness = null;
    d.model_license = null;
    d.model_open_training = null;
    d.model_closed_training = null;
    d.model_reciprocity = null;
    d.agent_id = null;
    d.trailer = null;
    try setProvider(a, &d, provider);
    const stripped = stripBuildStamp(a, model_raw);
    try applyModel(a, &d, stripped, model_raw);
    d.harness_reciprocity = harnessReciprocityOf(&d);
    d.provider_reciprocity = providerReciprocityOf(&d);
    d.model_reciprocity = modelReciprocityOf(&d);
    d.reciprocal = computeReciprocal(&d);
    d.trailer = try buildTrailerLine(a, &d, "Co-authored-by");
    return d;
}

fn appendPairsFromJson(a: std.mem.Allocator, pairs: *std.ArrayList(AgentPair), bytes: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{}) catch return;
    if (parsed.value != .array) return;
    for (parsed.value.array.items) |row| {
        if (row != .object) continue;
        const obj = row.object;
        const provider = jstr(obj, "provider") orelse continue;
        const model_name = jstr(obj, "model") orelse continue;
        if (provider.len == 0 or model_name.len == 0) continue;
        const first = jint(obj, "first") orelse 0;
        try pairs.append(a, .{ .provider = provider, .model = model_name, .first = first });
    }
}

/// Run one history query and append its pairs; a missing table pair or unreadable store is
/// a local "no history" (the base detection stays the single result), never a hard failure.
fn appendPairsFromDb(a: std.mem.Allocator, io: std.Io, db: []const u8, pairs: *std.ArrayList(AgentPair), sql: []const u8) !void {
    const out = kiloSqliteJson(a, io, db, sql) catch |err| switch (err) {
        error.SqliteUnavailable => return err,
        else => return,
    };
    try appendPairsFromJson(a, pairs, out);
}

fn firstStringField(a: std.mem.Allocator, bytes: []const u8, field: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{}) catch return null;
    if (parsed.value != .array) return null;
    if (parsed.value.array.items.len == 0) return null;
    const row = parsed.value.array.items[0];
    if (row != .object) return null;
    return jstr(row.object, field);
}

fn activeSessionId(a: std.mem.Allocator, io: std.Io, db: []const u8, dir: []const u8, v2: bool) !?[]const u8 {
    const lit = try sqlStringLit(a, dir);
    const sql = if (v2)
        try std.fmt.allocPrint(a, "SELECT id FROM session_v2 WHERE directory={s} AND time_archived IS NULL ORDER BY (SELECT MAX(m.time_created) FROM session_message m WHERE m.session_id=session_v2.id) DESC LIMIT 1", .{lit})
    else
        try std.fmt.allocPrint(a, "SELECT id FROM session WHERE directory={s} AND time_archived IS NULL ORDER BY (SELECT MAX(m.time_created) FROM message m WHERE m.session_id=session.id) DESC LIMIT 1", .{lit});
    const out = kiloSqliteJson(a, io, db, sql) catch |err| switch (err) {
        error.SqliteUnavailable => return err,
        else => return null, // missing table pair / unreadable store — try the other shape
    };
    return firstStringField(a, out, "id");
}

fn pairsToDetections(a: std.mem.Allocator, io: std.Io, base: *const Detection, harness: []const u8, pairs: []const AgentPair) ![]Detection {
    if (pairs.len == 0) return oneDetection(a, base);
    const Resolved = struct { first: i64, d: Detection };
    var seen = std.StringHashMap(void).init(a);
    var resolved: std.ArrayList(Resolved) = .empty;
    for (pairs) |pair| {
        const model = stripBuildStamp(a, pair.model);
        if ((try resolveRecipe(a, harness, pair.provider, model)) == null) {
            const h = rules.canonicalFilterDim(a, rules.HarnessRule, &rules.rulesForHarnesses, harness) orelse harness;
            const pr = rules.canonicalFilterDim(a, rules.ProviderRule, &rules.rulesForProviders, pair.provider) orelse pair.provider;
            const m = rules.canonicalFilterDim(a, rules.ModelRule, &rules.rulesForModels, model) orelse model;
            writeMissingSpecifiedAgent(io, h, pr, m);
            return error.UnknownSessionAgent;
        }
        const d = try detectionForPair(a, base, pair.provider, pair.model);
        const key = d.agent_id orelse try std.fmt.allocPrint(a, "{s}\x00{s}", .{ pair.provider, pair.model });
        if (seen.contains(key)) continue;
        try seen.put(key, {});
        try resolved.append(a, .{ .first = pair.first, .d = d });
    }
    if (resolved.items.len == 0) return oneDetection(a, base);
    std.mem.sort(Resolved, resolved.items, {}, struct {
        fn lessThan(_: void, x: Resolved, y: Resolved) bool {
            if (x.first != y.first) return x.first < y.first;
            const xid = x.d.agent_id orelse "";
            const yid = y.d.agent_id orelse "";
            return std.mem.lessThan(u8, xid, yid);
        }
    }.lessThan);
    const out = try a.alloc(Detection, resolved.items.len);
    for (resolved.items, 0..) |item, i| out[i] = item.d;
    return out;
}

fn collectOpencodeAgents(a: std.mem.Allocator, init: std.process.Init, base: *const Detection) ![]Detection {
    const env = init.environ_map;
    const io = init.io;
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return oneDetection(a, base);
    const db = try std.fs.path.join(a, &.{ home, ".local/share/opencode/opencode.db" });
    if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| return oneDetection(a, base);
    const dir = currentDir(a, io, env) orelse return oneDetection(a, base);
    const sid = env.get("OPENCODE_SESSION_ID") orelse
        (try activeSessionId(a, io, db, dir, true)) orelse
        (try activeSessionId(a, io, db, dir, false)) orelse return oneDetection(a, base);
    const lit = try sqlStringLit(a, sid);
    var pairs: std.ArrayList(AgentPair) = .empty;
    const v2_sql = try std.fmt.allocPrint(a,
        \\SELECT json_extract(data,'$.model.providerID') AS provider,
        \\  json_extract(data,'$.model.id') AS model,
        \\  MIN(time_created) AS first
        \\FROM session_message
        \\WHERE session_id={s} AND type='assistant'
        \\  AND json_extract(data,'$.model.id') IS NOT NULL
        \\  AND json_extract(data,'$.model.providerID') IS NOT NULL
        \\GROUP BY 1,2 ORDER BY first, provider, model
    , .{lit});
    try appendPairsFromDb(a, io, db, &pairs, v2_sql);
    if (pairs.items.len == 0) {
        const legacy_sql = try std.fmt.allocPrint(a,
            \\SELECT json_extract(data,'$.providerID') AS provider,
            \\  json_extract(data,'$.modelID') AS model,
            \\  MIN(time_created) AS first
            \\FROM message
            \\WHERE session_id={s} AND json_extract(data,'$.role')='assistant'
            \\  AND json_extract(data,'$.modelID') IS NOT NULL
            \\  AND json_extract(data,'$.providerID') IS NOT NULL
            \\GROUP BY 1,2 ORDER BY first, provider, model
        , .{lit});
        try appendPairsFromDb(a, io, db, &pairs, legacy_sql);
    }
    return pairsToDetections(a, io, base, base.harness_name orelse "opencode", pairs.items);
}

fn collectKiloAgents(a: std.mem.Allocator, init: std.process.Init, base: *const Detection) ![]Detection {
    const env = init.environ_map;
    const io = init.io;
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return oneDetection(a, base);
    const db = try std.fs.path.join(a, &.{ home, ".local/share/kilo/kilo.db" });
    if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| return oneDetection(a, base);
    const dir = currentDir(a, io, env) orelse return oneDetection(a, base);
    const sid = (try activeSessionId(a, io, db, dir, false)) orelse
        (try activeSessionId(a, io, db, dir, true)) orelse return oneDetection(a, base);
    const lit = try sqlStringLit(a, sid);
    const sql = try std.fmt.allocPrint(a,
        \\SELECT json_extract(data,'$.providerID') AS provider,
        \\  json_extract(data,'$.modelID') AS model,
        \\  MIN(time_created) AS first
        \\FROM message
        \\WHERE session_id={s} AND json_extract(data,'$.role')='assistant'
        \\  AND json_extract(data,'$.modelID') IS NOT NULL
        \\  AND json_extract(data,'$.providerID') IS NOT NULL
        \\GROUP BY 1,2 ORDER BY first, provider, model
    , .{lit});
    var pairs: std.ArrayList(AgentPair) = .empty;
    try appendPairsFromDb(a, io, db, &pairs, sql);
    if (pairs.items.len == 0) {
        const v2_sql = try std.fmt.allocPrint(a,
            \\SELECT json_extract(data,'$.model.providerID') AS provider,
            \\  json_extract(data,'$.model.id') AS model,
            \\  MIN(time_created) AS first
            \\FROM session_message
            \\WHERE session_id={s} AND type='assistant'
            \\  AND json_extract(data,'$.model.id') IS NOT NULL
            \\  AND json_extract(data,'$.model.providerID') IS NOT NULL
            \\GROUP BY 1,2 ORDER BY first, provider, model
        , .{lit});
        try appendPairsFromDb(a, io, db, &pairs, v2_sql);
    }
    return pairsToDetections(a, io, base, base.harness_name orelse "kilo", pairs.items);
}

fn collectCrushAgents(a: std.mem.Allocator, init: std.process.Init, base: *const Detection) ![]Detection {
    const env = init.environ_map;
    const io = init.io;
    const dir = currentDir(a, io, env) orelse return oneDetection(a, base);
    const db = try std.fs.path.join(a, &.{ dir, ".crush/crush.db" });
    if (std.Io.Dir.cwd().statFile(io, db, .{})) |_| {} else |_| return oneDetection(a, base);
    const sid_row = try kiloSqliteJson(a, io, db, "SELECT session_id AS id FROM messages ORDER BY created_at DESC LIMIT 1");
    const sid = firstStringField(a, sid_row, "id") orelse return oneDetection(a, base);
    const lit = try sqlStringLit(a, sid);
    const sql = try std.fmt.allocPrint(a,
        \\SELECT COALESCE(provider,'') AS provider,
        \\  COALESCE(model,'') AS model,
        \\  MIN(created_at) AS first
        \\FROM messages
        \\WHERE session_id={s} AND role='assistant'
        \\  AND COALESCE(provider,'') != ''
        \\  AND COALESCE(model,'') != ''
        \\GROUP BY 1,2 ORDER BY first, provider, model
    , .{lit});
    var pairs: std.ArrayList(AgentPair) = .empty;
    try appendPairsFromDb(a, io, db, &pairs, sql);
    return pairsToDetections(a, io, base, base.harness_name orelse "crush", pairs.items);
}

/// Enumerate the distinct agents observed in the current session, in first-observed order.
/// Harnesses without a per-message model history return the live base detection once.
pub fn collectSessionAgents(a: std.mem.Allocator, init: std.process.Init, base: *const Detection) ![]Detection {
    const harness = base.harness_name orelse return oneDetection(a, base);
    if (std.mem.eql(u8, harness, "opencode")) return collectOpencodeAgents(a, init, base);
    if (std.mem.eql(u8, harness, "kilo")) return collectKiloAgents(a, init, base);
    if (std.mem.eql(u8, harness, "crush")) return collectCrushAgents(a, init, base);
    return oneDetection(a, base);
}

fn hasCopilotAppAncestry(names: []const []const u8) bool {
    var has_runtime = false;
    var has_app = false;
    for (names) |name| {
        if (std.mem.eql(u8, name, "copilot-runtime") or std.mem.eql(u8, name, "copilot-runtime.exe")) {
            has_runtime = true;
        }
        // ancestry names are lowercased and Windows keeps the `.exe` suffix (the app binary is `GitHub.exe`, the mac bundle binary `github`).
        if (std.mem.eql(u8, name, "github") or std.mem.eql(u8, name, "github.exe") or std.mem.eql(u8, name, "github copilot") or std.mem.eql(u8, name, "github copilot.exe")) {
            has_app = true;
        }
    }
    return has_runtime and has_app;
}

/// COPILOT_CLI names the current agent unless the ancestry shows a different one.
/// The desktop app has its own rule, and a `claude` ancestor nearer than `copilot` means that Copilot started Claude Code.
/// `names` starts at the nearest ancestor. Without either name, the marker stands.
fn copilotCliMarkerIsCurrent(names: []const []const u8) bool {
    if (hasCopilotAppAncestry(names)) return false;
    // The order decides: the first agent process found is the one that runs this command.
    for (names) |name| {
        if (std.mem.eql(u8, name, "copilot") or std.mem.eql(u8, name, "copilot.exe")) return true;
        if (std.mem.eql(u8, name, "claude") or std.mem.eql(u8, name, "claude.exe")) return false;
    }
    return true;
}

/// Outcome of checking whether the environment's OpenCode markers name the live agent session.
const OpencodeMarkerState = enum { live, stale, unknown };

/// An OpenCode marker naming a session idle for longer than this is inherited from a parent app, not the live agent session.
/// The env carries the marker even when the session it names is hours old, so recency separates the two.
const opencode_stale_seconds = 600;

/// OpenCode's env markers can leak into a child session from a parent app (an OpenCode Desktop terminal that launched another agent).
/// When Hermes's own marker is present and the named OpenCode session is not current, the OpenCode marker is inherited, not this process's agent, so defer to Hermes instead of reporting a session that isn't live.
/// `.unknown` (no named session, no store, or the optional sqlite3 reader is unavailable) keeps the existing first-match behavior: we only override when the marker is provably stale.
fn opencodeMarkerState(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !OpencodeMarkerState {
    if (env.get("OPENCODE_MODEL")) |m| {
        if (m.len > 0) return .live; // the launcher pinned a model; no session needed
    }
    const session_id = env.get("OPENCODE_SESSION_ID") orelse return .unknown;
    const home = env.get("HOME") orelse "";
    if (home.len == 0) return .unknown;
    const db = std.fs.path.join(a, &.{ home, ".local/share/opencode/opencode.db" }) catch return .unknown;
    if (std.Io.Dir.cwd().statFile(io, db, .{}) == error.FileNotFound) return .unknown;
    const id_lit = try sqlStringLit(a, session_id);
    const v2_sql = "SELECT time_updated FROM session_v2 WHERE id={s} AND time_archived IS NULL LIMIT 1";
    const legacy_sql = "SELECT time_updated FROM session WHERE id={s} AND time_archived IS NULL LIMIT 1";
    var saw_error = false;
    var updated_at: ?i64 = null;
    if (querySessionUpdatedAt(a, io, db, v2_sql, id_lit)) |v| {
        updated_at = v;
    } else |err| {
        switch (err) {
            error.SqliteUnavailable => return .unknown,
            else => saw_error = true,
        }
    }
    if (updated_at == null) {
        if (querySessionUpdatedAt(a, io, db, legacy_sql, id_lit)) |v| {
            updated_at = v;
        } else |err| {
            switch (err) {
                error.SqliteUnavailable => return .unknown,
                else => saw_error = true,
            }
        }
    }
    const updated_at_ms = updated_at orelse return if (saw_error) .unknown else .stale;
    const now = std.Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
    return if (now - @divTrunc(updated_at_ms, 1000) > opencode_stale_seconds) .stale else .live;
}

/// The session row's `time_updated` (epoch ms), or null when the row is absent or the
/// store shape is not present in this database. `error.SqliteUnavailable` means the
/// optional sqlite3 reader is missing; the caller treats that as "cannot verify".
fn querySessionUpdatedAt(a: std.mem.Allocator, io: std.Io, db: []const u8, comptime sql: []const u8, id_lit: []const u8) !?i64 {
    const sql_full = try std.fmt.allocPrint(a, sql, .{id_lit});
    const out = kiloSqliteJson(a, io, db, sql_full) catch |err| switch (err) {
        error.SqliteUnavailable => return err,
        else => return null, // shape absent; the caller tries the next one
    };
    if (out.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, out, .{}) catch return null;
    if (parsed.value != .array or parsed.value.array.items.len == 0) return null;
    const row = parsed.value.array.items[0];
    if (row != .object) return null;
    if (row.object.get("time_updated")) |v| {
        if (v == .integer) return v.integer;
    }
    return null;
}

pub fn detect(init: std.process.Init, d: *Detection) !bool {
    const a = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;
    const anc = ancestorInfo(a, io);

    var rule: ?HarnessRule = null;
    var hsrc: []const u8 = "none";
    var hclaim_name: []const u8 = ""; // the matched env marker / proc name
    scan: for (rulesForHarnesses) |r| {
        if (std.mem.eql(u8, r.name, "github-copilot") and !hasCopilotAppAncestry(anc.names)) continue;
        // OpenCode markers can leak from a parent app (an OpenCode Desktop terminal that launched this session).
        // When Hermes's own marker is present and the named OpenCode session is not current (idle past the stale window), the OpenCode marker is inherited, not this process's agent, so defer to Hermes instead of reporting a session that isn't live.
        // `.unknown` leaves the current first-match behavior.
        if (std.mem.eql(u8, r.name, "opencode") and (env.get("HERMES_AGENT") != null or env.get("HERMES_PROFILE") != null)) {
            const opencode_state = opencodeMarkerState(a, io, env) catch .unknown;
            if (opencode_state == .stale) continue;
        }
        for (r.env_markers) |m| {
            if (env.get(m) != null) {
                // Environment markers are inherited, so COPILOT_CLI alone does not prove that Copilot runs this command.
                // `continue` skips only this marker. The other copilot markers and the later rules still apply.
                if (std.mem.eql(u8, m, "COPILOT_CLI") and !copilotCliMarkerIsCurrent(anc.names)) continue;
                rule = r;
                hsrc = "env";
                hclaim_name = m;
                break :scan;
            }
        }
    }
    if (rule != null and std.mem.eql(u8, rule.?.name, "pi")) {
        // pi marker requires an explicit true value
        const v = env.get("PI_CODING_AGENT") orelse "";
        if (!std.mem.eql(u8, v, "true")) {
            rule = null;
            hsrc = "none";
            hclaim_name = "";
        }
    }
    if (rule == null) {
        // ancestry scan — note the pre-existing "last match wins" overwrite semantics when two rules match the same ancestor: the loops keep assigning `rule` without breaking.
        // Left unchanged by the binary_names rewiring.
        for (rulesForHarnesses) |r| {
            if (std.mem.eql(u8, r.name, "github-copilot") and !hasCopilotAppAncestry(anc.names)) continue;
            for (r.binary_names) |pn| {
                for (anc.names) |n| {
                    if (std.mem.eql(u8, n, pn)) {
                        rule = r;
                        hsrc = "ancestor";
                        hclaim_name = n;
                    }
                }
            }
        }
    }

    if (rule) |r| {
        d.harness_label = try a.dupe(u8, r.label);
        if (r.short_title) |st| d.harness_short_title = try a.dupe(u8, st);
        d.harness_name = r.name;
        d.harness_id = try slugId(a, r.name);
        if (r.version) |v| d.harness_version = try a.dupe(u8, v);
        d.harness_license = r.license;
        d.raw.harness_urls = r.license_sources;
        d.harness_reciprocity_scandal = r.reciprocity_scandal;
        d.raw.scandal_urls = appendScandalUrls(a, &.{}, r.reciprocity_scandal_sources) catch &.{};
        d.matched_rule = r;
        // decision #11: the harness dim's evidence claim.
        // The source is the marker var / proc name that actually matched (present in raw.env / raw.process_lineage); the value is the harness's canonical name, which is what the rule links the marker to.
        if (hclaim_name.len > 0) {
            try addEvidenceClaim(a, d, .{
                .dim = "harness",
                .source = if (std.mem.eql(u8, hsrc, "env")) "env" else "lineage",
                .name = hclaim_name,
                .value = r.name,
            });
        }
        // populate env_vars with one entry per declared env-marker —
        // even when the runtime env didn't have it (`present=false`) so a human reading the fixture can tell which markers the rule checked vs. which were actually present.
        var env_list = std.ArrayList(EnvVarObservation).empty;
        for (r.env_markers) |m| {
            if (env.get(m)) |v| {
                const value: []const u8 = if (envValueAllowed(m)) v else "";
                try env_list.append(a, .{ .name = m, .value = value, .present = true });
            } else {
                try env_list.append(a, .{ .name = m, .value = "", .present = false });
            }
        }
        d.raw.env_vars = try env_list.toOwnedSlice(a);
        // populate process lineage from anc.
        // The full chain is emitted verbatim regardless of which harness was detected and whether detection ran via env marker or proc ancestry.
        // `canonical.harness_name` identifies the matched harness; the lineage is independent runtime provenance — it tells the maintainer WHERE the fixture was actually captured (e.g. inside a `<harness-id>` session vs. a fresh bash), which is useful audit info and never contradicts the canonical id.
        // A daemon-spawned from-capture worker runs the authored invocation verbatim in an isolated temp cwd (see dev.zig's `runOneComboCapture`), so the lineage shows where the fixture was really captured; hand-run captures show whatever tree the user invoked from.
        var lineage = std.ArrayList(Ancestor).empty;
        for (anc.pids, 0..) |pid, i| {
            const name: []const u8 = if (i < anc.names.len) anc.names[i] else "";
            try lineage.append(a, .{ .pid = pid, .name = name });
        }
        d.raw.process_lineage = try lineage.toOwnedSlice(a);
        const home = env.get("USERPROFILE") orelse (env.get("HOME") orelse "");
        if (std.mem.eql(u8, r.name, "cline")) {
            try detectCline(a, io, anc, home, d);
        } else if (std.mem.eql(u8, r.name, "goose")) {
            try detectGoose(a, io, env, env.get("APPDATA") orelse "", home, d);
        } else if (std.mem.eql(u8, r.name, "kimi-code")) {
            try detectKimi(a, io, home, d);
        } else if (std.mem.eql(u8, r.name, "mmx")) {
            try detectMmx(a, io, home, d);
        } else if (std.mem.eql(u8, r.name, "pi")) {
            try detectPi(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "zcode")) {
            try detectZcode(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "qwen")) {
            try detectQwen(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "kilo")) {
            try detectKilo(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "omp")) {
            try detectOmp(a, io, home, d);
        } else if (std.mem.eql(u8, r.name, "reasonix")) {
            try detectReasonix(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "crush")) {
            try detectCrush(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "opencode")) {
            try detectOpencode(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "dsh")) {
            try detectDsh(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "codewhale")) {
            try detectCodewhale(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "minimax-code")) {
            try detectMinimaxCode(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "vibe")) {
            try detectVibe(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "cursor")) {
            try detectCursor(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "copilot") or std.mem.eql(u8, r.name, "github-copilot")) {
            try detectCopilot(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "hermes")) {
            try detectHermes(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "autoclaw")) {
            try detectAutoClaw(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "zed")) {
            try detectZed(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "claude-code")) {
            try detectClaudeCode(a, io, env, home, d);
        } else if (std.mem.eql(u8, r.name, "freehand")) {
            try detectFreehand(a, io, env, home, d);
        }
        // detectors may set provider after model (e.g. a config file whose default_text_model line precedes its provider line), so compose the agent id once both dims are known rather than only inside applyModel.
        try setAgentId(a, d);
        // the rule's static training postures fill each dim only when the per-harness instance read above didn't; the instance read wins because it was written first.
        applyHarnessTraining(d, r);
    }
    // compute the per-entity deductions, then the final conservative boolean from them.
    d.harness_reciprocity = harnessReciprocityOf(d);
    d.provider_reciprocity = providerReciprocityOf(d);
    d.model_reciprocity = modelReciprocityOf(d);
    d.reciprocal = computeReciprocal(d);
    // co-author trailer (commits.md format).
    // The email local is the `agent_id` (harness-provider-model), which now includes the provider so reciprocity on changelogs can be post-verified from the trailer alone.
    // The display name uses `<harness_title> · <model_title>` with a middle-dot separator (rather than `-`) for human readability — the email is the machine-readable side and uses `-`.
    d.trailer = try buildTrailerLine(a, d, "Co-authored-by");
    // `detectable` — the dims this run's ladder *could* resolve (from the env-marker/process-ancestry match + the per-harness config read).
    // `detected` is derived from the canonical fields post-hoc in buildRaw; here we record only the capability.
    var detectable = std.ArrayList([]const u8).empty;
    if (d.harness_id != null) try detectable.append(a, "harness");
    if (d.provider_id != null) try detectable.append(a, "provider");
    if (d.model_id != null) try detectable.append(a, "model");
    d.detectable = try detectable.toOwnedSlice(a);
    return d.harness_label != null and d.provider_label != null and d.model_label != null;
}

test "copilotFusionModelId: folds only Copilot's generic auto selector" {
    try std.testing.expectEqualStrings("copilotfusion", copilotFusionModelId("auto"));
    try std.testing.expectEqualStrings("copilotfusion", copilotFusionModelId("AUTO"));
    // the fold is exact — never a prefix match — so other selectors keep their own identity
    try std.testing.expectEqualStrings("autopilot", copilotFusionModelId("autopilot"));
    try std.testing.expectEqualStrings("gpt-5.2", copilotFusionModelId("gpt-5.2"));
}

test "freehandProviderId: endpoint host outranks the transport" {
    // the observed live shape: openai-chat transport over the OpenRouter endpoint
    try std.testing.expectEqualStrings("openrouter", freehandProviderId("openai-chat", "https://openrouter.ai/api/v1").?);
    try std.testing.expectEqualStrings("google", freehandProviderId("openai-chat", "https://generativelanguage.googleapis.com/v1beta/openai").?);
    try std.testing.expectEqualStrings("deepseek", freehandProviderId("openai-chat", "https://api.deepseek.com/v1").?);
    try std.testing.expectEqualStrings("amazon-bedrock", freehandProviderId("anthropic", "https://bedrock-runtime.us-east-1.amazonaws.com/anthropic").?);
    try std.testing.expectEqualStrings("azure-foundry", freehandProviderId("anthropic", "https://my-resource.services.ai.azure.com/anthropic").?);
    // no known host: the transport's own provider, and openai-chat alone names none (never-guess)
    try std.testing.expectEqualStrings("anthropic", freehandProviderId("anthropic", "").?);
    try std.testing.expectEqualStrings("openai", freehandProviderId("openai-responses", "https://unknown.example/v1").?);
    try std.testing.expectEqualStrings("github-copilot", freehandProviderId("copilot", "").?);
    try std.testing.expect(freehandProviderId("openai-chat", "https://unknown.example/v1") == null);
    try std.testing.expect(freehandProviderId("", "") == null);
}

test "tomlStringValue: top-level scalar only" {
    try std.testing.expectEqualStrings("deepseek", tomlStringValue("provider = \"deepseek\"", "provider").?);
    try std.testing.expectEqualStrings("deepseek-v4-pro", tomlStringValue("  default_text_model = \"deepseek-v4-pro\"", "default_text_model").?);
    try std.testing.expect(tomlStringValue("# provider = \"commented\"", "provider") == null);
    try std.testing.expect(tomlStringValue("default_text_model = \"deepseek-v4-pro\"", "provider") == null);
    try std.testing.expect(tomlStringValue("provider = bare", "provider") == null);
}

test "dshGeneration: session file generations" {
    try std.testing.expectEqual(@as(?u32, 0), dshGeneration("session.jsonl"));
    try std.testing.expectEqual(@as(?u32, 0), dshGeneration("session.jsonl.zstd"));
    try std.testing.expectEqual(@as(?u32, 4), dshGeneration("session.v4.jsonl.zstd"));
    try std.testing.expectEqual(@as(?u32, 12), dshGeneration("session.v12.jsonl"));
    try std.testing.expect(dshGeneration("session.lock") == null);
    try std.testing.expect(dshGeneration("session.v.jsonl") == null);
}

test "minimaxRecordModel: model object, string, and defaultModel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const object = try std.json.parseFromSlice(std.json.Value, a, "{\"model\":{\"providerId\":\"minimax\",\"modelId\":\"MiniMax-M3.1-Flash\"}}", .{});
    const mm = minimaxRecordModel(object.value).?;
    try std.testing.expectEqualStrings("minimax", mm.provider.?);
    try std.testing.expectEqualStrings("MiniMax-M3.1-Flash", mm.model);
    try std.testing.expectEqualStrings("model.modelId", mm.field);

    const bare = try std.json.parseFromSlice(std.json.Value, a, "{\"model\":\"MiniMax-M3\"}", .{});
    const bm = minimaxRecordModel(bare.value).?;
    try std.testing.expect(bm.provider == null);
    try std.testing.expectEqualStrings("MiniMax-M3", bm.model);

    const default_model = try std.json.parseFromSlice(std.json.Value, a, "{\"defaultModel\":\"minimax/MiniMax-M3.1-Flash\"}", .{});
    const dm = minimaxRecordModel(default_model.value).?;
    try std.testing.expectEqualStrings("minimax", dm.provider.?);
    try std.testing.expectEqualStrings("MiniMax-M3.1-Flash", dm.model);

    const unknown = try std.json.parseFromSlice(std.json.Value, a, "{\"foo\":\"bar\"}", .{});
    try std.testing.expect(minimaxRecordModel(unknown.value) == null);
}

test "zedParseJsonc: comments and trailing commas outside strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src =
        \\// Zed settings
        \\{
        \\  "agent": {
        \\    "default_model": {
        \\      "provider": "deepseek",
        \\      "model": "deepseek-flash", // the current DeepSeek API alias
        \\    },
        \\  },
        \\  "note": "http://example.com // not a comment",
        \\  /* block comment */
        \\  "edit_predictions": { "allow_data_collection": false, },
        \\}
    ;
    const root = zedParseJsonc(a, src).?;
    try std.testing.expect(root == .object);
    try std.testing.expectEqualStrings("http://example.com // not a comment", jstr(root.object, "note").?);
    const agent = root.object.get("agent").?;
    const dm = agent.object.get("default_model").?;
    try std.testing.expectEqualStrings("deepseek", jstr(dm.object, "provider").?);
    try std.testing.expectEqualStrings("deepseek-flash", jstr(dm.object, "model").?);
    const ep = root.object.get("edit_predictions").?;
    try std.testing.expect(ep.object.get("allow_data_collection").? == .bool);
    try std.testing.expect(ep.object.get("allow_data_collection").?.bool == false);
}

test "zedFolderMatches: bare paths and JSON arrays, boundary-aware" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expect(zedFolderMatches(a, "/Users/me/proj", "/Users/me/proj"));
    try std.testing.expect(zedFolderMatches(a, "/Users/me/proj", "[\"/Users/me/other\",\"/Users/me/proj\"]"));
    try std.testing.expect(!zedFolderMatches(a, "/Users/me/proj", "/Users/me/project"));
    try std.testing.expect(!zedFolderMatches(a, "/Users/me/proj", "[\"/Users/me/proj-2\"]"));
    // Windows separators normalize before comparison.
    try std.testing.expect(zedFolderMatches(a, "C:\\Users\\me\\proj", "C:/Users/me/proj"));
}

test "claudeCodeLastModel: newest main-thread reply wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const switched =
        \\{"type":"assistant","message":{"model":"claude-opus-5"}}
        \\{"type":"user","message":{"role":"user"}}
        \\{"type":"assistant","message":{"model":"claude-opus-5-5"}}
        \\{"type":"user","message":{"role":"user","content":"tool result"}}
        \\
    ;
    try std.testing.expectEqualStrings("claude-opus-5-5", claudeCodeLastModel(a, switched).?);

    const sidechain =
        \\{"type":"assistant","message":{"model":"claude-opus-5-5"}}
        \\{"type":"assistant","isSidechain":true,"message":{"model":"claude-sonnet-5"}}
    ;
    try std.testing.expectEqualStrings("claude-opus-5-5", claudeCodeLastModel(a, sidechain).?);

    const synthetic =
        \\{"type":"assistant","message":{"model":"claude-opus-5-5"}}
        \\{"type":"assistant","message":{"model":"<synthetic>"}}
    ;
    try std.testing.expectEqualStrings("claude-opus-5-5", claudeCodeLastModel(a, synthetic).?);

    try std.testing.expect(claudeCodeLastModel(a, "{\"type\":\"user\",\"message\":{\"content\":\"assistant\"}}") == null);
    try std.testing.expect(claudeCodeLastModel(a, "") == null);
}

test "urlHost: scheme, credentials, port, and path stripped" {
    try std.testing.expectEqualStrings("api.anthropic.com", urlHost("https://api.anthropic.com"));
    try std.testing.expectEqualStrings("api.z.ai", urlHost("https://api.z.ai/api/anthropic"));
    try std.testing.expectEqualStrings("proxy.local", urlHost("http://user:pw@proxy.local:8080/v1?x=anthropic.com"));
    try std.testing.expectEqualStrings("api.deepseek.com", urlHost("api.deepseek.com/anthropic"));
}

test "claudeCodeProjectName: slashes and dots become dashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("-Users-me--claude", try claudeCodeProjectName(arena.allocator(), "/Users/me/.claude"));
}

test "claudeModelRuleName: dated, Vertex and Bedrock ids fold to the rule name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings("claude-sonnet-4", claudeModelRuleName(a, "claude-sonnet-4-20250514"));
    try std.testing.expectEqualStrings("claude-sonnet-4-5", claudeModelRuleName(a, "claude-sonnet-4-5@20250929"));
    try std.testing.expectEqualStrings("claude-sonnet-4", claudeModelRuleName(a, "anthropic.claude-sonnet-4-20250514-v1:0"));
    try std.testing.expectEqualStrings("claude-opus-5-5", claudeModelRuleName(a, "us.anthropic.claude-opus-5-5-20260101-v1:0"));
    // undated ids and ids without a recognizable stamp pass through unchanged
    try std.testing.expectEqualStrings("claude-opus-5-5", claudeModelRuleName(a, "claude-opus-5-5"));
    try std.testing.expectEqualStrings("<synthetic>", claudeModelRuleName(a, "<synthetic>"));
}

test "vibeSessionIdFromLockName: session locks only" {
    try std.testing.expectEqualStrings("571ba925-a474-61e3-4bbc-9fe8210430df", vibeSessionIdFromLockName("571ba925-a474-61e3-4bbc-9fe8210430df.lock.json").?);
    // directories, bare locks, and foreign names stay out
    try std.testing.expect(vibeSessionIdFromLockName("left-turns") == null);
    try std.testing.expect(vibeSessionIdFromLockName(".lock.json") == null);
    try std.testing.expect(vibeSessionIdFromLockName("session.lock") == null);
    try std.testing.expect(vibeSessionIdFromLockName("meta.json") == null);
    // a path separator inside the id is never a session id
    try std.testing.expect(vibeSessionIdFromLockName("../escape.lock.json") == null);
}

test "vibeModelFromMeta: config.active_model with model_name fallback" {
    const active = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"config\":{\"active_model\":\"zai-glm-5-3-flash-vibe-free\",\"model_name\":\"other\"}}", .{});
    defer active.deinit();
    try std.testing.expectEqualStrings("zai-glm-5-3-flash-vibe-free", vibeModelFromMeta(active.value).?);

    const fallback = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"config\":{\"model_name\":\"glm-5.3-flash\"}}", .{});
    defer fallback.deinit();
    try std.testing.expectEqualStrings("glm-5.3-flash", vibeModelFromMeta(fallback.value).?);

    // absent / empty / non-string / non-object shapes all resolve null
    const absent = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"config\":{}}", .{});
    defer absent.deinit();
    try std.testing.expect(vibeModelFromMeta(absent.value) == null);
    const empty = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"config\":{\"active_model\":\"\"}}", .{});
    defer empty.deinit();
    try std.testing.expect(vibeModelFromMeta(empty.value) == null);
    const non_string = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"config\":{\"active_model\":7}}", .{});
    defer non_string.deinit();
    try std.testing.expect(vibeModelFromMeta(non_string.value) == null);
    const no_config = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{}", .{});
    defer no_config.deinit();
    try std.testing.expect(vibeModelFromMeta(no_config.value) == null);
}

test "vibeWorkingDirFromMeta: environment.working_directory with origin_directory fallback" {
    const env_dir = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"environment\":{\"working_directory\":\"/Users/me/proj\"},\"origin_directory\":\"/Users/me/other\"}", .{});
    defer env_dir.deinit();
    try std.testing.expectEqualStrings("/Users/me/proj", vibeWorkingDirFromMeta(env_dir.value).?);

    const origin = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"origin_directory\":\"/Users/me/other\"}", .{});
    defer origin.deinit();
    try std.testing.expectEqualStrings("/Users/me/other", vibeWorkingDirFromMeta(origin.value).?);

    // a non-string environment falls through to origin_directory
    const broken_env = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"environment\":null,\"origin_directory\":\"/Users/me/other\"}", .{});
    defer broken_env.deinit();
    try std.testing.expectEqualStrings("/Users/me/other", vibeWorkingDirFromMeta(broken_env.value).?);

    const none = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{}", .{});
    defer none.deinit();
    try std.testing.expect(vibeWorkingDirFromMeta(none.value) == null);
}

test "detectClaudeCode: a session id without a transcript, an ARN, and a custom config dir" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), ".zig-cache", "tmp", &tmp.sub_path });
    const project = try claudeCodeProjectName(a, try std.process.currentPathAlloc(io, a));
    const folder = try std.fmt.allocPrint(a, "projects/{s}", .{project});
    try tmp.dir.createDirPath(io, folder);
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/other.jsonl", .{folder}), .data = "{\"type\":\"assistant\",\"message\":{\"model\":\"claude-sonnet-5\"}}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/arn.jsonl", .{folder}), .data = "{\"type\":\"assistant\",\"message\":{\"model\":\"arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/abcd1234efgh\"}}\n" });

    var env = std.process.Environ.Map.init(a);
    try env.put("CLAUDE_CONFIG_DIR", root);

    // the session's own transcript resolves the model, and the claim does not carry the real config dir
    try env.put("CLAUDE_CODE_SESSION_ID", "other");
    var own = Detection{};
    try detectClaudeCode(a, io, &env, "/nonexistent-home", &own);
    try std.testing.expectEqualStrings("claudesonnet5", own.model_id.?);
    const claim = own.raw.evidence[own.raw.evidence.len - 1];
    try std.testing.expectEqualStrings("<claude-config-dir>/projects/<project>/<session>.jsonl", claim.name);

    // a session id with no transcript never takes the model of another session in the same folder
    try env.put("CLAUDE_CODE_SESSION_ID", "not-written");
    var missing = Detection{};
    try detectClaudeCode(a, io, &env, "/nonexistent-home", &missing);
    try std.testing.expect(missing.model_id == null);
    try std.testing.expectEqualStrings("anthropic", missing.provider_id.?);

    // an ARN resolves no model and leaves no trace in the evidence or the session observations
    try env.put("CLAUDE_CODE_SESSION_ID", "arn");
    try env.put("CLAUDE_CODE_USE_BEDROCK", "1");
    var arn = Detection{};
    try detectClaudeCode(a, io, &env, "/nonexistent-home", &arn);
    try std.testing.expect(arn.model_id == null and arn.model_name == null);
    try std.testing.expectEqualStrings("amazonbedrock", arn.provider_id.?);
    for (arn.raw.evidence) |e| try std.testing.expect(std.mem.indexOf(u8, e.value orelse "", "arn:") == null);
    try std.testing.expectEqual(@as(usize, 0), arn.raw.session_files.len);

    // an ARN that ends in the model id resolves the model, and the account number stays out of the output
    try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/named-arn.jsonl", .{folder}), .data = "{\"type\":\"assistant\",\"message\":{\"model\":\"arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-sonnet-4-5-20250929-v1:0\"}}\n" });
    try env.put("CLAUDE_CODE_SESSION_ID", "named-arn");
    var named = Detection{};
    try detectClaudeCode(a, io, &env, "/nonexistent-home", &named);
    try std.testing.expectEqualStrings("claude-sonnet-4-5", named.model_name.?);
    try std.testing.expectEqualStrings("amazonbedrock", named.provider_id.?);
    for (named.raw.evidence) |e| try std.testing.expect(std.mem.indexOf(u8, e.value orelse "", "123456789012") == null);
    try std.testing.expectEqualStrings("us.anthropic.claude-sonnet-4-5-20250929-v1:0", named.raw.session_files[0].fields[0].value);
}

test "claudeModelIdFromArn: only the ARN types that end in the model id name a model" {
    // foundation model (no account number), system inference profile, GovCloud partition, and an undated id
    try std.testing.expectEqualStrings("anthropic.claude-sonnet-4-5-20250929-v1:0", claudeModelIdFromArn("arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-sonnet-4-5-20250929-v1:0").?);
    try std.testing.expectEqualStrings("global.anthropic.claude-opus-5-6", claudeModelIdFromArn("arn:aws:bedrock:us-east-1:123456789012:inference-profile/global.anthropic.claude-opus-5-6").?);
    try std.testing.expectEqualStrings("us-gov.anthropic.claude-sonnet-4-5-20250929-v1:0", claudeModelIdFromArn("arn:aws-us-gov:bedrock:us-gov-west-1:123456789012:inference-profile/us-gov.anthropic.claude-sonnet-4-5-20250929-v1:0").?);
    for ([_][]const u8{
        // the last part is an assigned id, also when it looks like a model name
        "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/abcd1234efgh",
        "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/us.anthropic.claude-opus-5-6",
        "arn:aws:bedrock:us-east-1:123456789012:provisioned-model/abcd1234efgh",
        "arn:aws:bedrock:us-east-1:123456789012:custom-model/anthropic.claude-3-haiku-20240307-v1:0/abcd1234efgh",
        // another vendor, another service, an unknown suffix, an extra segment, and incomplete values
        "arn:aws:bedrock:us-east-1::foundation-model/amazon.nova-pro-v1:0",
        "arn:aws:sagemaker:us-east-1:123456789012:inference-profile/us.anthropic.claude-opus-5-6",
        "arn:aws:bedrock:us-east-1::foundation-model/anthropic.claude-3-haiku-20240307-v1:0:200k",
        "arn:aws:bedrock:us-east-1:123456789012:inference-profile/123456789012.us.anthropic.claude-opus-5-6",
        "arn:aws:bedrock:us-east-1:123456789012:inference-profile/us.anthropic.claude-opus-5-6/123456789012",
        "arn:aws:bedrock:us-east-1:123456789012:inference-profile/",
        "arn:aws:bedrock",
    }) |arn| try std.testing.expect(claudeModelIdFromArn(arn) == null);
}

test "copilotCliMarkerIsCurrent: the nearest agent wins, and the desktop app keeps its own rule" {
    // Copilot CLI in a VS Code terminal that inherited Claude Code markers: no claude process is in the ancestry
    try std.testing.expect(copilotCliMarkerIsCurrent(&.{ "zsh", "copilot", "zsh", "code helper" }));
    // Copilot CLI started by Claude Code, and the reverse
    try std.testing.expect(copilotCliMarkerIsCurrent(&.{ "zsh", "copilot", "zsh", "claude" }));
    try std.testing.expect(!copilotCliMarkerIsCurrent(&.{ "zsh", "claude", "zsh", "copilot" }));
    // the desktop app
    try std.testing.expect(!copilotCliMarkerIsCurrent(&.{ "zsh", "copilot-runtime", "github" }));
    // no known ancestor
    try std.testing.expect(copilotCliMarkerIsCurrent(&.{"zsh"}));
}
