# contributing

How to maintain `agent-detect` as an agent or human.
Read this when you need to *do* something — refresh a fixture, add a harness rule, add a model or provider rule, cut a release.
For the *why* behind the design, see [DESIGN.md](./DESIGN.md).

## when detection fails you

`agent-detect explain` names the failing entity, the ladder rung that fired, and the remediation actions; its `contribute-data` actions point here.
When you open that issue or PR, attach the evidence: run **`agent-detect found`** and attach its output (plus `agent-detect explain` when the failure is a determination, not a detection).
`found` is the observation trail — what the ladder actually saw on your machine — which is exactly what a rule addition or a detector fix needs; redacted and portable by construction.

## refresh a fixture

A fixture's state is split across per-channel files under `fixtures/from-identity/` and `fixtures/from-capture/` — each a whole self-contained `{ outputs, meta }` envelope (normative schema: `fixtures/fixture.d.ts`).
The **directory IS the channel**: the filename stem is the `<harness>-<provider>-<model>-<platform>` fixture id (e.g. `cline-clinepass-kimik3-darwin`), and `outputs` carries `identify` (the 20-field canonical object) plus `"trailer co-author"` and `"trailer assisted-by"` — and the introspection channels: `found` (renamed from `raw`; legacy files keep `raw` until their next sweep — the validator accepts both), `explain`, the dotted `.stderr` channels (`identify.stderr`, `explain.stderr` — newline-split line arrays, present only on states that print stderr), and the check-reciprocal pair (`"check-reciprocal"` — the stdout verdict string, present on the states that print stdout; `"check-reciprocal.stderr"` — same line-array convention, present on 9/10).
`meta` carries the ledger (`updated_at`, and for captures `harness_version`) and the invocation of record (`prompt_invocation`/`version_invocation`).
The binary is the only thing that writes fixtures — agents never hand-author them — and a from-capture file is written **only on a successful capture**: no meta-only stubs exist.
A stem present in both folders has both channels; channel presence = file existence.

`fixtures/index.json` is the committed state store — it holds only the **non-derivable** state (`queue` the filter-entry array, `invocations` the authored launch argv, `backlog` the actionable gaps + the `known_but_failed` failure memory), declared normatively in TypeScript at `fixtures/index.d.ts` (the source of truth for structure — unset optionals are omitted, never serialized as `null`), with the semantics in DESIGN.md "the state split".
**Invocations are the dev agent's signal** — authoring one says "rules/argv are ready for this combo to capture"; zig reads them only to handle pop and `--repair`.
Queue entries are **filter tuples** (dims, mode, the staleness criteria set, `free`) — only the daemon expands them into concrete candidates, one per poll.

The refresh flow uses three binaries/actions with strict role separation:

