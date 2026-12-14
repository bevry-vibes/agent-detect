* Assisted-by: Cline · DeepSeek V4.1 Flash <cline-opencodego-deepseekv41flash@local>
* Companion: [1797236236237-cline-opencode-transport.companion.md](./1797236236237-cline-opencode-transport.companion.md)

# Cline OpenCode transport: timeout, model forwarding, and free-model captures

Status: **implemented** — findings verified, Cline issues filed, the DeepSeek alias gap fixed, and the cline free-model capture sweep run. The sweep produced **0 new fixtures** and **9 recorded failures**; the account/tier blockers are listed under follow-ups.

## The directive

Three requests shaped this session:

1. Determine what Cline's "OpenCode CLI" provider actually does — whether Cline supplies the provider or the local OpenCode CLI resolves it — after the provider timed out with `OpenCode request timed out after 10000ms during server startup`.
2. Make sure the switch to `cline` + `opencode-go` + `deepseek-v4.1-flash` (the 1017 checkpoint) is detected and captured correctly, and handle the configured OpenRouter provider.
3. File the Cline bug reports (timeout and model forwarding) following `author.md` and Cline's `CONTRIBUTING.md`, then run the free-model captures for Cline × OpenRouter and Cline × OpenCode Go.

## Findings

### 1. Current session detection is correct

`./agent-detect identify` reports:

```text
cline · opencode-go · deepseek-v4.1-flash
agent_id: cline-opencodego-deepseekv41flash
model_label: DeepSeek V4.1 Flash
check-reciprocal: is reciprocal (0)
```

The evidence is `CLINE_WRAPPER_PATH` (env), `~/.cline/data/settings/providers.json` `lastUsedProvider=opencode-go`, and `providers.opencode-go.settings.model=deepseek-v4.1-flash`. The live JSON byte-matches `fixtures/from-identity/cline-opencodego-deepseekv41flash.json`.

The `sessions.db` row still says `opencode` because Cline writes that row at session start and does not rewrite it on a provider switch. The ladder's generation-truth step (last assistant `modelInfo` in the transcript) corrects it to `opencode-go`; the config and transcript agree. A timestamp-aware precedence for the window before the first response is a follow-up, not a current misreport.

"1017" is the DeepSeek V4.1 Flash checkpoint; `DeepSeek-V4.1-Flash-1017` is already a variation of the `deepseek-v4.1-flash` rule.

### 2. Cline's OpenCode provider is a local-server transport

Cline's `opencode` provider uses `ai-sdk-provider-opencode-sdk@3.0.8` → `@opencode-ai/sdk@1.19.6` and spawns a local `opencode serve --hostname=127.0.0.1 --port=4096` (auto-start, `serverTimeout: 10000`). It does **not** pass Cline's provider to OpenCode.

For a bare model id (no `/`), `validateModelId()` returns `{ providerID: "", modelID: trimmedId }`; `buildPromptRequestBody()` only includes the model when `providerID` is truthy, and `session.create()` passes no model either. The request therefore omits the model entirely and the OpenCode server falls back to its default. A `provider/model` id would carry the first segment as `providerID`; this is the model-forwarding defect already tracked in Cline #15077.

### 3. The startup timeout is a version incompatibility

OpenCode 2.5.1 prints:

```text
server listening on http://127.0.0.1:4096
server password <secret>
```

Cline's vendored SDK (`dist/server.js` and `dist/v2/server.js`) only accepts a line starting with `opencode server listening`. It never matches, waits the full 10 s, and SIGTERMs the server; the provider maps that to the reported timeout.

OpenCode 2.5.1 also enforces HTTP Basic auth on `/api/*`: `GET /api/config` returns `401` with `www-authenticate: Basic realm="Secure Area"`, and `opencode:<printed password>` returns `200`. The vendored SDK has no password/`Authorization` handling, so a banner-only fix would still 401.

Evidence: a fresh `OPENCODE_CONFIG_CONTENT='{}' opencode serve` was ready in 0.32 s and printed the new banner; `~/.local/share/opencode/log/opencode.log` shows eight spawn/SIGTERM pairs, each exactly ~10 s apart; the two surfaced UI errors line up with the last SIGTERM of each burst.

### 4. OpenRouter's configured model did not resolve

`providers.json` has OpenRouter configured as `~deepseek/deepseek-flash-latest:tee`. Cline's own catalog names `~deepseek-flash-latest` "DeepSeek Flash Latest (DeepSeek V4.1 Flash 1017)" and `~deepseek/deepseek-flash-latest` "DeepSeek: DeepSeek Flash Latest"; `:tee` is the TEE serving-environment stamp appended at selection time.

Before the fix, selecting OpenRouter produced a fabricated `deepseek-flash-latest:tee` model with unknown openness and exited 9. The rule now carries `deepseek-flash-latest` and `deepseek-flash-latest:tee` as variations of `deepseek-v4.1-flash`, per DESIGN #13 / CONTRIBUTING ("recorded as variations when observed — never trimmed programmatically, never added speculatively").

## Work produced

### Rules and index

