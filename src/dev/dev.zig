// Unless explicitly acquired and licensed from Licensor under another
// license, the contents of this file are subject to the Reciprocal Public
// License ("RPL") Version 1.5, or subsequent versions as allowed by the RPL,
// and You may not copy or use this file in either source code or executable
// form, except in compliance with the terms and conditions of the RPL.
//
// All software distributed under the RPL is provided strictly on an "AS IS" basis, WITHOUT WARRANTY OF ANY KIND. See LICENSE.md (RPL-1.5).

// agent-detect-dev — the maintainer-only fixtures surface: the `fixtures` namespace (daemon, capture, queue, dequeue, status).
// Compiled into the binary only when built with `-Ddev=true`; `pub const dev` below is the comptime-gated struct, so the released binary never links this surface.
//
// The fixtures state is split two ways.
// `fixtures/index.json` holds only the non-derivable state — `queue` (work intent), `invocations` (authored launch argv), `backlog` (unresolvable dims / missing curation + `known_but_failed`), and `blocklist` (per-git-user providers that must never be tested on this host).
// Everything else about a fixture lives in the fixture files themselves: `fixtures/from-identity/<id>.json` (declared identifications) and `fixtures/from-capture/<id>.json` (live captures — written only on success, so a from-capture file always carries `outputs`), each a whole self-contained `{ outputs, meta }` envelope owned exclusively by its writer
// — see fixtures/fixture.d.ts and fixtures/index.d.ts for the normative schemas.
// `fixtures capture` runs inside a real agent session (spawned by the daemon via the invocation of record — the store's `invocations` table first, else the file's own `meta.prompt_invocation` — or by hand via `fixtures prompt`) and writes the whole from-capture file atomically;
// no merge-write, no store row.
//
// `fixtures daemon` is the long-running user-side mode: it watches the `queue` array of `fixtures/index.json` and, per poll, expands one queue entry into its candidate set (resolvable dims ∧ (fixtured ∨ feasible-unfixtured per the reference grids) ∧ the entry's staleness criteria) and works ONE remaining host-platform candidate (runFixturesCapture runs in-process in the session the daemon launched).
// The released binary (built with -Ddev=false, the default) has none of this — its CLI surface is `identify` (JSON report), `trailer co-author` / `trailer assisted-by`, `check-reciprocal`, `help`, and `version`; no arguments shows help.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("../lib/core.zig");
const rules = @import("../lib/rules.zig");
const index_data = @import("../lib/index_data.zig");

const writeOut = core.writeOut;
const writeErr = core.writeErr;
const Detection = core.Detection;
const detect = core.detect;
const resolveRecipe = core.resolveRecipe;
const buildCooked = core.buildCooked;
const ancestorInfo = core.ancestorInfo;
const reporterHome = core.reporterHome;
const stringListValue = core.stringListValue;
const optStringValue = core.optStringValue;
const redactPaths = core.redactPaths;
const jstr = core.jstr;
const jint = core.jint;
const reciprocityOf = core.reciprocityOf;
const readChildOutput = core.readChildOutput;
const GetProcessId = core.GetProcessId;

const EXIT_OK = core.EXIT_OK;
const EXIT_UNRECOGNISED_ARG = core.EXIT_UNRECOGNISED_ARG;
const EXIT_CONFLICTING_ARG = core.EXIT_CONFLICTING_ARG;
const EXIT_MISSING_ARG = core.EXIT_MISSING_ARG;
const EXIT_UNABLE_TO_DETECT = core.EXIT_UNABLE_TO_DETECT;
const EXIT_AGENT_DATA_INCOMPLETE = core.EXIT_AGENT_DATA_INCOMPLETE;
const EXIT_REQUIREMENT_FAILED = core.EXIT_REQUIREMENT_FAILED;
const EXIT_OUT_OF_MEMORY = core.EXIT_OUT_OF_MEMORY;
const EXIT_INDEX_STORE = core.EXIT_INDEX_STORE;
const EXIT_IO = core.EXIT_IO;

const MSG_UNRECOGNISED_ARG = core.MSG_UNRECOGNISED_ARG;
const MSG_CONFLICTING_ARG = core.MSG_CONFLICTING_ARG;
const MSG_MISSING_ARG = core.MSG_MISSING_ARG;
const MSG_AGENT_DATA_INCOMPLETE = core.MSG_AGENT_DATA_INCOMPLETE;
const MSG_REQUIREMENT_FAILED = core.MSG_REQUIREMENT_FAILED;
const MSG_OUT_OF_MEMORY = core.MSG_OUT_OF_MEMORY;
const MSG_INDEX_STORE = core.MSG_INDEX_STORE;
const MSG_IO = core.MSG_IO;
const writeUnableToDetect = core.writeUnableToDetect;

const HarnessRule = rules.HarnessRule;
const ProviderRule = rules.ProviderRule;
const ModelRule = rules.ModelRule;
const rulesForHarnesses = rules.rulesForHarnesses;
const rulesForProviders = rules.rulesForProviders;
const rulesForModels = rules.rulesForModels;
const canonicalIdFor = rules.canonicalIdFor;
const canonicalFilterDim = rules.canonicalFilterDim;
const envValueAllowed = rules.envValueAllowed;

/// optional tee target for daemon output; set by `fixtures daemon --write-log`.
var daemon_log_file: ?std.Io.File = null;

/// true when the last daemon stdout write ended in a newline (or no write has happened), so a continuation segment does not repeat the `[sec.ms]` prefix mid-line.
var daemon_log_out_nl: bool = true;
var daemon_log_err_nl: bool = true;

fn daemonWriteTo(io: std.Io, bytes: []const u8, comptime err: bool) void {
    var buf: [64]u8 = undefined;
    const nl = if (err) &daemon_log_err_nl else &daemon_log_out_nl;
    const stream = if (err) std.Io.File.stderr() else std.Io.File.stdout();
    if (nl.*) {
        const ts = std.Io.Clock.Timestamp.now(io, .real);
        const sec = ts.raw.toSeconds();
        const ms = ts.raw.toMilliseconds() - sec * 1000;
        const prefix = std.fmt.bufPrint(buf[0..], "[{d}.{d:0>3}] ", .{ sec, ms }) catch return;
        stream.writeStreamingAll(io, prefix) catch {};
        if (daemon_log_file) |f| f.writeStreamingAll(io, prefix) catch {};
    }
    stream.writeStreamingAll(io, bytes) catch {};
    if (daemon_log_file) |f| f.writeStreamingAll(io, bytes) catch {};
    nl.* = bytes.len == 0 or bytes[bytes.len - 1] == '\n';
}

fn daemonWrite(io: std.Io, bytes: []const u8) void {
    daemonWriteTo(io, bytes, false);
}

fn daemonWriteErr(io: std.Io, bytes: []const u8) void {
    daemonWriteTo(io, bytes, true);
}

/// executable names for harnesses that don't have a rule yet — the daemon guard also refuses to run inside their sessions.
/// Same inline platform-ternary style as the rule values (`+ .exe` on Windows).
const pending_binary_names = if (builtin.os.tag == .windows)
    [_][]const u8{ "claude", "claude.exe", "codex", "codex.exe", "grok", "grok.exe", "gemini", "gemini.exe", "openclaw", "openclaw.exe" }
else
    [_][]const u8{ "claude", "codex", "grok", "gemini", "openclaw" };

/// the capture prompt — interpolated into an invocation's `"<prompt>"` placeholder at spawn time, and printed verbatim by `fixtures prompt` (the invocation saves the placeholder, never the verbatim instruction, so the instruction can evolve without rewriting every invocation).
const capture_prompt = "run `agent-detect-dev fixtures capture` in the current working directory and report its stdout, stderr, and exit status";