- **`agent-detect-dev fixtures daemon`** — runs OUTSIDE any agent session: it refuses to start in-session (env-marker + ancestry guard; see DESIGN.md "user-only daemon").
  Where the agent can spawn a detached process (Linux/macOS) the agent starts it itself, the harness env-marker variables unset; the user is asked to open it in a terminal only on environments where a detached spawn isn't available (Windows) — see "daemon launch: agent-started detached run".
  It is **pure**: every poll it refreshes the backlog from a folder scan, scans the queue-entry array (from-identity entries first), purges entries whose expansion has no remaining candidates anywhere, expands the first entry with remaining host-platform work (stamping `started_at` on its first work), and evaluates ONE candidate (`from-identity`: declared generation, zero tokens;
  `from-capture`: probe the invocation's `version_invocation` then launch the real harness session via its `prompt_invocation`;
  the worker runs in a fresh, empty OS temp dir as its cwd, with the store target pointed at the repo's fixtures dir via `AGENT_DETECT_FIXTURES_DIR`).
  It never writes fixture files outside pop processing and never inserts queue entries.
  Crash-resume derives from the fixture files — a capture that died with the daemon simply re-runs.
  Failed candidates damp for the daemon run (one attempt per candidate per run) and persist their redacted message in `known_but_failed` + `daemon.log`; pops never gate on failure.
  A failure we can reasonably expect to persist for the session skips at the coarsest level that covers it: an uninstalled harness (version probe failed) skips every combo; a provider that fails on auth/tokens (401/402/403, quota, credits) skips only its combos under that harness; a model with a likewise-persistent failure (not found, deprecated) skips only that provider+harness combo.
  The skips gate the capture universe alone — from-identity work never launches a harness binary — and they evaporate with the session (an install, a top-up, or a login is one daemon restart away).
- **`agent-detect-dev fixtures capture`** — runs *inside an agent* session;
  captures the current session into `fixtures/from-capture/<id>.json` (whole-file atomic write, written only on success; the invocation of record persists, the ledger stamps fresh) and clears the combo's `backlog.known_but_failed` entry.
  **Fixtures only** — a partial detection exits 8 with no file written (never writes `queue`).
- **`agent-detect-dev fixtures prompt`** — prints the capture prompt (what a harness session is asked to run).
  The daemon interpolates it into an invocation's `<prompt>` placeholder; a hand-run capture composes its launch around it: `pi --provider chutes --model <model> -p "$(agent-detect-dev fixtures prompt)"`.
- **`agent-detect-dev fixtures queue`** — **upsert only, no evaluation.**
  One queue entry per selected mode is stamped from the given dims and staleness flags; the daemon expands.
  `--repair` pops the backlog instead (see below).
- **`agent-detect-dev fixtures dequeue`** — **DELETE only.** Deletes the matching `queue` entries (by dims + the stamped staleness criteria); never touches fixture files.
- **`agent-detect-dev fixtures status`** — the derived snapshot: fixtured counts per folder, the backlog sets (it maintains them), feasible-unfixtured totals, stale/fresh breakdowns under the `--stale` composite.
  Run it whenever you need to discern what the fixture universe needs next.

The shared filters (at least one required for `queue`/`dequeue`): `--harness=H`, `--provider=P`, `--model=M`, `--platform=PLAT` constrain their dim to equality;
`--fixture=<h>-<p>-<m>-<plat>` is an exact 4-part id;
`--agent=<h>-<p>-<m>` sets h-p-m (platform may be added with `--platform=`).
Dim filters compose (AND) with the staleness flags and `--free`/`--paid` below.
(There are no `--no-*` flags — an unset dim is expressed by simply omitting it.)

The **refresh modes** (`--from-identity` / `--from-capture`) select the worker.
No mode flag → **both** entries are queued per candidate (the declared pass first, then the capture upgrade).
Both flags together → exit 3.
`dequeue` filters by the stored mode the same way (no flag → all modes).

The **staleness family** (shared by `queue`/`dequeue`) is **pure enqueue** (or pure row filter for dequeue — a criteria-set comparison, never a probe at queue time).
An entry carries a **set** of criteria; a candidate is stale iff ANY carried criterion says stale; absent evidence ⇒ stale:
- `--stale-by-output` — the two channel files' `outputs.identify` are not both present and deep-equal (a missing channel counts stale).
- `--stale-by-days=N` / `--stale-by-hours=N` / `--stale-by-minutes=N` — mode-scoped age of `meta.updated_at` (the entry stores MINUTES).
- `--stale-by-harness-version` — the capture file's `meta.harness_version` differs from a live `version_invocation` probe (a harness upgrade re-captures without waiting for an age threshold).
- `--stale-by-invocation` — the capture file's recorded `meta.prompt_invocation` is missing or differs from the latest one in index.json's `invocations` table (an updated invocation re-captures).
- `--stale` — the composite: output OR days=27 OR harness-version OR detect-version OR invocation.
  **Defaulted on**: a queue upsert with no staleness flags carries the full composite.
  An explicit `--stale-*` forms the criteria set alone; `--stale` plus an explicit `--stale-*` overwrites just that composite component (`--stale --stale-by-days=0`, `--stale --stale-by-days=999999999`).
- `--refresh` — carry NO criteria: every candidate is worked regardless of freshness. Conflicts with `--stale` and every `--stale-*` (exit 3).
- `--free` / `--paid` — membership in the free-models grid `fixtures/map-provider-model-freeprovidermodel.csv` (the source of truth for free models;
  the zig store code reads this grid at expansion time, along with the feasibility grids `map-harness-provider-harnessprovider.csv` and `map-provider-model-providermodel.csv`).

Dequeue defaulting mirrors queue: a bare dims-only dequeue matches exactly the entry a bare upsert created (the composite); `--refresh` matches criteria-less entries.

**`--repair`** (on `fixtures queue`) pops the backlog and re-queues the now-actionable items against the current rule tables and grids: an `unknown_invocations` id that now has an invocation of record (a store table entry or the file's own `meta.prompt_invocation`) → removed + a targeted `--fixture=<id>` from-capture entry;
an unknown harness/provider/model slug that a new rule made resolvable → removed + a from-identity entry filtered on that dim;
the unfixtured (feasible grid combos with no fixture) → one from-identity entry over the feasible universe, honoring dims filters.
Items still unresolvable or still invocation-less stay in the backlog; run `fixtures status` to see what remains and why.

To refresh one fixture end-to-end:

1. Start the daemon — the agent launches it detached where the platform allows: Linux one-shot below, macOS `scripts/launch-daemon-macos.sh start`, and only Windows needs the user to open a terminal.
   ```sh
   ./zig-out/bin/agent-detect-dev fixtures daemon
   ```
2. Queue the work (from the user's terminal or an agent session — enqueue is pure):
   ```sh
   ./zig-out/bin/agent-detect-dev fixtures queue \
     --harness=<harness_id> \
     --provider=<provider_id> \
     --model=<model_id> \
     --platform=darwin
   ```
   With no staleness flag this carries the full `--stale` composite; re-assert the SAME flags when refreshing (the criteria set is part of the dedupe identity).
3. The daemon expands the queue entry and evaluates candidates one per poll: the `from-identity` pass writes the declared `from-identity/<id>.json` (zero tokens), and the `from-capture` pass launches the harness headlessly via the file's `prompt_invocation` so it runs `fixtures capture` inside a live model session (token-consuming — announce with the pre-capture review window and confirm with the user first).

For batch refreshes: `fixtures queue --stale-by-days=0` re-queues everything past its declared date (date staleness covers binary drift); `fixtures queue --refresh` re-evaluates a whole filter unconditionally.
A bare dims-only queue command (`fixtures queue --harness=cline --from-identity`) sweeps every fixtured-or-feasible combo matching those dims under the composite criteria.
Failed candidates are damped for the daemon run and remembered in `backlog.known_but_failed` — pops never gate on failure, so a re-assert of the entry (or `--repair`) retries them;
fix the cause first and the next success clears the entry.

### common expected failures when refreshing

Queue jobs run in two modes with different failure surfaces.
The `from-identity` worker resolves declared identification from provided ids — a failure there is a **rule-table bug** (unknown dims, malformed combo), surfaced as `daemon: from-identity failed for <combo>` with the failure remembered in `backlog.known_but_failed` + `daemon.log`.
Fix the rules and re-queue.

Account-level failures — **credits depleted** (insufficient balance / credits error in the worker stderr), **rate limit encountered** (`429` / "too many requests" — back off, do not retry in a tight loop), **upgraded plan required** (`401`/`403`, "upgrade your plan") — are only reachable on `from-capture` jobs (the real harness session talks to the provider).
Treat those as **environment-level failures**, not detection bugs: resolve the account condition, then re-assert the queue entry (or `fixtures queue --refresh` for a forced pass).
A `from-capture` failure (timeout / nonzero exit / post-check fail / detection-partial exit 8) records a redacted message in `backlog.known_but_failed` and damps the candidate for that daemon run — no spin.
An uninstalled harness (no `version_invocation` or the probe exits nonzero) records "harness unavailable".
A `from-capture` job launches a real model session and consumes tokens (free-tier quota or subscription) — confirm with the user first; a hand-run `fixtures capture` consumes that session's tokens.

### cross-device runbook

The store and the fixture files sync across hosts via git.
Only the matching platform's daemon expands a candidate (`platform = the entry's or the host's`), so a `platform='darwin'` entry is never worked on Windows — the entry simply stays queued there until a darwin daemon finishes it:

1. On host A (e.g. macOS): run the daemon, let the platform's work drain, then commit index.json + fixture files (single-writer workflow — pull before daemon, commit after).
2. On host B (e.g. Windows): `git pull`, `pwsh scripts/zig.ps1 build dev`, run the daemon — it works only the host-platform candidates that remain.
3. Failed candidates retry on the host that can reach the harness (re-assert the entry or use `--repair`).

Bring a new host's harnesses up once before its first daemon run: `pwsh scripts/install-harnesses.ps1 -Check` shows what is missing, the same script installs it, and `scripts/sync-harness-configs.ps1` (run from any host; it prompts for the target) ships the config/auth state across — see "per-harness install" and "per-harness config locations" above.

### committed-store hygiene

`fixtures/index.json` is **committed** with each landing (it is the cross-host work queue + failure memory).
Never commit `index.json.lock` / `index.json.tmp` or the daemon files (`daemon.log`, `daemon.ctl`) — they are gitignored.
The store is quiet by design — the per-channel fixture files carry the fixture state, so the store only changes when the queue/backlog/failure tables change.
The dev agent reads `backlog.known_but_failed` + `daemon.log` + `fixtures status` to review regeneration completeness; purging fixture files is user discretion.

## minimal invocation (authored invocations)

Authored `prompt_invocation` entries carry only the arguments **necessary** to pin harness + provider + model and run the capture prompt.
Extra flags that merely alter runtime behaviour (e.g. cline's `--thinking <level>`) are **dropped unless documented as necessary** by the harness for the invocation to work headlessly. Token-saving reasoning controls are the one launch-time exception: the capture runner and dev daemon inject cline `--thinking none`, pi/omp `--thinking off`, freehand `--effort low`, reasonix `--effort low`, vibe `--thinking off`, copilot `--reasoning-effort none`, hermes `--reasoning none` and claude `--effort low` immediately after argv[0]; goose gets `GOOSE_THINKING_EFFORT=none` in its child env. They are never written into the invocation of record or fixture meta, so `--stale-by-invocation` does not fire. Harnesses without a documented safe control (opencode, kimi-code, qwen, kilo, crush, dsh, codewhale, minimax-code, mmx, cursor) are left alone.
Permission / approval flags (`--auto-approve`, `--auto`, `--allow-all`, `--permission-mode bypassPermissions`, `--non-interactive`) are necessary — a headless session cannot answer interactive prompts.
Prompt-passing flags (`-p`, `--prompt`, `--message`, `run`/`text` subcommands) are the invocation's spine; for a TUI harness that blocks headless, the non-interactive prompt form is necessary (omp's `omp -p --model <provider>/<model> <prompt>` is exactly this).
When you author an invocation, audit it against this policy; `fixtures status` + `git diff fixtures/` keeps the drift visible.

## test matrix: harnesses, providers, models

The committed fixtures double as the integration test of the detection ladder.
The matrix **policy** — harness scope, model/provider policy, the paid default, the global-settings rule, evidence attribution — lives in DESIGN.md "test matrix"; the install scripts and the config-location table below are the what-to-do side.
The matrix itself is the union of the two channel folders' filename stems (`fixtures/from-identity/` + `fixtures/from-capture/`) — one fixture id per `agent_id`-per-platform, the capture files carrying the invocation of record (`meta.prompt_invocation`/`meta.version_invocation`) — expanded by the daemon from queue entries and captured per platform, plus the authored `invocations` table.

### per-harness install

`scripts/install-harnesses.ps1` (PowerShell 7.6+, macOS / Linux / Windows — one script, one registry) installs the matrix harnesses, so there is no install table here anymore — the script is the registry.
Run it without flags for the interactive flow: every harness renders, a missing one offering an `install` radio and an installed one `upgrade` / `uninstall` radios (a hybrid: at most one set per row, none required) — each chosen action then walks its method menu, and nothing runs before you confirm.
Add `-Yes` (or run under `CI=true`) for the non-interactive flow the CI daemon runner uses: every missing harness installs through its first available method, and the exit code reports failures.
Add `-Upgrade` to refresh only the harnesses already installed, each through its first available method; missing harnesses are reported and skipped (`-Upgrade` cannot be combined with `-Check` or `-List`). `-Uninstall` removes selected harnesses non-interactively; casks use `brew uninstall --zap`, Codewhale runs its own `--purge-data` first, and Hermes uses `hermes uninstall --full --yes`. `-PurgeData` additionally deletes the harness's config/cache/session directories (destructive) — including Windows AppData locations and Scoop persist data — and still purges selected harnesses whose binaries are already gone; `-DryRun` prints the whole uninstall + purge plan without changing anything. Deprecated harnesses can be kept as uninstall-only rows so install lists stay clean while removal still works; Cursor CLI is the first such row.

The method order is policy:

- Windows: scoop before winget before the app store; npm before custom installers. Exception: OpenCode Desktop uses the official direct NSIS installer (`exe`) only, never Scoop - the app self-updates into `%LOCALAPPDATA%\Programs\ai.opencode.desktop` and leaves a Scoop copy stale and duplicated.
- macOS: homebrew before npm for the harnesses with a native tap; custom installers last.
- Linux: npm before anything; soar appimages before flatpak (both wait for verified package ids in the registry); custom installers last.
- A method whose tool is missing prompts before installing that tool (`soar`, `brew`, `uv` have scripted bootstraps); declining or failing to add it falls through to the row's next method. Non-interactive runs bootstrap without a prompt.
- npm itself may sit behind the maintainer's `node-env` wrapper (a dorothy command exposing a node.js environment): when plain `npm` is not on `PATH`, the script routes every npm invocation through `node-env -- npm ...`.
- Installers may place binaries in `XDG_BIN_HOME` (default `~/.local/bin`) or the npm global prefix bin (behind `node-env` when plain npm is off `PATH`): the probe resolves `PATH`, then both directories, and reports where an off-`PATH` binary lives.

`-Check` probes every harness binary (`<probe> --version`) and prints the installed/missing state without installing anything - the first thing to run on a new host when the daemon records "harness unavailable". It also resolves desktop apps on macOS across every mounted volume's `Applications` folder (not just `/Applications`) and on Windows from their install paths (including Cline Desktop, Kilo Desktop, and both OpenCode Desktop layouts: the legacy Electron desktop and Rune), and reports their install source - Homebrew cask (token and version), Mac App Store, Scoop package, official Windows installer, or manual/direct download. On Windows it expands Scoop `scoop\apps\opencode-desktop\<version>` paths as well as the direct `LOCALAPPDATA\Programs\ai.opencode.desktop` install, reads the app's `opencode-cli.version` for the real release version, and lists every installed copy separately; `-Check` and `-Apps` print a warning when a desktop app has multiple installed copies so duplicate versions are visible. A missing CLI whose desktop app is present counts as installed, with the matched app path shown. `-Apps` lists only the detected apps with their source, and `-List` prints the bundle-id/name and Windows path match patterns. `-Uninstall` stops the app's running processes, runs the Windows desktop uninstaller (Cline's NSIS uninstaller, Kilo's Squirrel `Update.exe --uninstall`), and removes leftover install files.
The registry (probe binary, per-platform methods, package names, custom installers) lives in the script; add a harness when its rule lands (the `codex` and `chatgpt` rows are install-only: `codex` ahead of its pending rule, `chatgpt` for the retired Codex app's ChatGPT successor).

The registry is CLI-first. Cursor CLI (`cursor-agent`) is deprecated into the Grok Build TUI: its install row was replaced with an uninstall-only row, while its rule, fixtures/index entries and desktop-app detection stay, and capture runs blacklist it. The Cline, Kilo, and MiniMax Code desktop clients are separate products: Cline Desktop is the `cline-app` cask, MiniMax Code Desktop is `minimax-ai/tap/minimax-code` (pass `--language=en` for the overseas build), and Kilo Desktop has no cask (install its official DMG only with an explicit decision).

`opencode-desktop` is an install-only row (its detection rule has not landed) covering macOS (`opencode-desktop` cask), Windows (official NSIS installer, `/S`), and Linux. On Windows the official direct installer is the sole supported method: do not install OpenCode Desktop through Scoop or another package manager, because the app's built-in updater installs new versions into `%LOCALAPPDATA%\Programs\ai.opencode.desktop` outside the package manager; a pre-existing Scoop copy stays at its old version and creates a second install/taskbar entry with its own client state. Linux installs the official rolling AppImage URL through `soar` (bootstrapping soar on prompt when absent) and falls back to the official `.rpm` when soar cannot be added; a direct URL has no soar update feed, so upgrades re-install from the rolling alias with `--force` and the app's own updater keeps the AppImage current in place. The Linux probes are `opencode-desktop-linux` (soar symlink) and `ai.opencode` (rpm alternative).

The Codex desktop app is the exception: its standalone app is retired and now ships inside the ChatGPT desktop app, so the registry carries an install-only `chatgpt` row with real app detection — `/Applications/ChatGPT.app` on macOS (via the `chatgpt` cask), the `OpenAI.Codex` MSIX on Windows (via winget `OpenAI.ChatGPT`), and the `chatgpt` package on Linux (preview; manual `.deb` / `.rpm` / Arch install). The old `codex-app` cask is Homebrew-deprecated (2027-07-12). `OpenAI.Codex` is the CLI, `OpenAI.ChatGPT` is the app, and the CLI remains the separate `codex` row (`codex` cask on macOS, scoop `codex` / winget `OpenAI.Codex` / npm `@openai/codex`). The desktop apps do not join detection until their own rules, detectors, and fixtures land.
`minimax-code`'s npm install carries an explicit two-package `--allow-scripts=@minimax-ai/code,better-sqlite3` allow-list because the optional native SQLite dependency needs its build script; no other harness gets lifecycle scripts.

### CI bootstrap and weekly captures

`scripts/lib/harness-keys.ps1` loads the OpenRouter key (`OPENROUTER_KEY` / `OPENROUTER_API_KEY`) from `.dev.vars` locally (gitignored) or `OPENROUTER_API_KEY` from GitHub Secrets in CI; OpenCode no longer has a static key — CI exchanges its OIDC token for a one-hour `OPENCODE_API_KEY` via `https://opencode.ai/console/auth/oauth/token`. Keys are injected as process environment only and never printed or persisted; the config fallback writes the value only into the target provider's own slot. `scripts/harnesses.ps1 keys` reports loaded key names. `.dev.vars` remains supported for ad-hoc test setups but carries only the OpenRouter key.

`scripts/harness-providers.ps1` is the single maintainer tool for this surface, with `-Action plan|targets|configure|capture|identity`. `capture` is the daemon-less sweep: it walks every invocation of record, keeps only tuples in `fixtures/index-data.json → provider_map_to_free_models` with `-Free`, and launches each through `agent-detect-dev fixtures capture` in a real session; `-MaxCaptures` caps spend. `targets` prints the comma-separated harness ids with matching invocations for the selected filters (used by CI to install only the harnesses it will capture). `identity` regenerates the from-identity declarations from the existing rule tables — it discovers nothing new, so CI skips it. `plan` previews bootstraps, `configure` writes config with an exact `-Model`. The daemon guard is not involved — no daemon runs in CI or inside an agent session.

`-Action plan` derives harness targets from the registry/free grid (no hardcoded purge list), reports deprecated Cursor CLI as `[blacklist]`, config-sourced combos as skipped and uninvoked harnesses as `[none]`. `-Action configure` edits only each target provider's own entry and writes the supplied key value into that provider's key slot (never logged or printed); it has no default model, and `-Apply` requires an exact free `-Model`. It warns outside CI; Qwen is excluded in CI (no OpenRouter model auto-fetch); Codex/ChatGPT, Copilot/GitHub Copilot, Claude and dsh are reported unsupported. During `capture`, pinned argv/env is authoritative and config-sourced combos call `-Action configure -Model <exact-provider/model>` immediately before launch. There is no fixed model env step.

`.github/workflows/harness-captures.yml` runs weekly (Sunday 04:00 UTC) and on demand. The `capture` job runs on macOS/Linux/Windows with the latest Node.js/npm and the pinned Zig: it installs only the CLI harnesses that platform's free sweep will capture (never desktop apps), reports the OpenRouter key's documented spend limits and free-model daily request counter (`GET /api/v1/key`, which resets at UTC midnight), then runs a full free-model sweep — every `opencode` (OpenCode Console) and `openrouter` free invocation across the CI harnesses, with config applied per combo by the capture runner — and finishes with the index check. OpenCode Go is excluded in CI because the CI account's OIDC workspace has no OpenCode Go subscription (`opencodego` remains available to local captures). Each platform packages its fixture diff and capture logs as a persistent artifact. The `publish` job downloads all three artifacts, applies the patches to one tree, rechecks the index, runs the fixture tests (`zig build test`), uses `opencode` to write the PR body, commits with a generated `Co-authored-by:` trailer, and opens a **single** PR with the combined result. Secrets are injected as environment only; no key value is committed or written to a file.

### per-harness config locations

Where each harness keeps the config and session state that `identify` reads (read-only), that a capture exercises, and that `scripts/sync-harness-configs.ps1` ships between hosts.
Paths are `$HOME`-relative; the Windows variants follow each harness's own platform split.

| harness    | config                                                                       | session store / data                                                                 |
| ---------- | ---------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| cline      | `~/.cline/data/settings/providers.json`                                       | —                                                                                     |
| codewhale  | `~/.codewhale/config.toml` (`CODEWHALE_CONFIG_PATH` overrides)                 | `~/.codewhale/sessions/<id>.json` (`metadata.model` / `metadata.model_provider`)        |
| copilot    | —                                                                             | `~/.copilot/data.db`                                                                   |
| crush      | `~/.local/share/crush/crush.json` (Windows: `%LOCALAPPDATA%\Crush\crush.json`) | `<project>/.crush/crush.db` (project-local)                                            |
| dsh        | `$DSH_HOME/settings.yaml` (default `~/.dsh`)                                   | `$DSH_HOME/sessions/--<cwd>--/<id>/session.vN.jsonl.zstd` (`request/header` → provider/model) |
| goose      | `~/.config/goose/config.yaml` (Windows: `%APPDATA%\Block\goose\config\config.yaml`) | —                                                                                 |
| hermes     | `$HERMES_HOME` (default `~/.hermes`): `config.yaml`                            | `$HERMES_HOME/state.db` (`profiles/<profile>/state.db` under a non-default `HERMES_PROFILE`) |
| kilo       | —                                                                             | `~/.local/share/kilo/kilo.db`                                                          |
| kimi-code  | `~/.kimi-code/config.toml` (binary `~/.kimi-code/bin/kimi`)                    | —                                                                                      |
| minimax-code | `~/.minimax/config.yaml` (`$MINIMAX_DATA_DIR`/`$MAVIS_DATA_DIR` override)     | `~/.minimax/v2/sqlite/runtime-state.sqlite` (`local_runtime_sessions.record_json`)      |
| mmx        | `~/.mmx/config.json`                                                           | —                                                                                      |
| omp        | `~/.omp/agent/config.yml`                                                      | —                                                                                      |
| opencode   | —                                                                             | `~/.local/share/opencode/opencode.db`                                                  |
| pi         | `~/.pi/agent/settings.json`                                                    | —                                                                                      |
| qwen       | `~/.qwen/settings.json`                                                        | —                                                                                      |
| reasonix   | `~/.reasonix/config.toml`                                                      | —                                                                                      |
| vibe       | `~/.vibe/config.toml`                                                          | —                                                                                      |
| zcode      | `~/.zcode/v2/config.json` (custom providers), `~/.zcode/v2/setting.json` (family + the training toggle) | rollouts under `~/.zcode/`                                              |

`cursor` keeps no model config on disk (`~/.cursor/cli-config.json` carries only an unwired privacy candidate signal; the model arrives via `CURSOR_MODEL`), and `autoclaw` reads env/state only.
`scripts/sync-harness-configs.ps1` ships the table's directories to another host over ssh from any pwsh host (macOS, Linux, Windows): run it without arguments and it prompts for the target hostname, the username there, and the target platform — linux / macos take the same HOME-relative paths, windows follows the harnesses' own split (crush to `LOCALAPPDATA`, goose to `APPDATA`, both probed over ssh; a windows target needs an ssh server and rsync on `PATH`). Dry-run by default, `-Apply` to transfer, never deletes on the destination — the config/auth setup for a new daemon host short of the keychain/credential-manager logins (those need a one-time re-login per harness).

### provider model discovery (three sources)

When adding a new provider, enumerate its models from three sources and record the outcome in the reference grids (see "committed-store hygiene"):

1. **Provider's own API** — OpenAI-compatible endpoints generally expose `GET {base_url}/models` unauthenticated, e.g. `curl -s https://llm.chutes.ai/v1/models | jq -r '.data[].id'` (14 TEE-stamped ids) or `curl -s https://opencode.ai/zen/go/v1/models | jq -r '.data[].id'` (33 ids).
2. **OpenRouter** — `GET /api/v1/models` (`hugging_face_id` + `supported_parameters`), and for per-provider availability `GET /api/v1/models/<id>/endpoints`, which lists the serving providers of a model (e.g. `qwen/qwen3.8-27b` → Chutes, AkashML, Phala, …).
3. **Harness surface** — the harness's own provider/model commands and config: `kimi provider list [--json]`, the `[models."<provider>/<id>"]` sections of `~/.kimi-code/config.toml`, `kimi provider catalog` (models.dev registry import).

Keep only models suitable for coding — the evergreen set's tool-calling constraint (`supported_parameters` contains `tools`) is the documented filter.

### probing the grids before a daemon batch (dev agent runbook)

The grids define the feasible universe — everything the daemon will declare and capture.
Stale grids send the daemon at dead combos (or miss new ones), so **refresh both grids before queueing a large batch**.
Both probes are zero-token local work:

1. **Providers per harness** → `map-harness-provider-harnessprovider.csv` (one row per harness; a non-`-` cell means the harness can reach that provider).
   For each harness rule's binary, enumerate its provider catalog with the harness's own discovery surface — e.g. `pi auth list` / `pi --list-providers`, `omp`'s per-provider `models.db`, `opencode`'s config, `kimi`/`cline`/`crush` config files, `goose config`, `qwen`/`copilot`/`cursor-agent` auth state.
   Record every provider the harness can actually reach on this host AND the providers documented by the harness itself (a provider the harness supports but this host has no account for is still feasible — the capture failure is the account signal, not a feasibility signal).
   Remove cells for providers the harness no longer supports (e.g. an extension was uninstalled).
2. **Models per harness-provider pair** → `map-provider-model-providermodel.csv` (cell = that provider's served model-id string, as the harness spells it).
   For each (harness, provider) pair from step 1, enumerate the model catalog — `pi --provider <p> --list-models`, the harness's models command, or its config/catalog files.
   The cell must be the exact string the invocation's `--model`/config expects (the capture post-check pins the combo, so a wrong spelling surfaces as a known_but_failed mismatch).
3. **Cross-check** the free axis (`map-provider-model-freeprovidermodel.csv`) against the refreshed model catalog (free ids still free; new free ids added), and the evergreen snapshots (see below).
4. **Commit the grids, then** queue the batch (`fixtures queue`) and start the daemon.
   `fixtures status` before and after: the feasible-unfixtured total is the batch size you are about to create.

Harness catalog commands drift between versions — verify each harness's discovery surface against `--help` before trusting a scripted probe, and prefer the harness's own output over web catalogs.

Build commands below use `./scripts/zig` on Unix; on Windows use `pwsh scripts/zig.ps1` (or `scripts\zig.cmd`) with the same arguments.
The wrapper installs the `minimum_zig_version` toolchain into the gitignored `vendor/zig/` on first use and always runs that copy, so local builds and CI share one compiler.

The default native `./scripts/zig build` also links the installed released binary into the developer's bin directory: `XDG_BIN_HOME` when set and non-empty, otherwise `~/.local/bin` on Unix or `%USERPROFILE%\.local\bin` on Windows. It creates the directory when needed and never overwrites an existing entry (a regular file, directory, symlink, or dangling symlink): an existing installed `agent-detect` — from Homebrew or any other installer — keeps precedence, and the local link is skipped. To use the local build instead, remove that entry or point `XDG_BIN_HOME` at a directory earlier on `PATH`. `zig build test`, `zig build dist`, cross-target builds (`-Dtarget=...`), and `zig build dev` do not touch this directory; Windows users without Developer Mode or administrator rights get a warning naming the `mklink` command instead of a failed build. `./scripts/test-local-bin-symlink.sh` covers these cases.

The maintainer probes the free combos + the MiniMax subscription:

```sh
./scripts/zig build dev
./zig-out/bin/agent-detect-dev fixtures queue   # both modes, the whole default universe; pure enqueue, zero tokens
./zig-out/bin/agent-detect-dev fixtures daemon --write-log
```

The daemon scans entries in order `from-identity` → `from-capture` (declared work first, capture upgrades after) and captures each candidate to `fixtures/<id>-<platform>.json`.
Review each fixture's evidence claims as they land.
Contributors add other combos (rules → store rows → captures on their platform):

- `--from-identity` — declared-only population: the harness is not installed or won't run. Zero tokens; the fixture is declared, not observed.
- `--from-capture` — real re-captures only (token-consuming, user-confirmed).

A bulk/maintenance model addition (a sweep, expanding a harness across a batch of providers, or a free-catalog import) adds a model only when it clears the evergreen model set (top 100 weekly models from OpenRouter's models API, filtered to models that support tool calling: `supported_parameters` contains `tools`) — the policy is DESIGN.md decision #13 and the tracked set is `fixtures/evergreen-models.json`, regenerated from OpenRouter alone as part of maintenance (no CI task; see DESIGN.md #13 for the dropped alternative sources).
This does not apply retroactively to models already in the matrix, and it does not apply to an individual addition a user explicitly needs.
The gate is on additions only — a supported model is dropped when the harness or provider whose addition made it supported no longer offers it, never merely because it fell out of the evergreen set (someone is using agent-detect for the added dim).
Observed-but-unadded ids (the non-evergreen remainder of a provider catalog) are recorded in `fixtures/map-provider-model-providermodel.csv`.
Free-vs-paid only decides whether a free launch/capture is attached — query the harness's own model catalog first (e.g. omp's `~/.omp/agent/models.db` per-provider `cost`: input==0 → free);
OpenRouter's `/api/v1/models` (explicit `:free` ids + `pricing`) and artificialanalysis.ai (per-model price) are the cross-checks.
Name variations across services (`:free` vs `-free`, release stamps like `-0731`, reasoning-effort suffixes) are coalesced into one canonical model per family and recorded as variations on the recipe — never added as duplicates (the CLI-side alias resolution is the "alias conventions" section below).

As part of maintenance, regenerate the tracked evergreen snapshots from OpenRouter (top 100 weekly tool-calling-capable models, and the available providers) with authenticated calls:

```sh
curl -s -H "Authorization: Bearer $OPENROUTER_API_KEY" \
  "https://openrouter.ai/api/v1/models?sort=top-weekly&limit=100" \
  | jq '[.data[] | select((.supported_parameters // []) | index("tools"))]' \
  > fixtures/evergreen-models.json

curl -s -H "Authorization: Bearer $OPENROUTER_API_KEY" \
  "https://openrouter.ai/api/v1/providers" \
  | jq '.data' \
  > fixtures/evergreen-providers.json
```

(The authenticated calls above are canonical; an unauthenticated request returns the same public ranking when no key is available.)

Three reference grids complement the snapshots, all read by the zig program at expansion time.
The two **feasibility grids** are load-bearing: a pair is feasible iff its cell is present and not `-`, and the feasible-unfixtured universe (grid cross-product minus the fixtured stems) is what from-identity can declare — so keep them in sync with the fixture universe (append the provider's row alongside each catalog enumeration; `fixtures status` + the migration audit flag drift):
`fixtures/map-provider-model-providermodel.csv` (rows = provider alphanumeric ids, columns = model alphanumeric ids, cell = that provider's served model-id string or `-`) and `fixtures/map-harness-provider-harnessprovider.csv` (rows = harness ids, columns = provider ids, cell = the harness's provider-id string or `-`).
The third is the free axis: `fixtures/map-provider-model-freeprovidermodel.csv` — the SOURCE OF TRUTH for free models (replacing the retired `free_provider_to_model` store table).
It is SPARSE: rows only for providers with ≥1 free model, columns only for models that are free at some provider, cell = that provider's free model-id string, `-` otherwise.

### monitoring + control runbook

Run the daemon with `fixtures daemon --write-log` (log: `fixtures/daemon.log`) and poll that log at ~1s — the daemon writes a status heartbeat every ~1s (0.25s while the from-identity fast path drains — identity work is zero-token and paces at 0.25s per declaration, ignoring `--poll-seconds`), faster than the iteration delays.
The startup banner prints the daemon's own `process id` (how you kill it or tell two instances' log streams apart) and the resolved `git identity` — the `github.username` the blocklist keys on; an unset identity prints with a ⚠ (the blocklist gates nothing on that host, and the banner says so instead of staying silent) — each `from-capture` announces its `worker pid` and a `worker log` path, and the worker's stdout is teed to the log live (`worker: ` prefix) so a capture can be followed while it runs.
The daemon also logs the exact spawn command (quoted argv) under a fresh, empty OS temp-dir cwd per capture (the worker's `<project>`; see DESIGN.md "capture workers").
The worker's stderr goes to `fixtures/tmp/<fixture-id>.worker.log` (tail it while the capture runs);
on failure the daemon reads the stdout tail and the worker-log tail into the `known_but_failed` record, so a failure line always says what the worker actually saw.

**One daemon per host.**
Always close the previous instance (task / launch agent / terminal run) before starting a new one — a second daemon double-drains the queue and interleaves the same `daemon.log`.
A hung daemon does not answer `daemon.ctl`; kill it by the pid from the banner, and kill any orphaned capture workers left behind (`Get-CimInstance Win32_Process | Where-Object CommandLine -match "fixtures capture"`).
The common hang class is closed by design: the timeout watchdog kills the worker's whole process tree (Windows `taskkill /F /T`), so an orphaned grandchild holding the stdout pipe can no longer survive the kill (DESIGN.md "capture workers").
Pacing: `from-identity` jobs process at ~0.25s intervals (zero-token work ignores `--poll-seconds`); each `from-capture` is announced ~15s ahead (`--capture-review-seconds=N`, cancellable) and followed by a ~15s review pause; the empty queue and capture paths poll at `--poll-seconds` (default 5).
Control is the same on macOS/Linux/Windows:

```sh
printf 'pause\n'    > fixtures/daemon.ctl   # pause: finish in-flight, then no new pops
printf 'resume\n'   > fixtures/daemon.ctl   # resume
printf 'stop\n'     > fixtures/daemon.ctl   # stop after the in-flight job
printf 'restart\n'  > fixtures/daemon.ctl   # finish in-flight, then reboot onto the current build
```

The daemon checks the file every ~1s and clears it after acting; Ctrl+C in the daemon terminal is the graceful-stop shortcut.
`restart` is the new-build pickup: run `./scripts/zig build dev`, then write `restart` — the daemon finishes its in-flight work and re-executes its own binary path with the same flags (POSIX keeps the pid, fds, and terminal; Windows spawns a copy with inherited stdio and exits).

### daemon launch: agent-started detached run (Linux one-shot)

Where the platform allows a detached spawn, the AGENT starts the daemon itself and only asks the user on environments where it can't (Windows) — see DESIGN.md "user-only daemon" for the policy.
The guard stays legitimately satisfied: `setsid` re-parents the process to init (the ancestry scan sees no agent), and the launch unsets every harness rule's `env_markers` variable (the env scan sees none).

```sh
cd /abs/path/to/agent-detect
setsid env -u ZCODE_APP_VERSION -u ZCODE_BASE_URL …<one -u per marker>… \
  ./zig-out/bin/agent-detect-dev fixtures daemon --write-log >> fixtures/daemon.log 2>&1 < /dev/null &
```

The marker set is the union of the rules' `env_markers` arrays in `src/lib/rules.zig`; the guard's refusal message names any marker the launch missed — add its `-u` and relaunch.
Everything else stays the real user environment (PATH, HOME, provider keys) — the from-capture workers need it.
A detached daemon has no Ctrl+C: stop it via `printf 'stop\n' > fixtures/daemon.ctl`.
One daemon per host still applies.

### daemon launch: macOS LaunchAgent bootstrap (macOS-only, no sudo)

The daemon is user-only in the session sense: it refuses to start when an env marker is set or an ancestor process matches a harness agent, so it must run as a plain user process with a clean ancestry and a marker-free environment (each launch recipe below provides both).
A terminal run is the universal baseline; on macOS the daemon can instead be registered per-user via `launchctl bootstrap` (no sudo, survives the terminal closing, restarts after a crash).
The checkout ships the lifecycle wrapper:

```sh
scripts/launch-daemon-macos.sh start      # write the plist + bootstrap (one daemon per host)
scripts/launch-daemon-macos.sh status
scripts/launch-daemon-macos.sh stop       # unload + disable automatic login start
scripts/launch-daemon-macos.sh restart
scripts/launch-daemon-macos.sh logs
scripts/launch-daemon-macos.sh uninstall
```

It writes `~/Library/LaunchAgents/com.agent-detect.fixtures.plist`, preserves the invoking shell's `PATH` (the harness binaries need it), sets `HOME`, and uses `KeepAlive` `SuccessfulExit=false` so a clean `daemon.ctl stop` stays stopped while a crash restarts. The manual plist below is the same recipe:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.agent-detect.fixtures</string>
  <key>ProgramArguments</key>
  <array>
    <string>/abs/path/to/zig-out/bin/agent-detect-dev</string>
    <string>fixtures</string>
    <string>daemon</string>
    <string>--write-log</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/abs/path/to/harness/bin:/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin</string>
  </dict>
  <key>WorkingDirectory</key><string>/abs/path/to/repo</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key><false/>
  </dict>
  <key>ThrottleInterval</key><integer>10</integer>
</dict>
</plist>
```

`EnvironmentVariables.PATH` is **required** for `from-capture` jobs: launchd does not inherit your shell PATH, and the daemon spawns harness binaries by bare name (e.g. `cline`), so without it every real capture fails with `spawn failed: FileNotFound`.
Include the directories holding your harness binaries (homebrew `/opt/homebrew/bin`, npm/uv shims, etc.).

```sh
launchctl bootstrap "gui/$(id -u)" /path/to/agent-detect.fixtures.plist   # start
launchctl bootout  "gui/$(id -u)"/com.agent-detect.fixtures               # stop + unload
launchctl list | rg com.agent-detect.fixtures                             # status
```

With the `SuccessfulExit=false` `KeepAlive` form, `printf 'stop\n' > fixtures/daemon.ctl` is a clean stop that launchd leaves stopped; `bootout` is the hard stop that also unloads the job.
If `gui/$(id -u)` is unavailable (no logged-in GUI session — e.g. a truly headless host), use `tmux`/`screen` for the terminal recipe instead.
The sudo-free equivalents are `systemd --user` on Linux and Task Scheduler / NSSM on Windows.
### daemon launch: Linux systemd user unit (no sudo)

The `systemd --user` equivalent of the LaunchAgent bootstrap: no root, survives the terminal closing, respawns on crash.
Write the unit to `~/.config/systemd/user/agent-detect-drain.service` (substitute your repo path and harness bin dirs):

```ini
[Unit]
Description=agent-detect fixtures drain daemon

[Service]
WorkingDirectory=/abs/path/to/agent-detect
ExecStart=/abs/path/to/zig-out/bin/agent-detect-dev fixtures daemon --write-log
Environment=PATH=/home/YOU/.npm-global/bin:/usr/local/bin:/usr/bin
Restart=on-failure

[Install]
WantedBy=default.target
```

`Environment=PATH` is **required** for `from-capture` jobs: a user unit does not inherit your shell PATH, and the daemon spawns harness binaries by bare name (e.g. `cline`) — without it every real capture fails with `spawn failed: FileNotFound`.
Include the directories holding your harness binaries (npm-global `bin/`, cargo `bin/`, etc.).
The unit runs with a clean ancestry (the parent is systemd), which satisfies the user-only daemon guard.

```sh
systemctl --user daemon-reload                        # after writing/editing the unit
systemctl --user start agent-detect-drain.service     # start
systemctl --user stop agent-detect-drain.service      # stop
systemctl --user status agent-detect-drain.service    # status
journalctl --user -u agent-detect-drain.service -f    # follow output
```

- **One daemon per host** still applies — stop any terminal/scheduled instance before starting the unit.
- **npm-global harnesses and PATH.**
  npm-installed harnesses (e.g. `cline`) often live outside the shell config's PATH — the npm prefix dir (commonly `~/.npm-global/bin`) is not added by npm itself.
  A terminal-run daemon inherits your interactive PATH, but if the harness only resolves in the session that installed it, prefix it explicitly when starting the daemon: `PATH="$HOME/.npm-global/bin:$PATH" ./zig-out/bin/agent-detect-dev fixtures daemon --write-log`
  Symptom when missing: every `from-capture` candidate fails within milliseconds with `harness unavailable — version probe failed` (the spawn can't resolve the binary), while `from-identity` work is unaffected.
  Fix the PATH first, then re-assert the entry (`fixtures queue --harness=<h> --platform=linux`) and rerun the daemon — the next success clears the `known_but_failed` record.
- The `--write-log` heartbeat lands in `fixtures/daemon.log` as on the other platforms; `journalctl` carries the same lines.

#### the transient unit — programmatic, no files

The persistent unit above is the installed form; the transient form needs no unit file and writes nothing under `~/.config/systemd/user/` — it is how an agent session hands the daemon over without hosting it.
`systemd-run --user` starts the daemon as a child of the user manager: a clean ancestry (the in-agent guard passes even though an agent issued the command), the manager's environment (no agent markers contaminate the captures), and it survives the session that started it.

```sh
systemd-run --user --unit=agent-detect-daemon --collect \
  --property=MemoryMax=1G \
  --working-directory="$PWD" \
  --setenv=PATH="$PATH" \
  "$PWD/zig-out/bin/agent-detect-dev" fixtures daemon --write-log
systemctl --user stop agent-detect-daemon      # stop (writing stop to fixtures/daemon.ctl also works)
journalctl --user -u agent-detect-daemon       # its stdout; fixtures/daemon.log carries the same lines
```

`--setenv=PATH` carries the session's PATH — the user manager's default PATH misses the harness binaries, the same failure mode the persistent unit's `Environment=PATH` guards against.
`--collect` removes the unit once it exits, so the name is reusable for the next drain.
One daemon per host still applies: stop any terminal-run instance before starting the transient one. The `MemoryMax` guard is belt-and-braces: the daemon resets its per-iteration arena (a drain OOM taught it that, 2026-09-21), and the cap degrades any future leak into a clean unit kill instead of a machine-wide OOM.
- On headless (ssh-only) hosts, `loginctl enable-linger "$USER"` keeps the user manager (and the daemon) alive after logout; otherwise the unit stops at end-of-session.
- While the unit holds `agent-detect-dev` open, `./scripts/zig build` (whose default step installs the dev binary) fails with `AccessDenied` / `ETXTBSY` — stop the daemon before rebuilding.

### daemon launch: Windows scheduled task (no admin)

A per-user scheduled task is the Windows equivalent of the LaunchAgent bootstrap: no admin, survives the terminal closing, and — unlike launchd — an **interactive** scheduled task inherits the user's full session environment (shell PATH, harness env), so `from-capture` jobs find the harness binaries without an explicit `EnvironmentVariables` block.
PowerShell 7.6+, run once:

```powershell
#Requires -Version 7.6
# close any previous instance first (one daemon per host — see
# "monitoring + control runbook"):
Stop-ScheduledTask -TaskName "agent-detect-drain-windows" -ErrorAction SilentlyContinue
Get-Process -Name "agent-detect-dev" -ErrorAction SilentlyContinue | Stop-Process -Force
$repo = "C:\abs\path\to\agent-detect"
$exe = Join-Path $repo "zig-out\bin\agent-detect-dev.exe"
$action = New-ScheduledTaskAction -Execute $exe -Argument "fixtures daemon --write-log --poll-seconds=1" -WorkingDirectory $repo
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME"
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
Register-ScheduledTask -TaskName "agent-detect-drain-windows" -Action $action -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName "agent-detect-drain-windows"
```

- Use `Register-ScheduledTask`, not `New-ScheduledTask` (the latter builds the object without registering or starting it).
- `-ExecutionTimeLimit ([TimeSpan]::Zero)` lifts the task time limit; without it Task Scheduler kills the daemon after 72h.
- Stop: `Stop-ScheduledTask -TaskName agent-detect-drain-windows`, or the graceful path (finishes the in-flight capture): `printf 'stop\n' > fixtures/daemon.ctl`.
- The control file is a **sticky flag**: after a graceful stop, clear it (`Set-Content fixtures/daemon.ctl "" -NoNewline`) before the next `Start-ScheduledTask`, or the fresh daemon reads the stale `stop` and exits immediately.
- When the drain is done: `Unregister-ScheduledTask -TaskName agent-detect-drain-windows -Confirm:$false`.
- While the daemon holds `agent-detect-dev.exe` open, `./scripts/zig build` (whose default step installs the dev binary) fails with AccessDenied — stop the daemon before rebuilding.

### global-settings rule

Never change a global harness/provider/model setting to make a fixture pass — use env/arg/scope flags only (policy + rationale: DESIGN.md "test matrix", global-settings rule).

## recipe-mode identify / trailer (hard-to-detect agents)

`identify`, `trailer co-author`, `trailer assisted-by`, and `check-reciprocal` accept a complete combo to emit a report without live detection:

```sh
./zig-out/bin/agent-detect identify --harness=cline --provider=clinepass --model=kimik3
./zig-out/bin/agent-detect trailer co-author --harness=cline --provider=clinepass --model=kimik3
```

All three of `--harness=`, `--provider=`, `--model=` are required (or none — then live detection runs).
A partial combo exits 4; an id not in the rule tables exits 7.
Ids may be given in canonical, strict-slug, label, or case-variation form (`cline-pass`, `clinepass`, `Cline Pass`, or `CLINE_PASS` all work) — resolution follows the "alias conventions" section below.
This is how a harness whose provider/model can't be auto-detected still gets a report and trailer.

## deduction guidance (sourcing the rule values)

The vocabulary: **the training** (the `*_training` rule fields — what the published terms permit for the data use, by default), **the setting** (`harness_{open,closed}_setting` — what the local artifact of this installation configures; `enabled | disabled | NOASSERTION | null`), and **the scandal** (`{harness,provider}_reciprocity_scandal` — `true` or absent).
The code resolves an axis through the six-rung ladder and computes one `{entity}_reciprocity` deduction per entity; see DESIGN.md "the training / setting / scandal deduction". The guidance below governs every rule-curation pass:

- **The axis rule.** When an axis could not be determined, record `null` (we never researched) or `NOASSERTION` (we researched, and the documents do not agree) — never guess an axis.
  A known training arrangement with an unknown axis records NOASSERTION on the closed axis, with the inference and its gaps in the comment; the axis outcome is then undeterminable, and the exit-9 nudge drives the research.
- **The billing rule.** If avoiding the training requires billing, the value is `opt-out`: it takes a user action to not train, and the user action is the billing. Record the billing escape in the comment.
- **The scandal criterion.** The law ("consent and copyright violations, except takings that feed reciprocal output; violations that feed no model are out of scope"), the taking-by-outcome matrix, and the six redemption gates live in [research/scandals.md](../research/scandals.md) — judge every finding there, never from the rule table alone.
  The flag carries its sources in `reciprocity_scandal_sources` (surfaced in raw as `scandal-urls`), one flag per entity, never `false`.
- **The licence is not a gate.** An open licence says nothing about data behaviour — Grok Build is Apache-2.0 and uploaded whole repositories. Source the training values for every harness, whatever its licence.

## add a new harness rule

Add a `HarnessRule` entry to the `rulesForHarnesses` array in `src/lib/rules.zig`. Required fields:

| field             | how to fill                                                                                                |
| ----------------- | ---------------------------------------------------------------------------------------------------------- |
| `name`            | strictly lowercase alphanumeric — what the harness calls itself canonically (e.g. `kimi-code`)              |
| `label`           | the human-readable brand form (e.g. `Kimi Code`); used to derive `harness_id`                              |
| `license`         | SPDX keyword per the table below                                                                           |
| `license_sources` | two URLs: the project page + the LICENSE file linked from it. `null`/`NOASSERTION` license keeps this empty |
| `open_training`   | optional, closed-source harnesses only: the docs-derived open-model training posture per the tables below  |
| `closed_training` | optional, closed-source harnesses only: the docs-derived closed-model training posture per the tables below |
| `training_sources`| URLs that informed the training postures, mirroring `license_sources` (one array covers both fields). Empty when both postures are `null` |
| `env_markers`     | env-var names unique to this harness (one or more). Run the harness' `--help` and inspect its config to discover |
| `binary_names`    | the executable names for ancestry matching, probing, launching, and the daemon guard — written inline as a platform ternary: bare stems first, then platform extensions (`.cmd`/`.ps1` only for npm-shimmed harnesses; `.exe`-only otherwise) |
| `variations`      | optional extra alias display-strings not covered by `name`/`label`/`short_title` (e.g. `"Kilo Code CLI"`). Keep minimal — see the alias conventions below |

`license` semantics (per SPDX spec) — the reciprocity consequences of each value (exit 9/10) are DESIGN.md's exit-status registry:

| value            | meaning                                                    |
| ---------------- | ---------------------------------------------------------- |
| `null`           | no data available                                          |
| `"NOASSERTION"`  | attempted, inconclusive                                    |
| `"NONE"`         | concluded: no license present (verified proprietary/closed) |
| SPDX id (`MIT`, `Apache-2.0`, …) | open license                                |

Example: `cursor` and `copilot` are closed-source harnesses verified as no-license, so their rules carry `license = "NONE"` with their project/terms URLs as `license_sources`.

`open_training` / `closed_training` semantics — the provider pair mirrored onto the harness: whether the harness uses user conversations to train open / closed models.
Never-guess: values are derived from public docs, not guessed; `null` until sourced.
The reciprocity conjunct consumes only the *instance-resolved* `harness_closed_training` (`harness_open_training` is informational, exactly as `provider_open_training` is), resolved per field at detection time in this order:

1. an instance read wins — the per-harness detector reads a settings file the harness itself writes (first signal: zcode's `optimizeAgentExperienceEnabled` in `~/.zcode/v2/setting.json` — `false` → both fields `"never"` (conversations verified unused);
   `true` → open `"enforced"` (training actively happens on the GLM line) + closed `"NOASSERTION"` (whether any closed model is involved is undeterminable — Z.ai serves one closed model, the API-only GLM-ASR-2512 — the fail-safe);
   key absent → both `"NOASSERTION"`;
   file missing → untouched, `null`);
2. the static fallback copies the rule's posture verbatim per field (the vocabulary is shared, so no remapping).

| value            | meaning                                                    |
| ---------------- | ---------------------------------------------------------- |
| `null`           | no data available                                          |
| `"NOASSERTION"`  | researched, inconclusive (instance: looked, no clear answer) |
| `"enforced"`     | trains, no opt-out exists (instance: training actively on)  |
| `"opt-out"`      | trains by default, the user can opt out                     |
| `"opt-in"`       | off by default, the user can enable                         |
| `"never"`        | verified never trains (instance: verified not training)     |

A closed harness (`license = "NONE"`) passes the harness conjunct on `never`/`opt-in`/`opt-out` — capability-based, exactly as `provider_closed_training` is treated; `enforced`/`"NOASSERTION"` fail it (exit 10); `null` is data-incomplete (exit 9 — the nudge to correct the data).
Open-source harnesses are unaffected — the conjunct is gated to `"NONE"` licenses.

Post-plan follow-up (user-noted): evaluate `open_training_config` / `closed_training_config` fields to isolate training *policy* (the docs-derived posture) from *active training config* (the instance-determined state);
today's design merges both into one field per dim.
Revisit once live captures exercise the merged fields.

After adding the rule:

1. Build the dev binary: `./scripts/zig build dev`.
2. Declare the rule's combos — the feasible-unfixtured universe (the grid-filtered cross-product minus the fixtured stems) expands automatically once the harness/provider/model pairs are feasible per the reference grids (`map-harness-provider-harnessprovider.csv` / `map-provider-model-providermodel.csv` — add the cells if the pairs are new):
   ```sh
   ./zig-out/bin/agent-detect-dev fixtures queue --harness=<harness_id> --from-identity
   ./zig-out/bin/agent-detect-dev fixtures daemon
   ```
   (Any dim the new rule makes resolvable that was sitting in the backlog's unknown_* sets clears via `fixtures queue --repair`.)
3. Author the invocations for the combos that should capture: add an entry to the `invocations` table in `fixtures/index.json` keyed by the fixture id, with `prompt_invocation` (the launch argv that runs `fixtures capture` inside a live session — argv[0] is the concrete per-platform binary, the last element is the capture prompt placeholder `<prompt>`) and `version_invocation` (`[<binary>, "--version"]`), per the minimal-invocation policy above, then `fixtures queue --from-capture --harness=<harness_id>` and run the daemon again (token-consuming, user-confirmed).
   A successful capture records the invocation into the fixture file's own meta.
4. Commit the new rules, the grids, the declared fixtures, the invocations, and the store.

If the harness is closed-source and you can't verify the SPDX license, leave `license: null` and `license_sources: &.{}` — a maintainer fills them in once verified.
If the harness' provider/model can't be auto-detected at all, the rule alone is enough for recipe-mode `identify`/`trailer` (see above) — you don't need a live capture.

### harness quality filters

Bulk/maintenance harness additions must clear the tracked evergreen harness set — `fixtures/evergreen-harnesses.txt`, the top 50 programming/code agents curated from the two agent directories referenced in that file's header (deepseek-ai/awesome-deepseek-agent and vercel-labs/skills).
The quality filters the dev agent applies when regenerating it:

- **code-focused** — the agent is a programming/coding agent (terminal, editor, or IDE-embedded); general chat assistants, desktop clients, and skill-only runners are excluded.
- **active/maintained** — the project has recent commits and releases, an open issue tracker, and an actively-maintained integration guide (DeepSeek guide + agent-skills support are the two directory signals used as a proxy).
- **high-quality** — credible ecosystem footprint: multi-model support, agent-skills (SKILL.md) support, and editor+CLI reach.
- **canonical id** — the entry's id is the harness rule's `name` in `rulesForHarnesses` once the rule exists; otherwise the id appears as a "pending harnesses" bullet until a contributor adds the rule.

This guard is for bulk/maintenance work only — a rule for an individual agent a user explicitly needs is always allowed, and an agent that stalls (unmaintained, archived) is dropped on regeneration.

## add a new model or provider rule

Model and provider rules live alongside the harness rules in `src/lib/rules.zig` as `rulesForModels` and `rulesForProviders` arrays.
Their structs are `ModelRule` and `ProviderRule`.

**Model rule fields:**

| field        | how to fill                                                                                                                     |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------- |
| `name`       | the bare model id (e.g. `kimi-k3`); stripped of any `provider/` prefix by `applyModel`                                          |
| `label`      | the canonical display label (e.g. `Kimi K3`)                                                                                    |
| `short_title`| optional shorter brand form (e.g. `M3` for `MiniMax M3`); `null` when there's no established short form                       |
| `openness`   | the openness tier of the weights: one of `open-source`, `open-weight`, or `closed` (emitted as `model_openness`)                |
| `open_training` / `closed_training` | what the model selection trains, per axis — model-intrinsic serving arrangements only (a surface- or tier-specific exception stays at the provider level); when the axis could not be determined, record NOASSERTION/null (the deduction guidance) |
| `license`    | SPDX id of the model weights (`Apache-2.0`, `MIT`), `NOASSERTION` when a custom non-SPDX license exists, `NONE` for a verified closed model with no license granted, or `null` when unverified — same semantics as the harness license table. Emitted as `model_license` in the canonical output |
| `sources`    | independent cross-references that informed the reciprocity decision — typically the HF model page + its LICENSE file           |
| `variations` | optional extra alias display-strings not covered by `name`/`label`/`short_title` (default `&.{}`)                              |

**Provider rule fields:**

| field               | how to fill                                                                                                  |
| ------------------- | ------------------------------------------------------------------------------------------------------------ |
| `name`              | the provider id used by harness configs (e.g. `cline-pass`, `anthropic`)                                     |
| `label`             | the human-readable provider name (e.g. `Cline Pass`, `Anthropic`)                                           |
| `short_title`       | optional short brand form (e.g. `M3`); `null` when there's no established short form (most providers omit it) |
| `closed_training`   | one of `enforced`, `opt-in`, `opt-out`, `never`, or `null` (unverified). Reflects whether the provider trains closed models on customer data |
| `open_training`     | same enum. Reflects whether the provider trains open-weight/open-source models on customer data                |
| `sources`           | two independent same-provider policy documents (typically privacy policy + terms of service) that informed both training values |
| `variations`        | optional extra alias display-strings not covered by `name`/`label`/`short_title` (default `&.{}`)            |

Reciprocity and training values are *derived from public docs*, not guessed. If you can't verify a value, leave it `null` — a maintainer fills it in once verified.

**Model-intrinsic training (the opt-in-by-model successor).**
A provider's own training values state the provider's default surface.
Training that is model-intrinsic — reachable only by *choosing* a specific model (contributor tiers, a model's own free period) — lives on that model's `model_{open,closed}_training` pair, not on the provider.
Training that is tier- or surface-reachable (a free tier that spans models, a billing-dependent default) keeps the strictest reachable surface at the provider (the google/nvidia precedent).
When cataloging a new provider, audit its `map-provider-model-providermodel.csv` row for tier spellings (`:free`, `-free`, `-contributor`, free-period exceptions named in its policy docs) and route each exception to its model rule or its provider comment — this is exactly the slip that made OpenRouter's contributor tiers and OpenCode's free-period models first land as `never`.

**Axis semantics (convention).** How a policy maps onto the two training axes when the wording does not state (or states ambiguously) which model types it covers:

- A policy that does not distinguish which model types it trains applies its value to BOTH axes — mirrored values are the default, not an accident.
- An exclusively closed-model company (serves no open-weight models) keeps the open axis `null` (not applicable). Precedent: `anthropic`, `github-copilot`, `xai`, `openai-codex`.
- An exclusively open-model company (serves no closed models) cannot use `null` on the closed axis — `provider_closed_training` is load-bearing for exit 9 and would break `check-reciprocal` for open-model sessions — so the closed axis is `never` with a comment noting the vacuous case (no closed models are served to train).
  Precedent: `xiaomi`, `phala`.
- Tiered policies (free tier trains / paid doesn't; unpaid instances train / paid don't) resolve to the strictest REACHABLE surface — the opt-in-by-model rule above, restated.

### model rule identity & family folding

Rule identity is model version × param size × license, with naming by **official claim** and distinction by **discernment need**:

- Name a model as the service officially names it.
  A distinction (param size, `-pro`, template suffix) belongs in the id only where it's needed to discern the model from a competing claim on the non-distinct name.
  A version known officially as `blah-version` keeps the plain id even where the line has other sizes (`qwen3.5` — `Qwen/Qwen3.5` holds the bare name as an official claim);
  a version released in multiple param sizes with no official (or competing) claim on the non-distinct name gets one size-bearing rule per size (`qwen3.8-27b`, `qwen3.8-2.4t-a95b` — both official spellings; bare "Qwen3.8" is contested collection-level);
  a single-size release has no contest, so its id omits the size (`nemotron-3-nano-omni`, `minimax-m3`).
- Provider serving spellings — secure-environment stamps (Chutes' `-TEE` suffix), endpoint/tier variants (`-vision-exp`, `-contributor`), release stamps (`-0731`, `-2507`), quantizations, and `provider/model` namespaces — fold into the size's rule as `variations`, and only for ids actually observed (never speculative).
- **Floating aliases are ephemeral.** A vendor alias that tracks whatever the upstream currently ships (`-latest` and friends — Mistral's `mistral-small-latest`/`mistral-large-latest`, kilo's `~…-latest` catalog cells) is a spelling of the stamped rule it resolves to at that moment, never a rule of its own: fold it as a `variations` entry, and the `known_fixtures` suite fails any `-latest` rule name so the drift can't land silently.
  When the upstream repoints the alias at a new version, move the variation to the new rule and let `fixtures queue --repair` re-key the affected combos.
- Never fold spellings that differ in `model_license` or param size; `model_license` is emitted in the canonical output precisely so the license dimension stays visible in every report.
- Closed derivatives keep their own rules (`qwen3.8-max` is the closed version based on the open `Qwen3.8-2.4T-A95B` — its own rule, `license NONE`).
- **Phantom-provider guard:** provider rules mirror provider SURFACES the user configures (`minimax-code`, `deepseek-flash`, `kimi-code`, `cline-pass` — a harness's own named entry, each with its own policy surface).
  Never mint a provider rule whose name is a model id: crush's hyper.json key `qwen3.7-plus/…` is hyper's internal routing alias, and the real identity is `crush-hyper-qwen37plus` (detector + rule comments carry the fold; the phantom `qwen3.7-plus` provider rule was removed 2026-08-29).
  When a harness's config nests models under a router, the router is the provider.

**Individuation granularity (doctrine).** The external indexes (models.dev, OpenRouter) are inputs for identity resolution — never authorities on how finely we individuate.
Their granularity serves configuration: models.dev lists regional mirrors (`-cn`), tier surfaces (zen free vs paid vs go), and endpoint variants because a configuring user must select the exact one.
Ours serves identification and reciprocation: one rule per policy surface.
Spellings that share a vendor, a policy, and a served catalog fold together as variations no matter how many keys an index gives them (`kimi-coding-cn` → `kimi-coding`); individuation is reserved for surfaces whose policy or served catalog actually differs (qwen.ai's enforced tier vs Alibaba Model Studio's never; the Gemini API's tiered opt-in vs Vertex's never; opencode zen vs go; ollama's local runtime vs the ollama.com cloud API — the `:cloud` suffix and the baseUrl discriminate, DESIGN decision #15).
We will never match another index one to one — different concerns — and we rule providers no index carries yet (`phala`).
A future configuration surface (`agent-detect provider-config` style) would attach the index ids to our provider rules as selectable sub-providers: selection needs their granularity, identification does not.
- Grandfathered splits retired 2026-08-29: `deepseek-v4-flash-free` and `zai-glm-4.7` folded into their parents as tier/prefix spellings (option B of `.plans/1787978000867-retroactive-folding-options.md`);
  no same-model split remains, and the non-retroactivity clause covers everything else.
- Hugging Face collections bound families: `qwen38` and `qwen38-flash-next` are distinct families despite the shared name prefix.
  See a family via the collection page, `GET https://huggingface.co/api/collections/<owner>/<slug>` (the `.items` array), a card's "Model tree" link, or `GET /api/models?author=<org>&search=<name>`.

### alias conventions (harness / provider / model rules)

Every rule's CLI alias set is `name` + `label` + `short_title` (if present) + `variations`, all normalized to a strict slug: lowercase + strip non-alphanumeric, **whole-string** (no word stripping — removing suffixes like `-code`/`cli`/`pass` would wrongly conflate `kimi-code`↔ `kimi` and `cline-pass`↔`cline`).
Resolution is **exact-name-first** (`--harness=cline` always means the `cline` rule, never `cline-pass`), then first-rule-in-array-order over the normalized alias set.
Add `variations` only where a real-world alias is nowhere in `name`/`label`/`short_title` (e.g. `kilo`'s full product name `Kilo Code CLI`); label/short_title matching covers the common forms.
A slug that would match two rules in the same table fails the alias-uniqueness test — keep every rule's alias set globally distinct within its table (same-name labels across *different* tables are fine).
Provider-served id forms carrying a serving-environment suffix (e.g. Chutes' TEE-stamped `Kimi-K3-TEE` / `moonshotai/Kimi-K3-TEE`) are recorded as `variations` on the base model rule when observed — never trimmed programmatically, never added speculatively.

## cut a release

See [commits.md](./commits.md) — its `releases` tweaks carry the calver versioning and the bump-commit style.

## pending harnesses

The list of harnesses we want this binary to support.
Append a markdown task-list bullet here when a new harness is wanted.
The binary itself won't act on it (the `harness_name` must be in `rulesForHarnesses` for the daemon to recognize), but the bullet is the maintainer's next-session list.
When a pending harness gets its rule added, queue its from-identity pass (`fixtures queue --harness=<harness_id> --from-identity` — see "adding a rule" below) and author invocations (`prompt_invocation`/`version_invocation`) for the combos that should capture.

The maintainer (Benjamin Lupton) added `cursor` + `copilot` (2026-08-11) and scoped the rest below as follow-ups for other contributors to pick up — he won't use them, so their rules land only when someone else maintains them.

- [ ] **codex** — OpenAI Codex CLI (`codex exec <prompt>`; config `~/.codex/config.toml` `model`/`model_provider`; sessions `~/.codex/sessions/`; proc `codex`).
  The desktop app now ships inside the ChatGPT app (macOS `chatgpt` cask; winget `OpenAI.ChatGPT` / Store `9PLM9XGG6VKS` on Windows; Linux preview; the installer's `chatgpt` row), shares `~/.codex`, and has no headless launcher, so the CLI surface is the capture path.
- [ ] **grok** — Grok CLI (`grok --always-approve <prompt>`; config `~/.grok/config.toml` + models `~/.grok/models_cache.json`; sessions `~/.grok/sessions/` + `worktrees.db`; proc `grok`).
- [ ] **gemini** — Gemini CLI (`gemini -p <prompt>`; config `~/.gemini/settings.json`; proc `gemini`).
- [ ] **amp / roo / qoder / openhands** — maintained CLIs (Replit/Anvil, Roo Code, Alibaba, OpenHands); not installed on the maintainer's machine; rules + from-identity fixtures when a contributor picks them up.
- [ ] **devin / droid / zencoder / kimchi / firebender** — declared-only (from-identity) Tier-2 harnesses; config dirs `~/.config/devin/`, `~/.factory/`, `~/.zencoder/`, `~/.config/kimchi/harness/`, `~/.firebender/`; rules + recipes when a contributor picks them up.
- [ ] **continue / cody / windsurf** — other VS Code-embedded agents (need a different ladder step to detect extension-host children).
- [ ] **trae / junie / augment / codebuddy** — IDE-native agents (Trae, JetBrains Junie, Augment Code, Tencent CodeBuddy) from the evergreen harness set; rules + from-identity fixtures when a contributor picks them up.
- [ ] **aider-desk / antigravity / kiro** — additional evergreen harness set entries (AiderDesk, Google Antigravity, Kiro CLI); rules + recipes when a contributor picks them up.
- [ ] **openclaw** — the open-source gateway framework AutoClaw embeds (MIT, https://github.com/openclaw/openclaw;
  standalone installs run `openclaw` with OPENCLAW_* env — OPENCLAW_STATE_DIR (default ~/.openclaw), OPENCLAW_CONFIG_PATH, OPENCLAW_GATEWAY_PORT — and user-configured providers via openclaw.json `models.providers`;
  the per-agent session store (agents/<agentId>/sessions/sessions.json → .jsonl transcripts whose assistant records carry message.provider/message.model) is the same surface the autoclaw detector reads).
  When it lands it goes AFTER autoclaw in rulesForHarnesses: the env scan is first-match and AutoClaw sessions carry both marker families, so the more specific product rule must scan first.
  Rules + from-identity when a contributor picks it up.

**dsh / codewhale / minimax-code** (2026-11-02, macOS harness refresh): the three rules landed with live detectors, not defaults.
`dsh` reads `$DSH_HOME/sessions/--<cwd>--/<id>/session.vN.jsonl.zstd` (highest generation, Zig std Zstandard), taking `request/header` → `header.config.provider/model`; `DSH_API_KEY` is a marker only.
`codewhale` reads the newest `~/.codewhale/sessions/<id>.json` whose `metadata.workspace` matches the cwd (else newest overall) for `metadata.model` / `metadata.model_provider`, then `config.toml` `provider` / `default_text_model`; `CODEWHALE_PROVIDER` / `CODEWHALE_MODEL` win first.
`minimax-code` reads `~/.minimax/config.yaml` `defaultModel` (provider/model) and falls back to the newest `local_runtime_sessions.record_json` in `v2/sqlite/runtime-state.sqlite`; `MINIMAX_DATA_DIR` / `MAVIS_DATA_DIR` select the data dir, and `DO_NOT_TRACK` is deliberately not a marker because it is the cross-tool convention.
`dsh` and `minimax-code` keep `NOASSERTION` training postures (the docs are silent); `codewhale` is never/never on its content-free telemetry schema.
Invocations: `dsh --profile headless <prompt>`, `codewhale exec --auto <prompt>`, `mcode exec --mode standard <prompt>`; the desktop clients are install-only (`cline-app`, `minimax-ai/tap/minimax-code --language=en`), and Kilo Desktop has no cask yet.

**zed** (2026-11-11): the rule landed with a live detector, not a default.
`zed` reads `~/.config/zed/settings.json` (JSONC — comments and trailing commas parse) for `agent.default_model`, then the active thread in the per-thread store — `~/Library/Application Support/Zed/threads/threads.db` on macOS (which keeps Application Support even when `XDG_DATA_HOME` is exported), `$XDG_DATA_HOME/zed/threads/threads.db` on Linux, and `%LOCALAPPDATA%\Zed\threads\threads.db` on Windows — taking the zstd-compressed thread blob's `model.provider`/`model.model` for the newest thread whose `folder_paths` name the cwd.
The store read uses the optional `sqlite3` CLI (hex-encoded so no binary crosses the text pipe); unlike the other sqlite-backed harnesses, its absence is not fatal — `settings.json` alone resolves the pair, so no exit 6.
The same settings file carries the training instance read: `edit_predictions.allow_data_collection` (`true` → enabled, `false` → disabled, absent → disabled because the documented default is an opt-in that is off, non-bool → NOASSERTION). `telemetry.anthropic_retention` is a provider-retention control for Anthropic-covered models, not a training signal, and stays unwired.
Invocations: none — Zed's agent panel is GUI-driven (no headless launcher), so from-captures are manual (`meta.capture_kind = "manual"`, no `prompt_invocation`): the from-identity declaration (`zed-deepseek-deepseekv41flash`) and the live manual capture (`zed-deepseek-deepseekv41flash-darwin`, captured 2026-11-11) are the fixtures of record. The daemon announces `agent-detect-dev fixtures capture --manual` on stderr when a from-capture candidate is picked.

**github-copilot** / **GitHub Copilot** (2026-11-13): detected by the app session marker together with its `copilot-runtime` → `github` process ancestry. The stable harness ID is `githubcopilot`; **GitHub Copilot.app** and **Copilot App** are accepted aliases. Provider/model use `COPILOT_MODEL` when set; otherwise they come from the newest non-archived `~/.copilot/data.db` session, preferring a running one. The app has no headless launcher, so each model selection's from-capture must be run manually from its live session (`fixtures capture --manual --harness-version=1.4.0`). The session store records the **Copilot Fusion** selection as the generic selector `auto`; the detector folds that spelling to `model_id: copilotfusion` inside Copilot sessions only (a global `auto` rule would claim every harness's own auto selector). It records this selected dynamic route, not the underlying model used for a response (`from-capture/githubcopilot-githubcopilot-copilotfusion-darwin.json`).

**claude-code** / **Claude Code** (2026-11-17): one rule covers the CLI and the Claude desktop app, because the app runs the same `claude` binary with the same markers and transcripts (decision #18: the detection does not differ).
The `CLAUDECODE` and `CLAUDE_CODE_ENTRYPOINT` markers reach every child process, so the rule sits after the CLI harnesses and before `zed` and `github-copilot`.
The provider follows Claude Code's own switches: `CLAUDE_CODE_USE_BEDROCK` / `_VERTEX` / `_FOUNDRY` give `amazon-bedrock` / `google-vertex` / `azure-foundry`, `CLAUDE_CODE_USE_ANTHROPIC_AWS` leaves it unresolved (no rule), an `ANTHROPIC_BASE_URL` host folds through `providerForBaseUrl` (an unknown host stays unresolved), and no base URL means `anthropic`.
The model comes from the session transcript `<CLAUDE_CONFIG_DIR or ~/.claude>/projects/<project>/<CLAUDE_CODE_SESSION_ID>.jsonl`, found by the session id because the shell may have left the session's project: the newest `assistant` record that is neither a sidechain nor `<synthetic>`, read from the file's tail. Without a session id, the newest transcript in the cwd's project folder. A session id with no transcript leaves the model unresolved, because the newest file in the folder can belong to a different session.
The recorded API id folds to the undated rule name: a trailing `-YYYYMMDD` (Anthropic) or `@YYYYMMDD` (Vertex) release stamp is stripped, along with Bedrock's `anthropic.`/region prefix and `-vN:M` version suffix, so dated and provider-hosted spellings resolve (`claude-sonnet-4-20250514` → `claude-sonnet-4`). An id that still matches no rule stays unsourced (never guessed). A full Bedrock ARN stays out of every output, because it can carry the AWS account number. A `foundation-model/` or `inference-profile/` ARN ends in the model id, so only that id is used. Every other ARN type (for example `application-inference-profile/`) ends in an assigned id that does not name the model, so the model stays unresolved.
Inside a subagent, detection therefore reports the main thread's model.
The evidence claim names that layout, not the real path, because the folder and file names carry the encoded project path and the session id. A custom `CLAUDE_CONFIG_DIR` shows as `<claude-config-dir>`.
The VS Code extension is an IDE surface, so DESIGN.md's IDE-extension rough-edge note applies: an editor window or tmux server that inherited `CLAUDECODE` from a parent agent session leaks the marker into every terminal it opens, and extension-hosted chats may carry no marker at all — per-extension testing is still outstanding.
Training is closed opt-out: consumer accounts train while the claude.ai privacy setting is on, commercial accounts never do, and no local copy of the setting exists to read. The harness is not scandal-flagged: Anthropic's findings ride the `anthropic` provider rule.
Fixtures of record: the live manual captures `claudecode-anthropic-claudeopus55-darwin` (Claude Code 2.1.325) and `claudecode-anthropic-claudeopus56-darwin` (Claude Code 2.1.358), both in the desktop app, and the declarations for the new `anthropic` → `claude-opus-5-5` and `claude-opus-5-6` cells. `claude -p <prompt>` is the headless launcher; no invocation is authored yet.

**freehand** (2026-12-11): the rule landed with a live detector, not a default.
`detectFreehand` reads the running session's own `$FREEHAND_SESSION/config.json` (the runtime writes `FREEHAND_SESSION` into every bash tool's env) for `model` plus the `provider` transport and `api_base`, falling back to `$FREEHAND_HOME/config.json` (or `~/.freehand/config.json`) top-level defaults when the session config is absent; the credential keys (`auth`, `api_key_env`) are never read or recorded.
The provider folds the endpoint host first (`providerForBaseUrl`, plus the `generativelanguage.googleapis.com` → google, `aiplatform.googleapis.com` → google-vertex, `amazonaws.com` → amazon-bedrock, and `.ai.azure.com` → azure-foundry folds the Freehand service presets need), else the transport itself (`anthropic` → anthropic, `openai-responses` → openai, `copilot` → github-copilot, whose generic `auto` selector folds to copilotfusion in-session); an `openai-chat` transport with no known host resolves no provider (never-guess).
Training posture never/never: the upstream security doc states "No telemetry. Freehand sends no analytics or usage reports" — the only external request beyond the configured model service is interface favicons.
Catalog verdict: Freehand's enumerable catalog is its built-in service presets (`SERVICES` in `session.py`: openai, anthropic, openrouter, gemini, deepseek, kimi/kimi-cn, qwen/qwen-cn, zai, zhipu, minimax/minimax-cn, xai, groq, mistral, bedrock/bedrock-openai, azure/azure-claude, vertex/vertex-claude) plus the copilot transport — associations are declared for those sixteen provider surfaces (147 from-identity combos); a custom `openai-chat` endpoint individuates when one is actually observed, like any other custom base URL.
Invocations pin the transport explicitly: `freehand --provider openai-chat --api-base <endpoint> --model <served id> -p <prompt>` (headless `-p`; no permission flag exists or is needed). The live capture of record is `freehand-openrouter-museember11-darwin` (2026-12-11, hand-run in-session; the accompanying `muse-ember-1.1` model rule carries the observed `:free` spelling as a variation).
The remaining free-OpenRouter captures were attempted 2026-12-11 and failed environment-level (retired `:free` ids returning 404, the daily free-model quota returning 429, one paid slug returning 402 on a credit-less account) — they stay queued (`--harness=freehand --from-capture --free`) for the daemon to retry once the account condition clears.

### catalog-inference verdicts (recorded so they aren't re-litigated)

Per-harness result of Part-1 catalog inference (2026-08-11): **pi**, **opencode**, **kilo**, **crush**, **qwen**, **kimi** are inferable (recipes added from their local catalogs / the models.dev catalog via `kimi provider catalog list`);
**reasonix** is partial (only the configured `[[providers]]`, currently deepseek-flash);
**goose**, **mmx**, **vibe** are **not inferable** (no enumerable local model catalog — goose is local-inference only, mmx is oauth-only, vibe exposes only `active_model`).

Provider catalog verdicts (2026-08-29, kimi-code host): **chutes** is inferable from all three sources (provider API unauthenticated = 14 TEE-stamped ids, agreeing with the kimi-code config surface and OpenRouter's `…/endpoints` listing);
the two non-evergreen ids (`Qwen/Qwen3-32B-TEE`, `Qwen/Qwen3.6-27B-TEE`) are grid-recorded, not ruled.
**opencode-go** (OpenCode Go's flat-rate subscription, `https://opencode.ai/zen/go/v1`) is inferable from its unauthenticated `/v1/models` (33 ids);
the evergreen subset got rules, the remaining non-evergreen ids (`qwen3.7-max`, `mimo-v2-pro`, `mimo-v2-omni`, `hy3-preview`) are grid-recorded. The 2026-11-21 refresh also ruled `longcat-2.0`, `qwen3.5-plus`, `qwen3.6-plus`, `step-5-preview`, `muse-spark-1.3`, `gpt-6-luna`, `grok-4.7`, `claude-haiku-5-5`, `kimi-k3.1-pro` and `gemini-4-argon`.
**opencode** is **OpenCode Console** (renamed from Zen in Nov 2025) — the pay-as-you-go inference gateway with a much larger catalog; the `opencode` rule keeps the `opencode-zen` / `opencode-free` aliases, OpenCode Console's connected DeepSeek provider (`console-deepseek`, the workspace's own DeepSeek API key) folds onto `deepseek`, and its connected BYOK QwenCloud Token Plan provider (`console-qwen-cloud-token-plan`, alongside the QwenCloud docs' `qwencloud-token-plan` / `qwencloud-token-plan-personal` OpenCode config keys) folds onto the `qwencloud` rule (opt-in/opt-in per the QwenCloud Customer Agreement's Models Supplemental; distinct from `qwen` and `alibaba`). QwenCloud shares the binding training clause with Alibaba Cloud Model Studio (Alibaba Cloud International Website Product Terms §4.48.1(e): “unless you separately provide your consent”, opt-in) but stays a separate rule as its own configured storefront surface; `alibaba` and `alibaba-coding-plan` record that same binding opt-in posture rather than the Model Studio FAQ/privacy “never” summary (which the Product Terms qualify).
The live-combo alias `qwen3.8-flash` was audited 2026-09-24 (`.plans/1790219820902`): it IS the Flash-Next line — the `Qwen/Qwen3.8-Flash-Next` card states "Qwen3.8-Flash is the official version based on Qwen3.8-Flash-Next", OpenRouter's listing maps the id to that repo, and the weights carry the custom Qwen Community License 1.0 (open-weight, license NOASSERTION).

**hermes** (2026-09-06, authored by the maintainer's Hermes session; revised 2026-09-07 by the fold review — `.plans/1788716755355`): the harness rule landed with a live from-capture on `hermes-ollamacloud-glm53flash-darwin` (the ollama-cloud fold renamed it, and the 2026-09-20 individuation renamed it again;
detection ladder: the `HERMES_AGENT=true` env marker, then `session_model_usage` in `~/.hermes/state.db` for the live provider/model — `billing_provider` + `model` per API call — then `config.yaml`'s `model.default`/`provider` as fallback;
the daemon pins combos via `HERMES_MODEL`/`HERMES_PROVIDER`, which `hermes chat --provider P -m M` sets per session without touching the user's config).
Provider/model discovery source: the harness's own `plugins/model-providers/` catalog (`name` + `aliases` + `env_vars` + `base_url` per profile) cross-checked against its models.dev mirror (`~/.hermes/models_dev_cache.json` — models.dev is a fifth index alongside OpenRouter/provider-API/harness-surface for this harness: most of its provider profiles resolve to models.dev provider keys).
The maintainer has since uninstalled hermes — the rule, the fixture, and the invocations stand for whoever picks the harness up (contributor scope); the staged queue entries were dropped.
The review's folds re-shaped the provider surfaces it had ruled: `ollama-cloud` folded into `ollama` (DESIGN decision #15 — the `:cloud`/baseUrl individuation is the recorded follow-up), and the individuation landed 2026-09-20 (`.plans/1789895398`): the fold-era stems renamed to `ollamacloud` and the local rule awaits its first local-runtime fixture;
the Moonshot/Kimi family folded to two rules — `moonshotai` (the api.moonshot.ai surface; pi's and the kimi-code CLI's keys) and `kimi-coding` (the api.kimi.com/coding subscription; hermes's `kimi-coding`/`kimi-coding-cn` profiles and the CLI's `kimi-code` key) — matching models.dev's `moonshotai`/`kimi-for-coding` individuation;
`opencode-free`/`opencode-zen` folded into `opencode` ("OpenCode Console" since the Nov-2025 rebrand — hermes's keyless and subscribed profiles are two tiers of the one relay);
hermes's `kilocode` profile folded onto the `kilo` rule (models.dev `kilo`, "Kilo Gateway") and `nebius-token-factory` onto `nebius` via its label.
Training-policy research refreshed the provider rules from primary docs and was re-verified by the review (see the corrections on `zai`, `qwen`, `nvidia`, `nebius`, `xiaomi` in `.plans/1788716755355` D8);
`nous` and `openai-codex` keep harnessprovider cells but await a ruled-model catalog (hermes's caches never enumerated them — no providermodel row, so the cells are inert until a contributor lands one).

**autoclaw** (2026-09-06, authored by the maintainer's AutoClaw auto-coder session; revised 2026-09-07 by the fold review): the harness rule landed with the provider surface individuated as `autoclaw` (the bundled Z.ai channel — autoglm-api.autoglm.ai/autoclaw-proxy, X-Product: autoclaw, X-Channel: zai — mirroring the `zai` policy, re-verified opt-in/opt-in by the review; a user-configured direct api.z.ai baseUrl resolves to `zai`).
The maintainer has since uninstalled autoclaw — the rule and grids stand for whoever picks it up (contributor scope); the staged queue entry was dropped.
Catalog from the runtime config: zaicoding_glm-5.3 (glm-5.3 variation), zai_glm-5.3-flash (glm-5.3-flash variation), zai_glm-5-turbo (glm-5-turbo's channel spelling — a distinct official Z.ai model per docs.z.ai + OpenRouter, no public weights → closed),
tdpsk_deepseek-v4-flash-202605 + tdpsk_deepseek-v4-pro-202606 (deepseek-v4-flash/pro variations — YYYYMM stamps + tdpsk_ channel prefix fold per DESIGN #13),
and zai_auto / zai_auto-fast (the Auto router aliases — maintainer directive: NEVER model rules; the session store records the configured mode, not the routing decision, so an Auto session's underlying model is not locally observable — the accepted limitation; live detection passes the alias through unruled and the maintainer attributes interim Auto-mode work via recipe mode, e.g. `--harness=autoclaw --provider=autoclaw --model=glm-5.3`).
models.dev individuates the surfaces the same way (`zai` direct API beside `zai-coding-plan`/`zhipuai-coding-plan`).
Detection ladder: AUTOCLAW_* env markers (or AutoClaw ancestry) → session store (OPENCLAW_AGENT_SESSION_KEY → sessions.json → the newest assistant record's message.provider/message.model) → openclaw.runtime.json config fallback, with the provider surface folded via models.providers[key].baseUrl.
Not free-axis: the bundled channel is subscription-metered.
from-capture invocations pending — the desktop app has no mapped headless launcher; harness_version source identified (Info.plist CFBundleShortVersionString, observed 1.17.8; no env var).

**phala** (2026-09-07, authored by the maintainer's ZCode session on its own provider): the `phala` provider rule — Phala's TEE inference gateway at https://inference.phala.com/v1 (an OpenRouter endpoint provider, no models.dev key), serving exclusively open-weight models in hardware enclaves;
never/never on the technical-inaccessibility basis (end-to-end TEE encryption; "The platform retains the encrypted data for the user but technically doesn't have access to the raw data"), closed axis the commented vacuous case.
Discovery: unauthenticated `GET /v1/models` (the provider's own API — the first of the three sources); catalog grid-recorded (deepseek-v4-flash is served there without tool calling, so no cell).
Detection: ZCode custom providers resolve via `~/.zcode/v2/config.json` — the endpoint host (`provider.<key>.options.baseURL`, folded through `providerHostFold`: inference.phala.com → `phala`, ollama.com → `ollama-cloud`) is the stronger signal, the display name (`provider.<key>.name`) the fallback.
Non-zero pricing → not free.