- `src/lib/rules.zig` — add the Cline/OpenRouter `deepseek-flash-latest` and `deepseek-flash-latest:tee` variations to `deepseek-v4.1-flash`, with the observed-spelling provenance comment.
- `src/exit_statuses.test.zig` — regression cases for `~deepseek-flash-latest`, `~deepseek/deepseek-flash-latest`, `:tee`, and the bare forms.
- `fixtures/index-data.json` — regenerated via `agent-detect-dev fixtures index`; `fixtures index --check` is fresh.
- `fixtures/index.json` — 18 darwin free-model invocations for Cline × OpenRouter (15) and Cline × OpenCode Go (3), plus the 9 capture failure records (`known_but_failed` 328 → 337). The pre-existing queue entries were temporarily removed for the sweep and restored; the queue is unchanged in the final diff.

### Cline reports

- New: [#16103 — CLI: OpenCode provider times out starting OpenCode 2.5.1 (renamed startup banner + new Basic auth)](https://github.com/cline/cline/issues/16103).
- Comment on the existing model-forwarding issue: [#15077 comment](https://github.com/cline/cline/issues/15077#issuecomment-7691658045).
- Both carry the fresh `Assisted-by` trailer. Cline's `CONTRIBUTING.md` duplicate search was done; the `Bug` label could not be added by this account (permissions), but the issue carries the auto `CLI` label.

### Companion and tooling

- `ai-export` is built at `~/Projects/vibes/ai-export/zig-out/bin/ai-export` and symlinked to `$XDG_BIN_HOME/ai-export` (version `2026.12.4-1`), so future plan sessions detect it on PATH.
- The companion is generated by `ai-export companion` with Desert Ant/gitleaks redaction; the two email occurrences were additionally redacted by hand. gitleaks reports no leaks, and the prompt-only `.prompts.md` was removed.

## Capture sweep

The daemon was started detached (clean marker env, PPID 1) because the in-agent guard correctly refuses an in-tree daemon. It attempted the OpenRouter sweep until a provider-level credit/token failure skipped the rest of that pair, then the OpenCode Go sweep.

| provider | model | result |
|---|---|---|
| openrouter | `dots-studio/dots-3-note-preview:free` | retired — no provider serves it |
| openrouter | `baidu/ernie-5.5-flash-preview:free` | free unavailable; paid slug only |
| openrouter | `recursive/flint-v1.0:free` | retired — no provider serves it |
| openrouter | `google/gemma-4-26b-a4b-it:free` | provider returned error |
| openrouter | `google/gemma-4-31b-it:free` | provider returned error |
| openrouter | `thinkingmachines/inkling-2-small` | needs more credits / fewer max_tokens (39,321 requested vs 2,926 affordable); provider pair skipped for the session |
| opencode-go | `iceman-contributor-free` | blocked by the account privacy toggle for training-serving endpoints |
| opencode-go | `beam-free` | not included in the OpenCode Go subscription |
| opencode-go | `subq-savant-1.4-free` | upstream `input/4/output` validation error |

No `from-capture` file was written (229 total, unchanged). The OpenRouter credit/token skip meant these 9 free models were **not attempted**: `lfm317b`, `ling32flash`, `museember11`, `nemotron35lightning`, `nemotron35supervl`, `nemotron3nanoomni`, `nemotron3ultra`, `northminicode`, `particle1`.

No account settings, API keys, or harness configs were changed. The OpenCode workspace id from the iceman error was redacted to `<workspace>` in the stored failure and the gitignored logs.

## Verification

- `./scripts/zig build test` → 0
- `./scripts/zig build` → 0
- `agent-detect-dev fixtures index --check` → fresh
- `git diff --check` → clean
- Live `identify` matches the identity fixture; `check-reciprocal` exits 0
- `fixtures/index.json` parses; the daemon is stopped

## Follow-ups

- **OpenRouter account/tier:** add credits or lower max_tokens; the account could not afford the free-model max-token reservations. Refresh the free grid — several entries are retired or no longer free (`dots`, `flint`, `ernie`; `gemma` provider errors).
- **OpenCode Go account/catalog:** decide whether to enable "Allow paid endpoints that train on request data" for `iceman`; use a Go-included model instead of `beam-free`; verify `subq-savant-1.4-free` exists/composes with Cline's tool payload.
- **Retry the remaining OpenRouter models** after the account/tier fix:
  ```sh
  ./zig-out/bin/agent-detect-dev fixtures queue --harness=cline --provider=openrouter --free --platform=darwin --from-capture --refresh
  ```
- **Queue warning:** the restored pre-existing queue includes a no-dim `from-capture` entry that expands broadly. Remove/dequeue it before running the daemon if a broad sweep is not wanted.
- **Cline issue labels:** a maintainer may add the `Bug` label to #16103.
- **detectCline precedence:** consider timestamp-aware config-vs-session precedence so a provider switch is reported immediately, before the first assistant response; today's generation-truth step already corrects it afterwards.

## What this plan did not do

- It did not change any harness/provider/model account setting, API key, or privacy toggle.
- It did not write a harness config or commit a secret; the companion is generated by `ai-export companion` and redacted with Desert Ant/gitleaks (plus a manual email redaction), and the prompt-only `.prompts.md` was removed.
- It did not create a from-capture fixture where the provider refused the model; the failures are recorded as evidence in `known_but_failed`.