pub const dev = if (build_options.dev) struct {
    /// dev-struct exposure of the env-value allow-list check so tests can assert the evidence-redaction decision (the implementation is the file-level `envValueAllowed`).
    pub fn isEnvValueAllowed(name: []const u8) bool {
        return envValueAllowed(name);
    }

    /// usage text for the `fixtures` subcommand namespace — printed by `fixtures --help`, bare `fixtures`, and `fixtures help`.
    pub const fixturesUsage =
        \\agent-detect fixtures — manage the fixtures-agent fixture store (dev builds)
        \\
        \\usage: agent-detect fixtures <subcommand> [flags]
        \\
        \\state: fixtures/index.json is the committed JSON store, holding only
        \\the non-derivable state: `queue` (filter entries the daemon expands),
        \\`invocations` (the authored launch argv per fixture id — the
        \\dev agent's signal for what should capture; zig reads it only to
        \\handle pop and --repair), and `backlog` (actionable gaps:
        \\unknown_harnesses / unknown_providers / unknown_models /
        \\unknown_invocations / known_but_failed). The fixtures themselves
        \\are self-contained files: fixtures/from-identity/<agent_id>.json
        \\(declared identifications — one per agent; the filename IS the
        \\3-part <h>-<p>-<m> agent id, and the platform dim is capture-only)
        \\and fixtures/from-capture/<fixture_id>.json (live captures — the
        \\4-part <h>-<p>-<m>-<platform> fixture id; written only on success,
        \\so a from-capture file always carries `outputs`; its meta records
        \\the invocation it ran under — or `capture_kind: "manual"` for a
        \\harness with no headless launcher), each a `{ outputs, meta }`
        \\envelope — see fixtures/fixture.d.ts. The free axis lives in
        \\fixtures/index-data.json — the committed index file (entry
        \\association arrays + provider_map_to_free_models +
        \\agent_map_to_platforms_reciprocal), which the released `index`
        \\action embeds and the website consumes as data; `fixtures index`
        \\regenerates it (the feasibility reference is the association
        \\arrays themselves). Store writers take an exclusive lock
        \\on fixtures/index.json.lock and write atomically (temp + rename);
        \\each fixture file is owned exclusively by its channel's writer.
        \\
        \\blocklist: `blocklist` maps `git config --global github.username`
        \\→ { providers: [provider-slug, ...] } — providers the hosts
        \\running as that user must never test PAID combos on (paid plan
        \\expired, credits exhausted, ...). A blocked provider's paid
        \\combos never become daemon candidates (either mode) and
        \\`fixtures capture` refuses them (exit 10); its free-grid combos
        \\stay workable. Entries use the strict provider slugs the
        \\fixture dims use (`opencode-go` → `opencodego`). Manual captures
        \\(`capture = .manual` on the harness rule) spend no new tokens and
        \\are exempt from it.
        \\
        \\manual-capture harnesses: a rule with `capture = .manual` has no
        \\headless launcher. The daemon never launches it — when a
        \\from-capture candidate is picked it prints
        \\`manual capture required for <fixture-id>` to stderr, so the
        \\invoking agent can run `agent-detect-dev fixtures capture
        \\--manual` itself when it is that harness. The writer then records
        \\`capture_kind: "manual"` and no prompt_invocation.
        \\
        \\daemon flags:
        \\  --write-log                 tee daemon output to fixtures/daemon.log
        \\  --poll-seconds=N            base poll interval (default 5;
        \\                              from-identity work ignores it and
        \\                              paces at 0.25s — it is zero-token)
        \\  --capture-review-seconds=N  pre/post capture pause (default 15)
        \\  --capture-timeout-seconds=N from-capture worker timeout (default 600)
        \\
        \\control: write pause/resume/stop/restart to fixtures/daemon.ctl
        \\(checked every ~1s; the daemon clears it after acting). restart
        \\finishes in-flight work, then reboots onto the current build —
        \\write it after `./scripts/zig build dev` replaced the executable. Ctrl+C
        \\is the graceful stop.
        \\
        \\subcommands (see each subcommand's `--help` for its flags — modes,
        \\staleness, and filters are shared and documented once):
        \\  (none), help, --help, -h   this help
        \\  daemon                     expand the queue-entry array (identity
        \\                              entries: declared generation; capture
        \\                              entries: real harness session), one
        \\                              candidate per poll — run as a user,
        \\                              never inside an agent; --write-log also
        \\                              writes all daemon output to
        \\                              fixtures/daemon.log
        \\  capture [--manual]         capture the current session into
        \\                              fixtures/from-capture/<id>.json (spawned
        \\                              by the daemon; fixtures only). --manual
        \\                              is the live-session path for harnesses
        \\                              with no headless launcher
        \\  prompt                     print the capture prompt (what a harness
        \\                              session is asked to run)
        \\  queue                      upsert one queue entry per refresh mode
        \\                              from the given dims/staleness flags (no
        \\                              evaluation; the daemon expands);
        \\                              --repair pops the backlog
        \\  dequeue                    DELETE matching queue entries (filters
        \\                              required; never touches fixtures)
        \\  status                     print the derived snapshot: fixtured
        \\                              counts, backlog sets, feasible-unfixtured
        \\                              totals, stale/fresh breakdowns (also
        \\                              maintains the backlog table)
        \\  index                      regenerate fixtures/index-data.json from
        \\                              the rule tables + the from-identity
        \\                              channel, keeping the hand-maintained
        \\                              direct facts (--check verifies instead)
        \\  identity                   regenerate the from-identity declarations
        \\                              over the feasible universe (zero tokens;
        \\                              the channel's reset/refresh tool)
        \\
        \\exit codes: 0 = ok, 2 = unrecognised argument, 3 = conflicting argument,
        \\4 = missing required arguments, 5 = incompatible environment, 6 = incomplete
        \\environment, 8 = unable to detect, 9 = agent data incomplete, 10 = capture
        \\refused, 11 = out of memory, 12 = index store error, 13 = filesystem I/O error
        \\
    ;

    /// flags shared by `fixtures queue` and `fixtures dequeue` (modes, staleness, filters). Referenced by both subcommand usages so the common surface is documented once.
    pub const queueDequeueFlags =
        \\refresh modes (queue stamps entries, dequeue filters them; both together
        \\→ exit 3; no flag → BOTH modes are queued per candidate):
        \\  --from-identity        resolve the declared identification from provided ids —
        \\                    observed; zero tokens; harness binary not required
        \\  --from-capture    launch the real harness (via the invocation of
        \\                    record) so it runs `fixtures capture` in a live
        \\                    model session — token-consuming,
        \\                    user-confirmed only
        \\
        \\filters (at least one required for queue/dequeue):
        \\  --fixture=ID  4-part <h>-<p>-<m>-<platform> id (exact; capture
        \\                entries only — --from-identity rejects it)
        \\  --agent=ID    3-part <h>-<p>-<m> id
        \\  --harness=H   constrain harness to H (any of H/P/M/PLAT; the
        \\                platform dim is capture-only — --from-identity
        \\                rejects --platform=, the from-identity channel
        \\                carries no platform dim)
        \\
        \\staleness (a queue entry carries a SET of criteria; a candidate is
        \\stale iff ANY carried criterion says stale; absent evidence ⇒ stale):
        \\  --stale                 the composite: output OR age 27 days OR
        \\                    harness-version OR invocation — the default when
        \\                    no staleness flag is given
        \\  --stale-by-output      the two channel files' outputs.identify are not
        \\                    both present and deep-equal (missing = stale)
        \\  --stale-by-days=N      mode-scoped age of meta.updated_at, in days
        \\  --stale-by-hours=N     ditto, in hours
        \\  --stale-by-minutes=N   ditto, in minutes — the daemon skips only
        \\                   when the file is still age-fresh
        \\  --stale-by-harness-version  meta.harness_version differs from a live
        \\                   version_invocation probe
        \\  --stale-by-invocation      the file's recorded invocation is missing
        \\                   or differs from the latest one in index.json
        \\  --refresh         carry NO criteria — every candidate is worked
        \\                   regardless of freshness. Conflicts with --stale and
        \\                   every --stale-* (exit 3). `--stale` together with an
        \\                   explicit --stale-* keeps the composite and lets the
        \\                   explicit flag overwrite just that component.
        \\
        \\other:
        \\  --repair          (queue only) pop the backlog and re-queue the
        \\                   now-actionable items against the current rule
        \\                   tables and grids; unresolvable /
        \\                   still-invocation-less items stay in the backlog
        \\  --free / --paid   membership in provider_map_to_free_models (the index file)
        \\
    ;

    /// usage for `fixtures queue` — printed by `fixtures queue --help` and on queue argument errors. Subcommand-scoped so an error never dumps the whole namespace help.
    pub const queueUsage =
        \\agent-detect fixtures queue — upsert queue entries (no evaluation)
        \\
        \\usage: agent-detect fixtures queue [staleness] [filters] [mode]
        \\
        \\One queue entry per selected mode is upserted from the given dims and
        \\staleness criteria (no mode flag → both `--from-identity` and
        \\`--from-capture` entries). With no staleness flag the full `--stale`
        \\composite is stamped; an explicit `--stale-*` forms the criteria set
        \\alone; `--stale` plus an explicit `--stale-*` overwrites just that
        \\composite component; `--refresh` stamps no criteria. The daemon
        \\expands entries — queue never evaluates. A re-assert of an existing
        \\(dims, mode, criteria, free) tuple replaces the entry in place and
        \\resets its `started_at` (a fresh sweep). At least one filter or
        \\staleness flag is required (or `--repair`).
        \\
    ++ queueDequeueFlags ++
        \\exit codes: 0 = ok, 2 = unrecognised argument, 3 = conflicting argument,
        \\4 = missing required arguments, 11 = out of memory, 12 = index store error,
        \\13 = filesystem I/O error
        \\
    ;

    /// usage for `fixtures dequeue` — printed by `fixtures dequeue --help` and on dequeue argument errors.
    pub const dequeueUsage =
        \\agent-detect fixtures dequeue — DELETE matching queue entries (never touches fixtures)
        \\
        \\usage: agent-detect fixtures dequeue [staleness] [filters] [mode]
        \\
        \\Deletes every `queue` entry matching the filters. Filters are
        \\required; no evaluation happens, nothing is captured. Dequeue
        \\defaulting mirrors queue, so a bare filter matches exactly the entry
        \\a bare upsert created; `--refresh` matches criteria-less entries.
        \\
    ++ queueDequeueFlags ++
        \\exit codes: 0 = ok, 2 = unrecognised argument, 3 = conflicting argument,
        \\4 = missing required arguments, 11 = out of memory, 12 = index store error,
        \\13 = filesystem I/O error
        \\
    ;

    /// true when the args after a `fixtures` subcommand contain a help flag (`help`, `--help`, `-h`) — lets `fixtures queue --help` print the subcommand usage instead of an argument error.
    pub fn subcommandWantsHelp(init: std.process.Init) bool {
        const a = init.arena.allocator();
        var args_it = std.process.Args.Iterator.initAllocator(init.minimal.args, a) catch return false;
        defer args_it.deinit();
        _ = args_it.skip(); // argv0
        _ = args_it.skip(); // "fixtures"
        _ = args_it.skip(); // subcommand
        while (args_it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "help")) return true;
        }
        return false;
    }

    /// print the `fixtures` namespace help and exit 0.
    pub fn runFixturesHelp(init: std.process.Init) !u8 {
        const io = init.io;
        writeOut(io, fixturesUsage);
        return 0;
    }

    // ------------------------------------------------------------------ index.json state store (queue + backlog + known_but_failed) ------------------------------------------------------------------

    // store v5 adds the `blocklist` table: per-user provider ids the hosts running as that user must never test (credits exhausted, rate-limited, ...), keyed by `git config --global github.username`.
    const INDEX_STORE_VERSION: i64 = 5;
    const INDEX_LOCK_BUDGET_MS: u64 = 5000;
    const INDEX_LOCK_RETRY_MS: u64 = 50;

    /// the fixtures directory every scanner/writer roots at. Production code uses the repo's `fixtures/`; the store tests re-root it at a throwaway tree via `setFixturesRootForTests`.
    var fixtures_root: []const u8 = "fixtures";

    /// test hook: point the channel-folder scanners at a throwaway tree (a directory containing `from-identity/` / `from-capture/`).
    pub fn setFixturesRootForTests(path: []const u8) void {
        fixtures_root = path;
    }

    /// backing store for a derived `fixtures_root` — the root is a `[]const u8` global read by every scanner/writer, so a derived path has to outlive this call.
    var fixtures_root_buf: [std.fs.max_path_bytes]u8 = undefined;

    /// re-root the fixtures dir so a from-capture worker always finds the repo's store, in precedence order:
    /// 1. `AGENT_DETECT_FIXTURES_DIR` (what the daemon sets for the workers it spawns), else
    /// 2. the default relative `fixtures/`, when it resolves in this cwd (the interactive/daemon case), else
    ///   3. `<repo>/fixtures` derived from the dev binary's own path.
    /// Step 3 exists because step 1 cannot be relied on: a harness that executes commands through a long-lived daemon of its own (cline routes them through its hub, started before the capture and with its own env and cwd) never forwards the variable, and step 2 then resolves against that daemon's cwd —
    /// leaving the worker with an empty store and a `no invocation of record` failure after a whole model session was spent.
    /// The dev binary always lives at `<repo>/zig-out/bin/`, so the repo is derivable without any inherited state.
    pub fn applyFixturesRootEnv(io: std.Io, env: *const std.process.Environ.Map) void {
        if (env.get("AGENT_DETECT_FIXTURES_DIR")) |dir| {
            fixtures_root = dir;
            return;
        }
        if (std.Io.Dir.cwd().statFile(io, "fixtures/index.json", .{})) |_| return else |_| {}
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const exe = selfPath(io, &buf) orelse return;
        const bin_dir = std.fs.path.dirname(exe) orelse return; // <repo>/zig-out/bin
        const zig_out = std.fs.path.dirname(bin_dir) orelse return; // <repo>/zig-out
        const repo = std.fs.path.dirname(zig_out) orelse return; // <repo>
        const derived = std.fmt.bufPrint(&fixtures_root_buf, "{s}/fixtures", .{repo}) catch return;
        // only trust it if the store really is there — a copied-out dev binary must not silently adopt an unrelated directory.
        var probe: [std.fs.max_path_bytes]u8 = undefined;
        const check = std.fmt.bufPrint(&probe, "{s}/index.json", .{derived}) catch return;
        if (std.Io.Dir.cwd().statFile(io, check, .{})) |_| {
            fixtures_root = derived;
        } else |_| {}
    }

    /// `{fixtures_root}/<name>` in a stack buffer (index + lock paths).
    fn fixturesJoin(name: []const u8, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
        return std.fmt.bufPrint(buf[0..], "{s}/{s}", .{ fixtures_root, name }) catch null;
    }

    /// the two per-channel folder names. The directory IS the channel — no channel key prefixes inside files.
    const IDENTITY_DIR = "from-identity";
    const CAPTURE_DIR = "from-capture";

    /// the canonical platforms of the fixtures universe.
    const platforms_all = [_][]const u8{ "darwin", "linux", "windows" };

    fn modeFolder(mode: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, mode, "from-identity")) return IDENTITY_DIR;
        if (std.mem.eql(u8, mode, "from-capture")) return CAPTURE_DIR;
        return null;
    }

    /// `fixtures/<folder>/<stem>.json` — a channel file's path. Caller owns.
    fn channelPath(a: std.mem.Allocator, folder: []const u8, stem: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "{s}/{s}/{s}.json", .{ fixtures_root, folder, stem });
    }

    /// current unix epoch seconds (staleness source / ledger stamps).
    fn unixNow(io: std.Io) i64 {
        const ts = std.Io.Clock.Timestamp.now(io, .real);
        return ts.raw.toSeconds();
    }

    /// fresh default store root (missing index.json → this).
    fn emptyRoot(a: std.mem.Allocator) !std.json.Value {
        var root: std.json.Value = .{ .object = .empty };
        try root.object.put(a, "store_version", .{ .integer = INDEX_STORE_VERSION });
        try root.object.put(a, "queue", .{ .array = std.json.Array.init(a) });
        var backlog: std.json.Value = .{ .object = .empty };
        try backlog.object.put(a, "known_but_failed", .{ .object = .empty });
        try root.object.put(a, "backlog", backlog);
        try root.object.put(a, "invocations", .{ .object = .empty });
        try root.object.put(a, "blocklist", .{ .object = .empty });
        return root;
    }

    /// acquire the exclusive lock on `<root>/index.json.lock` (creating it when missing). Retries with `tryLock` on a ~5s budget, sleeping 50ms between attempts. Kernel-managed locks release on exit/crash — no stale-lock heuristics. Caller owns the returned file; closing it unlocks.
    fn acquireIndexLock(io: std.Io) !std.Io.File {
        std.Io.Dir.cwd().createDirPath(io, fixtures_root) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return error.FilesystemIoError,
        };
        var lock_buf: [std.fs.max_path_bytes]u8 = undefined;
        const lock_path = fixturesJoin("index.json.lock", &lock_buf) orelse return error.FilesystemIoError;
        const lock_file = std.Io.Dir.cwd().createFile(io, lock_path, .{}) catch return error.FilesystemIoError;
        errdefer lock_file.close(io);
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .{ .nanoseconds = @as(i96, INDEX_LOCK_BUDGET_MS) * std.time.ns_per_ms }, .clock = .boot });
        while (true) {
            if (lock_file.tryLock(io, .exclusive) catch return error.FilesystemIoError) break;
            const now = std.Io.Clock.Timestamp.now(io, .boot);
            if (now.raw.nanoseconds >= deadline.raw.nanoseconds) return error.IndexStoreLockTimeout;
            std.Io.sleep(io, .{ .nanoseconds = INDEX_LOCK_RETRY_MS * std.time.ns_per_ms }, .boot) catch return error.IndexStoreLockTimeout;
        }
        return lock_file;
    }

    /// parse `fixtures/index.json` into a `std.json.Value` tree.
    /// Missing file → the empty store; corrupt/unparseable/unknown `store_version` → `error.IndexStoreError` (exit 12).
    /// Readers take no lock (the temp+rename write protocol makes visibility atomic).
    /// The legacy store v1 tables (`fixtures` map + `errors` ledger — both superseded by the per-channel fixture files, and the free axis' original table) are dropped on load and never re-serialized: back-compat by drop, not dual-read.
    fn indexLoad(io: std.Io, a: std.mem.Allocator) !std.json.Value {
        var idx_buf: [std.fs.max_path_bytes]u8 = undefined;
        const index_path = fixturesJoin("index.json", &idx_buf) orelse return error.IndexStoreError;
        const data = std.Io.Dir.cwd().readFileAlloc(io, index_path, a, @fromBackingInt(@intCast(1 << 26))) catch |err| switch (err) {
            error.FileNotFound => return emptyRoot(a),
            else => return error.IndexStoreError,
        };
        var parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return error.IndexStoreError;
        if (parsed.value != .object) return error.IndexStoreError;
        const sv = parsed.value.object.get("store_version") orelse return error.IndexStoreError;
        if (sv != .integer or sv.integer != INDEX_STORE_VERSION) return error.IndexStoreError;
        _ = parsed.value.object.orderedRemove("fixtures");
        _ = parsed.value.object.orderedRemove("errors");
        _ = parsed.value.object.orderedRemove("free_provider_to_model");
        // store v2 strays — known_but_failed moved inside backlog, and the invocation table is `invocations` (a `curation` key never shipped).
        _ = parsed.value.object.orderedRemove("known_but_failed");
        _ = parsed.value.object.orderedRemove("curation");
        // v4 → v5: the blocklist table is new; default it in so readers never branch on a missing key.
        if (parsed.value.object.get("blocklist") == null) {
            try parsed.value.object.put(a, "blocklist", .{ .object = .empty });
        }
        return parsed.value;
    }

    /// serialize `root` and atomically write it over `fixtures/index.json` (temp + rename). Called while holding the exclusive lock.
    fn indexSave(io: std.Io, a: std.mem.Allocator, root: std.json.Value) !void {
        const json_bytes = std.json.Stringify.valueAlloc(a, root, .{ .whitespace = .indent_2 }) catch return error.IndexStoreError;
        var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
        var idx_buf: [std.fs.max_path_bytes]u8 = undefined;
        const tmp_path = fixturesJoin("index.json.tmp", &tmp_buf) orelse return error.FilesystemIoError;
        const index_path = fixturesJoin("index.json", &idx_buf) orelse return error.FilesystemIoError;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = json_bytes }) catch return error.FilesystemIoError;
        std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), index_path, io) catch return error.FilesystemIoError;
    }

    /// get-or-create the object under `root[key]`.
    fn getOrPutObject(a: std.mem.Allocator, root: *std.json.Value, key: []const u8) !*std.json.ObjectMap {
        if (root.* != .object) return error.IndexStoreError;
        const gop = try root.object.getOrPut(a, key);
        if (!gop.found_existing) gop.value_ptr.* = .{ .object = .empty };
        if (gop.value_ptr.* != .object) return error.IndexStoreError;
        return &gop.value_ptr.object;
    }

    /// get-or-create the array under `root[key]`.
    fn getOrPutArray(a: std.mem.Allocator, root: *std.json.Value, key: []const u8) !*std.json.Array {
        if (root.* != .object) return error.IndexStoreError;
        const gop = try root.object.getOrPut(a, key);
        if (!gop.found_existing) gop.value_ptr.* = .{ .array = std.json.Array.init(a) };
        if (gop.value_ptr.* != .array) return error.IndexStoreError;
        return &gop.value_ptr.array;
    }

    // ------------------------------------------------------------------ store data shapes ------------------------------------------------------------------

    /// One entry in the `queue` array — a filter tuple, never a concrete work item (only the daemon expands).
    /// Dims are nullable filters.
    /// The entry carries a SET of staleness criteria (a candidate is stale iff ANY carried criterion says stale); all four absent = a `--refresh` entry (every candidate is worked).
    /// `free` is a nullable affirmative boolean (null = unset).
    /// `started_at` is stamped by the daemon on first work of the entry — the pop protocol's comparison anchor; there is no `finished_at` (fully-satisfied entries are purged).
    /// `runner` records the enqueueing pid (provenance lives here only — fixture files carry no runner).
    pub const QueueEntry = struct {
        harness: ?[]const u8 = null,
        provider: ?[]const u8 = null,
        model: ?[]const u8 = null,
        platform: ?[]const u8 = null,
        mode: []const u8 = "",
        stale_by_output: bool = false,
        stale_by_minutes: ?i64 = null,
        stale_by_harness_version: bool = false,
        stale_by_invocation: bool = false,
        free: ?bool = null,
        runner: i64 = 0,
        started_at: ?i64 = null,
    };

    /// the staleness criteria a queue entry carries, as stamped from the CLI flags.
    /// A candidate is stale iff ANY carried criterion says stale (OR, short-circuit per candidate); no criteria carried = a `--refresh` entry (everything is worked).
    pub const StaleCriteria = struct {
        output: bool = false,
        minutes: ?i64 = null,
        harness_version: bool = false,
        invocation: bool = false,

        /// the `--stale` composite: output OR age 27 days OR harness-version OR invocation.
        /// This is what a queue upsert carries when no staleness flag is given — idle re-queues only pick genuinely stale combos, and `--refresh` is the one explicit opt back into full re-evaluation.
        pub const composite: StaleCriteria = .{
            .output = true,
            .minutes = 27 * 24 * 60,
            .harness_version = true,
            .invocation = true,
        };

        pub fn isNone(self: StaleCriteria) bool {
            return !self.output and self.minutes == null and
                !self.harness_version and !self.invocation;
        }

        pub fn eql(x: StaleCriteria, y: StaleCriteria) bool {
            return x.output == y.output and x.minutes == y.minutes and
                x.harness_version == y.harness_version and x.invocation == y.invocation;
        }
    };

    /// one channel file loaded from `fixtures/<folder>/<stem>.json` — the dims come from the stem (the filename is the only channel key);
    /// `identify` is `outputs.identify`;
    /// the meta fields are the ledger + curation stamps.
    /// `platform` is capture-only — from-identity files carry no platform (the filename is the agent id).
    /// `exists == false` for absent/unparseable files (the caller treats absent evidence as stale).
    pub const ChannelFile = struct {
        stem: []const u8 = "",
        harness: []const u8 = "",
        provider: []const u8 = "",
        model: []const u8 = "",
        platform: []const u8 = "",
        valid_stem: bool = false,
        exists: bool = false,
        identify: ?std.json.Value = null,
        updated_at: ?i64 = null,
        harness_version: ?[]const u8 = null,
        prompt_invocation: ?[]const []const u8 = null,
        version_invocation: ?[]const []const u8 = null,
        /// `meta.capture_kind`: "programmatic" (or absent, the legacy default) or "manual".
        capture_kind: ?[]const u8 = null,
    };

    /// load `fixtures/<folder>/<stem>.json` into a `ChannelFile`. Missing or unparseable → the zero file with `exists = false` (no error — absence is a staleness input, not a fault).
    /// The stem split is channel-aware: from-identity stems are the 3-part agent id (the filename IS the agent id — the platform dim is capture-only), from-capture stems stay the 4-part fixture id.
    pub fn loadChannelFile(io: std.Io, a: std.mem.Allocator, folder: []const u8, stem: []const u8) !ChannelFile {
        var cf = ChannelFile{ .stem = stem };
        if (std.mem.eql(u8, folder, IDENTITY_DIR)) {
            if (splitId(a, stem, 3)) |parts| {
                cf.harness = parts[0];
                cf.provider = parts[1];
                cf.model = parts[2];
                cf.valid_stem = true;
            } else |_| {}
        } else if (splitFixtureId(a, stem)) |parts| {
            cf.harness = parts[0];
            cf.provider = parts[1];
            cf.model = parts[2];
            cf.platform = parts[3];
            cf.valid_stem = true;
        } else |_| {}
        const path = try channelPath(a, folder, stem);
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, @fromBackingInt(@intCast(1 << 24))) catch return cf;
        // no `a.free(data)` — the returned Value aliases the parsed buffer (see zig.md: freeing an aliased arena slice clobbers it).
        const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return cf;
        if (parsed.value != .object) return cf;
        cf.exists = true;
        if (parsed.value.object.get("outputs")) |outputs| {
            if (outputs == .object) {
                cf.identify = outputs.object.get("identify");
                if (cf.identify != null and cf.identify.? != .object) cf.identify = null;
            }
        }
        if (parsed.value.object.get("meta")) |meta| {
            if (meta == .object) {
                const mo = meta.object;
                cf.updated_at = jint(mo, "updated_at");
                cf.harness_version = jstr(mo, "harness_version");
                cf.prompt_invocation = stringArrayFromValue(a, mo.get("prompt_invocation"));
                cf.version_invocation = stringArrayFromValue(a, mo.get("version_invocation"));
                cf.capture_kind = jstr(mo, "capture_kind");
            }
        }
        return cf;
    }

    /// the harness rule's capture mode; unknown dims fall back to `.programmatic` (never guess manual).
    fn harnessCaptureMode(a: std.mem.Allocator, harness: []const u8) rules.CaptureMode {
        const canon = canonicalIdFor(a, HarnessRule, &rulesForHarnesses, harness) orelse return .programmatic;
        const rule = rules.harnessRuleForName(canon) orelse return .programmatic;
        return rule.capture;
    }

    /// is this capture file a manual observation (`meta.capture_kind = "manual"`)?
    fn channelFileIsManual(cf: ChannelFile) bool {
        const kind = cf.capture_kind orelse return false;
        return std.mem.eql(u8, kind, "manual");
    }

    /// write a whole channel file atomically (temp + rename) — the writer owns the file; no merge, no store row.
    /// The directory is created on demand (the fixture root exists by lock-file grace).
    fn writeChannelFile(a: std.mem.Allocator, io: std.Io, folder: []const u8, stem: []const u8, root: std.json.Value) !void {
        const json_bytes = try std.json.Stringify.valueAlloc(a, root, .{ .whitespace = .indent_2 });
        const dir_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ fixtures_root, folder });
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return error.FilesystemIoError,
        };
        const path = try channelPath(a, folder, stem);
        const tmp_path = try std.fmt.allocPrint(a, "{s}.tmp", .{path});
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = json_bytes }) catch return error.FilesystemIoError;
        std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), path, io) catch return error.FilesystemIoError;
    }

    /// deep equality of two `outputs.identify` objects — the `--stale-by-output` criterion.
    /// Order-independent structural comparison: the two channels are written by different workers, so key order is not meaningful.
    pub fn identifyEqual(x: std.json.Value, y: std.json.Value) bool {
        switch (x) {
            .null => return y == .null,
            .bool => |b| return y == .bool and y.bool == b,
            .integer => |i| return y == .integer and y.integer == i,
            .float => |f| return y == .float and y.float == f,
            .number_string => |s| return y == .number_string and std.mem.eql(u8, y.number_string, s),
            .string => |s| return y == .string and std.mem.eql(u8, y.string, s),
            .array => |arr| {
                if (y != .array or y.array.items.len != arr.items.len) return false;
                for (arr.items, y.array.items) |xi, yi| {
                    if (!identifyEqual(xi, yi)) return false;
                }
                return true;
            },
            .object => |obj| {
                if (y != .object or y.object.count() != obj.count()) return false;
                var it = obj.iterator();
                while (it.next()) |kv| {
                    const yv = y.object.get(kv.key_ptr.*) orelse return false;
                    if (!identifyEqual(kv.value_ptr.*, yv)) return false;
                }
                return true;
            },
        }
    }

    /// the feasibility grids — the committed index file's association arrays are
    /// the reference: harness `providers` (harness → provider cells) and provider
    /// `models` (provider → model-id cells).
    /// A pair is feasible iff its cell is present; feasible-unfixtured combos are the from-identity backlog universe (impossible combos never become candidates).
    /// A missing/broken file loads as the empty set (the daemon then expands nothing).
    pub const FeasibilityGrids = struct {
        harness_provider: std.StringHashMap(void),
        provider_model: std.StringHashMap(void),

        pub fn empty(a: std.mem.Allocator) FeasibilityGrids {
            return .{
                .harness_provider = std.StringHashMap(void).init(a),
                .provider_model = std.StringHashMap(void).init(a),
            };
        }

        pub fn putHarnessProvider(self: *FeasibilityGrids, a: std.mem.Allocator, h: []const u8, p: []const u8) !void {
            try self.harness_provider.put(try std.fmt.allocPrint(a, "{s}|{s}", .{ h, p }), {});
        }

        pub fn putProviderModel(self: *FeasibilityGrids, a: std.mem.Allocator, p: []const u8, m: []const u8) !void {
            try self.provider_model.put(try std.fmt.allocPrint(a, "{s}|{s}", .{ p, m }), {});
        }

        pub fn hpHas(self: *const FeasibilityGrids, h: []const u8, p: []const u8) bool {
            var buf: [256]u8 = undefined;
            const key = std.fmt.bufPrint(&buf, "{s}|{s}", .{ h, p }) catch return false;
            return self.harness_provider.contains(key);
        }

        pub fn pmHas(self: *const FeasibilityGrids, p: []const u8, m: []const u8) bool {
            var buf: [256]u8 = undefined;
            const key = std.fmt.bufPrint(&buf, "{s}|{s}", .{ p, m }) catch return false;
            return self.provider_model.contains(key);
        }

        /// load both grids from the embedded index file's direct association arrays (same structures the CSV loaders built — the file is their successor).
        pub fn load(a: std.mem.Allocator) !FeasibilityGrids {
            var self = empty(a);
            const idx = index_data.Index.load(a) catch return self;
            for (idx.harnesses) |hv| {
                if (hv != .object) continue;
                const h = blk: {
                    const id = hv.object.get("id") orelse continue;
                    if (id != .string) continue;
                    break :blk id.string;
                };
                const prov = hv.object.get("providers") orelse continue;
                if (prov != .array) continue;
                for (prov.array.items) |pv| {
                    if (pv == .string) try self.putHarnessProvider(a, h, pv.string);
                }
            }
            for (idx.providers) |pv| {
                if (pv != .object) continue;
                const p = blk: {
                    const id = pv.object.get("id") orelse continue;
                    if (id != .string) continue;
                    break :blk id.string;
                };
                const mods = pv.object.get("models") orelse continue;
                if (mods != .array) continue;
                for (mods.array.items) |mv| {
                    if (mv == .string) try self.putProviderModel(a, p, mv.string);
                }
            }
            return self;
        }
    };

    // ------------------------------------------------------------------ backlog (actionable gaps) + known_but_failed (failure memory) ------------------------------------------------------------------

    /// the backlog sets, in store order.
    /// The three unknown_* dim sets hold unique dim slugs from unresolvable stems (folder stems and invocations-table ids alike);
    /// `unknown_invocations` holds fixture ids of from-capture files that carry no invocation of record — the signal to the dev agent that rules/argv are still needed for a successful (re-)capture.
    /// `known_but_failed` lives inside the backlog too (flat id → redacted message).
    /// Never null/empty strings; a stem that can't split 4-way attributes no dim and lands in no set (the envelope test flags the file).
    const backlog_sets = [_][]const u8{ "unknown_harnesses", "unknown_providers", "unknown_models", "unknown_invocations" };

    fn strLess(_: void, x: []const u8, y: []const u8) bool {
        return std.mem.lessThan(u8, x, y);
    }

    /// the stored items of one backlog set (strings, as stored). Caller owns the returned slice (`a.free` it).
    pub fn backlogItems(a: std.mem.Allocator, root: *const std.json.Value, set: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (root.* != .object) return out.toOwnedSlice(a);
        const bl = root.object.get("backlog") orelse return out.toOwnedSlice(a);
        if (bl != .object) return out.toOwnedSlice(a);
        const arr = bl.object.get(set) orelse return out.toOwnedSlice(a);
        if (arr != .array) return out.toOwnedSlice(a);
        for (arr.array.items) |item| {
            if (item == .string) try out.append(a, item.string);
        }
        return out.toOwnedSlice(a);
    }

    /// idempotent union of `items` into backlog set `set` (sorted, unique).
    pub fn backlogUnionPure(a: std.mem.Allocator, root: *std.json.Value, set: []const u8, items: []const []const u8) !void {
        const bl = try getOrPutObject(a, root, "backlog");
        var merged: std.ArrayList([]const u8) = .empty;
        if (bl.getPtr(set)) |arr_v| {
            if (arr_v.* == .array) {
                for (arr_v.array.items) |item| {
                    if (item == .string) try merged.append(a, item.string);
                }
            }
        }
        outer: for (items) |item| {
            for (merged.items) |m| {
                if (std.mem.eql(u8, m, item)) continue :outer;
            }
            try merged.append(a, item);
        }
        std.mem.sort([]const u8, merged.items, {}, strLess);
        var arr: std.json.Array = std.json.Array.init(a);
        for (merged.items) |m| try arr.append(.{ .string = m });
        try bl.put(a, set, .{ .array = arr });
    }

    /// remove one item from a backlog set (no-op when absent). Mutates through `getPtr` — a by-value copy would dangle (see zig.md). `a` should be the store's arena: the replacement array lives as long as the store tree.
    pub fn backlogRemovePure(a: std.mem.Allocator, root: *std.json.Value, set: []const u8, item: []const u8) void {
        if (root.* != .object) return;
        const bl = root.object.getPtr("backlog") orelse return;
        if (bl.* != .object) return;
        const arr_v = bl.object.getPtr(set) orelse return;
        if (arr_v.* != .array) return;
        var kept: std.json.Array = std.json.Array.init(a);
        for (arr_v.array.items) |entry| {
            if (entry == .string and std.mem.eql(u8, entry.string, item)) continue;
            kept.append(entry) catch return;
        }
        arr_v.* = .{ .array = kept };
    }

    /// the longest message a `known_but_failed` entry stores.
    const KNOWN_BUT_FAILED_MAX = 400;

    /// put (or overwrite — last failure wins) a `known_but_failed` message for a fixture id.
    /// The message is project-path and home-path redacted, key-shaped strings elided, and truncated before it touches the committed store.
    /// Informational only — pops never gate on it.
    pub fn knownButFailedPutPure(a: std.mem.Allocator, root: *std.json.Value, fixture_id: []const u8, message: []const u8, home: []const u8, project: []const u8) !void {
        const bl = try getOrPutObject(a, root, "backlog");
        const gop = try bl.getOrPut(a, "known_but_failed");
        if (!gop.found_existing) gop.value_ptr.* = .{ .object = .empty };
        if (gop.value_ptr.* != .object) return error.IndexStoreError;
        try gop.value_ptr.object.put(a, fixture_id, .{ .string = try redactMessage(a, message, home, project) });
    }

    /// remove a `known_but_failed` entry (any channel of the combo succeeded — the fixture file is the success memory).
    pub fn knownButFailedClearPure(root: *std.json.Value, fixture_id: []const u8) void {
        if (root.* != .object) return;
        const bl = root.object.getPtr("backlog") orelse return;
        if (bl.* != .object) return;
        const kb = bl.object.getPtr("known_but_failed") orelse return;
        if (kb.* != .object) return;
        _ = kb.object.swapRemove(fixture_id);
    }

    /// the failure message for a fixture id, or null.
    pub fn knownButFailedFor(root: *const std.json.Value, fixture_id: []const u8) ?[]const u8 {
        if (root.* != .object) return null;
        const bl = root.object.get("backlog") orelse return null;
        if (bl != .object) return null;
        const kb = bl.object.get("known_but_failed") orelse return null;
        if (kb != .object) return null;
        const v = kb.object.get(fixture_id) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    /// the providers the given user must never test, from the store's `blocklist` map (`<github-username> → { providers: [...] }`).
    /// Unknown user / malformed entries → empty.
    /// The entries are strict provider slugs — the same alphanumeric ids the fixture dims use (`opencode-go` → `opencodego`).
    pub fn blocklistProvidersFor(a: std.mem.Allocator, root: *const std.json.Value, username: []const u8) ![]const []const u8 {
        if (username.len == 0) return &.{};
        if (root.* != .object) return &.{};
        const bl = root.object.get("blocklist") orelse return &.{};
        if (bl != .object) return &.{};
        const entry = bl.object.get(username) orelse return &.{};
        if (entry != .object) return &.{};
        const providers = entry.object.get("providers") orelse return &.{};
        if (providers != .array) return &.{};
        var list: std.ArrayList([]const u8) = .empty;
        for (providers.array.items) |item| {
            if (item != .string) continue;
            if (item.string.len == 0) continue;
            try list.append(a, item.string);
        }
        return list.toOwnedSlice(a);
    }

    /// is `provider_slug` on the blocklist? Exact, case-sensitive match (slugs are machine-written rule ids, not user input).
    pub fn providerBlocked(blocked: []const []const u8, provider_slug: []const u8) bool {
        for (blocked) |p| {
            if (std.mem.eql(u8, p, provider_slug)) return true;
        }
        return false;
    }

    /// the git identity the blocklist keys on: `git config get --global github.username` (the modern subcommand), falling back to the portable `git config --global --get` form for older gits.
    /// null when unset — nothing is blocklisted then.
    fn gitConfigUsername(a: std.mem.Allocator, io: std.Io) ?[]const u8 {
        const argv_get = [_][]const u8{ "git", "config", "get", "--global", "github.username" };
        const argv_fallback = [_][]const u8{ "git", "config", "--global", "--get", "github.username" };
        const forms = [_][]const []const u8{ &argv_get, &argv_fallback };
        for (forms) |argv| {
            var child = std.process.spawn(io, .{
                .argv = argv,
                .stdout = .pipe,
                .stderr = .ignore,
            }) catch return null;
            const out = readChildOutput(a, io, child, false) catch {
                // reap the child even when the drain fails — an un-waited child lingers as a zombie.
                _ = child.wait(io) catch {};
                return null;
            };
            const term = child.wait(io) catch return null;
            if (term != .exited or term.exited != 0) continue;
            const trimmed = std.mem.trim(u8, out, " \t\r\n");
            if (trimmed.len == 0) continue;
            return a.dupe(u8, trimmed) catch null;
        }
        return null;
    }

    fn isTokenChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
    }

    /// redact project/home paths + key-shaped strings and truncate to `KNOWN_BUT_FAILED_MAX` chars.
    fn redactMessage(a: std.mem.Allocator, message: []const u8, home: []const u8, project: []const u8) ![]u8 {
        const red = try redactPaths(a, message, project, home);
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < red.len) {
            if (std.mem.startsWith(u8, red[i..], "sk-") and
                i + 3 < red.len and isTokenChar(red[i + 3]) and
                (i == 0 or !isTokenChar(red[i - 1])))
            {
                try out.appendSlice(a, "<redacted>");
                i += 3;
                while (i < red.len and isTokenChar(red[i])) i += 1;
            } else if (std.mem.startsWith(u8, red[i..], "Bearer ")) {
                try out.appendSlice(a, "Bearer <redacted>");
                i += 7;
                while (i < red.len and isTokenChar(red[i])) i += 1;
            } else {
                try out.append(a, red[i]);
                i += 1;
            }
        }
        if (out.items.len > KNOWN_BUT_FAILED_MAX) {
            return std.fmt.allocPrint(a, "{s}…", .{out.items[0..KNOWN_BUT_FAILED_MAX]});
        }
        return out.toOwnedSlice(a);
    }

    /// an invocation of record — the argv that launches `fixtures capture` inside a live session (`prompt`) plus the availability/ version probe (`version`).
    /// Authored by the dev agent into the store's `invocations` table (the pre-success signal); a successful capture records the invocation it ran under into the file's own `meta`.
    /// Zig reads invocations only to handle pop and `--repair`.
    pub const Invocation = struct {
        prompt: ?[]const []const u8 = null,
        version: ?[]const []const u8 = null,
    };

    /// the whole `invocations` table as a map (id → Invocation).
    pub fn invocationsTable(a: std.mem.Allocator, root: *const std.json.Value) !std.StringHashMap(Invocation) {
        var map = std.StringHashMap(Invocation).init(a);
        if (root.* != .object) return map;
        const inv = root.object.get("invocations") orelse return map;
        if (inv != .object) return map;
        var it = inv.object.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.* != .object) continue;
            const o = kv.value_ptr.object;
            try map.put(kv.key_ptr.*, .{
                .prompt = stringArrayFromValue(a, o.get("prompt_invocation")),
                .version = stringArrayFromValue(a, o.get("version_invocation")),
            });
        }
        return map;
    }

    /// the invocation of record for one fixture id from the store's `invocations` table, or null.
    pub fn invocationFromTable(a: std.mem.Allocator, root: *const std.json.Value, fixture_id: []const u8) !?Invocation {
        if (root.* != .object) return null;
        const inv = root.object.get("invocations") orelse return null;
        if (inv != .object) return null;
        const v = inv.object.get(fixture_id) orelse return null;
        if (v != .object) return null;
        return .{
            .prompt = stringArrayFromValue(a, v.object.get("prompt_invocation")),
            .version = stringArrayFromValue(a, v.object.get("version_invocation")),
        };
    }

    /// element-wise argv equality (null ⇔ null).
    fn argvEqual(x: ?[]const []const u8, y: ?[]const []const u8) bool {
        if (x == null or y == null) return x == null and y == null;
        if (x.?.len != y.?.len) return false;
        for (x.?, y.?) |xa, ya| {
            if (!std.mem.eql(u8, xa, ya)) return false;
        }
        return true;
    }

    /// scan one channel folder for fixture-file stems. Subfolders are scanned only as their own universes.
    pub fn scanFolderStems(io: std.Io, a: std.mem.Allocator, folder: []const u8) ![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        const dir_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ fixtures_root, folder });
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return out.toOwnedSlice(a);
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |ent| {
            if (ent.kind != .file) continue;
            const name = ent.name;
            if (name.len <= ".json".len or !std.mem.endsWith(u8, name, ".json")) continue;
            const stem = name[0 .. name.len - ".json".len];
            // dupe: `ent.name` is only valid until the next iteration
            try out.append(a, try a.dupe(u8, stem));
        }
        return out.toOwnedSlice(a);
    }

    /// refresh the backlog from a full scan: union in the gaps the scan finds, remove the items that have resolved (a dim now covered by a rule; an invocation now authored — in the store's table or the file's own meta).
    /// Idempotent; called under the store lock by the daemon's pick and `fixtures status`.
    pub fn refreshBacklogPure(io: std.Io, a: std.mem.Allocator, root: *std.json.Value) !void {
        var unk_h: std.ArrayList([]const u8) = .empty;
        var unk_p: std.ArrayList([]const u8) = .empty;
        var unk_m: std.ArrayList([]const u8) = .empty;
        var unk_inv: std.ArrayList([]const u8) = .empty;
        const inv_table = try invocationsTable(a, root);
        for ([_][]const u8{ IDENTITY_DIR, CAPTURE_DIR }) |folder| {
            const stems = try scanFolderStems(io, a, folder);
            for (stems) |stem| {
                // channel-aware split — from-identity stems are the 3-part agent id
                var parts: [4][]const u8 = undefined;
                if (std.mem.eql(u8, folder, IDENTITY_DIR)) {
                    const p3 = splitId(a, stem, 3) catch continue; // malformed stems flag in the envelope test
                    parts = .{ p3[0], p3[1], p3[2], "" };
                } else {
                    const p4 = splitFixtureId(a, stem) catch continue; // malformed stems flag in the envelope test
                    parts = .{ p4[0], p4[1], p4[2], p4[3] };
                }
                const h_ok = canonicalIdFor(a, HarnessRule, &rulesForHarnesses, parts[0]) != null;
                const p_ok = canonicalIdFor(a, ProviderRule, &rulesForProviders, parts[1]) != null;
                const m_ok = canonicalIdFor(a, ModelRule, &rulesForModels, parts[2]) != null;
                if (!h_ok) try unk_h.append(a, parts[0]);
                if (!p_ok) try unk_p.append(a, parts[1]);
                if (!m_ok) try unk_m.append(a, parts[2]);
                if (std.mem.eql(u8, folder, CAPTURE_DIR)) {
                    // no invocation of record anywhere → the dev agent still needs to author one for a successful (re-)capture.
                    // Manual captures are exempt: there is no headless invocation to author, and the daemon emits the manual command instead.
                    const cf = try loadChannelFile(io, a, folder, stem);
                    const manual = channelFileIsManual(cf) or harnessCaptureMode(a, parts[0]) == .manual;
                    if (!manual and cf.prompt_invocation == null and !inv_table.contains(stem)) try unk_inv.append(a, stem);
                }
            }
        }
        // invocations-table ids whose dims don't resolve are gaps too — authored argv for an unknown dim is exactly a rules signal.
        var kit = inv_table.keyIterator();
        while (kit.next()) |k| {
            const parts = splitFixtureId(a, k.*) catch continue;
            if (canonicalIdFor(a, HarnessRule, &rulesForHarnesses, parts[0]) == null) try unk_h.append(a, parts[0]);
            if (canonicalIdFor(a, ProviderRule, &rulesForProviders, parts[1]) == null) try unk_p.append(a, parts[1]);
            if (canonicalIdFor(a, ModelRule, &rulesForModels, parts[2]) == null) try unk_m.append(a, parts[2]);
        }
        try backlogUnionPure(a, root, "unknown_harnesses", unk_h.items);
        try backlogUnionPure(a, root, "unknown_providers", unk_p.items);
        try backlogUnionPure(a, root, "unknown_models", unk_m.items);
        try backlogUnionPure(a, root, "unknown_invocations", unk_inv.items);
        // removals — an item that resolves leaves the backlog.
        for (backlog_sets, 0..) |set, si| {
            const items = try backlogItems(a, root, set);
            for (items) |item| {
                const resolved = switch (si) {
                    0 => canonicalIdFor(a, HarnessRule, &rulesForHarnesses, item) != null,
                    1 => canonicalIdFor(a, ProviderRule, &rulesForProviders, item) != null,
                    2 => canonicalIdFor(a, ModelRule, &rulesForModels, item) != null,
                    else => blk: {
                        // resolved when an invocation of record exists (table or file meta), the capture is manual (no invocation needed), or the capture file is gone (no file → nothing to act on for the gap); a load error keeps the item (a broken file is still a signal).
                        if (inv_table.contains(item)) break :blk true;
                        const cf = loadChannelFile(io, a, CAPTURE_DIR, item) catch break :blk false;
                        break :blk !cf.exists or cf.prompt_invocation != null or channelFileIsManual(cf) or harnessCaptureMode(a, cf.harness) == .manual;
                    },
                };
                if (resolved) backlogRemovePure(a, root, set, item);
            }
        }
    }

    // ------------------------------------------------------------------ queue entry (de)serialization + pure ops ------------------------------------------------------------------

    /// serialize a queue entry.
    /// Null-as-absent: unset optional fields are omitted from the store (the reader treats missing as null), keeping the committed JSON free of `: null` bloat.
    /// Structure source of truth: `fixtures/index.d.ts`.
    fn queueEntryValue(a: std.mem.Allocator, e: QueueEntry) !std.json.Value {
        var o: std.json.Value = .{ .object = .empty };
        if (e.harness) |v| try o.object.put(a, "harness", .{ .string = v });
        if (e.provider) |v| try o.object.put(a, "provider", .{ .string = v });
        if (e.model) |v| try o.object.put(a, "model", .{ .string = v });
        if (e.platform) |v| try o.object.put(a, "platform", .{ .string = v });
        try o.object.put(a, "mode", .{ .string = e.mode });
        const crit = StaleCriteria{
            .output = e.stale_by_output,
            .minutes = e.stale_by_minutes,
            .harness_version = e.stale_by_harness_version,
            .invocation = e.stale_by_invocation,
        };
        if (crit.eql(StaleCriteria.composite)) {
            // shorthand: the full composite stores as `stale: true`
            try o.object.put(a, "stale", .{ .bool = true });
        } else {
            if (e.stale_by_output) try o.object.put(a, "stale_by_output", .{ .bool = true });
            if (e.stale_by_minutes) |v| try o.object.put(a, "stale_by_minutes", .{ .integer = v });
            if (e.stale_by_harness_version) try o.object.put(a, "stale_by_harness_version", .{ .bool = true });
            if (e.stale_by_invocation) try o.object.put(a, "stale_by_invocation", .{ .bool = true });
        }
        if (e.free) |v| try o.object.put(a, "free", .{ .bool = v });
        // runner last — provenance trails the work-defining fields
        if (e.started_at) |v| try o.object.put(a, "started_at", .{ .integer = v });
        try o.object.put(a, "runner", .{ .integer = e.runner });
        return o;
    }

    fn queueEntryFromValue(v: std.json.Value) !QueueEntry {
        if (v != .object) return error.IndexStoreError;
        const o = v.object;
        var out = QueueEntry{
            .harness = jstr(o, "harness"),
            .provider = jstr(o, "provider"),
            .model = jstr(o, "model"),
            .platform = jstr(o, "platform"),
            .mode = sjstr(o, "mode"),
            .stale_by_output = jbool(o, "stale_by_output") orelse false,
            .stale_by_minutes = jint(o, "stale_by_minutes"),
            .stale_by_harness_version = jbool(o, "stale_by_harness_version") orelse false,
            .stale_by_invocation = jbool(o, "stale_by_invocation") orelse false,
            .free = jbool(o, "free"),
            .runner = sjint(o, "runner"),
            .started_at = jint(o, "started_at"),
        };
        // shorthand: `stale: true` expands to the full composite
        if (jbool(o, "stale") orelse false) {
            out.stale_by_output = StaleCriteria.composite.output;
            out.stale_by_minutes = StaleCriteria.composite.minutes;
            out.stale_by_harness_version = StaleCriteria.composite.harness_version;
            out.stale_by_invocation = StaleCriteria.composite.invocation;
        }
        return out;
    }

    /// the shared validator — single source of truth for valid queue entries.
    /// Called by BOTH the queue writer and the daemon reader.
    /// The mode is one of the two refresh flavours; a carried age threshold is ≥ 0 (0 = "older than now" — everything age-stale).
    pub fn validateQueueEntry(e: QueueEntry) !void {
        if (!std.mem.eql(u8, e.mode, "from-identity") and !std.mem.eql(u8, e.mode, "from-capture")) return error.InvalidQueueRow;
        if (e.stale_by_minutes) |mins| {
            if (mins < 0) return error.InvalidQueueRow;
        }
    }

    /// the dedupe tuple: dims + mode + the staleness criteria set + free (everything except `runner`/`started_at` — a re-assert must repeat the SAME flag set or it lands as a second, differently-defaulting entry).
    fn queueEntryTupleEqual(x: QueueEntry, y: QueueEntry) bool {
        return optStrEq(x.harness, y.harness) and
            optStrEq(x.provider, y.provider) and
            optStrEq(x.model, y.model) and
            optStrEq(x.platform, y.platform) and
            std.mem.eql(u8, x.mode, y.mode) and
            x.stale_by_output == y.stale_by_output and
            x.stale_by_minutes == y.stale_by_minutes and
            x.stale_by_harness_version == y.stale_by_harness_version and
            x.stale_by_invocation == y.stale_by_invocation and
            x.free == y.free;
    }

    /// upsert a queue entry: a re-assert of an existing tuple replaces the entry in place (fresh `started_at` = null — a fresh sweep); otherwise the entry is appended.
    pub fn queueUpsertPure(a: std.mem.Allocator, root: *std.json.Value, entry: QueueEntry) !void {
        const q = try getOrPutArray(a, root, "queue");
        const value = try queueEntryValue(a, entry);
        for (q.items, 0..) |item, i| {
            const existing = queueEntryFromValue(item) catch continue;
            if (queueEntryTupleEqual(entry, existing)) {
                q.items[i] = value;
                return;
            }
        }
        try q.append(value);
    }

    /// stamp the staleness criteria for a queue upsert from the CLI flags (§ staleness defaulting):
    /// - `--refresh` → no criteria (every candidate worked);
    /// - `--stale` → the composite, with any explicit `--stale-*` overwriting just that component;
    /// - explicit `--stale-*` alone → exactly those criteria;
    /// - nothing → the composite (the default; churn prevention).
    pub fn stampCriteria(f: FilterOptions) StaleCriteria {
        if (f.refresh) return .{};
        const minutes = staleMinutes(f);
        if (f.stale) {
            return .{
                .output = true,
                .minutes = minutes orelse StaleCriteria.composite.minutes,
                .harness_version = true,
                .invocation = true,
            };
        }
        const explicit = StaleCriteria{
            .output = f.stale_by_output,
            .minutes = minutes,
            .harness_version = f.stale_by_harness_version,
            .invocation = f.stale_by_invocation,
        };
        if (!explicit.isNone()) return explicit;
        return StaleCriteria.composite;
    }

    /// does a stored queue entry match the dequeue filter?
    /// Dims/mode constrain to equality when set;
    /// the staleness criteria must equal the filter's stamped criteria (a bare dequeue filter matches exactly the entry a bare upsert created; `--refresh` matches criteria-less entries);
    /// `free` matches when set.
    pub fn dequeueMatches(f: FilterOptions, e: QueueEntry) bool {
        if (f.harness.len > 0 and !optStrEq(e.harness, f.harness)) return false;
        if (f.provider.len > 0 and !optStrEq(e.provider, f.provider)) return false;
        if (f.model.len > 0 and !optStrEq(e.model, f.model)) return false;
        if (f.platform.len > 0 and !optStrEq(e.platform, f.platform)) return false;
        if (f.mode.len > 0 and !std.mem.eql(u8, e.mode, f.mode)) return false;
        const exp = stampCriteria(f);
        if (e.stale_by_output != exp.output) return false;
        if ((e.stale_by_minutes == null) != (exp.minutes == null)) return false;
        if (e.stale_by_minutes != null and e.stale_by_minutes.? != exp.minutes.?) return false;
        if (e.stale_by_harness_version != exp.harness_version) return false;
        if (e.stale_by_invocation != exp.invocation) return false;
        if (f.free != null and e.free != f.free) return false;
        return true;
    }

    // ------------------------------------------------------------------ store I/O wrappers (lock → reload → mutate → atomic save → unlock) ------------------------------------------------------------------

    /// upsert a queue entry under the store lock.
    fn upsertQueueEntry(io: std.Io, a: std.mem.Allocator, entry: QueueEntry) !void {
        const lock_file = try acquireIndexLock(io);
        defer lock_file.close(io);
        var root = try indexLoad(io, a);
        try queueUpsertPure(a, &root, entry);
        try indexSave(io, a, root);
    }

    /// DELETE matching queue entries (dequeue). Returns entries deleted.
    fn deleteQueueEntries(io: std.Io, a: std.mem.Allocator, f: FilterOptions) !usize {
        const lock_file = try acquireIndexLock(io);
        defer lock_file.close(io);
        var root = try indexLoad(io, a);
        const q = try getOrPutArray(a, &root, "queue");
        var deleted: usize = 0;
        var i: usize = q.items.len;
        while (i > 0) {
            i -= 1;
            const entry = queueEntryFromValue(q.items[i]) catch continue;
            if (!dequeueMatches(f, entry)) continue;
            _ = q.orderedRemove(i);
            deleted += 1;
        }
        try indexSave(io, a, root);
        return deleted;
    }

    /// record a `known_but_failed` message under the store lock (the workers' failure memory; informational only).
    fn recordKnownButFailed(io: std.Io, a: std.mem.Allocator, fixture_id: []const u8, message: []const u8, env: *const std.process.Environ.Map) !void {
        const lock_file = try acquireIndexLock(io);
        defer lock_file.close(io);
        var root = try indexLoad(io, a);
        const project = std.process.currentPathAlloc(io, a) catch "";
        try knownButFailedPutPure(a, &root, fixture_id, message, reporterHome(env), project);
        try indexSave(io, a, root);
    }

    /// clear a `known_but_failed` entry under the store lock (a channel of the combo succeeded). No-op when absent.
    fn clearKnownButFailed(io: std.Io, a: std.mem.Allocator, fixture_id: []const u8) !void {
        const lock_file = try acquireIndexLock(io);
        defer lock_file.close(io);
        var root = try indexLoad(io, a);
        if (knownButFailedFor(&root, fixture_id) == null) return;
        knownButFailedClearPure(&root, fixture_id);
        try indexSave(io, a, root);
    }

    // ------------------------------------------------------------------ the pop protocol — expansion (only the daemon expands) ------------------------------------------------------------------

    fn candidateLess(_: void, x: Candidate, y: Candidate) bool {
        return std.mem.lessThan(u8, x.fixture_id, y.fixture_id);
    }

    /// expand one queue entry into its remaining candidate set.
    /// The universe is one — resolvable dims ∧ (fixtured ∨ feasible-unfixtured per the reference grids for from-identity;
    /// invocations known to the store — its `invocations` table ∪ capture files carrying `meta.prompt_invocation` — for from-capture)
    /// — filtered by the entry's dims, platform (from-capture only), staleness criteria, and the free flag.
    /// A candidate is DONE when the mode's success `meta.updated_at` is present AND ≥ the entry's `started_at` (a never-worked entry has no done candidates);
    /// candidates this daemon session already failed are damped out.
    /// Absent evidence ⇒ every carried criterion says stale.
    /// from-identity candidates are agent ids — one per agent, host-agnostic (the platform dim is capture-only), so the identity expansion runs once, never per platform.
    pub fn expandEntry(io: std.Io, a: std.mem.Allocator, root: *const std.json.Value, free: *const FreeGrid, grids: *const FeasibilityGrids, entry: QueueEntry, host: []const u8, damped: ?*const std.StringHashMap(void), skips: ?*const SessionSkips, blocked: []const []const u8) !ExpandResult {
        if (std.mem.eql(u8, entry.mode, "from-identity")) {
            const list = try expandForPlatform(io, a, root, free, grids, entry, "", damped, null, blocked);
            return .{ .host_candidates = list, .remaining_anywhere = list.len };
        }
        const platforms: []const []const u8 = if (entry.platform) |p| &[_][]const u8{p} else &platforms_all;
        var host_list: std.ArrayListUnmanaged(Candidate) = .empty;
        var remaining: usize = 0;
        for (platforms) |plat| {
            const list = try expandForPlatform(io, a, root, free, grids, entry, plat, damped, skips, blocked);
            remaining += list.len;
            if (std.mem.eql(u8, plat, host)) {
                for (list) |c| try host_list.append(a, c);
            }
        }
        std.mem.sort(Candidate, host_list.items, {}, candidateLess);
        return .{ .host_candidates = try host_list.toOwnedSlice(a), .remaining_anywhere = remaining };
    }

    fn expandForPlatform(io: std.Io, a: std.mem.Allocator, root: *const std.json.Value, free: *const FreeGrid, grids: *const FeasibilityGrids, entry: QueueEntry, plat: []const u8, damped: ?*const std.StringHashMap(void), skips: ?*const SessionSkips, blocked: []const []const u8) ![]Candidate {
        const folder = modeFolder(entry.mode) orelse return &.{};
        var out: std.ArrayListUnmanaged(Candidate) = .empty;
        var fixtured: std.StringHashMap(void) = .init(a);
        const stems = try scanFolderStems(io, a, folder);
        for (stems) |stem| try fixtured.put(stem, {});
        // the candidate ids for this mode + platform.
        // from-identity: the folder's files.
        // from-capture: the invocation universe — the store's `invocations` table ∪ capture files carrying `meta.prompt_invocation` (files without any invocation are backlog unknown_invocations, never candidates).
        var ids: std.ArrayList([]const u8) = .empty;
        var seen: std.StringHashMap(void) = .init(a);
        const inv_table = if (std.mem.eql(u8, entry.mode, "from-capture"))
            try invocationsTable(a, root)
        else
            std.StringHashMap(Invocation).init(a);
        {
            var kit = inv_table.keyIterator();
            while (kit.next()) |k| {
                const gop = try seen.getOrPut(k.*);
                if (gop.found_existing) continue;
                try ids.append(a, k.*);
            }
        }
        for (stems) |stem| {
            const gop = try seen.getOrPut(stem);
            if (gop.found_existing) continue;
            if (std.mem.eql(u8, entry.mode, "from-capture")) {
                const cf = try loadChannelFile(io, a, folder, stem);
                const manual_rule = if (rules.harnessRuleForFixtureId(a, stem)) |r| r.capture == .manual else false;
                if (cf.prompt_invocation == null and !manual_rule and !channelFileIsManual(cf)) continue; // backlog unknown_invocations
            }
            try ids.append(a, stem);
        }
        for (ids.items) |id| {
            // channel-aware split — from-identity candidates are the 3-part agent ids (plat is ""), from-capture stay 4-part fixture ids
            const parts: [4][]const u8 = blk: {
                if (std.mem.eql(u8, entry.mode, "from-identity")) {
                    const p3 = splitId(a, id, 3) catch continue; // unresolvable ids land in the backlog, never expand
                    break :blk .{ p3[0], p3[1], p3[2], "" };
                }
                break :blk splitFixtureId(a, id) catch continue; // unresolvable ids land in the backlog, never expand
            };
            if (!std.mem.eql(u8, parts[3], plat)) continue;
            if (entry.harness) |v| {
                if (!std.mem.eql(u8, parts[0], v)) continue;
            }
            if (entry.provider) |v| {
                if (!std.mem.eql(u8, parts[1], v)) continue;
            }
            if (entry.model) |v| {
                if (!std.mem.eql(u8, parts[2], v)) continue;
            }
            if (!dimsResolvable(a, parts)) continue;
            // manual captures never launch a harness (the live session runs the capture), so neither the paid blocklist nor the session-skip hierarchy (which exists to avoid repeated launch failures) applies to them.
            const manual_capture = harnessCaptureMode(a, parts[0]) == .manual;
            // blocklist gate (paid-only) — the invoking user's never-test providers never become candidates in either mode, EXCEPT their free combos: the paid plan expired, the free models stay testable. So the daemon never launches (and `capture` never validates) a paid session on those providers.
            if (!manual_capture and providerBlocked(blocked, parts[1]) and !free.has(parts[1], parts[2])) continue;
            // the session-skip hierarchy (capture mode only — identity work never launches a harness binary, so an uninstalled harness cannot fail it): a skipped harness/provider-under-harness/model-combo is not a candidate this session.
            if (!manual_capture) {
                if (skips) |sk| {
                    if (sk.skipped(parts[0], parts[1], parts[2])) continue;
                }
            }
            if (entry.free) |fr| {
                if (fr != free.has(parts[1], parts[2])) continue;
            }
            if (damped) |dm| {
                if (dm.contains(id)) continue;
            }
            const cf = try loadChannelFile(io, a, folder, id);
            const tinv: ?Invocation = if (inv_table.count() > 0) inv_table.get(id) else null;
            if (!(try entryStale(io, a, entry, cf, tinv))) continue;
            // completion-timestamp done rule (only once the entry started)
            if (entry.started_at) |started| {
                if (cf.updated_at) |t| {
                    if (t >= started) continue;
                }
            }
            try out.append(a, .{ .fixture_id = id, .harness = parts[0], .provider = parts[1], .model = parts[2], .platform = parts[3] });
        }
        // feasible-unfixtured universe — from-identity only: the grid-filtered cross-product minus the fixtured stems, so impossible combos never become candidates and from-identity can never mint them.
        // (From-capture candidates come only from the invocation universe — authoring the invocation is the dev agent's signal that a capture is wanted.
        // Manual-capture harnesses are the exception: they have no invocation to author, so their feasible-unfixtured combos are candidates and the daemon emits the manual command instead of launching.)
        // The stems are agent ids (3-part) — the platform dim is capture-only.
        if (std.mem.eql(u8, entry.mode, "from-identity")) {
            var hit = grids.harness_provider.keyIterator();
            while (hit.next()) |hk| {
                const hp = hk.*;
                const bar = std.mem.indexOfScalar(u8, hp, '|') orelse continue;
                const h = hp[0..bar];
                const p = hp[bar + 1 ..];
                if (entry.harness) |v| {
                    if (!std.mem.eql(u8, h, v)) continue;
                }
                if (entry.provider) |v| {
                    if (!std.mem.eql(u8, p, v)) continue;
                }
                var mit = grids.provider_model.keyIterator();
                while (mit.next()) |mk| {
                    const pm = mk.*;
                    const bar2 = std.mem.indexOfScalar(u8, pm, '|') orelse continue;
                    const p2 = pm[0..bar2];
                    const m = pm[bar2 + 1 ..];
                    if (!std.mem.eql(u8, p2, p)) continue;
                    if (entry.model) |v| {
                        if (!std.mem.eql(u8, m, v)) continue;
                    }
                    const stem = (try agentIdFrom(a, h, p, m)) orelse continue;
                    if (fixtured.contains(stem)) continue;
                    if (seen.contains(stem)) continue; // table-only invocations already queued above
                    if (!dimsResolvable(a, .{ h, p, m, "" })) continue;
                    if (providerBlocked(blocked, p) and !free.has(p, m)) continue;
                    if (entry.free) |fr| {
                        if (fr != free.has(p, m)) continue;
                    }
                    if (damped) |dm| {
                        if (dm.contains(stem)) continue;
                    }
                    // no file ⇒ absent evidence ⇒ any carried criterion (and a criteria-less --refresh entry) says stale.
                    try out.append(a, .{ .fixture_id = stem, .harness = h, .provider = p, .model = m });
                }
            }
        }
        // manual-capture harnesses in from-capture mode: no invocation authoring signal exists, so the feasible-unfixtured grid combos are the candidates (the daemon prints the manual command on stderr rather than launching).
        if (std.mem.eql(u8, entry.mode, "from-capture")) {
            var hit = grids.harness_provider.keyIterator();
            while (hit.next()) |hk| {
                const hp = hk.*;
                const bar = std.mem.indexOfScalar(u8, hp, '|') orelse continue;
                const h = hp[0..bar];
                const p = hp[bar + 1 ..];
                if (harnessCaptureMode(a, h) != .manual) continue;
                if (entry.harness) |v| {
                    if (!std.mem.eql(u8, h, v)) continue;
                }
                if (entry.provider) |v| {
                    if (!std.mem.eql(u8, p, v)) continue;
                }
                var mit = grids.provider_model.keyIterator();
                while (mit.next()) |mk| {
                    const pm = mk.*;
                    const bar2 = std.mem.indexOfScalar(u8, pm, '|') orelse continue;
                    const p2 = pm[0..bar2];
                    const m = pm[bar2 + 1 ..];
                    if (!std.mem.eql(u8, p2, p)) continue;
                    if (entry.model) |v| {
                        if (!std.mem.eql(u8, m, v)) continue;
                    }
                    const agent = (try agentIdFrom(a, h, p, m)) orelse continue;
                    const stem = try std.fmt.allocPrint(a, "{s}-{s}", .{ agent, plat });
                    if (fixtured.contains(stem)) continue;
                    if (seen.contains(stem)) continue;
                    if (!dimsResolvable(a, .{ h, p, m, plat })) continue;
                    if (entry.free) |fr| {
                        if (fr != free.has(p, m)) continue;
                    }
                    if (damped) |dm| {
                        if (dm.contains(stem)) continue;
                    }
                    try out.append(a, .{ .fixture_id = stem, .harness = h, .provider = p, .model = m, .platform = plat });
                }
            }
        }
        std.mem.sort(Candidate, out.items, {}, candidateLess);
        return out.toOwnedSlice(a);
    }

    /// do the three dims of a split fixture id resolve against the current rule tables? Unresolvable stems are backlog, not candidates.
    fn dimsResolvable(a: std.mem.Allocator, parts: [4][]const u8) bool {
        return canonicalIdFor(a, HarnessRule, &rulesForHarnesses, parts[0]) != null and
            canonicalIdFor(a, ProviderRule, &rulesForProviders, parts[1]) != null and
            canonicalIdFor(a, ModelRule, &rulesForModels, parts[2]) != null;
    }

    /// evaluate the entry's carried criteria for one candidate — true when ANY carried criterion says stale (work needed); all fresh ⇒ false; no criteria carried (a `--refresh` entry) ⇒ true.
    /// Reads only local state (the channel files, the invocation table, and — for `stale_by_harness_version` — a zero-token `version_invocation` probe).
    fn entryStale(io: std.Io, a: std.mem.Allocator, entry: QueueEntry, cf: ?ChannelFile, tinv: ?Invocation) !bool {
        const carried = entry.stale_by_output or entry.stale_by_minutes != null or
            entry.stale_by_harness_version or entry.stale_by_invocation;
        if (!carried) return true; // --refresh: everything is worked
        const file = cf orelse return true; // absent evidence ⇒ stale
        if (entry.stale_by_output) {
            // stale iff the channels' outputs.identify are not both present and deep-equal (a missing channel counts stale).
            // The join is trio-shaped: the identity file `h-p-m` compares against EVERY capture file of its trio (one is enough);
            // a capture file `h-p-m-<platform>` compares against its trio's one identity file.
            var drift = true;
            if (file.identify != null) {
                if (std.mem.eql(u8, entry.mode, "from-identity")) {
                    const cap_stems = try scanFolderStems(io, a, CAPTURE_DIR);
                    for (cap_stems) |cs| {
                        if (cs.len <= file.stem.len or !std.mem.startsWith(u8, cs, file.stem) or cs[file.stem.len] != '-') continue;
                        const other = try loadChannelFile(io, a, CAPTURE_DIR, cs);
                        if (other.identify != null and identifyEqual(file.identify.?, other.identify.?)) {
                            drift = false;
                            break;
                        }
                    }
                } else {
                    const p4 = splitFixtureId(a, file.stem) catch return true;
                    const id_stem = (try agentIdFrom(a, p4[0], p4[1], p4[2])) orelse return true;
                    const other = try loadChannelFile(io, a, IDENTITY_DIR, id_stem);
                    if (other.identify != null and identifyEqual(file.identify.?, other.identify.?)) drift = false;
                }
            }
            if (drift) return true;
        }
        if (entry.stale_by_minutes) |mins| {
            const ts = file.updated_at orelse return true;
            if (isStale(io, ts, mins)) return true;
        }
        if (entry.stale_by_harness_version) {
            var fresh = false;
            if (file.harness_version) |stored| {
                // probe against the file's recorded version_invocation, else the table's latest.
                var vl = file.version_invocation;
                if (vl == null) {
                    if (tinv) |ti| vl = ti.version;
                }
                if (vl) |v| {
                    if (launchVersion(io, a, v)) |live| {
                        if (std.mem.eql(u8, live, stored)) fresh = true;
                    }
                }
            }
            if (!fresh) return true;
        }
        if (entry.stale_by_invocation and std.mem.eql(u8, entry.mode, "from-capture")) {
            // stale iff the file's recorded invocation is missing or differs from the latest one in index.json (from-identity files carry no invocation — nothing to compare).
            // Manual captures carry no launch invocation by design, so the criterion does not apply to them.
            if (!channelFileIsManual(file)) {
                const f_inv = file.prompt_invocation orelse return true;
                if (tinv) |ti| {
                    if (!argvEqual(f_inv, ti.prompt)) return true;
                }
            }
        }
        return false;
    }

    /// one expanded candidate for a queue entry — a from-capture fixture id (the 4-part fixture id) or a from-identity agent id (the 3-part `h-p-m`, `platform` empty: the platform dim is capture-only).
    pub const Candidate = struct {
        fixture_id: []const u8,
        harness: []const u8 = "",
        provider: []const u8 = "",
        model: []const u8 = "",
        platform: []const u8 = "",
    };

    /// the expansion outcome for one queue entry: the remaining host-platform candidates (sorted by fixture id) plus the count of remaining candidates across ALL platforms (`remaining_anywhere == 0` ⇒ delete the entry;
    /// host candidates empty but others remaining ⇒ keep the entry — another host's portion).
    pub const ExpandResult = struct {
        host_candidates: []Candidate,
        remaining_anywhere: usize,
    };

    /// a picked daemon job: the queue entry's index, the candidate to work, and the entry itself (mode + description).
    const DaemonPick = struct {
        queue_index: usize,
        candidate: Candidate,
        entry: QueueEntry,
    };

    /// bool field; missing/non-bool → null.
    fn jbool(o: std.json.ObjectMap, key: []const u8) ?bool {
        const v = o.get(key) orelse return null;
        return switch (v) {
            .bool => |b| b,
            else => null,
        };
    }

    /// string field; missing → "".
    fn sjstr(o: std.json.ObjectMap, key: []const u8) []const u8 {
        const v = o.get(key) orelse return "";
        return switch (v) {
            .string => |s| s,
            else => "",
        };
    }

    /// int field; missing/non-int → 0.
    fn sjint(o: std.json.ObjectMap, key: []const u8) i64 {
        return jint(o, key) orelse 0;
    }

    fn optStrEq(x: ?[]const u8, y: ?[]const u8) bool {
        if (x == null or y == null) return x == null and y == null;
        return std.mem.eql(u8, x.?, y.?);
    }

    /// optional string-array field; missing/non-array → null.
    fn stringArrayFromValue(a: std.mem.Allocator, v: ?std.json.Value) ?[]const []const u8 {
        const arr = (v orelse return null);
        if (arr != .array) return null;
        const out = a.alloc([]const u8, arr.array.items.len) catch return null;
        for (arr.array.items, 0..) |item, i| {
            if (item != .string) return null;
            out[i] = item.string;
        }
        return out;
    }

    /// Free-model membership, sourced from the committed index file's
    /// `provider_map_to_free_models` — the source of truth for free models (the free-grid CSV's
    /// successor, whose provider→models rows this map mirrors). A broken file loads as the empty set.
    pub const FreeGrid = struct {
        set: std.StringHashMap(void),

        pub fn empty(a: std.mem.Allocator) FreeGrid {
            return .{ .set = std.StringHashMap(void).init(a) };
        }

        pub fn put(self: *FreeGrid, a: std.mem.Allocator, provider: []const u8, model: []const u8) !void {
            try self.set.put(try std.fmt.allocPrint(a, "{s}|{s}", .{ provider, model }), {});
        }

        pub fn has(self: *const FreeGrid, provider: []const u8, model: []const u8) bool {
            var buf: [256]u8 = undefined;
            const key = std.fmt.bufPrint(&buf, "{s}|{s}", .{ provider, model }) catch return false;
            return self.set.contains(key);
        }

        pub fn load(a: std.mem.Allocator) !FreeGrid {
            var self = empty(a);
            const idx = index_data.Index.load(a) catch return self;
            var it = idx.free.iterator();
            while (it.next()) |kv| {
                const provider = kv.key_ptr.*;
                if (kv.value_ptr.* != .array) continue;
                for (kv.value_ptr.*.array.items) |mv| {
                    if (mv == .string) try self.put(a, provider, mv.string);
                }
            }
            return self;
        }
    };

    // ------------------------------------------------------------------ id splitting / joining ------------------------------------------------------------------

    /// Split a `-`-separated composite id into exactly `n` non-empty segments.
    /// Each returned slice is a fresh allocation the caller owns.
    /// Returns `error.InvalidSegmentCount` on any malformed input —
    /// the typed wrappers below re-map it so call sites keep distinguishing `error.InvalidAgentId` (3-part) from `error.InvalidFixtureId` (4-part) in their messages.
    fn splitId(a: std.mem.Allocator, id: []const u8, comptime n: usize) ![n][]u8 {
        var it = std.mem.tokenizeScalar(u8, id, '-');
        var parts: [n][]u8 = undefined;
        for (0..n) |i| {
            const seg = it.next() orelse return error.InvalidSegmentCount;
            if (seg.len == 0) return error.InvalidSegmentCount;
            parts[i] = try a.dupe(u8, seg);
        }
        if (it.next() != null) return error.InvalidSegmentCount;
        return parts;
    }

    /// Split an `agent_id` into its three sub-ids.
    fn splitAgentId(a: std.mem.Allocator, agent: []const u8) ![3][]u8 {
        return splitId(a, agent, 3) catch return error.InvalidAgentId;
    }

    /// Split a `fixture_id` (the h-p-m-platform composite) into its four sub-ids.
    fn splitFixtureId(a: std.mem.Allocator, fixtures: []const u8) ![4][]u8 {
        return splitId(a, fixtures, 4) catch return error.InvalidFixtureId;
    }

    /// join `parts` with `sep` into one allocated string. Caller owns.
    fn joinId(a: std.mem.Allocator, sep: []const u8, parts: []const []const u8) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        for (parts, 0..) |p, i| {
            if (i > 0) try list.appendSlice(a, sep);
            try list.appendSlice(a, p);
        }
        return list.toOwnedSlice(a);
    }

    /// Compose a `fixture_id` (h-p-m-platform) from the four dims. Returns null when any dim is missing (never a fabricated partial id). Used for fixture naming and messaging only — never stored.
    fn fixtureIdFrom(a: std.mem.Allocator, h: []const u8, p: []const u8, m: []const u8, plat: []const u8) !?[]u8 {
        if (h.len == 0 or p.len == 0 or m.len == 0 or plat.len == 0) return null;
        return @as(?[]u8, try joinId(a, "-", &.{ h, p, m, plat }));
    }

    /// Compose an `agent_id` (h-p-m) from the three dims — the from-identity channel's key (the filename IS the agent id).
    /// Returns null when any dim is missing (never a fabricated partial id).
    fn agentIdFrom(a: std.mem.Allocator, h: []const u8, p: []const u8, m: []const u8) !?[]u8 {
        if (h.len == 0 or p.len == 0 or m.len == 0) return null;
        return @as(?[]u8, try joinId(a, "-", &.{ h, p, m }));
    }

    /// spawn the current executable's `trailer <subtype>` action and return its stdout, trimmed (single-line string).
    /// Empty `combo_h` = bare run (session-env detection); non-empty = recipe-mode combo flags.
    /// Returns null on any failure.
    fn spawnTrailerLine(a: std.mem.Allocator, io: std.Io, self_path: []const u8, subtype: []const u8, combo_h: []const u8, combo_p: []const u8, combo_m: []const u8) !?[]const u8 {
        var argv_buf: [8][]const u8 = undefined;
        var n: usize = 0;
        argv_buf[n] = self_path;
        n += 1;
        argv_buf[n] = "trailer";
        n += 1;
        argv_buf[n] = subtype;
        n += 1;
        if (combo_h.len > 0) {
            argv_buf[n] = try std.fmt.allocPrint(a, "--harness={s}", .{combo_h});
            n += 1;
            argv_buf[n] = try std.fmt.allocPrint(a, "--provider={s}", .{combo_p});
            n += 1;
            argv_buf[n] = try std.fmt.allocPrint(a, "--model={s}", .{combo_m});
            n += 1;
        }
        const argv = argv_buf[0..n];
        var child = std.process.spawn(io, .{
            .argv = argv,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return null;
        const out = readChildOutput(a, io, child, false) catch return null;
        defer a.free(out);
        const term = child.wait(io) catch return null;
        if (term != .exited or term.exited != 0) return null;
        const t = std.mem.trim(u8, out, " \t\r\n");
        if (t.len == 0) return null;
        return @as(?[]const u8, try a.dupe(u8, t));
    }

    // ------------------------------------------------------------------ launch / version probe helpers ------------------------------------------------------------------

    /// spawn `launch` verbatim (curated per-row argv) and return whether it exits 0 — the availability probe.
    fn launchExitZero(io: std.Io, a: std.mem.Allocator, launch: []const []const u8) bool {
        var child = std.process.spawn(io, .{
            .argv = launch,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return false;
        const out = readChildOutput(a, io, child, false) catch return false;
        a.free(out);
        const term = child.wait(io) catch return false;
        return term == .exited and term.exited == 0;
    }

    /// Once the queue drains, prune ai-export's noise sessions if the tool is available. Never runs while work remains.
    const NoiseCleanup = enum { skipped, ok, failed };
    fn runNoiseCleanup(io: std.Io) NoiseCleanup {
        var child = std.process.spawn(io, .{
            .argv = &.{ "ai-export", "noise", "delete", "--from-harness" },
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch |err| {
            if (err == error.FileNotFound) return .skipped;
            return .failed;
        };
        const term = child.wait(io) catch return .failed;
        return if (term == .exited and term.exited == 0) .ok else .failed;
    }

    /// run an invocation's `version_invocation` and return the first version token its stdout yields, or null when it doesn't run or no token matches.
    /// Zero-token: version calls invoke the harness binary directly, they never touch a model API.
    fn launchVersion(io: std.Io, a: std.mem.Allocator, launch: []const []const u8) ?[]const u8 {
        var child = std.process.spawn(io, .{
            .argv = launch,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return null;
        const out = readChildOutput(a, io, child, false) catch return null;
        defer a.free(out);
        const term = child.wait(io) catch return null;
        if (term != .exited or term.exited != 0) return null;
        if (scanVersionToken(out)) |tok| {
            return a.dupe(u8, tok) catch null;
        }
        return null;
    }

    /// extract the first version token from a `--version` stdout capture.
    /// The scanner matches `\d+(\.\d+)+([-+][0-9A-Za-z.-]+)?` — verified against every harness's `--version` format (bare semver, `v`-prefixed, `/`-separated, multi-line, calver+hash).
    /// Returns null when no token matches.
    pub fn scanVersionToken(s: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (i < s.len) {
            if (!std.ascii.isDigit(s[i])) {
                i += 1;
                continue;
            }
            const start = i;
            i += 1;
            var groups: usize = 1;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            while (i < s.len and s[i] == '.' and i + 1 < s.len and std.ascii.isDigit(s[i + 1])) {
                groups += 1;
                i += 2;
                while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            }
            if (groups >= 2) {
                if (i < s.len and (s[i] == '-' or s[i] == '+')) {
                    i += 1;
                    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '.' or s[i] == '-')) i += 1;
                }
                return s[start..i];
            }
        }
        return null;
    }

    // ---------------------------------------------------------------- fixtures fixture subcommands ----------------------------------------------------------------

    /// assemble a fixture_id from the three sub-ids. Caller owns the returned slice.
    pub fn fixtureId(a: std.mem.Allocator, agent: []const u8) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        try list.appendSlice(a, agent);
        try list.append(a, '-');
        try list.appendSlice(a, core.platformId());
        return list.toOwnedSlice(a);
    }

    /// shared filter for `fixtures queue` / `fixtures dequeue`.
    /// Four dimension flags (`--harness=`, `--provider=`, `--model=`, `--platform=`) constrain their dim to equality; an unmentioned dim is unconstrained.
    /// `--fixture=` expands to all four dims (h-p-m-platform); `--agent=` expands to h-p-m, leaving platform unconstrained unless `--platform=` is also given.
    /// The staleness family stamps the entry's criteria set (`--stale` composite with component overwrite, explicit `--stale-*` alone, `--refresh` = none);
    /// `--free`/`--paid` are a nullable affirmative boolean;
    /// `any` is true iff at least one option was present.
    pub const FilterOptions = struct {
        harness: []const u8 = "",
        provider: []const u8 = "",
        model: []const u8 = "",
        platform: []const u8 = "",
        fixture: ?[]const u8 = null,
        agent: ?[]const u8 = null,
        /// staleness — `--stale` and the `--stale-*` family, plus `--refresh` (conflicts with both; validateFilters).
        stale: bool = false,
        stale_by_output: bool = false,
        /// age thresholds.
        /// Each is the same criterion at a different unit; at most one may be set.
        /// The queued entry always stores the age in MINUTES in `stale_by_minutes` (days/hours convert at stamp time).
        stale_by_days: ?i64 = null,
        stale_by_hours: ?i64 = null,
        stale_by_minutes: ?i64 = null,
        stale_by_harness_version: bool = false,
        stale_by_invocation: bool = false,
        refresh: bool = false,
        /// (queue only) pop the backlog and re-queue actionable items; dequeue rejects it (conflict, exit 3).
        repair: bool = false,
        /// free axis: `--free` → true, `--paid` → false, unset → null.
        free: ?bool = null,
        /// refresh mode: `"from-identity" | "from-capture"`, or `""` when no mode flag was given.
        /// `queue` stamps one entry per selected mode (no flag → both); `dequeue` filters by it (no flag → all modes).
        mode: []const u8 = "",
        any: bool = false,
        /// true when `--fixture=` or `--agent=` (the composite ids) contributed the equality dims — used for the creation path.
        composite: bool = false,
    };

    pub const FilterError = error{
        /// no filter option present at all
        NoFilter,
        /// `--fixture=` not a valid 4-part id
        InvalidFixtureId,
        /// `--agent=` not a valid 3-part id
        InvalidAgentId,
        /// `--stale-by-days=`/`--stale-by-hours=`/`--stale-by-minutes=` not an integer ≥ 0
        InvalidThreshold,
        /// contradictory or disallowed combination
        ConflictingFilters,
        /// allocation failure while expanding composite ids
        OutOfMemory,
    };

    /// the shared filter validator — the conflict matrix:
    /// - at most one age threshold, each ≥ 0
    /// - `--refresh` conflicts with `--stale` and every `--stale-*` (refresh already means "everything is stale"; OR-combining explicit criteria would be a no-op)
    /// The `--free`/`--paid` XOR is enforced at parse time; the stored entry keeps a nullable boolean.
    pub fn validateFilters(f: FilterOptions) FilterError!void {
        const age_scopes = @as(usize, @intFromBool(f.stale_by_days != null)) +
            @as(usize, @intFromBool(f.stale_by_hours != null)) +
            @as(usize, @intFromBool(f.stale_by_minutes != null));
        if (age_scopes > 1) return FilterError.ConflictingFilters;
        if ((f.stale_by_days orelse 0) < 0 or
            (f.stale_by_hours orelse 0) < 0 or
            (f.stale_by_minutes orelse 0) < 0) return FilterError.ConflictingFilters;
        if (f.refresh and (f.stale or f.stale_by_output or age_scopes > 0 or
            f.stale_by_harness_version or f.stale_by_invocation)) return FilterError.ConflictingFilters;
        // the platform dim is capture-only: the from-identity channel carries no platform at all (identity files are keyed by the 3-part agent id), so a platform filter can never apply to it. An explicit --from-identity therefore rejects it — and --fixture=, whose id bakes a platform in; use --agent=.
        if (std.mem.eql(u8, f.mode, "from-identity") and (f.platform.len > 0 or f.fixture != null)) {
            return FilterError.ConflictingFilters;
        }
    }

    /// parse the shared filter flags from argv (expects argv0, "fixtures", <subcommand> already consumed).
    /// Errors use `FilterError` so the caller can emit the command-specific message and usage.
    fn parseFilters(init: std.process.Init) FilterError!FilterOptions {
        const a = init.arena.allocator();
        var f: FilterOptions = .{};
        var seen_fixture = false;
        var seen_agent = false;
        var seen_harness = false;
        var seen_provider = false;
        var seen_model = false;
        var seen_platform = false;

        var args_it = std.process.Args.Iterator.initAllocator(init.minimal.args, a) catch return FilterError.NoFilter;
        defer args_it.deinit();
        _ = args_it.skip(); // argv0
        _ = args_it.skip(); // "fixtures"
        _ = args_it.next() orelse return FilterError.NoFilter; // <subcommand>
        while (args_it.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "--fixture=")) {
                f.fixture = arg["--fixture=".len..];
                seen_fixture = true;
            } else if (std.mem.startsWith(u8, arg, "--agent=")) {
                f.agent = arg["--agent=".len..];
                seen_agent = true;
            } else if (std.mem.startsWith(u8, arg, "--harness=")) {
                f.harness = arg["--harness=".len..];
                seen_harness = true;
            } else if (std.mem.startsWith(u8, arg, "--provider=")) {
                f.provider = arg["--provider=".len..];
                seen_provider = true;
            } else if (std.mem.startsWith(u8, arg, "--model=")) {
                f.model = arg["--model=".len..];
                seen_model = true;
            } else if (std.mem.startsWith(u8, arg, "--platform=")) {
                f.platform = arg["--platform=".len..];
                seen_platform = true;
            } else if (std.mem.eql(u8, arg, "--stale")) {
                f.stale = true;
            } else if (std.mem.eql(u8, arg, "--stale-by-output")) {
                f.stale_by_output = true;
            } else if (std.mem.eql(u8, arg, "--stale-by-invocation")) {
                f.stale_by_invocation = true;
            } else if (std.mem.eql(u8, arg, "--stale-by-harness-version")) {
                f.stale_by_harness_version = true;
            } else if (std.mem.startsWith(u8, arg, "--stale-by-days=")) {
                f.stale_by_days = std.fmt.parseInt(i64, arg["--stale-by-days=".len..], 10) catch return FilterError.InvalidThreshold;
            } else if (std.mem.startsWith(u8, arg, "--stale-by-hours=")) {
                f.stale_by_hours = std.fmt.parseInt(i64, arg["--stale-by-hours=".len..], 10) catch return FilterError.InvalidThreshold;
            } else if (std.mem.startsWith(u8, arg, "--stale-by-minutes=")) {
                f.stale_by_minutes = std.fmt.parseInt(i64, arg["--stale-by-minutes=".len..], 10) catch return FilterError.InvalidThreshold;
            } else if (std.mem.eql(u8, arg, "--refresh")) {
                f.refresh = true;
            } else if (std.mem.eql(u8, arg, "--repair")) {
                f.repair = true;
            } else if (std.mem.eql(u8, arg, "--free")) {
                if (f.free != null and f.free.? != true) return FilterError.ConflictingFilters;
                f.free = true;
            } else if (std.mem.eql(u8, arg, "--paid")) {
                if (f.free != null and f.free.? != false) return FilterError.ConflictingFilters;
                f.free = false;
            } else if (std.mem.eql(u8, arg, "--from-identity") or std.mem.eql(u8, arg, "--from-capture")) {
                // exactly one mode flag (both → conflicting).
                // No flag means both modes are queued per candidate.
                // The stored value is the FULL "from-*" string so the daemon's worker branch can compare it verbatim.
                const m = arg[2..];
                if (f.mode.len > 0 and !std.mem.eql(u8, f.mode, m)) return FilterError.ConflictingFilters;
                f.mode = m;
            }
        }

        try validateFilters(f);

        // `--fixture=` supplies all four dims and may not combine with `--agent=` or any `--X=`; `--platform=` is allowed but must be identical to the fixtures id's platform part.
        if (seen_fixture) {
            if (seen_agent or seen_harness or seen_provider or seen_model) return FilterError.ConflictingFilters;
            const parts = splitFixtureId(a, f.fixture.?) catch return FilterError.InvalidFixtureId;
            // dupe: `parts` are freed on return, but the filter must outlive parseFilters (it's returned to the caller)
            f.harness = a.dupe(u8, parts[0]) catch return FilterError.OutOfMemory;
            f.provider = a.dupe(u8, parts[1]) catch return FilterError.OutOfMemory;
            f.model = a.dupe(u8, parts[2]) catch return FilterError.OutOfMemory;
            if (seen_platform and !std.mem.eql(u8, f.platform, parts[3])) return FilterError.ConflictingFilters;
            f.platform = a.dupe(u8, parts[3]) catch return FilterError.OutOfMemory;
            f.composite = true;
        } else if (seen_agent) {
            // `--agent=` supplies h-p-m; `--platform=` may supplement it (identical to `--fixture=` when combined). No `--X=` other than `--platform=` may combine with `--agent=`.
            if (seen_harness or seen_provider or seen_model) return FilterError.ConflictingFilters;
            const parts = splitAgentId(a, f.agent.?) catch return FilterError.InvalidAgentId;
            // dupe: `parts` are freed on return; the filter outlives it
            f.harness = a.dupe(u8, parts[0]) catch return FilterError.OutOfMemory;
            f.provider = a.dupe(u8, parts[1]) catch return FilterError.OutOfMemory;
            f.model = a.dupe(u8, parts[2]) catch return FilterError.OutOfMemory;
            f.composite = true;
        }

        // canonicalize the h/p/m filter dims to the store's slug-id form when they resolve to a known rule (the store dims use `slugId(canonicalName)` — e.g. `kimicode`, never `kimi-code`), so label forms (`Kilo Code`), canonical spellings (`kimi-code`), slug forms (`kimicode`), and case variants (`KILO`) all match the same rows.
        // Unknown dims pass through raw — the repair path intentionally allows unknown ids.
        // The platform dim is never canonicalized.
        if (f.harness.len > 0) {
            if (canonicalFilterDim(a, HarnessRule, &rulesForHarnesses, f.harness)) |canon| {
                f.harness = a.dupe(u8, canon) catch return FilterError.OutOfMemory;
            }
        }
        if (f.provider.len > 0) {
            if (canonicalFilterDim(a, ProviderRule, &rulesForProviders, f.provider)) |canon| {
                f.provider = a.dupe(u8, canon) catch return FilterError.OutOfMemory;
            }
        }
        if (f.model.len > 0) {
            if (canonicalFilterDim(a, ModelRule, &rulesForModels, f.model)) |canon| {
                f.model = a.dupe(u8, canon) catch return FilterError.OutOfMemory;
            }
        }

        const staleness_count = @as(usize, @intFromBool(f.stale)) +
            @as(usize, @intFromBool(f.stale_by_output)) +
            @as(usize, @intFromBool(f.stale_by_days != null)) +
            @as(usize, @intFromBool(f.stale_by_hours != null)) +
            @as(usize, @intFromBool(f.stale_by_minutes != null)) +
            @as(usize, @intFromBool(f.stale_by_harness_version)) +
            @as(usize, @intFromBool(f.stale_by_invocation)) +
            @as(usize, @intFromBool(f.refresh)) +
            @as(usize, @intFromBool(f.repair));
        const axis_count = @as(usize, @intFromBool(f.free != null));

        f.any = seen_fixture or seen_agent or seen_harness or seen_provider or
            seen_model or seen_platform or staleness_count > 0 or axis_count > 0;
        if (!f.any) return FilterError.NoFilter;
        return f;
    }

    /// the set of modes to emit for a queue request: no mode flag → both (`from-identity` first); one flag → that mode only.
    fn queueModes(f: FilterOptions) [2]?[]const u8 {
        if (f.mode.len > 0) return .{ f.mode, null };
        return .{ "from-identity", "from-capture" };
    }

    /// the age threshold in MINUTES (days/hours convert at stamp time — the entry has a single `stale_by_minutes` age field).
    fn staleMinutes(f: FilterOptions) ?i64 {
        if (f.stale_by_minutes != null) return f.stale_by_minutes;
        if (f.stale_by_hours != null) return @as(?i64, f.stale_by_hours.? * 60);
        if (f.stale_by_days != null) return @as(?i64, f.stale_by_days.? * 24 * 60);
        return null;
    }

    /// human-readable description of a queue entry for diagnostics.
    fn describeQueueEntry(a: std.mem.Allocator, e: QueueEntry) ![]u8 {
        const h = e.harness orelse "";
        const p = e.provider orelse "";
        const m = e.model orelse "";
        const plat = e.platform orelse "";
        if (h.len > 0 and p.len > 0 and m.len > 0 and plat.len > 0) {
            return (try fixtureIdFrom(a, h, p, m, plat)) orelse try a.dupe(u8, "sweep");
        }
        var list: std.ArrayList(u8) = .empty;
        try list.appendSlice(a, "sweep");
        const dims = [_][2][]const u8{
            .{ "harness", h },
            .{ "provider", p },
            .{ "model", m },
            .{ "platform", plat },
        };
        for (dims) |d| {
            if (d[1].len > 0) {
                try list.append(a, ' ');
                try list.appendSlice(a, d[0]);
                try list.append(a, ':');
                try list.appendSlice(a, d[1]);
            }
        }
        return list.toOwnedSlice(a);
    }

    /// `fixtures capture` — capture the current real session into `fixtures/from-capture/<id>.json` (the whole `{ outputs, meta }` envelope, written atomically; the writer owns the file).
    /// Failure semantics: if the detection ladder fails to resolve harness *or* provider *or* model, exit 8 with no file written (partial detection is bad data per DESIGN).
    /// The daemon spawns this via the invocation of record (the store's `invocations` table first, else the file's own `meta.prompt_invocation`) inside a live model session;
    /// a hand-run capture (see `fixtures prompt`) is a real session too.
    ///
    /// **Filename contract** — the fixture is written as a single `fixtures/from-capture/<fixture_id>.json`, where `fixture_id = agent_id + "-" + platform_id` (e.g. `cline-clinepass-kimik3-darwin`).
    /// The `-<platform>` suffix keeps per-platform config paths from churning each other across CI runs; see DESIGN.md "per-platform fixtures" for the rationale.
    ///
    /// **Writer rule for `meta`** — the meta is **complete**:
    /// the invocation of record (the store's `invocations` table entry first, else the `meta.prompt_invocation` / `meta.version_invocation` in the file being replaced) is always recorded, and `updated_at` / `harness_version` are stamped fresh (the version from a live `version_invocation` probe).
    /// A capture that cannot record all of `harness_version` / `prompt_invocation` / `version_invocation` fails (exit 9) and writes no file: a partial meta is bad data, and from-capture only gets fully programmatically-invokable captures.
    /// usage for `fixtures capture` — printed by `fixtures capture --help` and on argument errors.
    pub const fixturesCaptureUsage =
        \\agent-detect-dev fixtures capture — capture the current real session into fixtures/from-capture/<id>.json
        \\
        \\usage: agent-detect-dev fixtures capture [--manual] [--harness-version=V]
        \\
        \\The normal mode requires a fully programmatic invocation of record: the daemon launches
        \\the harness via prompt_invocation, and the meta records that invocation.
        \\
        \\--manual
        \\        Observe the current live session by hand. No prompt_invocation is required or
        \\        recorded (the harness has no headless launcher); the paid blocklist does not
        \\        apply (this capture spends no new tokens). meta.capture_kind = "manual".
        \\--harness-version=V
        \\        Manual captures only: use V when the harness version cannot be probed.
        \\
        \\Exit codes: 0 = ok, 8 = detection incomplete, 9 = agent data incomplete, 10 = blocklisted.
    ;

    pub fn runFixturesCapture(init: std.process.Init) !u8 {
        const a = init.arena.allocator();
        const io = init.io;

        if (subcommandWantsHelp(init)) {
            writeOut(io, fixturesCaptureUsage);
            return EXIT_OK;
        }
        var manual = false;
        var version_override: ?[]const u8 = null;
        var args_it = std.process.Args.Iterator.initAllocator(init.minimal.args, a) catch return error.IndexStoreError;
        defer args_it.deinit();
        _ = args_it.skip(); // argv0
        _ = args_it.skip(); // "fixtures"
        _ = args_it.skip(); // "capture"
        while (args_it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--manual")) {
                manual = true;
            } else if (std.mem.startsWith(u8, arg, "--harness-version=")) {
                const v = arg["--harness-version=".len..];
                if (v.len == 0) {
                    writeErr(io, "fixtures capture: --harness-version= requires a value\n");
                    writeOut(io, fixturesCaptureUsage);
                    return EXIT_MISSING_ARG;
                }
                version_override = v;
            } else {
                writeErr(io, "fixtures capture: unrecognised argument: '");
                writeErr(io, arg);
                writeErr(io, "'\n");
                writeOut(io, fixturesCaptureUsage);
                return EXIT_UNRECOGNISED_ARG;
            }
        }
        if (version_override != null and !manual) {
            writeErr(io, "fixtures capture: --harness-version= applies to --manual captures only\n");
            return EXIT_CONFLICTING_ARG;
        }

        var d = Detection{};
        _ = try detect(init, &d);

        const resolved = (if (d.harness_id != null) @as(usize, 1) else 0) +
            (if (d.provider_id != null) @as(usize, 1) else 0) +
            (if (d.model_id != null) @as(usize, 1) else 0);

        // partial detection (1 or 2 dims): partial is bad data per DESIGN — report + exit 8, NO file written. Nothing is written if zero dims resolve.
        if (resolved >= 1 and resolved < 3) {
            writeErr(io, "fixtures capture: partial detection (");
            writeErrCount(io, resolved);
            writeErr(io, "/3 dims) — no fixture written\n");
            return EXIT_UNABLE_TO_DETECT;
        }
        if (resolved == 0) {
            writeErr(io, "fixtures capture: harness/provider/model did not resolve — nothing recorded\n");
            return EXIT_UNABLE_TO_DETECT;
        }

        const agent_aid = d.agent_id orelse {
            writeErr(io, "fixtures capture: agent_id did not compute\n");
            return EXIT_UNABLE_TO_DETECT;
        };

        const fixture_id = try fixtureId(a, agent_aid);
        const rule: ?HarnessRule = rules.harnessRuleForFixtureId(a, agent_aid);

        // blocklist gate (paid-only, defense in depth — the daemon's expansion already skips the paid combos, so this only fires on direct invocations): the invoking git user's never-test providers are never captured on this host — unless the combo is free (provider_map_to_free_models in the index file), because the paid plan expiring never blocks the free models.
        // Manual captures are exempt: they observe the already-running session and spend no new tokens.
        if (!manual) {
            const username = gitConfigUsername(a, io);
            if (username) |u| {
                var blocked_root = try indexLoad(io, a);
                const blocked = try blocklistProvidersFor(a, &blocked_root, u);
                if (d.provider_id) |pid| {
                    if (d.model_id) |mid| {
                        var free_grid = try FreeGrid.load(a);
                        if (providerBlocked(blocked, pid) and !free_grid.has(pid, mid)) {
                            var mbuf: [256]u8 = undefined;
                            const m = std.fmt.bufPrint(mbuf[0..], "fixtures capture: {s} is blocklisted for git user {s} (provider \"{s}\") — not tested, no fixture written\n", .{ fixture_id, u, pid }) catch "fixtures capture: combo is blocklisted for this user — no fixture written\n";
                            writeErr(io, m);
                            return EXIT_REQUIREMENT_FAILED;
                        }
                    }
                }
            }
        }

        // from-capture outputs: identify from the live detection, both trailer variants from spawning the current binary's `trailer` action in the session env (bare — session-env detection).
        const cooked = try buildCooked(a, &d);
        var self_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const self_path = selfPath(io, &self_path_buf);
        const co = if (self_path) |sp| try spawnTrailerLine(a, io, sp, "co-author", "", "", "") else null;
        const ab = if (self_path) |sp| try spawnTrailerLine(a, io, sp, "assisted-by", "", "", "") else null;

        // invocation of record: the store's `invocations` table first (the latest), else whatever the replaced file recorded.
        // A programmatic capture requires the complete invocation; a manual capture records no prompt_invocation at all.
        const existing = try loadChannelFile(io, a, CAPTURE_DIR, fixture_id);
        var store_root = try indexLoad(io, a);
        const tinv = try invocationFromTable(a, &store_root, fixture_id);
        const rec_prompt: ?[]const []const u8 = blk: {
            if (tinv) |ti| {
                if (ti.prompt) |p| break :blk p;
            }
            break :blk existing.prompt_invocation;
        };
        const rec_version: ?[]const []const u8 = blk: {
            if (tinv) |ti| {
                if (ti.version) |v| break :blk v;
            }
            break :blk existing.version_invocation;
        };
        if (!manual and (rec_prompt == null or rec_version == null)) {
            writeErr(io, "fixtures capture: no invocation of record for ");
            writeErr(io, fixture_id);
            writeErr(io, " (nothing in the invocations table or the existing file) — no fixture written\n");
            return EXIT_AGENT_DATA_INCOMPLETE;
        }

        // live harness version snapshot. Programmatic: probe the recorded version_invocation (required).
        // Manual: prefer the recorded/probeable version invocation; fall back to the rule's first binary `--version`,
        // then to an explicit --harness-version=V. A version cannot be guessed.
        var version_invocation: ?[]const []const u8 = if (manual) null else rec_version;
        var hver: ?[]const u8 = null;
        if (rec_version) |v| {
            hver = launchVersion(io, a, v);
            if (hver != null) version_invocation = v;
        }
        if (hver == null and manual) {
            if (version_override) |v| {
                hver = try a.dupe(u8, v);
            } else if (rule) |r| {
                if (r.binary_names.len > 0) {
                    var bin: []const u8 = r.binary_names[0];
                    if (builtin.os.tag == .windows) {
                        for (r.binary_names) |n| {
                            if (std.mem.endsWith(u8, n, ".exe")) {
                                bin = n;
                                break;
                            }
                        }
                    }
                    const probe = [2][]const u8{ bin, "--version" };
                    if (launchVersion(io, a, &probe)) |v| {
                        hver = v;
                        version_invocation = try a.dupe([]const u8, &probe);
                    }
                }
            }
        }
        if (hver == null) {
            if (manual) {
                writeErr(io, "fixtures capture: manual capture could not determine the harness version (probe the harness's `--version` manually and pass --harness-version=V) — no fixture written\n");
            } else {
                writeErr(io, "fixtures capture: version probe yielded no version for ");
                writeErr(io, fixture_id);
                writeErr(io, " — no fixture written\n");
            }
            return EXIT_AGENT_DATA_INCOMPLETE;
        }
        const version = hver.?;

        const raw = try core.buildRaw(a, io, &d, init.environ_map, version, true);

        var outputs: std.json.Value = .{ .object = .empty };
        try outputs.object.put(a, "identify", cooked);
        try outputs.object.put(a, "trailer co-author", optStringValue(a, co));
        try outputs.object.put(a, "trailer assisted-by", optStringValue(a, ab));
        // the new channel keyset: `found` (renamed from `raw` — legacy files keep `raw` until their next re-capture; the validator accepts both) + the explain/stderr channels (in-process derivations of the captured Detection).
        try outputs.object.put(a, "found", raw);
        const reasons = try core.reasonsFor(a, &d);
        try outputs.object.put(a, "explain", try core.buildExplain(a, &d, reasons));
        if (try core.stderrLinesFor(a, &d, .identify)) |lines| try outputs.object.put(a, "identify.stderr", stringListValue(a, lines));
        if (try core.stderrLinesFor(a, &d, .explain)) |lines| try outputs.object.put(a, "explain.stderr", stringListValue(a, lines));
        if (core.checkReciprocalVerdict(&d)) |verdict| try outputs.object.put(a, "check-reciprocal", .{ .string = verdict });
        if (try core.stderrLinesFor(a, &d, .check_reciprocal)) |lines| try outputs.object.put(a, "check-reciprocal.stderr", stringListValue(a, lines));

        // meta — complete by construction (see fixtures/fixture.d.ts): the ledger stamps fresh, programmatic captures carry their prompt_invocation, manual captures carry capture_kind = "manual" instead.
        var meta: std.json.Value = .{ .object = .empty };
        try meta.object.put(a, "updated_at", .{ .integer = unixNow(io) });
        try meta.object.put(a, "harness_version", .{ .string = version });
        try meta.object.put(a, "capture_kind", .{ .string = if (manual) "manual" else "programmatic" });
        if (!manual) try meta.object.put(a, "prompt_invocation", stringListValue(a, rec_prompt.?));
        if (version_invocation) |v| try meta.object.put(a, "version_invocation", stringListValue(a, v));

        var root: std.json.Value = .{ .object = .empty };
        try root.object.put(a, "outputs", outputs);
        try root.object.put(a, "meta", meta);
        try writeChannelFile(a, io, CAPTURE_DIR, fixture_id, root);

        // success memory: any channel of this combo succeeding clears its known_but_failed entry.
        try clearKnownButFailed(io, a, fixture_id);

        const written_path = try channelPath(a, CAPTURE_DIR, fixture_id);
        writeOut(io, "fixtures capture: wrote ");
        writeOut(io, written_path);
        writeOut(io, "\n");
        if (manual) {
            writeErr(io, "fixtures capture: manual capture recorded without a prompt_invocation — the daemon cannot launch this harness; re-run `agent-detect-dev fixtures capture --manual` from inside its session\n");
        }
        return 0;
    }

    /// `fixtures queue [staleness] [filters] [mode]` — upsert queue entries (pure enqueue; no evaluation — the daemon expands).
    /// One entry per selected mode carries the dims and the stamped staleness criteria verbatim; at least one filter/staleness flag is required (else exit 4).
    /// Idempotent per (dims, mode, criteria, free) tuple: a re-assert replaces the entry in place and resets `started_at` (a fresh sweep).
    /// `--repair` replaces the upsert with the backlog-pop flow (runRepair).
    pub fn runFixturesQueue(init: std.process.Init) !u8 {
        const a = init.arena.allocator();
        const io = init.io;

        if (subcommandWantsHelp(init)) {
            writeOut(io, queueUsage);
            return EXIT_OK;
        }

        const f = parseFilters(init) catch |err| {
            switch (err) {
                error.NoFilter => writeErr(io, MSG_MISSING_ARG),
                error.InvalidFixtureId => writeErr(io, "fixtures queue: --fixture=<id> must be a 4-part <harness>-<provider>-<model>-<platform> id\n"),
                error.InvalidAgentId => writeErr(io, "fixtures queue: --agent=<id> must be a 3-part <harness>-<provider>-<model> id\n"),
                error.InvalidThreshold => writeErr(io, "fixtures queue: --stale-by-days=/--stale-by-hours=/--stale-by-minutes= must be integers >= 0\n"),
                error.ConflictingFilters => writeErr(io, MSG_CONFLICTING_ARG),
                error.OutOfMemory => writeErr(io, MSG_OUT_OF_MEMORY),
            }
            writeOut(io, queueUsage);
            return if (err == error.NoFilter) EXIT_MISSING_ARG else if (err == error.ConflictingFilters) EXIT_CONFLICTING_ARG else if (err == error.OutOfMemory) EXIT_OUT_OF_MEMORY else EXIT_UNRECOGNISED_ARG;
        };

        if (f.repair) return runRepair(init, f);

        const crit = stampCriteria(f);
        var queued: usize = 0;
        const modes = queueModes(f);
        for (modes) |mode_opt| {
            const mode = mode_opt orelse continue;
            const entry: QueueEntry = .{
                .harness = if (f.harness.len > 0) f.harness else null,
                .provider = if (f.provider.len > 0) f.provider else null,
                .model = if (f.model.len > 0) f.model else null,
                // the platform dim is capture-only — identity entries never carry it (the from-identity channel has no platform dim; see parseFilters)
                .platform = if (f.platform.len > 0 and std.mem.eql(u8, mode, "from-capture")) f.platform else null,
                .mode = mode,
                .stale_by_output = crit.output,
                .stale_by_minutes = crit.minutes,
                .stale_by_harness_version = crit.harness_version,
                .stale_by_invocation = crit.invocation,
                .free = f.free,
                .runner = getParentPid(),
                .started_at = null,
            };
            try validateQueueEntry(entry);
            try upsertQueueEntry(io, a, entry);
            queued += 1;
        }

        writeOut(io, "fixtures queue: queued ");
        writeCount(io, queued);
        writeOut(io, " entry/entries\n");
        return 0;
    }

    /// portable getppid.
    /// POSIX has `getppid(2)`;
    /// Windows uses `GetCurrentProcessId` (note: that returns *our* pid, not the parent's —
    /// for the runner field we accept either, the field is "the writer's identity" and the daemon uses liveness checks rather than the parent link).
    fn getParentPid() i64 {
        if (builtin.os.tag == .windows) {
            // No portable getppid on Windows in Zig 0.16 stdlib.
            // The daemon's liveness probe only needs the writer pid to be *some* pid, not specifically the parent.
            // Use our own pid as a stand-in — the runner field is informational.
            return @intCast(std.os.windows.GetCurrentProcessId());
        }
        if (builtin.os.tag == .linux) {
            // Linux has the syscall wrapper in std.os.linux — no libc linkage needed (the released binary is static musl; the native dev build links no libc).
            return @intCast(std.os.linux.getppid());
        }
        return @intCast(std.c.getppid());
    }

    /// `fixtures dequeue [staleness] [filters] [mode]` — **DELETE only; pure entry filters.**
    /// Matches stored entries by dims + the stamped staleness criteria + optional mode and deletes them.
    /// No evaluation, no fixture mutation.
    /// At least one filter/staleness flag is required.
    pub fn runFixturesDequeue(init: std.process.Init) !u8 {
        const a = init.arena.allocator();
        const io = init.io;

        if (subcommandWantsHelp(init)) {
            writeOut(io, dequeueUsage);
            return EXIT_OK;
        }

        const f = parseFilters(init) catch |err| {
            switch (err) {
                error.NoFilter => writeErr(io, MSG_MISSING_ARG),
                error.InvalidFixtureId => writeErr(io, "fixtures dequeue: --fixture=<id> must be a 4-part <harness>-<provider>-<model>-<platform> id\n"),
                error.InvalidAgentId => writeErr(io, "fixtures dequeue: --agent=<id> must be a 3-part <harness>-<provider>-<model> id\n"),
                error.InvalidThreshold => writeErr(io, "fixtures dequeue: --stale-by-days=/--stale-by-hours=/--stale-by-minutes= must be integers >= 0\n"),
                error.ConflictingFilters => writeErr(io, MSG_CONFLICTING_ARG),
                error.OutOfMemory => writeErr(io, MSG_OUT_OF_MEMORY),
            }
            writeOut(io, dequeueUsage);
            return if (err == error.NoFilter) EXIT_MISSING_ARG else if (err == error.ConflictingFilters) EXIT_CONFLICTING_ARG else if (err == error.OutOfMemory) EXIT_OUT_OF_MEMORY else EXIT_UNRECOGNISED_ARG;
        };

        if (f.repair) {
            writeErr(io, "fixtures dequeue: --repair applies to fixtures queue only\n");
            writeOut(io, dequeueUsage);
            return EXIT_CONFLICTING_ARG;
        }

        const deleted = try deleteQueueEntries(io, a, f);

        writeOut(io, "fixtures dequeue: deleted ");
        writeCount(io, deleted);
        writeOut(io, " entry/entries\n");
        return 0;
    }

    /// the `--repair` flow (on `fixtures queue`): pop the backlog, re-evaluate each item against the CURRENT binary's rule tables and grids, and re-queue the now-actionable items:
    /// - an unknown_harnesses/providers/models item now resolvable → removed from the backlog; one from-identity queue entry per item filtered on that dim (one entry covers all of the item's combos);
    /// - an unknown_invocations item that now has an invocation of record (the store's `invocations` table or the file's own meta.prompt_invocation) → removed;
    /// a `--fixture=<id>` from-capture entry upserted;
    /// - the unfixtured (derived from grids − fixtured, never a stored list) → one from-identity entry over the feasible universe, honoring the dims filters.
    /// Items still unresolvable / still invocation-less stay in the backlog; repair logs them.
    fn runRepair(init: std.process.Init, f: FilterOptions) !u8 {
        const a = init.arena.allocator();
        const io = init.io;

        const lock_file = try acquireIndexLock(io);
        defer lock_file.close(io);
        var root = try indexLoad(io, a);
        try refreshBacklogPure(io, a, &root);

        const crit = stampCriteria(f);
        var queued: usize = 0;

        // unknown dims — one from-identity entry per now-resolvable item, filtered on that dim.
        const dim_specs = [_]struct { set: []const u8, dim: usize }{
            .{ .set = "unknown_harnesses", .dim = 0 },
            .{ .set = "unknown_providers", .dim = 1 },
            .{ .set = "unknown_models", .dim = 2 },
        };
        const dim_flags = [_][]const u8{ "harness", "provider", "model" };
        for (dim_specs) |spec| {
            const items = try backlogItems(a, &root, spec.set);
            for (items) |slug| {
                const resolvable = switch (spec.dim) {
                    0 => canonicalIdFor(a, HarnessRule, &rulesForHarnesses, slug) != null,
                    1 => canonicalIdFor(a, ProviderRule, &rulesForProviders, slug) != null,
                    else => canonicalIdFor(a, ModelRule, &rulesForModels, slug) != null,
                };
                if (!resolvable) {
                    daemonWriteErr(io, "repair: ");
                    daemonWriteErr(io, slug);
                    daemonWriteErr(io, " is still unresolvable — left in backlog ");
                    daemonWriteErr(io, spec.set);
                    daemonWriteErr(io, "\n");
                    continue;
                }
                backlogRemovePure(a, &root, spec.set, slug);
                var dims: [3]?[]const u8 = .{
                    if (f.harness.len > 0) f.harness else null,
                    if (f.provider.len > 0) f.provider else null,
                    if (f.model.len > 0) f.model else null,
                };
                dims[spec.dim] = slug;
                try queueUpsertPure(a, &root, .{
                    .harness = dims[0],
                    .provider = dims[1],
                    .model = dims[2],
                    .platform = if (f.platform.len > 0) f.platform else null,
                    .mode = "from-identity",
                    .stale_by_output = crit.output,
                    .stale_by_minutes = crit.minutes,
                    .stale_by_harness_version = crit.harness_version,
                    .stale_by_invocation = crit.invocation,
                    .free = f.free,
                    .runner = getParentPid(),
                });
                queued += 1;
                daemonWrite(io, "repair: ");
                daemonWrite(io, slug);
                daemonWrite(io, " is now resolvable — queued from-identity --");
                daemonWrite(io, dim_flags[spec.dim]);
                daemonWrite(io, "=");
                daemonWrite(io, slug);
                daemonWrite(io, "\n");
            }
        }

        // unknown_invocations — an invocation now authored (the store's `invocations` table or the file's own meta.prompt_invocation) re-queues as a targeted from-capture entry.
        {
            const items = try backlogItems(a, &root, "unknown_invocations");
            for (items) |id| {
                const cf = try loadChannelFile(io, a, CAPTURE_DIR, id);
                const tinv = try invocationFromTable(a, &root, id);
                const known = cf.prompt_invocation != null or (tinv != null and tinv.?.prompt != null);
                if (!known) {
                    daemonWriteErr(io, "repair: ");
                    daemonWriteErr(io, id);
                    daemonWriteErr(io, " still has no invocation — left in backlog unknown_invocations\n");
                    continue;
                }
                backlogRemovePure(a, &root, "unknown_invocations", id);
                try queueUpsertPure(a, &root, .{
                    .harness = if (cf.valid_stem) cf.harness else null,
                    .provider = if (cf.valid_stem) cf.provider else null,
                    .model = if (cf.valid_stem) cf.model else null,
                    .platform = if (cf.valid_stem) cf.platform else null,
                    .mode = "from-capture",
                    .stale_by_output = crit.output,
                    .stale_by_minutes = crit.minutes,
                    .stale_by_harness_version = crit.harness_version,
                    .stale_by_invocation = crit.invocation,
                    .free = f.free,
                    .runner = getParentPid(),
                });
                queued += 1;
                daemonWrite(io, "repair: ");
                daemonWrite(io, id);
                daemonWrite(io, " now has an invocation — queued from-capture --fixture=");
                daemonWrite(io, id);
                daemonWrite(io, "\n");
            }
        }

        // the unfixtured — never a stored list;
        // one from-identity entry over the feasible universe (the daemon's feasible-unfixtured expansion derives the candidates), honoring the dims filters.
        try queueUpsertPure(a, &root, .{
            .harness = if (f.harness.len > 0) f.harness else null,
            .provider = if (f.provider.len > 0) f.provider else null,
            .model = if (f.model.len > 0) f.model else null,
            .platform = if (f.platform.len > 0) f.platform else null,
            .mode = "from-identity",
            .stale_by_output = crit.output,
            .stale_by_minutes = crit.minutes,
            .stale_by_harness_version = crit.harness_version,
            .stale_by_invocation = crit.invocation,
            .free = f.free,
            .runner = getParentPid(),
        });
        queued += 1;

        try indexSave(io, a, root);

        writeOut(io, "fixtures queue --repair: queued ");
        writeCount(io, queued);
        writeOut(io, " entry/entries\n");
        return 0;
    }

    /// `fixtures prompt` — output the capture prompt: the instruction a harness session receives (the daemon interpolates it into an invocation's `"<prompt>"` placeholder at spawn time; a hand-run capture composes its launch around this).
    /// Data-output action: one line on stdout, exit 0.
    pub fn runFixturesPrompt(init: std.process.Init) !u8 {
        const io = init.io;
        writeOut(io, capture_prompt);
        writeOut(io, "\n");
        return EXIT_OK;
    }

    /// `fixtures status` — the derived snapshot: fixtured counts per folder, the backlog sets (maintained: union-in the scan's gaps, remove resolved items), feasible-unfixtured totals, and the stale/fresh breakdown under the `--stale` composite.
    /// The dev agent's discernment surface — the log is the timeline, status is the now.
    pub fn runFixturesStatus(init: std.process.Init) !u8 {
        const a = init.arena.allocator();
        const io = init.io;

        const lock_file = try acquireIndexLock(io);
        defer lock_file.close(io);
        var root = try indexLoad(io, a);
        try refreshBacklogPure(io, a, &root);
        try indexSave(io, a, root);

        const id_stems = try scanFolderStems(io, a, IDENTITY_DIR);
        const cap_stems = try scanFolderStems(io, a, CAPTURE_DIR);
        const grids = try FeasibilityGrids.load(a);
        const status_free_grid = try FreeGrid.load(a);
        // the never-test providers for this host's git user — their PAID combos are excluded from the feasible-unfixtured counts below (they can never be worked; the free combos stay workable) and surfaced as their own line.
        const blocked: []const []const u8 = blk: {
            const u = gitConfigUsername(a, io) orelse break :blk &.{};
            break :blk blocklistProvidersFor(a, &root, u) catch &.{};
        };

        // feasible-unfixtured (from-identity): the grid-filtered cross-product minus the fixtured identity stems.
        // The stems are agent ids — the identity universe is platform-independent, so there is no per-platform (host) split anymore.
        var fixtured_ids: std.StringHashMap(void) = .init(a);
        for (id_stems) |stem| try fixtured_ids.put(stem, {});
        var feasible_unfixtured: usize = 0;
        {
            var hit = grids.harness_provider.keyIterator();
            while (hit.next()) |hk| {
                const hp = hk.*;
                const bar = std.mem.indexOfScalar(u8, hp, '|') orelse continue;
                const h = hp[0..bar];
                const p = hp[bar + 1 ..];
                var mit = grids.provider_model.keyIterator();
                while (mit.next()) |mk| {
                    const pm = mk.*;
                    const bar2 = std.mem.indexOfScalar(u8, pm, '|') orelse continue;
                    if (!std.mem.eql(u8, pm[0..bar2], p)) continue;
                    const stem = (try agentIdFrom(a, h, p, pm[bar2 + 1 ..])) orelse continue;
                    if (fixtured_ids.contains(stem)) continue;
                    if (!dimsResolvable(a, .{ h, p, pm[bar2 + 1 ..], "" })) continue;
                    if (providerBlocked(blocked, p) and !status_free_grid.has(p, pm[bar2 + 1 ..])) continue;
                    feasible_unfixtured += 1;
                }
            }
        }

        // stale/fresh breakdown under the `--stale` composite.
        const composite_entry: QueueEntry = .{
            .mode = "",
            .stale_by_output = StaleCriteria.composite.output,
            .stale_by_minutes = StaleCriteria.composite.minutes,
            .stale_by_harness_version = StaleCriteria.composite.harness_version,
            .stale_by_invocation = StaleCriteria.composite.invocation,
        };
        var stale_id: usize = 0;
        for (id_stems) |stem| {
            const cf = try loadChannelFile(io, a, IDENTITY_DIR, stem);
            var e = composite_entry;
            e.mode = "from-identity";
            if (try entryStale(io, a, e, cf, null)) stale_id += 1;
        }
        var stale_cap: usize = 0;
        for (cap_stems) |stem| {
            const cf = try loadChannelFile(io, a, CAPTURE_DIR, stem);
            var e = composite_entry;
            e.mode = "from-capture";
            const tinv = try invocationFromTable(a, &root, stem);
            if (try entryStale(io, a, e, cf, tinv)) stale_cap += 1;
        }

        writeOut(io, "fixtures status\n");
        writeOut(io, "  fixtured: from-identity ");
        writeCount(io, id_stems.len);
        writeOut(io, ", from-capture ");
        writeCount(io, cap_stems.len);
        writeOut(io, "\n");
        if (gitConfigUsername(a, io)) |u| {
            writeOut(io, "  blocklist for ");
            writeOut(io, u);
            writeOut(io, " (paid combos only; free-grid combos stay workable): ");
            if (blocked.len == 0) {
                writeOut(io, "(none)");
            } else {
                for (blocked, 0..) |p, i| {
                    if (i > 0) writeOut(io, ", ");
                    writeOut(io, p);
                }
            }
            writeOut(io, "\n");
        }
        writeOut(io, "  backlog:\n");
        for (backlog_sets) |set| {
            const items = try backlogItems(a, &root, set);
            writeOut(io, "    ");
            writeOut(io, set);
            writeOut(io, " (");
            writeCount(io, items.len);
            writeOut(io, ")");
            if (items.len > 0) {
                writeOut(io, ": ");
                for (items, 0..) |item, i| {
                    if (i > 0) writeOut(io, ", ");
                    writeOut(io, item);
                }
            }
            writeOut(io, "\n");
        }
        {
            const bl = root.object.get("backlog");
            var count: usize = 0;
            if (bl != null and bl.? == .object) {
                const kb = bl.?.object.get("known_but_failed");
                if (kb != null and kb.? == .object) count = kb.?.object.count();
            }
            writeOut(io, "  known_but_failed (");
            writeCount(io, count);
            writeOut(io, ")\n");
        }
        writeOut(io, "  feasible-unfixtured (from-identity): ");
        writeCount(io, feasible_unfixtured);
        writeOut(io, "\n");
        writeOut(io, "  staleness (--stale composite): from-identity ");
        writeCount(io, stale_id);
        writeOut(io, "/");
        writeCount(io, id_stems.len);
        writeOut(io, " stale, from-capture ");
        writeCount(io, stale_cap);
        writeOut(io, "/");
        writeCount(io, cap_stems.len);
        writeOut(io, " stale\n");
        return 0;
    }

    /// post-check for a captured fixture: parse the from-capture file, verify it was written during THIS attempt (`updated_at` ≥ `attempt_started` —
    /// a pre-existing file the session never touched is not a capture) and combo-match —
    /// `outputs.identify`'s harness/provider/model ids equal the queued dims.
    /// Returns false on any failure (the caller records known_but_failed; the committed file is left intact).
    fn postCheckComboFixture(a: std.mem.Allocator, io: std.Io, h: []const u8, p: []const u8, m: []const u8, plat: []const u8, attempt_started: i64) !bool {
        const f_id = (try fixtureIdFrom(a, h, p, m, plat)) orelse return false;
        const cf = try loadChannelFile(io, a, CAPTURE_DIR, f_id);
        const identify = cf.identify orelse {
            daemonWriteErr(io, "daemon: post-check: missing from-capture outputs.identify: ");
            daemonWriteErr(io, f_id);
            daemonWriteErr(io, "\n");
            return false;
        };
        if (cf.updated_at == null or cf.updated_at.? < attempt_started) {
            daemonWriteErr(io, "daemon: post-check: the session did not write a fresh capture (file predates the attempt): ");
            daemonWriteErr(io, f_id);
            daemonWriteErr(io, "\n");
            return false;
        }
        const cob = identify.object;
        const ch_id = sjstr(cob, "harness_id");
        const cp = sjstr(cob, "provider_id");
        const cm = sjstr(cob, "model_id");
        if (!(std.mem.eql(u8, ch_id, h) and std.mem.eql(u8, cp, p) and std.mem.eql(u8, cm, m))) {
            daemonWriteErr(io, "daemon: post-check: combo mismatch — from-capture identify ids '");
            daemonWriteErr(io, ch_id);
            daemonWriteErr(io, "/");
            daemonWriteErr(io, cp);
            daemonWriteErr(io, "/");
            daemonWriteErr(io, cm);
            daemonWriteErr(io, "' != queued '");
            daemonWriteErr(io, h);
            daemonWriteErr(io, "/");
            daemonWriteErr(io, p);
            daemonWriteErr(io, "/");
            daemonWriteErr(io, m);
            daemonWriteErr(io, "'\n");
            return false;
        }
        return true;
    }

    /// `from-identity` post-check: parse the declared fixture and confirm `outputs.identify`'s dims match the queue entry.
    /// Declared fixtures carry no evidence, so no evidence check applies.
    fn postCheckDeclaredFixture(a: std.mem.Allocator, io: std.Io, h: []const u8, p: []const u8, m: []const u8) !bool {
        const f_id = (try agentIdFrom(a, h, p, m)) orelse return false;
        const cf = try loadChannelFile(io, a, IDENTITY_DIR, f_id);
        const identify = cf.identify orelse return false;
        const cob = identify.object;
        return std.mem.eql(u8, sjstr(cob, "harness_id"), h) and
            std.mem.eql(u8, sjstr(cob, "provider_id"), p) and
            std.mem.eql(u8, sjstr(cob, "model_id"), m);
    }

    /// scan the fixture channels into the `agent_map_to_platforms_reciprocal` object: per agent_id, the captured platforms (the from-capture stems — platform presence = a successful capture on that platform; the stems are scanned, never parsed) and the reciprocity of record (the agent's single from-identity declaration — the filename IS the agent id). Shared by `fixtures index` and the freshness test.
    pub fn scanIdentityCombos(a: std.mem.Allocator, io: std.Io) !std.json.ObjectMap {
        const AgentFacts = struct {
            platforms: std.StringArrayHashMapUnmanaged(void) = .empty,
            known: bool = false,
            reciprocal: bool = false,
        };
        var agents: std.StringArrayHashMapUnmanaged(AgentFacts) = .empty;
        // platforms — the from-capture stems, trio-keyed. Parsed never: the stem's last segment is the platform.
        const cap_stems = try scanFolderStems(io, a, CAPTURE_DIR);
        for (cap_stems) |stem| {
            const parts = splitFixtureId(a, stem) catch continue;
            const agent = (try agentIdFrom(a, parts[0], parts[1], parts[2])) orelse continue;
            const gop = try agents.getOrPut(a, agent);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            try gop.value_ptr.platforms.put(a, parts[3], {});
        }
        // reciprocity of record — the single from-identity file per agent.
        const id_stems = try scanFolderStems(io, a, IDENTITY_DIR);
        for (id_stems) |stem| {
            const cf = try loadChannelFile(io, a, IDENTITY_DIR, stem);
            if (!cf.valid_stem or !cf.exists) continue;
            const gop = try agents.getOrPut(a, cf.stem);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            gop.value_ptr.known = true;
            gop.value_ptr.reciprocal = if (cf.identify) |identify| blk: {
                if (identify != .object) break :blk false;
                const r = identify.object.get("reciprocal") orelse break :blk false;
                break :blk r == .bool and r.bool;
            } else false;
        }
        var combos: std.json.ObjectMap = .empty;
        var keys: std.ArrayList([]const u8) = .empty;
        var kit = agents.iterator();
        while (kit.next()) |kv| {
            if (!kv.value_ptr.known) continue; // the agent universe on the wire is the declared identifications (captures only annotate platforms)
            try keys.append(a, kv.key_ptr.*);
        }
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lessThan(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lessThan);
        for (keys.items) |agent| {
            const facts = agents.get(agent).?;
            var plats: std.ArrayList([]const u8) = .empty;
            var pit = facts.platforms.iterator();
            while (pit.next()) |pkv| try plats.append(a, pkv.key_ptr.*);
            std.mem.sort([]const u8, plats.items, {}, struct {
                fn lessThan(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, x, y);
                }
            }.lessThan);
            var plat_arr = std.json.Array.init(a);
            for (plats.items) |plat| try plat_arr.append(.{ .string = plat });
            var entry: std.json.ObjectMap = .empty;
            try entry.put(a, "platforms", .{ .array = plat_arr });
            try entry.put(a, "reciprocal", .{ .bool = facts.reciprocal });
            try combos.put(a, agent, .{ .object = entry });
        }
        return combos;
    }

    /// usage for `fixtures index` — printed by `fixtures index --help` and on argument errors.
    pub const fixturesIndexUsage =
        \\agent-detect fixtures index — regenerate fixtures/index-data.json in place
        \\
        \\usage: agent-detect fixtures index [--check]
        \\
        \\The index file is the association + property source of truth (the map CSVs'
        \\successor; also the released `index` action's embedded data and the website's
        \\data/index.json). Regeneration keeps the hand-maintained direct facts — harness
        \\`providers`, provider `models`, `provider_map_to_free_models` — and rebuilds
        \\everything else: the entity fields from the rule tables, the mirror + closure
        \\association directions, and `agent_map_to_platforms_reciprocal` (the captured
        \\platforms from the from-capture stems + the declared reciprocity of record
        \\from the from-identity channel).
        \\
        \\  --check  verify freshness instead of writing: the file must equal a
        \\           regeneration (rule fields current, combos current) — exit 12 when stale
        \\
        \\exit codes: 0 = ok, 12 = index store error (stale, corrupt, or unwritable)
        \\
    ;

    /// `fixtures index` — regenerate `fixtures/index-data.json` in place (or verify it with --check). Reads the store file for the hand-maintained direct facts, scans the from-identity channel for the per-combo facts, and derives the rest from the rule tables via index_data.regenerate. Written atomically (temp + rename) under the index store's exclusive lock.
    pub fn runFixturesIndex(init: std.process.Init) !u8 {
        const a = init.arena.allocator();
        const io = init.io;

        if (subcommandWantsHelp(init)) {
            writeOut(io, fixturesIndexUsage);
            return EXIT_OK;
        }
        var check = false;
        var args_it = std.process.Args.Iterator.initAllocator(init.minimal.args, a) catch return error.IndexStoreError;
        defer args_it.deinit();
        _ = args_it.skip(); // argv0
        _ = args_it.skip(); // "fixtures"
        _ = args_it.skip(); // "index"
        while (args_it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--check")) {
                check = true;
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "help")) {
                writeOut(io, fixturesIndexUsage);
                return EXIT_OK;
            } else {
                writeErr(io, "fixtures index: unrecognised argument: '");
                writeErr(io, arg);
                writeErr(io, "'\n");
                writeOut(io, fixturesIndexUsage);
                return EXIT_UNRECOGNISED_ARG;
            }
        }

        // the on-disk file — the direct facts' home. Absent is fine (a fresh bootstrap derives everything from the rules); corrupt is an error.
        var idx_buf: [std.fs.max_path_bytes]u8 = undefined;
        const data_path = fixturesJoin("index-data.json", &idx_buf) orelse return error.IndexStoreError;
        var current: ?std.json.Value = null;
        if (std.Io.Dir.cwd().readFileAlloc(io, data_path, a, @fromBackingInt(@intCast(1 << 26))) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return error.IndexStoreError,
        }) |data| {
            const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return error.IndexStoreError;
            if (parsed.value != .object) return error.IndexStoreError;
            current = parsed.value;
        }

        // the free axis is hand-maintained — carried through verbatim (empty when absent)
        var free_obj: std.json.ObjectMap = .empty;
        if (current) |cv| {
            if (cv.object.get("provider_map_to_free_models")) |fv| {
                if (fv == .object) free_obj = fv.object;
            }
        }

        const combos = try scanIdentityCombos(a, io);

        const regenerated = try index_data.regenerate(a, current, free_obj, combos);

        if (check) {
            const cur = current orelse {
                writeErr(io, "fixtures index: fixtures/index-data.json is missing — run `agent-detect-dev fixtures index` to bootstrap it\n");
                return error.IndexStoreError;
            };
            if (index_data.valueEql(cur, regenerated)) {
                writeOut(io, "fixtures index: fixtures/index-data.json is fresh\n");
                return EXIT_OK;
            }
            writeErr(io, "fixtures index: fixtures/index-data.json is stale — run `agent-detect-dev fixtures index`\n");
            return error.IndexStoreError;
        }

        // write atomically (temp + rename) under the index store's exclusive lock
        const lock = try acquireIndexLock(io);
        defer lock.close(io);
        const json_bytes = std.json.Stringify.valueAlloc(a, regenerated, .{ .whitespace = .indent_2 }) catch return error.IndexStoreError;
        var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
        const tmp_path = fixturesJoin("index-data.json.tmp", &tmp_buf) orelse return error.FilesystemIoError;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = json_bytes }) catch return error.FilesystemIoError;
        std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), data_path, io) catch return error.FilesystemIoError;

        writeOut(io, "fixtures index: wrote fixtures/index-data.json (");
        writeCount(io, regenerated.object.get("harnesses").?.array.items.len);
        writeOut(io, " harnesses, ");
        writeCount(io, combos.count());
        writeOut(io, " declared combos)\n");
        return EXIT_OK;
    }

    /// usage for `fixtures identity` — printed by `fixtures identity --help` and on argument errors.
    pub const fixturesIdentityUsage =
        \\agent-detect-dev fixtures identity — regenerate the from-identity declarations (zero tokens)
        \\
        \\usage: agent-detect-dev fixtures identity [--harness=H --provider=P --model=M]
        \\
        \\Regenerates the from-identity channel over the feasible universe (the committed
        \\index file's association arrays) — one declaration per agent, the 3-part
        \\<h>-<p>-<m> filename. Every matched declaration is rewritten against the current
        \\rule tables (content out of sync is regenerated, never edited) — this is the
        \\channel's reset/refresh tool. Zero tokens, no harness launches: everything
        \\derives from the rule tables, the same derivation the daemon's from-identity
        \\worker performs per candidate (the daemon itself refuses to run inside an agent
        \\session; this action is plain maintenance, like `fixtures index`).
        \\
        \\Dim filters narrow the universe to the matching agents.
        \\
        \\exit codes: 0 = ok (per-combo failures are listed and recorded in
        \\known_but_failed), 2 = unrecognised argument, 12 = index store error
        \\
    ;

    /// `fixtures identity` — regenerate from-identity declarations directly: the daemon-less maintenance path (the daemon refuses to run inside an agent session; this action never launches anything, so it needs no guard).
    pub fn runFixturesIdentity(init: std.process.Init) !u8 {
        const a = init.arena.allocator();
        const io = init.io;

        var f_h: []const u8 = "";
        var f_p: []const u8 = "";
        var f_m: []const u8 = "";
        var args_it = std.process.Args.Iterator.initAllocator(init.minimal.args, a) catch return error.IndexStoreError;
        defer args_it.deinit();
        _ = args_it.skip(); // argv0
        _ = args_it.skip(); // "fixtures"
        _ = args_it.skip(); // "identity"
        while (args_it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "help")) {
                writeOut(io, fixturesIdentityUsage);
                return EXIT_OK;
            } else if (std.mem.startsWith(u8, arg, "--harness=")) {
                f_h = arg["--harness=".len..];
            } else if (std.mem.startsWith(u8, arg, "--provider=")) {
                f_p = arg["--provider=".len..];
            } else if (std.mem.startsWith(u8, arg, "--model=")) {
                f_m = arg["--model=".len..];
            } else {
                writeErr(io, "fixtures identity: unrecognised argument: '");
                writeErr(io, arg);
                writeErr(io, "'\n");
                writeOut(io, fixturesIdentityUsage);
                return EXIT_UNRECOGNISED_ARG;
            }
        }

        const grids = try FeasibilityGrids.load(a);
        var damped = std.StringHashMap(void).init(a);
        var declared: usize = 0;
        var failed: usize = 0;
        var hit = grids.harness_provider.keyIterator();
        while (hit.next()) |hk| {
            const hp = hk.*;
            const bar = std.mem.indexOfScalar(u8, hp, '|') orelse continue;
            const h = hp[0..bar];
            const p = hp[bar + 1 ..];
            if (f_h.len > 0 and !std.mem.eql(u8, h, f_h)) continue;
            if (f_p.len > 0 and !std.mem.eql(u8, p, f_p)) continue;
            var mit = grids.provider_model.keyIterator();
            while (mit.next()) |mk| {
                const pm = mk.*;
                const bar2 = std.mem.indexOfScalar(u8, pm, '|') orelse continue;
                if (!std.mem.eql(u8, pm[0..bar2], p)) continue;
                const m = pm[bar2 + 1 ..];
                if (f_m.len > 0 and !std.mem.eql(u8, m, f_m)) continue;
                if (!dimsResolvable(a, .{ h, p, m, "" })) continue;
                const agent = (try agentIdFrom(a, h, p, m)) orelse continue;
                const ok = runOneComboIdentity(a, io, init, &damped, agent) catch |err| blk: {
                    writeErr(io, "fixtures identity: worker error for ");
                    writeErr(io, agent);
                    writeErr(io, ": ");
                    writeErr(io, @errorName(err));
                    writeErr(io, "\n");
                    break :blk false;
                };
                if (ok) declared += 1 else failed += 1;
            }
        }
        writeOut(io, "fixtures identity: declared ");
        writeCount(io, declared);
        writeOut(io, ", failed ");
        writeCount(io, failed);
        writeOut(io, "\n");
        return EXIT_OK;
    }

    /// `from-identity` worker: resolve the combo via `resolveRecipe` (recipe-mode, no detection, zero tokens, no harness required), assemble the from-identity file (`outputs` = identify + both trailer variants; `meta` = updated_at), and write it whole (atomically).
    /// Declared, not observed.
    /// Failures land in known_but_failed and damp this daemon session; a success clears the combo's known_but_failed entry.
    /// a from-capture attempt's coarse outcome — the session-skip hierarchy's input (ruling, 2026-09-20):
    /// a failure we can reasonably expect to persist for the session skips at the coarsest level that covers it, so the daemon never burns a review window per combo of a dead harness.
    const CaptureOutcome = enum {
        ok,
        /// the harness binary is not installed / not runnable (version probe failed) — every combo of the harness is dead this session.
        harness_unavailable,
        /// the provider rejected the session under this harness — auth missing/invalid, tokens/credits exhausted (401/402/403, quota, billing) — dead for this harness this session, alive under other harnesses.
        provider_auth,
        /// the model rejected the session under this provider+harness — not found, unknown, deprecated — dead for this combo this session.
        model_unavailable,
        /// transient or unclassifiable — the per-fixture damping already covers it.
        other,
    };

    /// classify a failed capture's output tails (case-insensitive substring probes over the combined stdout+stderr text).
    /// Pure on purpose — the unit tests pin the patterns; the harness-side strings drift, so the probes stay broad and the classifier never guesses beyond the named classes.
    /// case-insensitive substring search — the markers are lowercase, the haystack is probed as-is over its full length
    /// (the harness's error text usually sits after the worker's own stdout preamble, so a bounded probe misses it).
    fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (haystack.len < needle.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    pub fn classifyCaptureFailure(text: []const u8) CaptureOutcome {
        const provider_markers = [_][]const u8{
            "unauthorized",  "forbidden",      "payment required", "invalid api key", "incorrect api key",
            "api key",       "authentication", "not authed",       "quota",           "credit",
            "out of tokens", "insufficient",   "billing",          "balance",         "401",
            "402",           "403",
        };
        const model_markers = [_][]const u8{
            "model not found", "no such model",       "model_not_found", "unknown model", "invalid model",
            "does not exist",  "no longer available", "deprecated",
        };
        for (model_markers) |marker| {
            if (containsIgnoreCase(text, marker)) return .model_unavailable;
        }
        for (provider_markers) |marker| {
            if (containsIgnoreCase(text, marker)) return .provider_auth;
        }
        return .other;
    }

    /// the session's skip hierarchy — the daemon-side memory of failures expected to persist for the session:
    /// a harness skipped because it is not installed covers every combo; a provider skipped for an auth/token failure covers only its combos under that harness; a model skipped for a likewise-persistent failure covers only that provider+harness combo.
    /// Finer than the blocklist (which is paid-combos-only and permanent), coarser than the per-fixture damping (which stays the fallback for everything unclassifiable) — and it evaporates with the session, so a fix (an install, a top-up, a login) is only a restart away.
    pub const SessionSkips = struct {
        harnesses: std.StringHashMap(void),
        providers: std.StringHashMap(void), // "harness|provider"
        models: std.StringHashMap(void), // "harness|provider|model"

        pub fn init(a: std.mem.Allocator) SessionSkips {
            return .{
                .harnesses = std.StringHashMap(void).init(a),
                .providers = std.StringHashMap(void).init(a),
                .models = std.StringHashMap(void).init(a),
            };
        }

        pub fn skipHarness(self: *SessionSkips, a: std.mem.Allocator, h: []const u8) !void {
            try self.harnesses.put(try a.dupe(u8, h), {});
        }

        pub fn skipProvider(self: *SessionSkips, a: std.mem.Allocator, h: []const u8, p: []const u8) !void {
            const key = try std.fmt.allocPrint(a, "{s}|{s}", .{ h, p });
            try self.providers.put(key, {});
        }

        pub fn skipModel(self: *SessionSkips, a: std.mem.Allocator, h: []const u8, p: []const u8, m: []const u8) !void {
            const key = try std.fmt.allocPrint(a, "{s}|{s}|{s}", .{ h, p, m });
            try self.models.put(key, {});
        }

        /// is this combo covered by any skip level? Stack buffers — no allocation on the hot expansion path.
        fn skipped(self: *const SessionSkips, h: []const u8, p: []const u8, m: []const u8) bool {
            if (self.harnesses.contains(h)) return true;
            var pb: [160]u8 = undefined;
            const pz = std.fmt.bufPrint(&pb, "{s}|{s}", .{ h, p }) catch return false;
            if (self.providers.contains(pz)) return true;
            var mb: [224]u8 = undefined;
            const mz = std.fmt.bufPrint(&mb, "{s}|{s}|{s}", .{ h, p, m }) catch return false;
            return self.models.contains(mz);
        }
    };

    fn runOneComboIdentity(a: std.mem.Allocator, io: std.Io, init: std.process.Init, damped: *std.StringHashMap(void), agent_id: []const u8) !bool {
        const parts = try splitAgentId(a, agent_id);
        const h = parts[0];
        const p = parts[1];
        const m_d = parts[2];
        const d = (try resolveRecipe(a, h, p, m_d)) orelse {
            daemonWriteErr(io, "daemon: from-identity: combo not in the rule tables — cannot declare a fixture\n");
            try recordKnownButFailed(io, a, agent_id, "combo not in the rule tables — cannot declare a fixture", init.environ_map);
            damped.put(agent_id, {}) catch {};
            return false;
        };
        // Declared, not observed — but the declaration carries its own evidence (ruling, 2026-09-21): the declared raw ships the rule-derived source arrays (harness/provider/model/scandal urls) plus detectable/detected, so an identity fixture is self-verifying without an instance. The instance-only fields (lineage, env, evidence claims) stay absent — nothing was observed; the capture channel is the only place they appear.
        const cooked = try buildCooked(a, &d);
        const raw = try core.buildDeclaredRaw(a, &d);

        var self_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const self_path = selfPath(io, &self_path_buf);
        const co = if (self_path) |sp| try spawnTrailerLine(a, io, sp, "co-author", h, p, m_d) else null;
        const ab = if (self_path) |sp| try spawnTrailerLine(a, io, sp, "assisted-by", h, p, m_d) else null;

        var outputs: std.json.Value = .{ .object = .empty };
        try outputs.object.put(a, "identify", cooked);
        try outputs.object.put(a, "trailer co-author", optStringValue(a, co));
        try outputs.object.put(a, "trailer assisted-by", optStringValue(a, ab));
        // the new channel keyset: `found` (renamed from `raw` — legacy files keep `raw` until their next sweep; the validator accepts both) + the explain/stderr channels (pure derivations of the recipe Detection — zero tokens).
        try outputs.object.put(a, "found", raw);
        const reasons = try core.reasonsFor(a, &d);
        try outputs.object.put(a, "explain", try core.buildExplain(a, &d, reasons));
        if (try core.stderrLinesFor(a, &d, .identify)) |lines| try outputs.object.put(a, "identify.stderr", stringListValue(a, lines));
        if (try core.stderrLinesFor(a, &d, .explain)) |lines| try outputs.object.put(a, "explain.stderr", stringListValue(a, lines));
        if (core.checkReciprocalVerdict(&d)) |verdict| try outputs.object.put(a, "check-reciprocal", .{ .string = verdict });
        if (try core.stderrLinesFor(a, &d, .check_reciprocal)) |lines| try outputs.object.put(a, "check-reciprocal.stderr", stringListValue(a, lines));
        var meta: std.json.Value = .{ .object = .empty };
        try meta.object.put(a, "updated_at", .{ .integer = unixNow(io) });
        var root: std.json.Value = .{ .object = .empty };
        try root.object.put(a, "outputs", outputs);
        try root.object.put(a, "meta", meta);
        try writeChannelFile(a, io, IDENTITY_DIR, agent_id, root);

        if (!(try postCheckDeclaredFixture(a, io, h, p, m_d))) {
            daemonWriteErr(io, "daemon: from-identity: post-check failed — recording failure\n");
            try recordKnownButFailed(io, a, agent_id, "post-check mismatch", init.environ_map);
            damped.put(agent_id, {}) catch {};
            return false;
        }

        try clearKnownButFailed(io, a, agent_id);
        return true;
    }

    /// `from-capture` worker: launch the real harness headlessly so it runs `fixtures capture` inside a live model session.
    /// The launch argv is the invocation of record — the store's `invocations` table entry first (the latest), else the file's recorded `meta.prompt_invocation` — read verbatim (no argv[0] substitution — the argv names the concrete per-platform binary);
    /// availability is probed via the same source's `version_invocation` (exit 0 ⇒ installed).
    /// Uses the REAL environment (real API keys/config are required); cwd stays the daemon's (the repo root) so the session writes `fixtures/from-capture/<id>.json` into the repo.
    /// A watchdog subprocess (`fixtures __timeout`) enforces `--capture-timeout-seconds` so a hung harness fails out instead of blocking the poll loop forever.
    /// Success = child exit 0 AND the post-check passing; failures land in known_but_failed (truncated + redacted) and damp this daemon session — retry via `fixtures queue --refresh`.
    /// A successful capture clears the combo's known_but_failed entry.
    /// Token-consuming — user-confirmed only.
    /// Launch-time-only reasoning reduction for capture workers. These flags are not written to the invocation of
    /// record, so fixtures and --stale-by-invocation are unaffected. Only harnesses with a documented, safe flag are
    /// included; opencode/kimi-code have no generic disable flag and are left alone.
    fn minimalThinkingArgs(fixture_id: []const u8) []const []const u8 {
        // cline and freehand are omitted: their reasoning flags are rejected by mandatory-reasoning
        // endpoints and model-specific effort sets respectively.
        if (std.mem.startsWith(u8, fixture_id, "pi-")) return &.{ "--thinking", "off" };
        if (std.mem.startsWith(u8, fixture_id, "omp-")) return &.{ "--thinking", "off" };
        if (std.mem.startsWith(u8, fixture_id, "reasonix-")) return &.{ "--effort", "low" };
        if (std.mem.startsWith(u8, fixture_id, "vibe-")) return &.{ "--thinking", "off" };
        if (std.mem.startsWith(u8, fixture_id, "copilot-")) return &.{ "--reasoning-effort", "none" };
        if (std.mem.startsWith(u8, fixture_id, "hermes-")) return &.{ "--reasoning", "none" };
        if (std.mem.startsWith(u8, fixture_id, "claude-")) return &.{ "--effort", "low" };
        return &.{};
    }

    fn runOneComboCapture(a: std.mem.Allocator, io: std.Io, init: std.process.Init, damped: *std.StringHashMap(void), fixture_id: []const u8, timeout_seconds: u64) !CaptureOutcome {
        const attempt_started = unixNow(io);
        const parts = try splitFixtureId(a, fixture_id);
        const h = parts[0];
        const p = parts[1];
        const m_d = parts[2];
        const plat = parts[3];

        // the invocation of record — the store's `invocations` table first (the latest), else the file's recorded meta.
        var store_root = try indexLoad(io, a);
        const tinv = try invocationFromTable(a, &store_root, fixture_id);
        const cf = try loadChannelFile(io, a, CAPTURE_DIR, fixture_id);
        const launch: []const []const u8 = blk: {
            if (tinv) |ti| {
                if (ti.prompt) |tp| break :blk tp;
            }
            if (cf.prompt_invocation) |fp| break :blk fp;
            // backstop: no invocation anywhere — the combo cannot launch. (Expansion only picks invocation-known candidates; this fires on a race with an un-authored invocation.)
            daemonWriteErr(io, "daemon: from-capture: no invocation of record for ");
            daemonWriteErr(io, fixture_id);
            daemonWriteErr(io, " — backlog unknown_invocations\n");
            damped.put(fixture_id, {}) catch {};
            return .other;
        };
        // availability probe via the same source's version_invocation (absent ⇒ the probe fails closed → unavailable).
        const version_invocation: ?[]const []const u8 = blk: {
            if (tinv) |ti| {
                if (ti.version) |v| break :blk v;
            }
            break :blk cf.version_invocation;
        };
        const vl_probe = version_invocation orelse {
            daemonWriteErr(io, "daemon: from-capture: harness unavailable for ");
            daemonWriteErr(io, fixture_id);
            daemonWriteErr(io, " — no version_invocation\n");
            try recordKnownButFailed(io, a, fixture_id, "harness unavailable — no version_invocation", init.environ_map);
            damped.put(fixture_id, {}) catch {};
            return .harness_unavailable;
        };
        if (!launchExitZero(io, a, vl_probe)) {
            daemonWriteErr(io, "daemon: from-capture: harness unavailable for ");
            daemonWriteErr(io, fixture_id);
            daemonWriteErr(io, "\n");
            try recordKnownButFailed(io, a, fixture_id, "harness unavailable — version probe failed", init.environ_map);
            damped.put(fixture_id, {}) catch {};
            return .harness_unavailable;
        }

        // spawn the invocation verbatim — its argv[0] IS the concrete binary for this platform, so there is no name cycling (a failed spawn is an artifact failure, not a name miss).
        var argv_buf: [32][]const u8 = undefined;
        const thinking_args = minimalThinkingArgs(fixture_id);
        const argv_len = launch.len + thinking_args.len;
        if (launch.len == 0 or argv_len > argv_buf.len) {
            daemonWriteErr(io, "daemon: from-capture: malformed prompt_invocation for ");
            daemonWriteErr(io, fixture_id);
            daemonWriteErr(io, "\n");
            try recordKnownButFailed(io, a, fixture_id, "capture failed — malformed prompt_invocation", init.environ_map);
            damped.put(fixture_id, {}) catch {};
            return .other;
        }
        // the worker runs in a fresh, empty OS temp dir as its cwd: the harness's project-local stores (`.crush/`, `.kilo/`, omp's `threads.cwd` rows) isolate per capture and never see the repo, so the agent can't prowl agent-detect's own files or this live session.
        // The temp dir is the fixture's `<project>` (evidence paths rooted there redact to `<project>`, see redactPaths).
        // Left for the OS to clean; the daemon also removes it best-effort after the wait (a busy file keeps it until reboot or user cleanup, harmless).
        var rnd: [12]u8 = undefined;
        io.random(&rnd);
        var name_b64: [std.base64.url_safe.Encoder.calcSize(12)]u8 = undefined;
        _ = std.base64.url_safe.Encoder.encode(&name_b64, &rnd);
        const tmp_root = init.environ_map.get("TEMP") orelse
            init.environ_map.get("TMP") orelse
            init.environ_map.get("TMPDIR") orelse "/tmp";
        var wd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const workdir = std.fmt.bufPrint(&wd_buf, "{s}/agent-detect-{s}", .{ tmp_root, &name_b64 }) catch null;
        if (workdir == null) {
            daemonWriteErr(io, "daemon: from-capture: cannot build workdir path for ");
            daemonWriteErr(io, fixture_id);
            daemonWriteErr(io, "\n");
            try recordKnownButFailed(io, a, fixture_id, "capture failed — cannot build workdir path", init.environ_map);
            damped.put(fixture_id, {}) catch {};
            return .other;
        }
        std.Io.Dir.cwd().createDirPath(io, workdir.?) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                daemonWriteErr(io, "daemon: from-capture: cannot create workdir for ");
                daemonWriteErr(io, fixture_id);
                daemonWriteErr(io, ": ");
                daemonWriteErr(io, @errorName(err));
                daemonWriteErr(io, "\n");
                try recordKnownButFailed(io, a, fixture_id, "capture failed — cannot create workdir", init.environ_map);
                damped.put(fixture_id, {}) catch {};
                return .other;
            },
        };
        // best-effort removal on every return path from here on (the OS temp-dir cleanup is the backstop).
        defer std.Io.Dir.cwd().deleteTree(io, workdir.?) catch {};
        var self_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const self_path = selfPath(io, &self_path_buf);
        const launch_prompt = if (self_path) |sp|
            std.fmt.allocPrint(a, "run `{s} fixtures capture` in the current working directory and report the result", .{sp}) catch null
        else
            null;
        if (launch_prompt == null) {
            daemonWriteErr(io, "daemon: from-capture: cannot resolve own path for ");
            daemonWriteErr(io, fixture_id);
            daemonWriteErr(io, "\n");
            try recordKnownButFailed(io, a, fixture_id, "capture failed — cannot resolve own path", init.environ_map);
            damped.put(fixture_id, {}) catch {};
            return .other;
        }
        defer a.free(launch_prompt.?);
        // the worker's store target: the repo's fixtures dir, absolute (the worker's cwd is the throwaway workdir). Inherited down to the harness shell that runs the capture command.
        var child_env = init.environ_map.clone(a) catch {
            daemonWriteErr(io, "daemon: from-capture: cannot clone env for ");
            daemonWriteErr(io, fixture_id);
            daemonWriteErr(io, "\n");
            try recordKnownButFailed(io, a, fixture_id, "capture failed — cannot clone env", init.environ_map);
            damped.put(fixture_id, {}) catch {};
            return .other;
        };
        var key_text_owned: ?[]u8 = null;
        defer {
            child_env.deinit();
            if (key_text_owned) |kt| a.free(kt);
        }
        // A maintainer-provided key file is read only into the worker's child env (never the daemon's own env,
        // where OPENCODE_API_KEY would trip the in-agent marker guard). Values are never logged.
        if (init.environ_map.get("AGENT_DETECT_KEY_FILE")) |key_file| {
            const key_text = std.Io.Dir.cwd().readFileAlloc(io, key_file, a, @fromBackingInt(@intCast(1 << 20))) catch null;
            if (key_text) |text| {
                key_text_owned = key_text;
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |raw| {
                    const line = std.mem.trim(u8, raw, " \t\r");
                    if (line.len == 0 or line[0] == '#') continue;
                    const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
                    const key = std.mem.trim(u8, line[0..eq], " \t");
                    var value = std.mem.trim(u8, line[eq + 1 ..], " \t");
                    if (value.len >= 2 and ((value[0] == '"' and value[value.len - 1] == '"') or (value[0] == '\'' and value[value.len - 1] == '\''))) {
                        value = value[1 .. value.len - 1];
                    }
                    if (std.mem.eql(u8, key, "OPENROUTER_API_KEY") or std.mem.eql(u8, key, "OPENCODE_API_KEY")) {
                        child_env.put(key, value) catch {};
                    }
                }
            }
        }
        const repo_dir = std.process.currentPathAlloc(io, a) catch "";
        const abs_fixtures = std.fmt.allocPrint(a, "{s}/fixtures", .{repo_dir}) catch null;
        if (abs_fixtures) |af| {
            child_env.put("AGENT_DETECT_FIXTURES_DIR", af) catch {};
            a.free(af);
        }
        // Goose has no CLI reasoning flag; its env config is the supported per-run control.
        if (std.mem.startsWith(u8, fixture_id, "goose-")) {
            child_env.put("GOOSE_THINKING_EFFORT", "none") catch {};
        }
        // Minimal-thinking flags sit immediately after argv[0]; the recorded invocation of record stays verbatim.
        argv_buf[0] = launch[0];
        for (thinking_args, 0..) |arg, idx| argv_buf[idx + 1] = arg;
        for (launch[1..], 0..) |arg, idx| {
            const at = 1 + thinking_args.len + idx;
            argv_buf[at] = if (std.mem.eql(u8, arg, "<prompt>")) launch_prompt.? else arg;
        }
        // the exact spawn command (quoted argv) in the daemon log, the only place the interpolated prompt is visible.
        {
            var cmd: std.ArrayList(u8) = .empty;
            defer cmd.deinit(a);
            try cmd.appendSlice(a, "  command: ");
            for (argv_buf[0..argv_len], 0..) |arg, i| {
                if (i > 0) try cmd.append(a, ' ');
                try cmd.append(a, '"');
                try cmd.appendSlice(a, arg);
                try cmd.append(a, '"');
            }
            try cmd.append(a, '\n');
            daemonWrite(io, cmd.items);
        }
        // the worker's stderr goes to a per-capture worker log (the user can tail it mid-run; the daemon reads its tail into the failure record), while its stdout is piped back and teed live into the daemon log as it is produced.
        // A file-backed stderr also removes the hang class where a grandchild holds a second pipe open past the watchdog's kill of the direct child.
        const worker_log_rel = try std.fmt.allocPrint(a, "fixtures/tmp/{s}.worker.log", .{fixture_id});
        defer a.free(worker_log_rel);
        std.Io.Dir.cwd().createDirPath(io, "fixtures/tmp") catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                daemonWriteErr(io, "daemon: from-capture: cannot create fixtures/tmp: ");
                daemonWriteErr(io, @errorName(err));
                daemonWriteErr(io, "\n");
                try recordKnownButFailed(io, a, fixture_id, "capture failed — cannot create worker log dir", init.environ_map);
                damped.put(fixture_id, {}) catch {};
                return .other;
            },
        };
        const log_file = std.Io.Dir.cwd().createFile(io, worker_log_rel, .{ .read = true, .truncate = true }) catch |err| {
            daemonWriteErr(io, "daemon: from-capture: cannot open worker log: ");
            daemonWriteErr(io, @errorName(err));
            daemonWriteErr(io, "\n");
            try recordKnownButFailed(io, a, fixture_id, "capture failed — cannot open worker log", init.environ_map);
            damped.put(fixture_id, {}) catch {};
            return .other;
        };
        {
            var lbuf: [160]u8 = undefined;
            const m = std.fmt.bufPrint(lbuf[0..], "  worker log: {s}\n", .{worker_log_rel}) catch "";
            daemonWrite(io, m);
        }
        const child = std.process.spawn(io, .{
            .argv = argv_buf[0..argv_len],
            .cwd = .{ .path = workdir.? },
            .environ_map = &child_env,
            .stdout = .pipe,
            .stderr = .{ .file = log_file },
        }) catch |err| {
            daemonWriteErr(io, "daemon: from-capture: spawn failed");
            daemonWriteErr(io, ": ");
            daemonWriteErr(io, @errorName(err));
            daemonWriteErr(io, "\n");
            try recordKnownButFailed(io, a, fixture_id, "capture failed — spawn error", init.environ_map);
            damped.put(fixture_id, {}) catch {};
            log_file.close(io);
            return .other;
        };
        // the child inherited its own handle; the parent's copy is done.
        log_file.close(io);

        // timeout watchdog — `agent-detect-dev fixtures __timeout <sec> <pid>`.
        const argv0 = selfPath(io, &self_path_buf) orelse return .other;
        const pid_num: u32 = if (builtin.os.tag == .windows)
            GetProcessId(child.id orelse return .other)
        else
            @intCast(child.id orelse return .other);
        const pid_str = try std.fmt.allocPrint(a, "{d}", .{pid_num});
        {
            var wpbuf: [64]u8 = undefined;
            const m = std.fmt.bufPrint(wpbuf[0..], "  worker pid: {d}\n", .{pid_num}) catch "";
            daemonWrite(io, m);
        }
        var tbuf: [64]u8 = undefined;
        const sec_str = std.fmt.bufPrint(&tbuf, "{d}", .{timeout_seconds}) catch "";
        var wargv = [_][]const u8{ argv0, "fixtures", "__timeout", sec_str, pid_str };
        _ = std.process.spawn(io, .{ .argv = &wargv, .stdout = .ignore, .stderr = .ignore }) catch {};

        // stream the worker's stdout into the daemon log as it is produced (a tee), so a capture can be followed live; the buffer keeps the tail for the failure record below.
        var out_capture: std.ArrayList(u8) = .empty;
        defer out_capture.deinit(a);
        {
            var rbuf: [8192]u8 = undefined;
            var reader = child.stdout.?.reader(io, &rbuf);
            while (out_capture.items.len < (1 << 16)) {
                var chunk: [8192]u8 = undefined;
                const n = reader.interface.readSliceShort(&chunk) catch break;
                if (n == 0) break;
                const piece = chunk[0..@min(n, (1 << 16) - out_capture.items.len)];
                daemonWriteErr(io, "  worker: ");
                daemonWriteErr(io, piece);
                if (piece[piece.len - 1] != '\n') daemonWriteErr(io, "\n");
                try out_capture.appendSlice(a, piece);
            }
        }
        var child_mut = child;
        const term = child_mut.wait(io) catch |err| {
            daemonWriteErr(io, "daemon: from-capture: child wait failed: ");
            daemonWriteErr(io, @errorName(err));
            daemonWriteErr(io, "\n");
            try recordKnownButFailed(io, a, fixture_id, "capture failed — child wait error", init.environ_map);
            damped.put(fixture_id, {}) catch {};
            return .other;
        };
        switch (term) {
            .exited => |code| {
                if (code != 0) {
                    daemonWriteErr(io, "daemon: from-capture worker failed for ");
                    daemonWriteErr(io, fixture_id);
                    daemonWriteErr(io, " (exit code ");
                    daemonWriteErrCount(io, code);
                    daemonWriteErr(io, ")\n");
                    if (out_capture.items.len > 0) {
                        daemonWriteErr(io, "  worker stdout: ");
                        daemonWriteErr(io, out_capture.items);
                        if (out_capture.items[out_capture.items.len - 1] != '\n') daemonWriteErr(io, "\n");
                    }
                    const err_tail = readWorkerLogTail(a, io, worker_log_rel) catch "";
                    defer if (err_tail.len > 0) a.free(err_tail);
                    if (err_tail.len > 0) {
                        daemonWriteErr(io, "  worker stderr tail: ");
                        daemonWriteErr(io, err_tail);
                        if (err_tail[err_tail.len - 1] != '\n') daemonWriteErr(io, "\n");
                    }
                    // detection-partial (exit 8) lands here too — valid ids, failed attempt → damped this session, retried next.
                    var msg: std.ArrayList(u8) = .empty;
                    try msg.appendSlice(a, "capture failed");
                    var nbuf: [32]u8 = undefined;
                    try msg.appendSlice(a, std.fmt.bufPrint(&nbuf, " (exit {d})", .{code}) catch "");
                    if (out_capture.items.len > 0) {
                        try msg.appendSlice(a, ": stdout ");
                        const tail_start = if (out_capture.items.len > 200) out_capture.items.len - 200 else 0;
                        try msg.appendSlice(a, out_capture.items[tail_start..]);
                    }
                    if (err_tail.len > 0) {
                        try msg.appendSlice(a, "; stderr ");
                        try msg.appendSlice(a, err_tail);
                    }
                    try recordKnownButFailed(io, a, fixture_id, msg.items, init.environ_map);
                    damped.put(fixture_id, {}) catch {};
                    // the session-skip hierarchy reads the combined tails (stdout carries the harness's own error text; stderr the worker's)
                    var combined: std.ArrayList(u8) = .empty;
                    defer combined.deinit(a);
                    try combined.appendSlice(a, out_capture.items);
                    try combined.appendSlice(a, err_tail);
                    return classifyCaptureFailure(combined.items);
                }
                if (!(try postCheckComboFixture(a, io, h, p, m_d, plat, attempt_started))) {
                    // the worker already wrote its file; the combo mismatch is a failure of the queued dims, not the session.
                    try recordKnownButFailed(io, a, fixture_id, "post-check mismatch", init.environ_map);
                    damped.put(fixture_id, {}) catch {};
                    return .other;
                }
                try clearKnownButFailed(io, a, fixture_id);
                return .ok;
            },
            else => {
                daemonWriteErr(io, "daemon: from-capture child terminated abnormally for ");
                daemonWriteErr(io, fixture_id);
                daemonWriteErr(io, "\n");
                try recordKnownButFailed(io, a, fixture_id, "capture failed — child terminated abnormally", init.environ_map);
                damped.put(fixture_id, {}) catch {};
                return .other;
            },
        }
    }

    /// last ≤400 bytes of a worker log (NUL-stripped) for the failure record; "" when the file is absent or empty.
    fn readWorkerLogTail(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, a, std.Io.Limit.limited(1 << 20)) catch return "";
        defer a.free(data);
        const start = if (data.len > 400) data.len - 400 else 0;
        var s: std.ArrayList(u8) = .empty;
        defer s.deinit(a);
        for (data[start..]) |b| {
            if (b != 0) try s.append(a, b);
        }
        return s.toOwnedSlice(a);
    }

    /// the daemon's per-poll pick: refresh the backlog table, then scan the queue-entry array in mode-rank order (from-identity first, then array order), deleting fully-satisfied entries (no remaining candidates anywhere) and malformed entries (logged + dropped — the errors ledger is gone;
    /// `daemon.log` is the dev agent's record), stamp `started_at` on the first entry with remaining host work, re-expand it, and return ONE candidate.
    /// All under one store lock cycle so the refresh + stamp + expansion + save are atomic against other writers.
    fn daemonPick(io: std.Io, a: std.mem.Allocator, damped: *std.StringHashMap(void), skips: *const SessionSkips, blocked: []const []const u8) !?DaemonPick {
        const lock_file = try acquireIndexLock(io);
        defer lock_file.close(io);
        var root = try indexLoad(io, a);
        const backlog_before = try std.json.Stringify.valueAlloc(a, root.object.get("backlog") orelse std.json.Value{ .object = .empty }, .{});
        try refreshBacklogPure(io, a, &root);
        const backlog_after = try std.json.Stringify.valueAlloc(a, root.object.get("backlog") orelse std.json.Value{ .object = .empty }, .{});
        const free_grid = try FreeGrid.load(a);
        const grids = try FeasibilityGrids.load(a);
        const q = try getOrPutArray(a, &root, "queue");
        const host = core.platformId();
        var dirty = !std.mem.eql(u8, backlog_before, backlog_after);
        var pick: ?DaemonPick = null;
        for ([_][]const u8{ "from-identity", "from-capture" }) |want_mode| {
            var i: usize = 0;
            while (i < q.items.len) {
                var entry = queueEntryFromValue(q.items[i]) catch {
                    daemonWriteErr(io, "daemon: malformed queue entry — dropping (see daemon.log)\n");
                    _ = q.orderedRemove(i);
                    dirty = true;
                    continue;
                };
                validateQueueEntry(entry) catch {
                    daemonWriteErr(io, "daemon: invalid queue entry — dropping (see daemon.log)\n");
                    _ = q.orderedRemove(i);
                    dirty = true;
                    continue;
                };
                if (!std.mem.eql(u8, entry.mode, want_mode)) {
                    i += 1;
                    continue;
                }
                const exp = try expandEntry(io, a, &root, &free_grid, &grids, entry, host, damped, skips, blocked);
                if (exp.remaining_anywhere == 0) {
                    _ = q.orderedRemove(i);
                    dirty = true;
                    continue;
                }
                if (exp.host_candidates.len == 0) {
                    // another host's portion — keep the entry, move on.
                    i += 1;
                    continue;
                }
                if (entry.started_at == null) {
                    // first work: stamp started_at (ONCE — re-stamping every poll would defeat the done rule and loop on this entry's first candidate forever), then re-expand with the completion-timestamp done rule live.
                    entry.started_at = unixNow(io);
                    q.items[i] = try queueEntryValue(a, entry);
                    const exp2 = try expandEntry(io, a, &root, &free_grid, &grids, entry, host, damped, skips, blocked);
                    if (exp2.host_candidates.len > 0) {
                        pick = .{ .queue_index = i, .candidate = exp2.host_candidates[0], .entry = entry };
                    }
                } else {
                    // already started — exp already applied the done rule against the stored started_at.
                    pick = .{ .queue_index = i, .candidate = exp.host_candidates[0], .entry = entry };
                }
                dirty = true;
                break;
            }
            if (pick != null) break;
        }
        if (dirty) try indexSave(io, a, root);
        return pick;
    }

    /// `fixtures daemon` — long-running.
    /// **Owns all evaluation.**
    /// Every poll it refreshes the backlog table, scans the queue-entry array in mode-rank order (from-identity first, then array order), purges entries with no remaining candidates anywhere, expands the first entry with remaining host-platform work (stamping `started_at` on its first work), and processes ONE candidate.
    /// from-identity jobs resolve the declared channel (zero tokens);
    /// from-capture jobs probe availability via the invocation's `version_invocation` then launch the real harness session via its `prompt_invocation` (with a pre-capture review window, token-consuming, user-confirmed only).
    /// A candidate's completion timestamp (the mode's success `meta.updated_at`) ≥ the entry's `started_at` makes it done;
    /// a candidate this daemon session already failed is damped (one attempt per candidate per run) —
    /// and a failure we can reasonably expect to persist for the session skips at the coarsest level that covers it (ruling, 2026-09-20): an uninstalled harness skips every combo, an auth/token provider failure skips that provider under that harness only, and a likewise-persistent model failure skips that provider+harness combo only (the skips gate the capture universe alone — identity work never launches a harness binary — and they evaporate with the session);
    /// crash-resume derives from the fixture files, so a capture that died with the daemon left no channel write and simply re-runs.
    /// Failures also persist as `known_but_failed` message rows plus `daemon.log` for the dev agent to discern; pops never gate on failure state.
    /// **The daemon never writes fixture files outside pop processing and never inserts queue entries.**
    ///
    /// **Never in-session**: refuses to start if running inside an agent (see `assertNotInAgent`).
    /// An in-tree daemon would pollute the captured `raw.process_lineage`, and its env vars would contaminate the capture — so the daemon runs detached from the agent tree with the marker env vars unset (the agent launches it that way where the platform allows; the user opens it only where it doesn't).
    /// See DESIGN.md "user-only daemon" for the rationale and CONTRIBUTING.md "refresh a fixture" + "daemon launch: agent-started detached run" for the role split and the recipes.
    pub fn runFixturesDaemon(init: std.process.Init) !u8 {
        const a = init.arena.allocator();
        const io = init.io;

        // parse daemon flags: --write-log, --poll-seconds=N, --capture-review-seconds=N, --capture-timeout-seconds=N.
        var write_log = false;
        var poll_seconds: u64 = 5;
        var review_seconds: u64 = 15;
        var capture_timeout_seconds: u64 = 600;
        {
            var args_it = std.process.Args.Iterator.initAllocator(init.minimal.args, a) catch return EXIT_OUT_OF_MEMORY;
            defer args_it.deinit();
            _ = args_it.skip(); // argv0
            _ = args_it.skip(); // "fixtures"
            _ = args_it.skip(); // "daemon"
            while (args_it.next()) |arg| {
                if (std.mem.eql(u8, arg, "--write-log")) {
                    write_log = true;
                } else if (std.mem.startsWith(u8, arg, "--poll-seconds=")) {
                    poll_seconds = std.fmt.parseInt(u64, arg["--poll-seconds=".len..], 10) catch return EXIT_CONFLICTING_ARG;
                } else if (std.mem.startsWith(u8, arg, "--capture-review-seconds=")) {
                    review_seconds = std.fmt.parseInt(u64, arg["--capture-review-seconds=".len..], 10) catch return EXIT_CONFLICTING_ARG;
                } else if (std.mem.startsWith(u8, arg, "--capture-timeout-seconds=")) {
                    capture_timeout_seconds = std.fmt.parseInt(u64, arg["--capture-timeout-seconds=".len..], 10) catch return EXIT_CONFLICTING_ARG;
                }
            }
        }
        var daemon_log_file_owned: ?std.Io.File = null;
        if (write_log) {
            std.Io.Dir.cwd().createDirPath(io, "fixtures") catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => {
                    writeErr(io, MSG_IO);
                    return EXIT_IO;
                },
            };
            const log_file = std.Io.Dir.cwd().createFile(io, "fixtures/daemon.log", .{}) catch |err| {
                daemonWriteErr(io, "daemon: cannot open fixtures/daemon.log: ");
                daemonWriteErr(io, @errorName(err));
                daemonWriteErr(io, "\n");
                return EXIT_IO;
            };
            daemon_log_file = log_file;
            daemon_log_file_owned = log_file;
        }
        defer {
            if (daemon_log_file_owned) |log_file| log_file.close(io);
            daemon_log_file = null;
        }

        try assertNotInAgent(a, init);

        // session-scoped failure damping — one attempt per candidate per daemon run (in-memory; the fixture files + known_but_failed are the durable memory).
        var damped = std.StringHashMap(void).init(a);
        // manual-capture announcements — one stderr instruction per candidate per daemon run (the candidate stays in the queue until the live session captures it).
        var manual_announced = std.StringHashMap(void).init(a);
        // the session-skip hierarchy (ruling, 2026-09-20): a failure we can reasonably expect to persist for the session skips at the coarsest level that covers it —
        // an uninstalled harness skips every combo; an auth/token provider failure skips that provider under that harness only; a likewise-persistent model failure skips that provider+harness combo only.
        // It evaporates with the session (an install, a top-up, or a login is one restart away), and it gates the capture universe only — identity work never launches a harness binary.
        var skips = SessionSkips.init(a);

        // the blocklist resolves once per daemon session: the providers the invoking git user must never test paid combos on (index.json `blocklist` keyed by `git config --global github.username`).
        // An unset git identity blocks nothing — and the intro below makes that state loud (⚠), never silent.
        const daemon_username: ?[]const u8 = gitConfigUsername(a, io);
        const blocked: []const []const u8 = blk: {
            const username = daemon_username orelse break :blk &.{};
            const lock_file = acquireIndexLock(io) catch break :blk &.{};
            defer lock_file.close(io);
            const root = indexLoad(io, a) catch break :blk &.{};
            break :blk blocklistProvidersFor(a, &root, username) catch &.{};
        };

        daemonWrite(io, "agent-detect-dev fixtures daemon: running\n");
        {
            var buf: [128]u8 = undefined;
            const m = std.fmt.bufPrint(buf[0..], "  poll rate: {d}s (from-capture review: {d}s, timeout: {d}s)\n", .{ poll_seconds, review_seconds, capture_timeout_seconds }) catch "  poll rate: 5s\n";
            daemonWrite(io, m);
        }
        daemonWrite(io, "  index file: fixtures/index.json\n");
        daemonWrite(io, "  control file: fixtures/daemon.ctl (write pause/resume/stop)\n");
        if (write_log) daemonWrite(io, "  log file: fixtures/daemon.log\n");
        {
            // the git identity is the blocklist key — print it up front so a host that forgot `git config --global github.username` is visible at a glance (the ⚠ marks the unset case: the blocklist gates nothing there).
            if (daemon_username) |u| {
                var gbuf: [160]u8 = undefined;
                const m = std.fmt.bufPrint(gbuf[0..], "  git identity: {s} (the blocklist key)\n", .{u}) catch "  git identity: (unreadable — too long)\n";
                daemonWrite(io, m);
            } else {
                daemonWrite(io, "  git identity: ⚠ unset — `git config --global github.username` is not set, so the blocklist gates nothing on this host\n");
            }
            if (blocked.len > 0) {
                var fbs = std.ArrayList(u8).empty;
                defer fbs.deinit(a);
                fbs.appendSlice(a, "  blocklisted providers (paid combos only): ") catch {};
                for (blocked, 0..) |p, i| {
                    if (i > 0) fbs.appendSlice(a, ", ") catch {};
                    fbs.appendSlice(a, p) catch {};
                }
                fbs.appendSlice(a, "\n") catch {};
                daemonWrite(io, fbs.items);
            }
        }
        {
            // the pid is how this instance is referenced (kill it, tell two interleaved log streams apart) — print it up front.
            var pbuf: [32]u8 = undefined;
            const m = std.fmt.bufPrint(pbuf[0..], "  process id: {d}\n", .{core.selfPid()}) catch "  process id: ?\n";
            daemonWrite(io, m);
        }
        daemonWrite(io, "  press Ctrl+C to stop\n");

        // decision #12 — one cross-platform control mechanism: the daemon checks `fixtures/daemon.ctl` every ~1s heartbeat and acts on pause/resume/stop, clearing the file after acting.
        var paused = false;
        var stop_requested = false;
        var restart_requested = false;
        var phase: enum { idle, pre_capture, post_review } = .idle;
        var pending_capture: ?DaemonPick = null;
        var phase_until: std.Io.Clock.Timestamp = .{ .raw = .zero, .clock = .boot };
        var next_poll: std.Io.Clock.Timestamp = .{ .raw = .zero, .clock = .boot };
        // the near-instant from-identity pacing (2026-09-20): identity work is zero-token, so it paces at 0.25s instead of the poll interval — `tick_ns` carries the matching tick so the sleep never overshoots the pace.
        const identity_pace_ns: u64 = @as(u64, 250) * std.time.ns_per_ms;
        var tick_ns: u64 = std.time.ns_per_s;
        // Noise cleanup runs once on each transition into an empty queue, not on every idle heartbeat.
        var queue_was_empty = false;
        // the per-iteration arena: every poll's pick + worker allocations come from here and reset once the iteration is done — the daemon used to draw everything from the process-lifetime arena, and a long drain (each pick re-expands the whole channel universe, thousands of parsed files) OOM'd at 6.7G within minutes once the identity fast path raised the poll rate (observed 2026-09-21).
        // Cross-iteration state lives on the outer arena instead: the damped/skips sets dupe their keys, and the pending-capture pick is kept alive by gating the reset (it only fires when the loop is idle with no pending job).
        var iter_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const ia = iter_arena.allocator();

        while (true) {
            if (phase == .idle and pending_capture == null and !paused) {
                _ = iter_arena.reset(.retain_capacity);
            }
            const now = std.Io.Clock.Timestamp.now(io, .boot);
            const boot_now_ns = now.raw.nanoseconds;

            // --- control check (every tick) ---
            const ctl = readControlAction(ia, io);
            if (ctl) |c| {
                if (std.mem.eql(u8, c, "pause") and !paused) {
                    paused = true;
                    daemonWrite(io, "daemon: pause requested — pausing\n");
                } else if (std.mem.eql(u8, c, "resume") and paused) {
                    paused = false;
                    daemonWrite(io, "daemon: resume requested — resuming\n");
                } else if (std.mem.eql(u8, c, "stop")) {
                    stop_requested = true;
                    daemonWrite(io, "daemon: stop requested — finishing in-flight work then exiting\n");
                } else if (std.mem.eql(u8, c, "restart")) {
                    // drains exactly like stop, then reboots instead of exiting — the pick-up-the-new-build path (write restart after `./scripts/zig build dev` replaced the executable).
                    stop_requested = true;
                    restart_requested = true;
                    daemonWrite(io, "daemon: restart requested — finishing in-flight work, then rebooting onto the current build\n");
                }
            }

            if (stop_requested and phase == .idle and pending_capture == null) {
                return daemonFinish(a, io, init, restart_requested);
            }
            // a stop during the pre-capture window cancels the pending capture (it has consumed no tokens yet).
            if (stop_requested and phase == .pre_capture and pending_capture != null) {
                daemonWrite(io, "daemon: stop during pre-capture review — canceled the pending capture\n");
                pending_capture = null;
                phase = .idle;
                return daemonFinish(a, io, init, restart_requested);
            }

            if (paused) {
                daemonWrite(io, "daemon: paused\n");
                try std.Io.sleep(io, .{ .nanoseconds = std.time.ns_per_s }, .boot);
                continue;
            }

            switch (phase) {
                .pre_capture => {
                    daemonWrite(io, "daemon: pre-capture review — capture starts in ");
                    const remaining = @max(@divTrunc(phase_until.raw.nanoseconds - boot_now_ns, std.time.ns_per_s) + 1, 1);
                    daemonWriteCount(io, remaining);
                    daemonWrite(io, "s (write stop to fixtures/daemon.ctl to cancel)\n");
                    if (boot_now_ns >= phase_until.raw.nanoseconds) {
                        const job = pending_capture orelse {
                            phase = .idle;
                            continue;
                        };
                        pending_capture = null;
                        daemonWrite(io, "daemon: starting capture for ");
                        daemonWrite(io, job.candidate.fixture_id);
                        daemonWrite(io, "\n");
                        // the damped set lives on the outer arena; dupe the iteration-arena fixture id
                        // before the worker stores it as a key (the next idle tick resets the iteration arena).
                        const fid_outer = try a.dupe(u8, job.candidate.fixture_id);
                        const outcome = runOneComboCapture(a, io, init, &damped, fid_outer, capture_timeout_seconds) catch |err| blk: {
                            daemonWriteErr(io, "daemon: capture worker error: ");
                            daemonWriteErr(io, @errorName(err));
                            daemonWriteErr(io, "\n");
                            break :blk CaptureOutcome.other;
                        };
                        phase = .post_review;
                        phase_until = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .{ .nanoseconds = @as(i96, review_seconds) * std.time.ns_per_s }, .clock = .boot });
                        if (outcome == .ok) {
                            daemonWrite(io, "daemon: captured ");
                            daemonWrite(io, job.candidate.fixture_id);
                            daemonWrite(io, "\n");
                        } else {
                            daemonWriteErr(io, "daemon: from-capture failed for ");
                            daemonWriteErr(io, job.candidate.fixture_id);
                            daemonWriteErr(io, " — attempt damped this session; see known_but_failed / daemon.log; retry via `fixtures queue --refresh`\n");
                            // the session-skip hierarchy: a persistent-looking failure skips the coarsest level that covers it, so the session stops burning review windows on combos it cannot land.
                            switch (outcome) {
                                .harness_unavailable => {
                                    skips.skipHarness(a, job.candidate.harness) catch {};
                                    daemonWriteErr(io, "daemon: harness ");
                                    daemonWriteErr(io, job.candidate.harness);
                                    daemonWriteErr(io, " is unavailable (not installed) — skipping its combos for the rest of the session\n");
                                },
                                .provider_auth => {
                                    skips.skipProvider(a, job.candidate.harness, job.candidate.provider) catch {};
                                    daemonWriteErr(io, "daemon: provider ");
                                    daemonWriteErr(io, job.candidate.provider);
                                    daemonWriteErr(io, " under harness ");
                                    daemonWriteErr(io, job.candidate.harness);
                                    daemonWriteErr(io, " failed on auth/tokens — skipping that pair for the rest of the session (other harnesses still try it)\n");
                                },
                                .model_unavailable => {
                                    skips.skipModel(a, job.candidate.harness, job.candidate.provider, job.candidate.model) catch {};
                                    daemonWriteErr(io, "daemon: model ");
                                    daemonWriteErr(io, job.candidate.model);
                                    daemonWriteErr(io, " under ");
                                    daemonWriteErr(io, job.candidate.provider);
                                    daemonWriteErr(io, "/");
                                    daemonWriteErr(io, job.candidate.harness);
                                    daemonWriteErr(io, " is unavailable — skipping that combo for the rest of the session\n");
                                },
                                .ok, .other => {},
                            }
                        }
                        daemonWrite(io, "daemon: capture finished — human review window ");
                        daemonWriteCount(io, review_seconds);
                        daemonWrite(io, "s\n");
                    }
                },
                .post_review => {
                    daemonWrite(io, "daemon: post-capture review\n");
                    if (boot_now_ns >= phase_until.raw.nanoseconds) {
                        phase = .idle;
                        daemonWrite(io, "daemon: review window complete\n");
                    }
                },
                .idle => {
                    if (boot_now_ns < next_poll.raw.nanoseconds) {
                        daemonWrite(io, "daemon: idle\n");
                    } else {
                        // one candidate per poll (decision #10): the from-capture and empty-queue paths schedule the next poll `poll_seconds` out on EVERY path below; a worked from-identity candidate schedules the near-instant pacing instead — identity work is zero-token and needs no cool-down.
                        next_poll = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .{ .nanoseconds = @as(i96, poll_seconds) * std.time.ns_per_s }, .clock = .boot });
                        tick_ns = std.time.ns_per_s;
                        const pick = daemonPick(io, ia, &damped, &skips, blocked) catch |err| blk: {
                            daemonWriteErr(io, "daemon: pick error: ");
                            daemonWriteErr(io, @errorName(err));
                            daemonWriteErr(io, "\n");
                            break :blk null;
                        };
                        if (pick) |p| {
                            queue_was_empty = false;
                            const desc = try describeQueueEntry(ia, p.entry);
                            var msg_buf: [320]u8 = undefined;
                            const m = std.fmt.bufPrint(msg_buf[0..], "daemon: processing {s} [{s}]\n", .{ desc, p.entry.mode }) catch "daemon: processing\n";
                            daemonWrite(io, m);

                            if (std.mem.eql(u8, p.entry.mode, "from-capture")) {
                                // manual-capture harnesses have no headless launcher: emit the command to stderr so the invoking harness can run it itself when it is that agent, and leave the queue entry in place (the capture lands later; its updated_at completes the entry).
                                if (rules.harnessRuleForFixtureId(ia, p.candidate.fixture_id)) |rule| {
                                    if (rule.capture == .manual) {
                                        if (!manual_announced.contains(p.candidate.fixture_id)) {
                                            daemonWriteErr(io, "daemon: manual capture required for ");
                                            daemonWriteErr(io, p.candidate.fixture_id);
                                            daemonWriteErr(io, " — if this session is that agent, run: agent-detect-dev fixtures capture --manual\n");
                                            manual_announced.put(try a.dupe(u8, p.candidate.fixture_id), {}) catch {};
                                        }
                                        next_poll = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .{ .nanoseconds = @as(i96, poll_seconds) * std.time.ns_per_s }, .clock = .boot });
                                        continue;
                                    }
                                }
                                if (pending_capture != null) {
                                    daemonWrite(io, "daemon: already have a pending from-capture job — skipping\n");
                                    continue;
                                }
                                pending_capture = p;
                                phase = .pre_capture;
                                phase_until = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .{ .nanoseconds = @as(i96, review_seconds) * std.time.ns_per_s }, .clock = .boot });
                                daemonWrite(io, "daemon: from-capture job — announcing ");
                                daemonWriteCount(io, review_seconds);
                                daemonWrite(io, "s before capture (write stop to fixtures/daemon.ctl to cancel)\n");
                                continue;
                            }

                            // the near-instant identity pacing: the next identity pick comes 0.25s out, and the tick shortens to match (the control file is checked MORE often, never less).
                            next_poll = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .{ .nanoseconds = identity_pace_ns }, .clock = .boot });
                            tick_ns = identity_pace_ns;
                            const fid_outer = try a.dupe(u8, p.candidate.fixture_id);
                            const ok = runOneComboIdentity(ia, io, init, &damped, fid_outer) catch |err| blk: {
                                daemonWriteErr(io, "daemon: identity worker error: ");
                                daemonWriteErr(io, @errorName(err));
                                daemonWriteErr(io, "\n");
                                break :blk false;
                            };
                            if (ok) {
                                var buf2: [256]u8 = undefined;
                                const msg = std.fmt.bufPrint(buf2[0..], "daemon: declared {s}\n", .{p.candidate.fixture_id}) catch "daemon: declared\n";
                                daemonWrite(io, msg);
                            } else {
                                daemonWriteErr(io, "daemon: from-identity failed for ");
                                daemonWriteErr(io, p.candidate.fixture_id);
                                daemonWriteErr(io, " — attempt damped this session; see known_but_failed / daemon.log\n");
                            }
                        } else {
                            next_poll = std.Io.Clock.Timestamp.fromNow(io, .{ .raw = .{ .nanoseconds = @as(i96, poll_seconds) * std.time.ns_per_s }, .clock = .boot });
                            if (!queue_was_empty) {
                                switch (runNoiseCleanup(io)) {
                                    .ok => daemonWrite(io, "daemon: ai-export noise delete: ok\n"),
                                    .skipped => daemonWrite(io, "daemon: ai-export noise delete: ai-export not in PATH\n"),
                                    .failed => daemonWriteErr(io, "daemon: ai-export noise delete failed\n"),
                                }
                            }
                            queue_was_empty = true;
                            daemonWrite(io, "daemon: idle, queue empty\n");
                        }
                    }
                },
            }
            // the tick — also the control-check cadence: ~1s normally, 0.25s while the identity fast path drains.
            try std.Io.sleep(io, .{ .nanoseconds = tick_ns }, .boot);
        }
    }

    /// `fixtures __timeout <seconds> <pid>` — internal watchdog used by the from-capture worker: sleeps N seconds (1s increments), then sends SIGTERM to the capture child so a hung harness fails out at `--capture-timeout-seconds` instead of blocking the poll loop.
    /// Fire-and-forget from the daemon's perspective.
    pub fn runTimeoutWorker(init: std.process.Init) !u8 {
        const a = init.arena.allocator();
        const io = init.io;
        var args_it = std.process.Args.Iterator.initAllocator(init.minimal.args, a) catch return EXIT_OUT_OF_MEMORY;
        defer args_it.deinit();
        _ = args_it.skip(); // argv0
        _ = args_it.skip(); // "fixtures"
        _ = args_it.skip(); // "__timeout"
        const sec_arg = args_it.next() orelse return EXIT_MISSING_ARG;
        const pid_arg = args_it.next() orelse return EXIT_MISSING_ARG;
        const seconds = std.fmt.parseInt(u64, sec_arg, 10) catch return EXIT_CONFLICTING_ARG;
        const pid = std.fmt.parseInt(u32, pid_arg, 10) catch return EXIT_CONFLICTING_ARG;
        var remaining = seconds;
        while (remaining > 0) : (remaining -= 1) {
            std.Io.sleep(io, .{ .nanoseconds = std.time.ns_per_s }, .boot) catch return EXIT_OK;
        }
        killPid(io, pid);
        return EXIT_OK;
    }

    /// terminate a pid (the capture child).
    /// SIGTERM on POSIX;
    /// a process-tree kill via `taskkill /F /T` on Windows —
    /// a plain TerminateProcess leaves the child's descendants (a cmd shim's node/kilo tree) alive, and an orphan grandchild holding the worker's stdout pipe blocks the daemon's read loop past the timeout, so the kill must reach the whole tree.
    fn killPid(io: std.Io, pid: u32) void {
        if (builtin.os.tag == .windows) {
            const pid_str = std.fmt.allocPrint(
                std.heap.page_allocator,
                "{d}",
                .{pid},
            ) catch return;
            defer std.heap.page_allocator.free(pid_str);
            const tk_argv = [_][]const u8{ "taskkill.exe", "/F", "/T", "/PID", pid_str };
            _ = std.process.spawn(io, .{ .argv = &tk_argv, .stdout = .ignore, .stderr = .ignore }) catch {};
            return;
        }
        std.posix.kill(@intCast(pid), .TERM) catch {};
    }

    /// the current executable's path in a fixed buffer, or null on failure (`std.process.executablePath` returns the length).
    fn selfPath(io: std.Io, buf: *[std.fs.max_path_bytes]u8) ?[]const u8 {
        var len = std.process.executablePath(io, buf) catch return null;
        if (len == 0) return null;
        // a replaced-on-disk binary reads "/proc/self/exe" with the kernel's " (deleted)" suffix — the restart flow's whole point is execing after `./scripts/zig build dev` renamed over the running file, so strip it
        const deleted = " (deleted)";
        if (len >= deleted.len and std.mem.eql(u8, buf[len - deleted.len .. len], deleted)) {
            len -= deleted.len;
        }
        return buf[0..len];
    }

    /// emit a decimal count on stdout (one allocation-free write).
    fn writeCount(io: std.Io, n: anytype) void {
        var buf: [32]u8 = undefined;
        writeOut(io, std.fmt.bufPrint(&buf, "{d}", .{n}) catch return);
    }

    /// emit a decimal count on stderr (one allocation-free write).
    fn writeErrCount(io: std.Io, n: anytype) void {
        var buf: [32]u8 = undefined;
        writeErr(io, std.fmt.bufPrint(&buf, "{d}", .{n}) catch return);
    }

    /// emit a decimal count through the daemon stdout log.
    fn daemonWriteCount(io: std.Io, n: anytype) void {
        var buf: [32]u8 = undefined;
        daemonWrite(io, std.fmt.bufPrint(&buf, "{d}", .{n}) catch return);
    }

    /// emit a decimal count through the daemon stderr log.
    fn daemonWriteErrCount(io: std.Io, n: anytype) void {
        var buf: [32]u8 = undefined;
        daemonWriteErr(io, std.fmt.bufPrint(&buf, "{d}", .{n}) catch return);
    }

    /// read `fixtures/daemon.ctl`, clear it, and return the action word (`pause` / `resume` / `stop` / `restart`) or null when absent/empty. The daemon clears the file after acting (decision #12).
    fn readControlAction(a: std.mem.Allocator, io: std.Io) ?[]const u8 {
        const data = std.Io.Dir.cwd().readFileAlloc(io, "fixtures/daemon.ctl", a, @fromBackingInt(@intCast(4096))) catch return null;
        // no `a.free(data)` — the returned word aliases `data` (Zig 0.16 arena free-list would reclaim it into the daemon's next allocations, clobbering the action word mid-use).
        std.Io.Dir.cwd().deleteFile(io, "fixtures/daemon.ctl") catch {};
        const t = std.mem.trim(u8, data, " \t\r\n");
        if (t.len == 0) return null;
        if (std.mem.eql(u8, t, "pause") or std.mem.eql(u8, t, "resume") or std.mem.eql(u8, t, "stop") or std.mem.eql(u8, t, "restart")) return t;
        return null;
    }

    /// reboot the daemon onto the current build — the `restart` control action. The typical use: `./scripts/zig build dev` replaced the executable while the daemon runs, and the daemon must pick the new build up.
    /// POSIX execs itself with the original argv (same pid, same fds, same terminal — the foreground relationship and Ctrl+C survive the reboot);
    /// Windows has no exec, so it spawns a copy with inherited stdio and exits (the copy is independent — stop it via `fixtures/daemon.ctl` or its printed pid).
    /// Returns only on failure.
    fn daemonRestartSelf(a: std.mem.Allocator, io: std.Io, init: std.process.Init) !void {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const self_path = selfPath(io, &path_buf) orelse return error.SelfPathUnavailable;

        // the relaunched daemon keeps its flags: argv0 comes from executablePath (more reliable than argv[0]); the rest verbatim from the launch.
        var argv_list = std.ArrayList(?[*:0]const u8).empty;
        defer argv_list.deinit(a);
        try argv_list.append(a, try a.dupeSentinel(u8, self_path, 0));
        var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
        defer it.deinit();
        _ = it.skip(); // argv0 — replaced above
        while (it.next()) |arg| try argv_list.append(a, try a.dupeSentinel(u8, arg, 0));

        if (builtin.os.tag == .windows) {
            const argv_slices = try a.alloc([]const u8, argv_list.items.len);
            for (argv_list.items, 0..) |arg, i| argv_slices[i] = std.mem.span(arg.?);
            _ = std.process.spawn(io, .{
                .argv = argv_slices,
                .stdin = .inherit,
                .stdout = .inherit,
                .stderr = .inherit,
            }) catch return error.RestartSpawnFailed;
            // no wait — exiting hands the terminal streams to the copy (waiting would chain one wrapper process per restart).
            std.process.exit(0);
        }

        const argv = try a.allocSentinel(?[*:0]const u8, argv_list.items.len, null);
        @memcpy(argv[0..argv_list.items.len], argv_list.items);

        // the raw environ pointer is not exposed by the new std — reconstruct envp from the parsed environ map.
        var envp_list = std.ArrayList(?[*:0]const u8).empty;
        defer envp_list.deinit(a);
        var eit = init.environ_map.iterator();
        while (eit.next()) |kv| {
            const pair = try std.fmt.allocPrint(a, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* });
            defer a.free(pair);
            try envp_list.append(a, try a.dupeSentinel(u8, pair, 0));
        }
        const envp = try a.allocSentinel(?[*:0]const u8, envp_list.items.len, null);
        @memcpy(envp[0..envp_list.items.len], envp_list.items);

        if (builtin.link_libc) {
            // darwin always links the system libc — execve through it; it returns -1 only on failure.
            _ = std.c.execve(argv.ptr[0].?, argv.ptr, envp.ptr);
        } else {
            // linux freestanding — the raw syscall wrapper; it never returns on success and carries an errno-encoded usize when it does.
            _ = std.os.linux.execve(argv.ptr[0].?, argv.ptr, envp.ptr);
        }
        return error.RestartExecFailed;
    }

    /// the graceful finish: print the stop line, or — when `restart` was requested — reboot onto the current build first (a successful reboot never returns). Returns the daemon's exit code.
    fn daemonFinish(a: std.mem.Allocator, io: std.Io, init: std.process.Init, restart_requested: bool) u8 {
        if (restart_requested) {
            daemonWrite(io, "daemon: rebooting onto the current build\n");
            daemonRestartSelf(a, io, init) catch |err| {
                daemonWriteErr(io, "daemon: restart failed (");
                daemonWriteErr(io, @errorName(err));
                daemonWriteErr(io, ") — stopping instead; relaunch by hand\n");
                daemonWrite(io, "daemon: stopped\n");
                return EXIT_OK;
            };
        }
        daemonWrite(io, "daemon: stopped\n");
        return EXIT_OK;
    }

    /// true iff the timestamp (unix secs) is older than `threshold_minutes`.
    fn isStale(io: std.Io, ts: i64, threshold_minutes: i64) bool {
        const now = std.Io.Clock.Timestamp.now(io, .real).raw.toSeconds();
        return now - ts > threshold_minutes * 60;
    }

    /// refuse to start the daemon if the current process is inside an agent. Two checks, both fail-closed:
    /// - env markers: refuse if any of the fixtures agent-marker env vars is set
    /// - process ancestry: refuse if any ancestor's basename matches a fixtures agent proc name
    fn assertNotInAgent(a: std.mem.Allocator, init: std.process.Init) !void {
        const io = init.io;
        // env markers — every marker declared by the harness rules (the launcher model-selector markers included) refuses the daemon.
        var it = init.environ_map.iterator();
        while (it.next()) |kv| {
            for (rulesForHarnesses) |r| {
                for (r.env_markers) |m| {
                    if (std.mem.eql(u8, kv.key_ptr.*, m)) {
                        daemonWriteErr(io, "fixtures daemon: refusing to start — env marker ");
                        daemonWriteErr(io, m);
                        daemonWriteErr(io, " is set. This command must be run by a user, not inside an agent.\n");
                        return error.RunningInAgent;
                    }
                }
            }
        }

        // process ancestry — the rules' `binary_names` plus the pending harnesses without a rule yet.
        const anc = ancestorInfo(a, io);
        for (anc.names) |n| {
            for (rulesForHarnesses) |r| {
                for (r.binary_names) |p| {
                    if (std.mem.eql(u8, n, p)) {
                        daemonWriteErr(io, "fixtures daemon: refusing to start — ancestor process ");
                        daemonWriteErr(io, n);
                        daemonWriteErr(io, " is a fixtures agent. This command must be run by a user, not inside an agent.\n");
                        return error.RunningInAgent;
                    }
                }
            }
            for (pending_binary_names) |p| {
                if (std.mem.eql(u8, n, p)) {
                    daemonWriteErr(io, "fixtures daemon: refusing to start — ancestor process ");
                    daemonWriteErr(io, n);
                    daemonWriteErr(io, " is a fixtures agent. This command must be run by a user, not inside an agent.\n");
                    return error.RunningInAgent;
                }
            }
        }
    }
} else struct {}; // end pub const dev
