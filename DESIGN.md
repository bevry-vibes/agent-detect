# design

## problem

AI agents working on Bevry projects must identify their **harness**, **provider**, and **model** before working, and must credit commits with an accurate `Co-authored-by` trailer (see [policy.md](https://github.com/bevry-vibes/skills/blob/main/policy.md) and [commits.md](https://github.com/bevry-vibes/skills/blob/main/commits.md)).
Hard-coded answers rot; manual per-harness techniques go unread.
This repo provides a single small native binary, `agent-detect`, that infers the identity from live evidence at runtime — and, in recipe mode, from the curated rule tables alone.

## why these design choices

### least-invasive-first detection ladder

We'd rather detect from a single env var than spawn a subprocess to read a harness's config file.
The detection ladder therefore reads in this order: env markers → ancestor process names → per-harness config files → the running session → the last model in the session log.
The implementation lives in `pub fn detect` in `src/lib/core.zig`, with each step documented inline in its per-harness detector's doc comment (`detectZcode`, `detectHermes`, `detectAutoClaw`, …).

**Known rough edge: IDE extension surfaces need more testing.**
Unlike a desktop app's children, an IDE extension host, the agent it spawns, and the editor's integrated terminal do not share one environment.
Extension-hosted chats (Cline, Copilot, …) can run with no marker in the terminal at all, while an editor window — or a tmux server — first launched from inside an agent session inherits that session's markers into every terminal it opens; a bare-shell detection there is then attributed to the outer harness whose marker leaked in.
The Claude Code VS Code extension is the reference case: it deletes `CLAUDECODE` from the CLI it spawns and sets `CLAUDE_CODE_ENTRYPOINT=claude-vscode`, so the panel's own CLI is clean, but a VS Code window started from a Claude Code shell still carries the markers into its terminals.
Tested 2026-12-27 on macOS with Claude Code 2.1.358 and Copilot CLI 1.0.129:
the Claude Code panel resolves correctly (entrypoint `claude-vscode`); an integrated terminal in a normally started VS Code carries no Claude Code marker; a VS Code window started from a Claude Code shell carries the markers into its terminals, so a bare shell there is still reported as `claudecode`.
A Copilot CLI session in that window was also reported as `claudecode`, before the `copilot` rule knew the `COPILOT_CLI` marker. With the marker, a Copilot CLI session that inherits the Claude Code markers resolves to the `copilot` harness. Cline, Cursor, and Windsurf are not tested.
Until the rest is tested per extension (which markers reach the panel CLI, which reach the integrated terminal, and whether a session artifact can gate the match), treat inherited-marker detections in an IDE terminal as evidence to verify, not proof.
Do not gate a marker on ancestry or a session artifact without that testing — the tmux/IDE inheritance cases are exactly where the ancestry link is gone.

### two-binary split (released + dev-only)

The released binary must stay minimal — no raw dump, no subcommands, no fixtures — so it ships as a single static file with no surprises.
Its CLI surface is `identify`, `found`, `explain`, `trailer co-author`, `trailer assisted-by`, `check-reciprocal`, `index` (the search view + the entity views; `registry` and `web` are its aliases — one command, three spellings), `help`, `version`.
`identify` and `trailer` also accept session modes — `--latest` (the default), `--all` (every agent observed in the current session), and `--agents=<csv>` (an explicit ordered agent-id list resolved from the rules) — and report every selected agent (JSONL for `identify`, one line for `trailer`).
The dev binary (`agent-detect-dev`) carries the maintainer's full toolkit: the `fixtures` subcommand namespace (capture / daemon / queue / dequeue / status / prompt — the last prints the capture prompt a harness session is asked to run; the internal `__timeout` watchdog the daemon spawns is not part of the user surface).
The split is enforced at compile time via the `dev` flag in `build.zig` and the `pub const dev = if (build_options.dev) struct { ... } else struct {};` block in `src/dev/dev.zig`.
The released binary cannot accidentally include dev code paths.

The split is about **code**, not portability: the `fixtures` workflow is cross-platform.
The state store is the local `fixtures/index.json` (read/written with Zig-native file locks — no external tools), so `fixtures` runs anywhere the released binary does.
`zig build dist` emits only the released binary — no dev variants are produced. The default native `zig build` install also links the installed released binary into `XDG_BIN_HOME` (else `~/.local/bin`; Windows `%USERPROFILE%\.local\bin`) only when no entry exists there, so an existing Homebrew or other install is never replaced.

### no `argv` capture (token + path leak)

The process lineage carries the basename of each ancestor process and **no argv**.
argv is omitted because it routinely contains tokens, absolute paths to private files, and positional-secret arguments — committing it to a fixture would leak those into git history.
The basename-only contract is what makes the fixture safe to commit; the exact mechanics and the Ancestor struct definition live in the `RawObservation.process_lineage` doc comment in `src/lib/core.zig`.

The same leak class applies to the paths that *are* committed: the evidence claims.
`redactPaths` (in `src/lib/core.zig`) rewrites every evidence value with the session's own paths substituted out (the worker's cwd becomes `<project>`, the user's home becomes `<home>`), and normalizes every surviving `\` to `/`, so a fixture reads the same on any host and carries no host-identifying data.
A literal prefix only counts at a `/`, `\`, or end-of-string boundary (so `proj` never eats `proj2`), and the project pass runs before the home pass (project paths sit under home).

### per-platform fixtures (no churn across platforms)

Harness config locations differ per platform (macOS uses `~/Library/Application Support/...`, Linux uses `~/.config/...`, Windows uses `%APPDATA%\...`).
The fixture filename includes the `platform_id` so a CI run on one platform never invalidates another platform's committed files.
Each platform's fixture id (`<harness>-<provider>-<model>-<platform>`) names two per-channel files, each a whole self-contained `{ outputs, meta }` envelope (normative schema: `fixtures/fixture.d.ts`):

- `fixtures/from-identity/<id>.json` — the declared identification channel, written by the from-identity worker (zero tokens): `outputs` = `identify` (the 29-field canonical object: `harness_id`, `provider_id`, `model_id`, `agent_id`, the training/setting/scandal fields, the computed reciprocities) plus `"trailer co-author"` and `"trailer assisted-by"`, plus `raw` — the **declared raw** (2026-09-21): `detectable`/`detected` and the four rule-derived source arrays (`harness-urls`, `provider-urls`, `model-urls`, `scandal-urls`), so a declaration is self-verifying without an instance; the instance-only fields (`platform_id`, `harness_version`, `process_lineage`, `evidence`) stay absent — nothing was observed;
  `meta` = `updated_at`.
- `fixtures/from-capture/<id>.json` — the live-capture channel, written by `fixtures capture` on success only (authored invocations for not-yet-captured combos live in the store's `invocations` table): `outputs` = identify + trailers + `raw` (the slimmed shapeless runtime observations, headed by `platform_id`, then `harness_version` (the live version snapshot — null when the agent's version is not yet knowable), then `detectable` and `detected`, then `process_lineage`, the `*-urls` reference arrays, and the `evidence` claims — the dev `raw` output verbatim);
  `meta` = `updated_at` (+ `harness_version`, + the invocation of record — `prompt_invocation`/`version_invocation`).
  The raw block deliberately does NOT duplicate the env vars / config files / session files verbatim (decision #4 — raw slimming): the `evidence` section documents the source that informed each canonical deduction.
  Env-source evidence claims on non-allowlisted env vars carry the literal `"<redacted>"` value so secrets never reach disk while the attribution chain stays audit-trailable.

The legacy single-file layout (top-level `cooked`/`raw`/`trailer`/ `origin`, then the `from-identity`/`from-capture`/`from-capture-raw` channel keys) is gone — the envelope replaced it, which is what makes the trailer-variations coverage and per-channel ownership possible.

The `-<platform>` suffix keeps per-platform config paths from churning each other across CI runs.
The filename contract is defined on the `fixtures capture` command (`dev.runFixturesCapture`) in `src/dev/dev.zig`.

### the `detectable` / `detected` raw fields

Both live at the top of the from-capture file's `outputs.raw` block, adjacent to each other and right after `platform_id`:

- `detectable` — the dims (`harness` / `provider` / `model`) this run *could* resolve: what the detection ladder reached (live mode) or what the recipe implies (recipe mode; up to all three).
- `detected` — the dims that actually landed in the `identify` block this run (a subset of, usually equal to, `detectable`).

A reader can instantly see what a fixture claims without scanning the `identify` block.

### the state split: store + per-channel fixture files (cross-process coordination)

The fixture state lives in two places, split by derivability:

- **`fixtures/index.json`** — the committed state store, holding only the **non-derivable** state: `queue` (work intent), `invocations` (the authored launch argv — the dev agent's signal for what should capture), `backlog` (actionable gaps + the `known_but_failed` failure memory), and `blocklist` (per-git-user never-test providers).
  The legacy store v1 `fixtures` map and `errors` ledger, and the v2 top-level `known_but_failed`, are dropped on load and never re-serialized — back-compat by drop, not dual-read.
- **The fixture files themselves** — `fixtures/from-identity/<id>.json` (declared identifications) and `fixtures/from-capture/<id>.json` (live captures — **written only on success**, so a from-capture file always carries `outputs`), each a whole self-contained `{ outputs, meta }` envelope.
  The **directory IS the channel** — no channel key prefixes inside files.
  Channel presence = file existence — no JSON parse needed.
  A stem present in both folders has both channels.
  The normative shapes are declared in TypeScript at **`fixtures/fixture.d.ts`** (the envelope) and **`fixtures/index.d.ts`** (the store): the schema files are the source of truth for structure and this section documents only the semantics.
  (The zig program never imports TypeScript.)
  **Null-as- absent:** unset optional fields are omitted entirely — never serialized as `null` — and the schema's `?:` optionality is exactly that contract (readers treat a missing field as unset).

**Per-channel file ownership.**
Each channel is owned exclusively by its writer: a writer serializes the entire file and atomically replaces it (temp + rename); there is no merge-write, no store row, and no writer contention (declaration and capture never touch the same bytes).
Git semantics: identity churn and capture churn isolate per file; PR review sees exactly which channel changed; a torn write damages only one channel.
The writer of a from-capture file records the **complete `meta`**: the **invocation of record** (`prompt_invocation` / `version_invocation` — the store's `invocations` table entry first, else whatever the replaced file recorded) plus a live `harness_version` (from the `version_invocation` probe), with `updated_at` stamped fresh.
A capture that cannot record the full set fails and writes no file — from-capture only gets fully programmatically-invokable captures (legacy files that predate the rule are grandfathered in `known_fixtures.test.zig` until their next re-capture).
There are **no meta-only stub files**: an authored invocation for a not-yet-captured combo lives in the store's `invocations` table, and the capture file appears only when a capture succeeds.
Curation is a signal to the dev agent (rules/argv needed for a successful capture); zig reads invocations only to handle pop and `--repair`.

Store tables (semantics only — shapes in the schemas):

- `queue` — the work **queue**: an array of **filter entries**, never concrete work items (only the daemon expands).
  Each entry carries a **set** of staleness criteria (a candidate is stale iff ANY carried criterion says stale; all absent = a `--refresh` entry);
  `free` is an affirmative boolean whose absent state takes the expansion default (unset = no filter);
  `started_at` is stamped by the daemon on the entry's first work and anchors the pop protocol's done rule.
  There is **no `finished_at`**: fully-satisfied entries are purged (deleted — the fixture files are the sweep record).
- `invocations` — the authored invocations, keyed by fixture id: `{ "prompt_invocation": [...], "version_invocation": [...] }`.
  The dev agent authors these (a signal for rules/etc needed for a successful capture);
  zig reads them only to handle **pop** (the launch argv + version probe — the table entry wins over the file's recorded meta as "the latest") and **`--repair`** (an `unknown_invocations` item that gains an entry re-queues as a targeted from-capture entry).
  A successful capture records the invocation it ran under into the fixture file's own `meta`; the table entry persists as the re-capture source.

  **Model pinning**: an invocation that does not pin the model via the harness's own flag (`crush -m`, `kilo --model`, `opencode --model`, `cline --provider/--model`, …) runs whatever the host's default is — "safe but unreliable": the writer rule keeps strays out, but the post-check fails (session ran the default, not the combo) and the worker's stderr banner shows the *default* model, which reads like a mystery until the unpinned launch is noticed.
  Pin wherever a flag exists, using ids from the host's own model catalog (`kilo models`, `opencode models`, `crush`'s `providers.json`, …) so the session really runs the combo.
  Two classes stay unpinned on purpose: harnesses whose detection reads a **config file** (qwen's `settings.json`, kimi-code's `config.toml`, mmx's `config.json`, goose's `config.yaml`, reasonix's `config.toml`, vibe's `VIBE_*` env) — the CLI flag is session-only and does not reach the config the detector reads, so an argv pin would make the session and the detection disagree (the capture can only pass by changing the host config, which is the user's call per the global-settings rule);
  and combos whose provider is not configured/authenticated on the host (no catalog entry, or the provider needs a sign-in the host lacks).
  Those are environment gaps, triaged per host, not invocation bugs.
- `backlog` — the actionable gaps + the failure memory: `unknown_harnesses` / `unknown_providers` / `unknown_models` (unique dim slugs from unresolvable stems — folder stems and invocations-table ids alike; a fix, adding a rule, is addressable per dim), `unknown_invocations` (fixture ids of from-capture files with no invocation of record anywhere), and `known_but_failed` (see below).
  Derived from folder scans; maintained (idempotent union on write, removed when resolved) by the daemon's pick and `fixtures status`.
  The unfixtured — the feasible-unfixtured universe derived from the grids minus the fixtured stems — is **never a stored list** (it is hundreds of ids).
- `backlog.known_but_failed` — retryable operational failures, flat and informational: `known_but_failed[<fixture-id>] = "<message>"` — the fixture id maps directly to the failure output (stderr tail or the worker's diagnostic), truncated and redacted (home paths, key-shaped strings) before it touches the committed store.
  No timestamps, no schema depth.
  Written by the workers on operational failure (capture exit ≠ 0, unavailable version probe, post-check mismatch); last-failure-wins across modes; removed when any channel of that combo succeeds (the fixture file is the success memory, this is the failure memory).
  Pops never gate on failure state; the dev agent reads the message and handles it.
  `--repair` upserts `--fixture=<id>` entries so the dev agent can force a targeted re-queue after fixing the cause; clearing an entry by hand is always safe.
- `blocklist` — the per-user never-TEST providers: `blocklist[<github-username>] = { providers: [strict provider slugs] }`, keyed by the host's `git config --global github.username` (the entries use the strict provider slugs the fixture dims use — `opencode-go` → `opencodego`).
  The blocklist is **paid-only** (ruling, 2026-09-20 — `.plans/1789895398`): a blocked provider's paid combos never become daemon candidates (either mode) and `fixtures capture` refuses them (exit 10), while its free combos (members of the free grid) stay workable — the host running as that user has an expired paid plan / exhausted credits on it, so paid testing there is never wanted, but the free models remain testable.
  An unset git identity blocks nothing; the table resolves once per daemon session and is surfaced by `fixtures status`.

- The free axis lives in **`fixtures/map-provider-model-freeprovidermodel.csv`** — a sparse provider×model grid (rows only for providers with ≥1 free model, columns only for models free somewhere, cell = the provider's free model-id or `-`).
  Source of truth for free models.
- The **reference grids** — `fixtures/map-harness-provider-harnessprovider.csv` (harness → provider cells) and `fixtures/map-provider-model-providermodel.csv` (provider → model-id cells) — are load-bearing (a doctrine change: they were hand-maintained, zig-unread): a pair is feasible iff its cell is present and not `-`.
  The feasible-unfixtured universe (grid-filtered cross-product − fixtured) is the from-identity backlog universe, so impossible combos never become candidates and from-identity can never mint them.
  Because they are load-bearing, the grids are **probed and refreshed before any large daemon batch** — the runbook lives in CONTRIBUTING.md "probing the grids before a daemon batch" (providers per harness, then models per harness-provider pair, both zero-token local probes).

Store writers take an exclusive lock on `fixtures/index.json.lock` (a gitignored lock file; kernel locks release on exit/crash — no stale-lock heuristics) and write atomically (serialize → `index.json.tmp` → rename).
Readers take no lock — the temp+rename protocol makes visibility atomic.
Fixture-file writers take no store lock (each owns its file).
Failure modes: lock timeout → exit 13; corrupt/unparseable/unknown-`store_version` index.json → exit 12; write/rename failure → exit 13.

Idempotency on `queue` is by tuple: a queue-command re-assert of an existing (dims, mode, stale-set, `free`) tuple replaces the entry in place and resets `started_at` to absent (a fresh sweep); the daemon's own writes preserve it.
A re-assert must repeat the SAME flag set (defaults included) or it lands as a second, differently-defaulting entry.

The **pop protocol** (the daemon's per-poll expansion):
1. Refresh the `backlog` from a folder scan, then scan entries in mode-rank order (from-identity first), then array order; delete entries with no remaining candidates anywhere and malformed entries (logged + dropped — the errors ledger is gone; `daemon.log` is the dev agent's record).
2. Expand the entry's universe — **one universe**: resolvable dims ∧ (fixtured ∨ feasible-unfixtured per the grids for from-identity;
   invocation-known for from-capture — the `invocations` table ∪ capture files carrying `meta.prompt_invocation`; files without any invocation are backlog unknown_invocations, never candidates) — filtered by dims, platform (the entry's, or the host's per platform in the loop), the staleness criteria, and the free flag.
3. A candidate is DONE when the mode's success `meta.updated_at` is present AND ≥ the entry's `started_at` (a never-worked entry has no done candidates); else if this daemon session already failed it (in-memory damping — one attempt per candidate per run) it is skipped; else it is a candidate.
   Stamp `started_at` on first work.
4. Work ONE remaining host-platform candidate per poll (adaptive pacing unchanged).
5. Candidates remain but none for this host: keep the entry, move on (another host's portion).
   Cross-host, the completion ledger rides git — an entry finishes on whichever host pops it after the last result lands.

Crash-resume derives from the fixture files: a capture that died with the daemon left no channel write, so its candidate re-runs.

The daemon is **pure**: it never writes fixture files outside pop processing and never inserts queue entries.

### the staleness model — `--stale`, `--refresh`, `--repair`

A queue entry carries a **set** of criteria; a candidate is stale iff ANY carried criterion says stale (OR; short-circuit per candidate).
Absent evidence ⇒ stale, so unfixtured and backlog candidates (no files, no meta) fire the composite naturally; nothing is exempt from staleness evaluation.
One candidate remains per folder stem; a candidate is stale iff ANY carried criterion says stale:

- **`--stale-by-output`** — stale iff the two channel files' `outputs.identify` objects are not both present and deep-equal (a missing channel file counts stale).
- **`--stale-by-minutes=N` / `--stale-by-hours=N` / `--stale-by-days=N`** — mode-scoped age of `meta.updated_at` (`from-identity/<id>.json` for from-identity, `from-capture/<id>.json` for from-capture); stored in minutes.
- **`--stale-by-harness-version`** — the capture file's `meta.harness_version` vs a live `version_invocation` probe (zero-token).
- **`--stale-by-invocation`** — the capture file's recorded `meta.prompt_invocation` is missing or differs from the latest one in index.json's `invocations` table (an updated invocation re-captures; a from-identity entry skips this criterion — declared files carry no invocation).

**`--stale`** ≡ output OR days=27 OR harness-version OR invocation — the composite.
**Defaulting:** `--stale` is defaulted to true — a queue upsert with no staleness flags carries the full composite.
Exceptions: any explicit `--stale-*` ⇒ `--stale` is NOT defaulted (the explicit flags alone form the entry's set); `--refresh` ⇒ the entry carries NO criteria, so every candidate is worked regardless of freshness (the explicit opt-back-in to full re-evaluation).
**Component overwrite:** `--stale` provided together with an explicit `--stale-*` ⇒ the explicit value overwrites the composite's default for that component only (`--stale --stale-by-days=0` = output + days=0 + harness-version + invocation; `--stale --stale-by-days=999999999` effectively disables the age component).
**Conflicts (exit 3):** `--refresh` with `--stale` or any `--stale-*`.
**Uniform default rule:** a queue item with no `--stale-*` and no `--refresh*` pops with the same `--stale` default.
**Why:** churn prevention — with `--stale` defaulted, idle re-queues only pick genuinely stale combos.

**`--repair`** (the one action flag; on `fixtures queue`): pops the backlog, re-evaluates each item against the CURRENT binary's rule tables and grids, and re-queues the now-actionable items:
- unknown_* dim item now resolvable → removed from the backlog + one from-identity entry per item filtered on that dim;
- unknown_invocations item that now has an invocation of record → removed + a `--fixture=<id>` from-capture entry;
- the unfixtured → one from-identity entry over the feasible universe, honoring dims filters.
Items still unresolvable / still invocation-less stay in the backlog; repair logs them.

**`fixtures status`** — the derived snapshot: fixtured counts per folder, the backlog sets (maintained), feasible-unfixtured totals, stale/fresh breakdowns under the composite.
The dev agent's discernment surface; the log is the timeline, status is the now.

### user-only daemon (started detached, never in-session)

The daemon runs OUTSIDE any agent session — its guard refuses to start otherwise (env-marker + ancestry check, fail-closed; `assertNotInAgent` in `src/dev/dev.zig` carries the exact checks).
Who starts it is a platform question: where the hosting agent can spawn a detached process (Linux, macOS), the agent starts the daemon itself — its own session, re-parented away from the agent tree, with the harness env-marker variables unset so the guard's env scan legitimately passes.
The user is asked to open a terminal only on environments where a detached spawn isn't available (Windows).
In-session runs stay forbidden: an in-tree daemon pollutes every capture's `process_lineage` and its env contaminates the captures — a detached run has neither property (to the guard and to the workers it is a plain user process).
Linux one-shot: `setsid env -u <each harness rule's marker vars> ./zig-out/bin/agent-detect-dev fixtures daemon --write-log` (the marker set is the union of the rules' `env_markers`; the guard's refusal message names any one the launch missed).
macOS reaches the same clean context via the per-user LaunchAgent bootstrap (`scripts/launch-daemon-macos.sh` writes the plist and manages `start`/`stop`/`status`/`logs`); Windows via a per-user scheduled task — CONTRIBUTING.md carries the recipes ("daemon launch: …").

### capture workers: isolated cwd, streamed output, whole-tree kill

A daemon-spawned `from-capture` worker is a real harness session and therefore an agent that can see its surroundings, so the spawn is defensive on three axes (all in `src/dev/dev.zig`; the spawn block carries the mechanics):

- **Isolated cwd.**
  The worker runs in a fresh, empty OS temp dir (`$TEMP/agent-detect-<random>`), never the repo: the harness's project-local stores (`.crush/`, `.kilo/`, omp's `threads.cwd` rows) isolate per capture, the agent can't prowl agent-detect's own files or the maintainer's live session, and the OS temp-dir cleanup is the backstop if the daemon forgets (the daemon also removes the dir best-effort after the wait).
  The temp dir IS the fixture's `<project>` (see the redaction above), the launch prompt names the daemon's absolute self path so the worker runs the right binary from the empty directory, and the store target rides `AGENT_DETECT_FIXTURES_DIR` (the daemon sets it to the repo's fixtures dir).
  The exact spawn command (quoted argv) is logged per capture.
- **Streamed output.**
  The worker's stdout is piped back and teed into `daemon.log` as it is produced (a discarded stdout once hid TUI harnesses like omp), while its stderr goes to a per-capture file-backed `fixtures/tmp/<fixture-id>.worker.log`.
  On failure the daemon appends the stdout tail and the worker-log tail to the `known_but_failed` record, so an opaque nonzero exit says what the worker actually saw.
- **Whole-tree kill.**
  The timeout watchdog kills the worker's whole process tree (Windows `taskkill /F /T`, POSIX `kill -TERM`), not just the direct child: a cmd shim's descendants (kilo's cmd → node → kilo.exe) survive a direct-child kill, and an orphaned grandchild holding the stdout pipe blocks the daemon's streaming read loop past the timeout, with nothing else able to unstick it.
  A job object with `KILL_ON_JOB_CLOSE` would be the stronger Windows fix (it also catches a detached escape); deferred.

### recipe-mode identify/trailer (hard-to-detect agents)

Some harnesses are hard or impossible to detect live (they don't run inside their own session, or leave no reliable markers).
For those, a maintainer adds the harness/provider/model to the rule tables and `identify`/`found`/`explain`/`trailer co-author`/`trailer assisted-by`/`check-reciprocal` accept a complete combo (`--harness=H --provider=P --model=M`) that resolves against the rules without live detection.
All three dims are required (or none); a partial combo exits 4 and an unknown id exits 7.
`detectable` in recipe mode reflects the recipe (up to all three dims).

### the website (`site/`) — a consumer, never a fork

The browsable registry at `agent-detect.bevry.me` is its own deployment (a Cloudflare Worker with static assets, living in `site/` and deployed via `deno task deploy` from there) — not part of the zig binary. Its `workers.dev` hostname and the `agentdetect.bevry.me` typo 308-redirect to the canonical domain.
It renders the committed rule tables, the index file (`fixtures/index-data.json`, copied verbatim to `data/index.json` — the same data the released binary embeds), and the from-identity channel as data, regenerated at build time: `site/tools/build_data.ts` compiles a temp copy of `src/lib/rules.zig` standalone and dumps the tables, so the site's name resolution can never drift from the CLI's, and mirrors `canonicalIdFor`/`canonicalFilterDim` semantics in `site/src/lib/registry.ts` (shared by the SPA and the worker). The site shows the from-identity channel only — the from-capture channel stays maintainer-side and never renders; on a result page the platforms of the declared fixtures are plain static pills (nothing on it is clickable) and the status row never wraps.
The site stores nothing and reads nothing from visitors.
Its **releases** page (`/releases`, linked from the menubar after `cli` and `registry`; the homepage only carries the menubar link) is the public changelog: `site/tools/build_data.ts` reads the annotated calver tags with `git cat-file`, so a release's notes are the tag's message — the same text CI publishes as the GitHub release. Permalinks are anchors, not pages: `/releases/#<tag>` names one release and `/releases/#<yyyy-mm-dd>` names every release cut that day, and both flash their targets. The older `/releases/<tag>` and `/releases/<date>` paths 308 to those anchors (`site/worker/index.ts`), so a published link keeps working. Tags cut before the notes rule carry only a title, so a `releases/<tag>.md` overlay in the repository supplies their notes without rewriting the tag; the site and the GitHub release body then show the overlay. No GitHub API call is made at build or in the browser, and `check_data` fails when a tag is missing from the served data.
The released CLI opens it — one command, `agent-detect index`, mapping onto the site's routes: the search view (no entity) deep-links the platform/free/reciprocal/email/search filters as `?platform=`/`?free=`/`?reciprocal=`/`?email=`/`?search=` scrolled to the registry section and prints the rule index (the committed `fixtures/index-data.json` the binary embeds — every harness/provider/model with the from-identity fixture's per-entity identify fields, its canonical id, and its association arrays); the entity views (`index agent|harness|provider|model <id>`, or one dim flag naming that entity, or all three naming the agent) map onto `/{agent,harness,provider,model}/<id>` and print the entity's facts. On an entity view the filters are predicates, never slices — a filter the entity fails exits 14 (found, filtered out) with the per-filter match states on stderr and the structured match report on stdout (the site's 422 body: the match states + a link to the view without the violating filters, which the `--web` opener shows); unknown agents/dims exit 7; `--web` opens, `--no-json` prints nothing. On the agent page, the captured platforms are plain static pills.

## scope

- **Multi-harness, multi-OS, multi-arch.** Per-platform native binaries via `zig build dist`. Universal/fat formats rejected — see [README.md](./README.md) for the per-platform binary table.
- **Zero required runtime dependencies.**
  The *released* binary is one file, no shared libraries, no runtime.
  The two OPTIONAL dependencies are the `sqlite3` CLI, spawned read-only for live session-store reads (kilo/opencode/copilot/crush/hermes inside a real session) — when it is absent, those detections exit 6 (see the exit status registry); and `index`'s platform url opener (`xdg-open`/`open`/`cmd start`), spawned only by `--web`, absent or failed there → exit 6 too. Everything else never spawns either.
  The maintainer `fixtures` workflow reads and writes the local `fixtures/index.json` with Zig-native file locks — no external tools are required.
- **Windows console is CP_UTF8.**
  The binary switches the console code page to CP_UTF8 at `main()` entry so the em dash and middle dot the CLI prints survive the OEM code page (cp437/850/1252); failures are ignored so console-less runs (the fixtures daemon) are unaffected.
- **Never guess.**
  When detection can't fully resolve harness + provider + model, the binary exits 8 (unable to detect) with a single-line error and writes no fixture.
  A partial detection is bad data, not a placeholder.
  The test suite (`src/known_fixtures.test.zig`) enforces the 29-field identify contract and that every committed from-capture file carries a `from-identity` channel (pre-rule strays are grandfathered in the test until their queued declarations drain), so a "backfill to make tests pass" approach can't slip in.

## exit status registry

The canonical exit-status registry.
Each distinct kind of outcome has its own number — `1` is **not** a fallback for everything; it is reserved strictly for genuinely unexpected/unclassified failures (uncaught zig errors, bugs).
Every known error kind has its own status (2–14).
The registry lives here; the CLI `--help` text only points at this section (plus brief per-action exit codes in context), and README.md mentions exit codes contextually per example only.

| code | name | meaning |
| ---- | ---- | ------- |
| 0 | success | action completed; also explicitly-requested help/version |
| 1 | unrecognised error | unexpected/unclassified (uncaught zig error, bug) |
| 2 | unrecognised argument | unknown action / flag / token for the selected action |
| 3 | conflicting argument | recognised but incompatible combination |
| 4 | missing required arguments | required arg(s) absent |
| 5 | incompatible environment refusing run | env present but incompatible → tool refuses |
| 6 | incomplete environment preventing run | env missing required dependency → can't run |
| 7 | missing specified agent | user-named combo not in rule tables |
| 8 | unable to detect unspecified agent | live detection identity unresolvable |
| 9 | agent data incomplete to make a determination | identity resolved, policy data missing |
| 10 | agent data complete and requirement failed | determination definitive + negative (e.g. not reciprocal) |
| 11 | out of memory | allocation failed (released + dev) |
| 12 | index store error | fixtures/index.json corrupt/unparseable/unknown store_version (dev) |
| 13 | filesystem I/O error | read/write/dir/lock op failed (dev capture/daemon) |
| 14 | found, filtered out | the entity resolved but a filter excluded it — `index`'s entity views gate on the filters |

Examples per group:

- **0** — `identify` (identified) → JSON; `found` → the observations JSON; `explain` (reciprocal) → the reasons JSON with an empty `reasons` array; `trailer co-author` → `Co-authored-by: ...`; `trailer assisted-by` → `Assisted-by: ...`; `check-reciprocal` → `is reciprocal`; `index` → the view's JSON (the search view: the filtered index file; an agent view: the agent's facts; a dim view: the entity's index entry); `version` → `agent-detect <version>`; `help`/`--help`/`-h`/no args/`trailer help`/`help trailer`/`index --help`/`help index` → usage.
- **1** — uncaught error → `error: <name>` + trace.
- **2** — `agent-detect foobar` → `unrecognised argument: 'foobar'` + usage; `--bogus`; `identify trailer` and `identify --json` (tokens outside the selected action's vocabulary); `found --all`, `index --all`, `--latest` outside identify/trailer; `index --platform=macosx` (no platform by that name — darwin/linux/windows, with macos→darwin and win→windows aliasing in); `index --no-open` (retired — opening is opt-in via `--web`); dev `fixtures frobnicate`.
- **3** — `agent-detect identify --all --latest` → `conflicting argument` + detail + usage; `identify --all --harness=H` (a session mode versus a recipe); `identify --agents=a,b --latest` (an explicit list versus session ordering); `identify --agents=a --harness=H` (the list already names complete agents); `index --web identify` and `--agent=`/`--email=`/`--platform=`/`--free`/`--reciprocal` on any other action are unrecognised (exit 2), not conflicts; `index --web --no-web`, `index --json --no-json`, `index --free --no-free`, `index --harness=A --provider=B` (two dim flags name nothing — one names that entity, all three name the agent), `index agent X --agent=Y` (the entity named twice); dev `fixtures queue --refresh --stale-by-minutes=30` and `fixtures queue --from-identity --platform=linux` (the platform dim is capture-only — the from-identity channel has no platform; `--fixture=` under `--from-identity` likewise).
- **4** — `identify --harness=cline` (partial combo); `identify --agents=` / `--agents=a,,b` / a trailing comma (empty list or entry); bare `agent-detect trailer`; `index --email=` with no value; `index agent` (an entity kind with no id); dev `fixtures queue` without filter.
- **5** — dev `fixtures daemon` inside an agent → `incompatible environment refusing run`.
- **6** — the optional `sqlite3` CLI is absent from PATH while a live session-store read needs it (kilo/opencode/copilot/crush/hermes inside a real session with a store on disk): the harness is known, detection cannot finish → `incomplete environment preventing run` rather than a misleading exit 8.
  `sqlite3` is the only optional dependency — see README.md's install section; a store-less run (recipe mode, config-file harnesses, plain shell) never spawns it.
  `index`'s opener is the second: `xdg-open` (linux) / `open` (macOS) / `cmd /c start` (Windows) absent from PATH or exiting failed → exit 6, and only `--web` spawns it.
- **7** — `identify`/`found`/`explain`/`trailer co-author`/`check-reciprocal` `--harness=foo --provider=bar --model=baz` → `missing specified agent (harness = "<resolved>", provider = "<resolved>", model = null)` — each dim reports its resolved strict-slug id or `null`; `index --harness=bogus` reports the same block (each provided dim `null` when unresolvable, unprovided dims `null`); `index agent <unknown-id>` and `index harness <unknown-dim>` → `unknown agent: ...` / `unknown harness: ...`. `identify --all` / `trailer ... --all` return 7 when any observed session agent has no rule-table entry (fail closed); `--agents` returns 7 at the first unresolvable id, after the successful prefix is already on STDOUT.
- **8** — `identify`/`trailer co-author`/`check-reciprocal` when live detection resolves nothing (plain shell); `found`/`explain` still emit their payload on stdout (the deliberate gate exception — observations and reasons are most wanted exactly then) plus the stderr registry line; dev `fixtures capture` partial → `unable to detect unspecified agent (harness = "<resolved>", provider = "<resolved>", model = null)` — each dim reports its resolved strict-slug id or `null`.
- **14** — `index agent cline-chutes-glm51 --platform=darwin` when the agent has no darwin capture → the stderr explanation (`resolved to agent <id> — but: did not match --platform=darwin (no captures)`) + the match report on stdout (the site's 422 body: per-filter match states and the link to the view without the violating filters) unless `--no-json`.
- **9** — `check-reciprocal`/`identify`/`found`/`explain` when any per-entity deduction is undeterminable: an axis outcome that could not be determined (training `NOASSERTION` — researched, inconclusive — or null, never researched; e.g. crush/hyper/step-3.7-flash, the model's openness unverified) → `agent (harness, provider, model) data incomplete to make a determination`.
  `identify --all` writes every JSONL line, then exits 9 if any agent's policy data is incomplete; `identify --agents` writes that agent's line and stops at 9 (the successful prefix stays). Trailer modes are unaffected: a trailer only needs identity, not policy data.
  Like the null provider/model dims, the nudge encourages correcting the data (source the training value, make the instance setting readable) rather than failing silently; the exit-9 wave over unresearched axes is the designed driver for the research sweeps.
- **10** — `check-reciprocal`/`explain` when any per-entity deduction is false: a closed model (kilo/anthropic/claude-sonnet-4), an `enforced` or `enabled` closed axis, an `opt-in`/`opt-out` closed axis with no readable setting (worst case), or a scandal-flagged entity → stderr `agent (harness, provider, model) data complete and requirement failed`, stdout `not reciprocal`.
  Also dev `fixtures capture` for a blocklisted provider → the host's git user must never test it (no fixture written).
- **11** — allocation failure anywhere (`try a.dupe`/`allocPrint` etc.) → `error.OutOfMemory`.
- **12** — dev `fixtures *` where `fixtures/index.json` is corrupt or carries an unknown `store_version` → `index store error`.
  Released `kiloSqliteJson` catches its own, so hard store errors are dev-only.
- **13** — dev capture/daemon `createDirPath`/`openDir`/`writeFile`/ log-`createFile` failures → filesystem I/O error.

**stdout/stderr discipline.**
`check-reciprocal` writes its determination to stdout only (`is reciprocal` on 0, `not reciprocal` on 10); exits 7/8/9 are stderr-only.
`identify` is a data-output action: exit 8 (identity unresolved) writes **no stdout** (no sensible data), exit 9 (identity complete, policy data missing) writes the partial report to stdout plus a stderr explainer, exit 0 writes the full report.
With `--all` or `--agents`, `identify` writes **JSONL** — one compact canonical object per line, no array wrapper, no blanks, final newline — and each line is the same object the single-agent report carries. `--all` writes every line before exit 9 can report an incomplete policy axis; `--agents` writes each success immediately, so a failure keeps the successful prefix.
`found` (the promoted, renamed `raw` action) and `explain` are the introspection actions — the deliberate exception: they emit their payload on every exit including 8, because observations and reasons are most wanted exactly when detection failed; their exit codes mirror the state (0/8/9/10) so wrappers gate on them identically.
`trailer` writes to stdout only on success; 4/7/8 are stderr-only. With `--all` or `--agents`, it writes one text line per agent (order and duplicates preserved for `--agents`); the same prefix rule applies.
Usage errors (2/3/4) dump the relevant usage text and never write JSON or a trailer line.

## failure reasons & remediation

The interpretation layer over the ladder — one pure derivation (`reasonsFor` over `Detection` state, no I/O) feeding three surfaces: the `explain` action's JSON, the compact stderr lines appended after the byte-stable registry first lines, and the fixture `explain`/`.stderr` channels.

**Reason codes** (kebab-cased in JSON) — one per distinct way a determination can fail or stall, classified in the ladder's own rung order:
- exit-10 family: `*-scandal` (fails first), `*-closed-enforced` (rung 1), `harness-setting-enabled` (rung 2 — the fixable fail), `*-closed-opt` (rung 5), `model-closed` (the openness gate).
- exit-9 family: `*-training-unsourced` (rung 6 — NOASSERTION or null; the nudge), `model-openness-unknown`.
- exit-8 family: `harness-unmatched`, `provider-unreadable`, `model-unreadable` — the first unresolved dim only (the ladder is sequential).

**Action kinds**: `fix-setting` (the rule's `closed_setting_hint` names where the setting lives; generic fallback when null), `switch-entity` (instruction carries rule-table-derived reciprocal alternatives — resolve-true only, never null/unknown, capped five, static values only for harnesses as in recipe mode), `preflight-combo` (the recipe-mode command form), `contribute-data` (the dual reference: `agent-detect found` command + CONTRIBUTING.md url), `read-policy`.

**stderr layering** — append-only after the registry first lines (the registry messages are the contract); one compact line per reason (entity + summary + the explain pointer); no action prose or URLs on stderr — `agent-detect explain` carries the full remediation.

**Fixture channels** — `outputs.explain` (the buildExplain object), `outputs["identify.stderr"]` / `outputs["explain.stderr"]` (newline-split line arrays, never multiline strings; absent when the action printed no stderr), and `outputs.found` (the renamed raw key — legacy files keep `raw` until their next sweep; the validator accepts both).
The check-reciprocal channels mirror that action's two surfaces: `outputs["check-reciprocal"]` is the stdout verdict string (`"is reciprocal"` / `"not reciprocal"` — present on the states that print stdout, 0 and 10; exit 9 is stderr-only so the verdict is absent there), and `outputs["check-reciprocal.stderr"]` is the same line-array convention (registry first line + compact reason lines; present on 9 and 10, absent on the clean state).

## evergreen decisions

Recorded so a future maintainer doesn't re-litigate them. Each item names the shipped behavior and why it was chosen.

1. **Never guess.**
   Partial detection exits 8 (unable to detect) and writes nothing to the fixture files — the fixtures-only approach means every committed `fixtures/from-*/*.json` is a real capture (or a rule-derived recipe report), never an assembly.
2. **Queue entries are filters, never work items.**
   A `queue` entry means "re-evaluate every candidate matching my dims and staleness criteria", not "fill missing combos" — the daemon expands the entry into its candidate set and works one per poll.
   Only the daemon expands.
3. **index.json via Zig-native locks, not sqlite.**
   The single committed `fixtures/index.json` gives cross-process coordination (an exclusive lock on a lock file + temp/rename atomic writes) and git-friendly, hand-editable storage with zero new dependencies in the released binary — and zero runtime dependencies in the `fixtures` workflow either.
   The store holds only the non-derivable state (queue / backlog / invocations): the fixture files themselves carry the saved outputs and the meta (ledger dates, writer version, and the invocation of record (`prompt_invocation`/ `version_invocation`) — not Zig);
   the free and feasibility axes live in grid CSVs (`map-provider-model-freeprovidermodel.csv`, `map-harness-provider-harnessprovider.csv`, `map-provider-model-providermodel.csv`).
4. **Kilo live-DB fallback.**
   Live identity inference falls back env marker → `KILO_MODEL` → a direct read of the live `~/.local/share/kilo/kilo.db`.
   The *active* session is the non-archived session whose newest `message` was written in the cwd (real conversational activity, not the session row's `time_updated`, which background syncs/compaction bump — and not the lazily-written `session.model` column).
   Opencode uses the same schema/query via `~/.local/share/opencode/opencode.db`, but `OPENCODE_SESSION_ID` is checked first so the exact session the shell belongs to wins over the cwd — several sessions can share a directory, and the newest message there may belong to a different model; copilot (CLI and the desktop app) prefers its running non-archived session.
   Crush reads its project-local store the same way: the newest assistant message's `model`/`provider` in `<cwd>/.crush/crush.db` (a `crush run -m <p>/<m>` override lives only in memory, so the DB is the only place the launched run's real model is visible), with `crush.json`'s `models.large` (the picker's last selection, what an unpinned run uses) as the fallback; the data dir follows the platform (`%LOCALAPPDATA%\Crush` on Windows, `~/.local/share/crush` on POSIX).
   `hyper.json`'s `default_large_model_id` is the hyper catalog's default, never a model source: a partial chain ends undetected, not guessed.
   Production stays SQLite-free except for these read-only session-store reads.
5. **No `--no-*` flags.** Fixture ids always carry all four dims; an unconstrained dim is an absent filter field on a queue entry only. There is no "explicit null" CLI spelling.
6. **No auto-reconcile.**
   Committed fixture files are authoritative; the store holds no fixture rows to reconcile — the known universe is the union of the two channel folders' filename stems, read at expansion time, and the backlog is refreshed from folder scans.
   Reconciliation work is explicit: `--repair` re-queues actionable gaps, staleness criteria re-work stale channels.
7. **Daemon runs outside agent sessions.** The env-marker + ancestry guard fails closed (`runFixturesDaemon`); the agent starts it detached where the platform allows (marker vars unset, re-parented off the agent tree — DESIGN "user-only daemon") and asks the user to open it only where a detached spawn isn't available. Never in-session.
8. **Released binary stays minimal.**
   No index.json store, no `fixtures`, no raw dump in the released artifact — the `dev` module (comptime-gated) in `src/dev/dev.zig` drops that code at compile time.
   Released actions: `identify`, `found`, `explain`, `trailer co-author`, `trailer assisted-by`, `check-reciprocal`, `index`, `help`, `version`.
9. **The 29-field canonical identify contract.**
   Test-enforced (see `src/known_fixtures.test.zig`); the capture raw block is shapeless (source-grouped keys, embedded as the from-capture file's `outputs.raw`), and harness rule *static* data (env-marker/binary-name lists) is intentionally NOT re-emitted in raw.
   The 29 fields: the 20-field base, with `model_reciprocity` (the openness tier) renamed `model_openness` and the freed name reused for the computed model deduction, plus the harness setting pair (null-as-absent), the two scandal flags (**explicit booleans** — false is visible, never inferred from absence; 2026-09-21), the three computed `{entity}_reciprocity` deductions, and the model training pair — the full shape lives in `fixtures/fixture.d.ts`.
   The from-identity file carries the **declared raw** as its `outputs.raw` (2026-09-21): `detectable`/`detected` plus the four rule-derived source arrays — the declaration's own evidence; the instance-only raw fields stay capture-side.
10. **`fixtures dequeue` = DELETE, `fixtures capture` = fixtures-only.**
    Dequeue never mutates fixtures; capture never touches queue; the daemon never writes `fixtures` outside pop processing and never inserts queue rows (purity).
11. **Recipe-mode `identify`.**
    A harness whose provider/model can't be auto-detected is a warning for a later dev agent, not a hard failure: `identify`/`found`/`explain`/`trailer co-author`/`trailer assisted-by`/`check-reciprocal` accept a full `--harness= --provider= --model=` combo resolved from the rule tables.
 12. **`*_id` fields are strict slugs.**
     `harness_id`, `provider_id`, `model_id`, `agent_id`, `platform_id`, and the derived `fixture_id` are strictly lowercase-alphanumeric slugs of the canonical `*_name` (no separators).
     `*_name` carries the service's own spelling; the ids are what machine matching and fixture filenames use.
 13. **Bulk model additions are constrained to the evergreen model set.**
     When models are added en masse (maintenance sweeps, expanding a harness across a batch of providers, free-catalog imports), every new model — paid or free, on any provider — must clear the coalesced evergreen model set (top 100 weekly models from OpenRouter's models API, filtered to models that support tool calling: `supported_parameters` contains `tools`).
     The gate is on additions only — a supported model is dropped when the harness or provider whose addition made it supported no longer offers it, never merely because it fell out of the set (an added dim is something someone is using agent-detect for).
     Observed-but-unadded provider catalog ids are recorded in the `fixtures/map-provider-model-providermodel.csv` reference grid.
     The tracked set is regenerated from OpenRouter alone (one authenticated call, see below) as part of maintenance; it is not maintained by hand and there is no CI task for it.
     Dropped alternatives — how the set used to be sourced, kept for information only:
     - [artificialanalysis.ai](https://artificialanalysis.ai) (Intelligence Index leaders),
     - [lmarena.ai / arena.ai](https://arena.ai) (LMArena leaderboard),
     - [llm-stats.com](https://llm-stats.com),
     - [huggingface.co/models](https://huggingface.co/models) (trending base-weights, finetunes/GGUF/image/audio models excluded),
     - [openrouter.ai/models?order=top-weekly](https://openrouter.ai/models?order=top-weekly) (the website, superseded by the `/api/v1/models` call below).
     This guard is for bulk/maintenance work only and does NOT apply retroactively to models already in the matrix, and it does NOT apply to an individual addition a user explicitly needs (a one-off `--harness= --provider= --model=` combo added on request is always allowed).
     "Free on that provider" only decides whether a free launch/capture is attached — a model free on one provider is not assumed free on another.
     Source of truth for free-vs-paid: a harness's own model catalog (omp's `models.db` per-provider `cost`) is the best harness-local source because it's the exact catalog the harness resolves against;
     OpenRouter's `/api/v1/models` is the best cross-provider source (explicit `:free` model ids + per-model `pricing`);
     artificialanalysis.ai lists per-model price and its cheapest/free models.
     arena.ai (LMArena) and HF trending are NOT free/paid sources — rankings and published weights respectively, not serving prices.
     The rank set (which models qualify) and the free/paid determination are separate concerns.
     Name variations across services (e.g. `gpt-5.6-sol` vs `gpt-5.6-luna`, `claude-opus-4.7/4.8/5`, `qwen3.5/3.6`, the `:free` vs `-free` vs `-0731` stamps) are coalesced into one canonical model per family, and the service-specific spellings are recorded as variations on the recipe, never added as duplicates.
     Provider serving-environment stamps (Chutes' TEE suffix) and endpoint/tier variants fold the same way;
     folding never crosses `model_license` or param-size differences, and ids carry a size distinction only where competing claims on the non-distinct name make it necessary to discern the model (official-claim naming; `model_license`, the 18th canonical field, keeps the license dimension explicit in every report).
     The tracked set is a direct snapshot of OpenRouter's own ranking — the raw `data` array of `GET /api/v1/models?sort=top-weekly&limit=100`, jq-filtered to models whose `supported_parameters` includes `tools` (`fixtures/evergreen-models.json`), regenerable with one authenticated call.
     The available-providers snapshot is `fixtures/evergreen-providers.json` (the raw `data` array of `GET /api/v1/providers`), regenerated the same way.
     The harness target set is `fixtures/evergreen-harnesses.txt` (top 50 programming/code agents, curated from the two agent directories referenced in its header; see CONTRIBUTING.md "harness quality filters").
     See CONTRIBUTING.md "probing scope + runbook" (evergreen model set).
 14. **`binary_names` is the single name origin.**
     Each harness rule carries one hand-maintained list of executable names (`HarnessRule.binary_names`, written inline as a platform ternary: bare stems first, then platform extensions — `.cmd`/`.ps1` only for the npm-shimmed harnesses).
     The detection ancestry scan and the daemon's in-agent guard read that one list, and the fixture tests validate every authored invocation's argv[0] against it, so they can never drift.
     The availability/`--version` probes and the capture launch read the authored invocation arrays (the store's `invocations` table / the capture file's recorded `meta`) — the invocation's argv[0] IS the concrete per-platform binary, spawned verbatim with no name substitution.
     Per-recipe name lists no longer exist; `harnessRuleForFixtureId` slug-resolves a recipe's first `agent_id` segment through `canonicalIdFor` (`kimicode` → the `kimi-code` rule).
     The guard additionally covers `pending_binary_names` (the not-yet-ruled harnesses).
     Adding a harness rule therefore means filling in one field, not five lists.
 15. **The ollama local/cloud individuation.** `ollama` and `ollama-cloud` were individuated 2026-09-06 (different processing semantics: local = nothing leaves the machine; cloud = transient third-party processing per ollama.com/privacy), folded back into one `ollama` rule 2026-09-07 (`.plans/1788716755355` D3 — the policy values are identical and the boundary was not yet reliably observable), and **re-individuated 2026-09-20** (`.plans/1789895398`): both recorded discriminators are implemented, so the boundary is observable now.
     (a) the `:cloud` model-id suffix is a cross-dim signal — the post-pass inside `applyModel` re-resolves the provider to `ollama-cloud` when the provider resolved `ollama` and the raw model spelling ends in `:cloud` (the observed fold flaw: ZCode's custom provider named "ollama" on localhost:11434 serving `:cloud`-tagged models routes those models to ollama.com);
     (b) the provider baseUrl is the stronger discriminator — `providerHostFold` sends ollama.com to `ollama-cloud`, local runtimes (localhost/LAN) stay on the name path and resolve `ollama`;
     every fixture from the fold era is cloud traffic and renamed to the `ollamacloud` stem (DESIGN decision #16 — names move, content regenerates).
     The `ollama` local rule carries no stems and lands with the rule-only coverage exemption; the first local-runtime fixture resolves it.
     (c) longer term, all local runtimes serving non-cloud models (ollama, lmstudio — models.dev already carries `lmstudio` as a provider — llama.cpp servers) may want a shared `local` provider rule, with the caveat that a local surface still carries its own vendor policy and can still be configured to proxy cloud endpoints — still deferred until a second local runtime is actually observed.
 16. **Fixture files are never retrospectively edited.**
     A committed fixture file's contents are an artifact of the run that wrote it: it is never appropriate to modify them after the fact.
     Renames/re-keying are fine (the filename is metadata — the fold mechanics rename), but content that is out of sync with the current rules is regenerated, not edited — the combo is added to the queue (a from-identity declaration or a from-capture re-run) and the worker writes the whole file fresh.
     Out-of-sync fixtures are fine to have in the meantime: the file's `meta.updated_at` acknowledges its age, and the staleness model re-works it on the next sweep.
17. **A drift repair extends parsing; it never drops a format still inside the version window.**
     Session-store, config-file, and env parsing must keep working for every format emitted by any harness version released within the staleness window (the 27-day default ≈ four weeks — the span of versions a user's running binary or a live capture can still come from).
     Concretely: when a harness renames or drops a field, the parser gains a second accepted shape — the zcode 3.14 repair accepts both role-bearing and role-absent rollout records and maps both the retired `builtin:zai-start-plan` and the renamed coding-plan provider keys; the 3.16 file rename (`model-io-sess_*` → `model-io-session_*`) keeps both filename shapes in the scan; it never switches to the new shape alone.
     An old shape may be retired only once no in-window release emits it, and until then the retired shape stays pinned by a test so a cleanup cannot silently strand it (the zcode rollout tests pin both sides of the 3.14 and 3.16 drift, and `zcodeProviderCanonical` is pinned for every in-window key spelling plus the never-guess pass-through).
18. **One rule per detection surface; a desktop/CLI pair is `<product>-desktop` / `<product>-cli`.**
     A harness rule names a detection surface, not a marketing name. When one product ships both a desktop app and a CLI whose detection differs, each surface gets its own rule and the pair carries explicit surface suffixes; a surface without a counterpart keeps the bare product name (`zed`, `autoclaw`, `zcode`), never a speculative `-desktop`.
     The GitHub Copilot pair predates this decision and is the current inconsistency: `copilot` (label "GitHub Copilot CLI") owns the bare product name while the desktop app is `github-copilot` (label "GitHub Copilot"). The intuitive spellings are accepted as variations in the meantime (`copilot-cli` / `copilot-desktop`), without changing the stable ids that agent ids, trailer emails, fixture stems, and site routes are built from.
     Renaming is deferred until a second desktop+CLI counterpart lands and confirms the pattern (e.g. Kilo Desktop / Kilo CLI); then all pairs migrate together in one coordinated break — canonical names `<product>-desktop`/`<product>-cli`, the old names retained as variations, renamed fixture stems (content regenerates per decision #16), and a documented old→new id map. Do not rename one pair ad hoc.

## test matrix: harnesses, providers, models

The committed fixture suite doubles as the integration test of the detection ladder.
This section pins the matrix policy — what gets a rule, a recipe, and a fixture — so contributors extend it without re-litigating scope.

- **Harness scope (coding harnesses only):** `cline`, `kimi`, `mmx`, `pi`, `qwen`, `kilo`, `omp`, `reasonix`, `crush`, `opencode`, `vibe`, `cursor`, `copilot`, `github-copilot`, `dsh`, `codewhale`, `minimax-code`, `freehand`.
  OpenCode is v2 only; the retired v1/`opencode2` surface is not part of the matrix.
  Claw / machine-control agents are out of scope.
  The Cline, Kilo, MiniMax Code, and Codex desktop clients are install-only; they join this list only when their own rules, detectors, and fixtures land.
  `goose` remains as a contributor-scope example fixture (kept, not extended).
  The remaining maintained CLIs (`claude`, `codex`, `grok`, `gemini`, `amp`, `roo`, `qoder`, `openhands`, `devin`, `droid`, `zencoder`, `kimchi`, `firebender`) are logged follow-ups in CONTRIBUTING.md's pending list, not in-scope until a contributor adds their rules.
- **Model policy:** open-weight/open-source models are preferred; free closed and popular closed models also get rules (detection must exceed the preferred set).
  `model_openness` is `open-source` | `open-weight` | `closed`, sourced from the HF card + LICENSE (or the provider's model page for closed models); the `model_{open,closed}_training` pair records what the model selection trains (model-intrinsic arrangements only, independent of the openness).
- **Provider policy:** zero-training or reciprocal-training providers are preferred.  Maintainer probing covers free combos of those plus the paid MiniMax subscription; anything beyond that is contributor scope via CONTRIBUTING.md.
  New free providers: OpenRouter, Groq, Cerebras, Z.ai, Kimi/Moonshot (training policies null until verified).
- **Controversy research:** the scandal/controversy research for ruled harnesses and providers lives in [research/scandals.md](./research/scandals.md) — the findings, the verdicts, and the mapping to rule flags; [research/README.md](./research/README.md) documents how to research, generate, and update it (the criterion, the batches, the judgement rules).
- **The training / setting / scandal deduction (the design lives in the 1788916141 plan; the vocabulary in the CONTRIBUTING deduction guidance):**
  Each entity resolves a closed axis through the six-rung ladder (worst case wins): `enforced` resolves active whatever the setting says (a settings artifact may only steer telemetry); an `enabled` setting resolves active whatever the training says (hard evidence beats a claim, including a false `never`); `disabled` resolves inactive; `never` with nothing readable resolves inactive; `opt-in`/`opt-out` with nothing readable resolve active (assume the toggle sits in the training branch); `NOASSERTION`/`null` resolve undeterminable (exit 9 — the nudge).
  A `{harness,provider}_reciprocity_scandal` flag fails its entity first (the fair-use purpose test: a taking that feeds weights that ship back is fair use — slide; a taking that feeds enclosure violates it — flag; see research/scandals.md).
  **The licence does not gate** — training, setting, and licence do not relate to each other (Grok Build is Apache-2.0 and still uploaded whole repositories): `harness_license` and `model_license` are information only, and the ladder applies to every harness.
  The harness setting (`harness_{open,closed}_setting`: `enabled | disabled | NOASSERTION | null`) is the instance state read from a local artifact (zcode's `optimizeAgentExperienceEnabled`; the cursor privacyMode is the unwired candidate).
  **Provider setting shortcoming:** provider-side data-use toggles are server-enforced account state, and no harness mirrors them locally (Cursor's `privacyCache` is the lone mirror, and its enum is undocumented) — so the provider axis resolves from its training alone, and a future `--query-remote` flag (out of scope; user consent per the no-network rule) would query the panel only when the training is `opt-in`/`opt-out` (the ambiguous cases).
  The three computed `{entity}_reciprocity` deductions (`true | false | null`) combine into the determination: any false → exit 10; else any null → exit 9; else exit 0.
- **Paid default:** MiniMax subscription. Subscriptions are preferred over pay-as-you-go (DeepSeek paid API is secondary; DeepSeek free combos use the free tier).
- **Global-settings rule:** never change a global harness/provider/model setting to make a fixture pass — use env/arg/scope flags only.
  `agent-detect` reads harness configs read-only and performs no config writes (nothing lands in a sandboxed HOME or anywhere else).
  Flag any needed global change instead.
- **Evidence-attribution rule:** raw/evidence are **review artifacts** — the mechanical evidence check was removed.
  Every detected dim's attribution is human + dev-agent review (capture review window + commit review of `outputs.raw`); the code no longer gates on it.
  Sources that can't serialize into a claim (custom database formats, e.g. kilo's sqlite session store) are logged follow-ups, never faked.
  Declared fixtures carry no OBSERVED evidence — their raw is the rule-derived source arrays (decision #9's declared raw), never an instance claim.
- **Cross-platform daemon control principle (decision #12):** one `fixtures/daemon.ctl` protocol for `pause`/`resume`/`stop`/`restart` across macOS/Linux/Windows — no per-platform signal doubles. `restart` (2026-09-20) drains like `stop`, then re-executes the daemon's own binary path with the original argv — the new-build pickup (`zig build dev` replaces the executable; POSIX exec keeps the pid, fds, and terminal, Windows spawns a copy with inherited stdio and exits).
  Ctrl+C stays the terminal graceful-stop shortcut; the daemon clears the control file after acting.
- **Refresh flavours:** every queue entry runs in one of two modes:
  - `from-identity` (resolve the declared identification from provided ids; declared, not observed; zero tokens; harness not required)
  - `from-capture` (launch the real harness so it runs `fixtures capture` in a live model session; token-consuming, user-confirmed only).
  **No mode flag → both entries are queued per candidate** (declared first by mode rank, capture upgrade after); exactly one flag → that mode only; both flags → exit 3.
  The fixture envelope is the per-channel object shape defined above ("per-platform fixtures").
  See CONTRIBUTING.md for installs and the probing runbook.
