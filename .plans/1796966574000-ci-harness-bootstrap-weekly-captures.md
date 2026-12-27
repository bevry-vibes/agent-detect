Assisted-by: OpenCode · Hy4 Flash <opencode-opencodego-hy4flash@local>
(provenance companion: [1796966574000-ci-harness-bootstrap-weekly-captures.companion.md](./1796966574000-ci-harness-bootstrap-weekly-captures.companion.md))

# CI harness bootstrap, weekly capture sweep, and local purge

Status: **executed and verified 2026-12-15**, with the resulting working tree still uncommitted. The maintainer's approved purge has been carried out; no harness has been reinstalled since.

## The directive

The maintainer wanted to purge local macOS harnesses after verification, while keeping the matrix tested on macOS, Linux and Windows. The weekly GitHub Actions workflow installs the latest harness versions, cycles through every documented free model/invocation, captures fixtures, and publishes one PR across all platforms. OpenRouter comes from a GitHub Secret; OpenCode uses a one-hour OIDC-exchanged key. `.dev.vars` remains supported for local test setups but now carries only `OPENROUTER_API_KEY`.

## Hard constraints

- User-facing binaries (`agent-detect`/`-dev`) are read-only toward harness config; maintainer-facing scripts may write config. Scripts prefer env/argv and fall back to config only for config-sourced combos.
- No secret value is printed, committed, persisted to the plist, or written to logs/artifacts. OIDC tokens are masked and written only to `GITHUB_ENV`. `.dev.vars` is gitignored.
- No daemon inside an agent session. CI uses runner scripts; the local daemon remains detached via launchd.
- Fixture bodies are never hand-authored. `fixtures/index.json` invocations are the launch source; `fixtures/index-data.json → provider_map_to_free_models` is the free axis; `fixtures index --check` is the gate.
- Minimal-thinking flags are spawn-time only, never written into invocations of record.
- Only free, documented models may be configured. The configurer has no default models; `-Apply` requires an exact `-Model`, normally supplied by the capture runner per combo.

## Code changes

### 1. `scripts/install-harnesses.ps1`

- Desktop-app detection across all mounted volumes; install-source detection from Caskroom; `-Apps`, `-List` patterns and richer `-Check`.
- Cursor CLI install row removed and replaced with an **uninstall-only** row; `-List` excludes it, `-Uninstall` includes it.
- Cursor custom-installer branches removed from `Get-MethodCommand`/`Invoke-Method`.
- New `-Uninstall`, `-PurgeData`, `-DryRun` modes, mutually exclusive with install modes; CI no longer implies `-Yes` in those modes.
- Uninstall overrides: casks use `brew uninstall --zap --cask` (codex, copilot-cli, cursor-cli, claude-code); Codewhale runs its own `--purge-data --yes` first; Hermes uses `uninstall --full --yes`; npm/scoop/winget/uv use normal commands.
- `$HarnessDataPaths` maps config/cache/session dirs, including project-local `.crush` discovery; `-PurgeData` deletes them with a printed list.

### 2. `scripts/harnesses.ps1` and `scripts/lib/harness-keys.ps1`

`harnesses.ps1` is the single entry point: `install|upgrade|uninstall|check|list|apps|keys|sync|plan|configure|capture|identity`. It dispatches to the installer, sync script and provider tool, keeping their concerns isolated. `lib/harness-keys.ps1` is the shared loader: OpenRouter required, OpenCode optional locally and OIDC-only in CI; `harnesses.ps1 keys` reports names only.

### 3. `scripts/harness-providers.ps1`

One consolidated tool with `-Action plan|configure|capture|identity`. It replaces the former bootstrap-providers, configure-harness-providers and run-fixture-captures scripts. `capture` walks every invocation of record, filters by platform and `-Free`, normalizes rule IDs to fixture slugs, uses pinned argv first, then env selectors, then config fallback via `-Action configure -Model`. Thinking flags and per-invocation key selectors are launch-time only. `identity` is the zero-token drift check; `plan` derives harness targets from the registry/free grid (no hardcoded purge list) and blacklists deprecated Cursor CLI. `configure` has no default models; `-Apply` requires `-Model`, and key slots are skipped when no key is present. Config writers create parent directories and use typed line arrays.

### 4. `src/dev/dev.zig`

`minimalThinkingArgs()` injects documented reasoning reductions after argv[0]. `AGENT_DETECT_KEY_FILE` reads keys into worker child env only. On each transition into an empty queue the daemon runs `ai-export noise delete --from-harness` if available, once per transition, logging the result. The key-file buffer is freed after `child_env.deinit()`.

### 5. `.github/workflows/harness-captures.yml`

Weekly Sunday 04:00 UTC plus manual dispatch. Both jobs preflight that `OPENROUTER_API_KEY` is set and that the GitHub OIDC token is available, failing with an explicit message. `capture` runs serially per platform: OIDC sign-in, pinned Zig, dev build, install/upgrade, full free sweep with `-MaxCaptures 100`, identity check, index check, per-platform patch/log artifact. `publish` downloads all artifacts, applies patches, rechecks the index, generates the PR body with `opencode`, commits with a generated co-author trailer, and opens one PR against `main`. No auto-merge.

### 6. `scripts/sync-harness-configs.ps1`

Kept for provisioning other hosts; deprecated/legacy Cursor CLI removed from its path table.

### 7. `fixtures/index-data.json`

`hy4flash` added to `provider_map_to_free_models.opencodego`; `fixtures index --check` passes.

### 8. Docs

`CONTRIBUTING.md` documents app detection, CI bootstrap, OIDC, free sweep, PR flow, uninstall modes and cursor deprecation. Plan companion regenerated with `ai-export companion`.

## Executed operations

- Approved purge: all installed harnesses except opencode, opencode-desktop, opencode-rune, ollama and zcode were uninstalled via package managers, then 43 config/cache/data paths were deleted, including project-local `.crush` dirs and leftovers from already uninstalled harnesses.
- Taps untapped: `can1357/tap`, `hmbown/deepseek-tui`, `kilo-org/tap`.
- Final inventory: `-Check` 4 installed / 20 missing; `-Apps` shows the three OpenCode apps; remaining binaries `opencode` and `ollama`.
- Local daemon test residue in `fixtures/index.json` was reverted and the queue restored to `HEAD`.

## Verification gate

1. `git diff --check`, PowerShell parse for all five scripts plus `lib/harness-keys.ps1`, YAML parse, secret-value scan. `harnesses.ps1 check|keys|plan|capture` smoke-tested through the dispatcher.
2. `./scripts/zig build dev` and `./scripts/zig build test`.
3. `./zig-out/bin/agent-detect-dev fixtures index --check`.
4. Daemon hook smoke test: `ai-export noise delete: ok` on empty queue (`--from-harness` only).
5. Uninstall modes tested with `-DryRun` only; no actual harness was uninstalled during implementation.

## Open items / proposals

- Commit the working tree; nothing in this batch is committed.
- Owner must update the `OPENROUTER_API_KEY` GitHub Secret and delete any stale `OPENCODE_API_KEY` secret.
- New OpenCode OIDC key can only be validated in GitHub Actions, not locally.
- Consolidation and target derivation are now done: `harness-providers.ps1` is the single tool, and `plan` derives targets from the registry/free grid.
- `scripts/sync-harness-configs.ps1` is kept for provisioning other hosts, but deprecated Cursor CLI has been removed from its path table.
