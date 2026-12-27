# Add `--all` (and explicit `--latest`) to `identify` and `trailer`

* Assisted-by: OpenCode · DeepSeek V4.1 Flash <opencode-opencodego-deepseekv41flash@local>
* Assisted-by: OpenCode · GLM 5.3 Flash <opencode-opencodego-glm53flash@local>
* Companion: [1795910852261-identify-trailer-all.session.md](1795910852261-identify-trailer-all.session.md)

Status: proposal — for review, nothing implemented

## Context

`identify` and `trailer` currently resolve **one** agent: whatever the detection ladder says is the current (latest) harness/provider/model. A session can switch models mid-conversation. This planning session did exactly that — DeepSeek V4.1 Flash, then GLM 5.3 Flash, then back — and the two `Assisted-by` lines above are written by hand because the tool cannot emit both.

Plans should cite every agent that contributed to them. That needs:

- `agent-detect trailer co-author --all`
- `agent-detect trailer assisted-by --all`
- `agent-detect identify --all`

with `--latest` becoming the explicit spelling of today's default.

A second multi-agent mode is needed for lists that are not the current session: `--agents=<csv-of-agent-ids>` on `identify`, `trailer co-author` and `trailer assisted-by`. It preserves the given order, preserves duplicates, and streams results until the first failure.

## Current behaviour (baseline)

- `identify` prints one canonical JSON report.
- `trailer co-author|assisted-by` prints one trailer line.
- Identity comes from the live detection ladder: env markers, harness settings, session store, config.
- Recipe mode (`--harness=H --provider=P --model=M`, all three) resolves a hypothetical combo instead of the live session.
- `trailer` writes STDOUT only on success; failures are STDERR-only.
- `identify` prints its report on exit 9 (identity complete, policy data incomplete) with the explainer on STDERR.

### What `--all` does today

**Nothing. `--all` is not a flag today.** It is an unrecognised argument, so it never reaches detection; the parser rejects it before any identity work. The same is true of `--latest` and `--agents`.

| Invocation today | What happens | Exit | Streams |
| --- | --- | --- | --- |
| `identify --all` | unknown flag after an action → conflict check | 3 | usage on STDOUT; `conflicting argument` on STDERR |
| `trailer assisted-by --all` | same | 3 | same |
| `trailer --all` | same (the conflict check runs before the missing-subtype check) | 3 | same |
| `identify --all --latest` | same (`--all` is the first unknown flag) | 3 | same |
| `identify --all --harness=opencode` | same | 3 | same |
| `identify --all --json` | same (the conflict check runs before the index-flag check) | 3 | same |
| `identify --agents=a,b` | same (unknown flag after an action) | 3 | same |
| `--all` / `--agents=a,b` (no action) | unknown bare word → unrecognised argument | 2 | usage on STDOUT; `unrecognised argument: '--all'` / `'--agents=a,b'` on STDERR |
| `identify --all --help` | help wins over every validation | 0 | usage on STDOUT |
| `identify --latest` | `--latest` is also unknown → conflict | 3 | same |

Verified against the current binary; e.g.:

```console
$ agent-detect identify --all
conflicting argument
<usage>
$ echo $?
3

$ agent-detect --all
unrecognised argument: '--all'
<usage>
$ echo $?
2
```

Why 3 and not 2? The parser has two buckets: `unknown` for the first unrecognised token **before any action**, and `conflict` for an extra token **after an action is set**. The final `else` puts every unrecognised token after an action into `conflict`; it does not distinguish an unknown flag from a second action word. So `identify --all` and `identify --bogus` both report `conflicting argument` (3), while `--all` alone reports `unrecognised argument` (2). This is the parser's pre-existing classification, not a statement that `--all` is a recognised-but-incompatible flag. Once `--all` is implemented, this specific case becomes valid; unknown flags after an action still take the 3 bucket unless a separate parser cleanup splits the two cases.

So there is no current `--all` behaviour to preserve or conflict with. Everything in the matrix below describes the **proposed** behaviour once `--all` becomes a recognised flag.

## Parser quirk fix (part of this change)

Today the parser conflates two error classes:

- a **recognised** action/subtype/flag that cannot be combined with another recognised token → `conflicting argument`, exit 3;
- a **token outside the selected action's vocabulary** → also `conflicting argument`, exit 3.

The second is wrong. Exit 2 means "unrecognised argument"; exit 3 must be reserved for arguments the selected action knows but cannot combine. A token valid for another action (or a second subtype, or another action word) is unrecognised **for this action**.

### Classification rule

| Exit | Meaning | Examples |
| --- | --- | --- |
| 2 | token is not in the selected action's vocabulary | `identify --bogus`, `identify foo`, `identify trailer`, `identify co-author`, `identify --json`, `identify --agent=X`, `trailer --json`, `trailer co-author assisted-by`, `found --all`, `index --all`, `--bogus` alone |
| 3 | two or more tokens are each known to the selected action, but incompatible | `identify --all --latest`, `identify --all --agents=a`, `identify --latest --harness=H`, `index --web --no-web`, `index agent X --agent=Y`, `index --json --no-json`, `index --free --no-free` |
| 4 | a recognised argument is missing its required value/companion | bare `trailer`, `identify --agents=`, `identify --harness=H --provider=P` (partial recipe), `index agent` with no id |

Current vs correct, after the flags exist:

| Invocation | Today | Correct | Why |
| --- | --- | --- | --- |
| `identify --bogus` | 3 | 2 | unknown to identify |
| `identify foo` | 3 | 2 | unknown positional |
| `identify --all` (until implemented) | 3 | 2 | not yet in identify's vocabulary |
| `identify --latest` (until implemented) | 3 | 2 | same |
| `identify trailer` | 3 | 2 | `trailer` is another action, not an identify argument |
| `identify co-author` | 3 | 2 | `co-author` is a trailer subtype, not an identify argument |
| `identify --json` | 3 | 2 | `--json` is index-only |
| `identify --web` / `--agent=` / `--email=` / `--platform=` / `--free` / `--reciprocal` / `--search=` | 3 | 2 | index-only |
| `trailer --json` | 3 | 2 | index-only |
| `trailer co-author assisted-by` | 3 | 2 | second subtype unknown to the selected `trailer co-author` |
| `found --all` / `--latest` / `--agents` | 3 | 2 | not in found's vocabulary |
| `explain --all` / `--latest` / `--agents` | 3 | 2 | same |
| `check-reciprocal --all` / `--latest` / `--agents` | 3 | 2 | same |
| `index --all` / `--latest` / `--agents` | 3 | 2 | not in index's vocabulary |
| `--bogus` alone | 2 | 2 | no action |
| `identify --all --latest` | n/a | 3 | both known to identify |
| `index --web --no-web` | 3 | 3 | both known to index |
| `index agent X --agent=Y` | 3 | 3 | both known to index |

### Where `--json` is used

Only `index` (and its `registry`/`web` aliases). `index` prints JSON by default; `--json` is the explicit spelling of that default, and `--no-json` suppresses STDOUT (exit status only). `identify` always prints JSON but does not accept `--json`; `trailer` always prints text and has no JSON mode. The top-level help mentions `--json`/`--no-json` only as "index only"; `index --help` shows `--no-json` in its usage. The vocabulary table below makes this explicit.

### Fix

Replace the final-`else` conflict assignment with a token classifier run after the action/subtype is known:

1. Collect tokens while parsing (flag names + values, bare words, subtypes).
2. Select the vocabulary from the action (and subtype for `trailer`).
3. Classify:
   - any token outside the vocabulary → 2 (`unrecognised argument: '<token>'`), first one wins;
   - else any known-but-incompatible combination → 3 (`conflicting argument` + detail);
   - else any missing required argument → 4.
4. `--help`/`--version` flags short-circuit before classification; `help <topic>` validates the topic separately (unknown topic → 2).
5. Keep `--no-open` as unrecognised (2).

Precedence: unknown (2) beats conflict (3) beats missing (4). Example: `identify trailer --all --latest` → 2 because `trailer` is unknown to identify, even though `--all --latest` would conflict if the action were identify. `identify --all --latest` → 3.

### Vocabularies

| Selected action | Recognised |
| --- | --- |
| `identify` | `--harness=`, `--provider=`, `--model=`, `--all`, `--latest`, `--agents=` |
| `trailer co-author` / `trailer assisted-by` | the same recipe/mode flags, exactly one subtype |
| `found` / `explain` / `check-reciprocal` | `--harness=`, `--provider=`, `--model=` |
| `index` | `--harness=`, `--provider=`, `--model=`, `--agent=`, `--email=`, `--platform=`, `--search=`, `--free`/`--no-free`, `--reciprocal`/`--no-reciprocal`, `--web`/`--no-web`, `--json`/`--no-json`, and at most one entity kind + id |
| `help` | one optional topic |
| `version` | none |
| all | `--help`/`-h`, `--version`/`-V` (short-circuit) |

`identify --agent=X` and `identify --json` are 2, not 3: both are index vocabulary. `index --all` is 2: `--all` is identify/trailer vocabulary.

### Tests

- Parser classification unit tests (extract a pure helper if needed) for every row in the tables above.
- Exit-code checks for `identify --bogus` (2), `identify foo` (2), `identify trailer` (2), `identify co-author` (2), `identify --json` (2), `trailer co-author assisted-by` (2), `found --all` (2), `index --all` (2), `identify --all --latest` (3), `index --web --no-web` (3), `index agent X --agent=Y` (3), `--bogus` (2), `identify --bogus --help` (0), `version --bogus` (0), `help --bogus` (2, unrecognised topic).
- Update `DESIGN.md` exit-registry examples: `identify --bogus` and `identify trailer` move from 3 to 2; `identify --json` moves from 3 to 2; `index --web --no-web` stays 3.

### Sequencing

Land this parser fix first; it is independent of the multi-agent flags. After the fix but before `--all`/`--latest` are implemented, `identify --all` reports 2 (unrecognised), not 3. The baseline table above records today's 3; this section records the transition.

## Definitions

- **Agent** — a resolved `harness × provider × model` triple, identified by `agent_id`.
- **Session** — the current harness session that the single-agent detection already reads. Not "all sessions in this cwd", and not subagent sessions unless their messages are in the parent transcript.
- **Latest** — today's behaviour: the agent of the newest observed message, or the live detection result when the store has no per-message model.
- **All** — every distinct agent observed on at least one user/assistant message in the current session transcript, in first-observed order.
- **Explicit list** — the ordered `--agents=a,b,c` list. It is not session-derived: each entry is a complete `agent_id` resolved from the rule tables, including duplicates, exactly as written.

Subagent sessions (a parent delegating to a child with its own transcript) are **out of scope** for the first implementation. They can be added later as a separate `--include-subagents` surface; silently folding them in would change what "session" means.

## Decisions recorded up front

- **Subagents:** skipped in v1. Only the current session's own message stream is enumerated.
- **Ordering:** first observed, ties by `agent_id`.
- **Unknown agents:** fail closed (exit 7), no partial STDOUT.
- **Format:** JSONL for multiple `identify` results; single pretty JSON for the default and `--latest`.
- **Default mode:** `--latest` is the explicit name for today's behaviour.
- **Same conflict surface:** explicit `--latest` and `--all` both depend on session message ordering, so they fail in the same places — including against `--agents` and recipe flags. Bare invocation (no mode flag) and bare recipe mode remain allowed.
- **Explicit lists:** `--agents` preserves order and duplicates, and uses recipe-mode detections (no live instance settings).
- **Partial output:** `--agents` outputs the successful prefix, then stops at the first failure and exits with that failure code. Future output modes are noted below.

## CLI surface

| Command | Default | `--latest` | `--all` | `--agents=a,b` |
| --- | --- | --- | --- | --- |
| `identify` | one pretty JSON report | same as default | JSONL, one agent per line | JSONL, one line per listed id, in list order |
| `trailer co-author` | one line | same as default | one line per agent | one line per listed id, in list order |
| `trailer assisted-by` | one line | same as default | one line per agent | one line per listed id, in list order |

`--agents` is independent of the live session: it works in a plain shell, resolves every id against the rule tables, and preserves the list exactly (order and duplicates).

### Why the multi-agent modes conflict

`--all` and explicit `--latest` are **session modes**: they depend on the session's message ordering. `--agents` is an **explicit-list mode**, and recipe flags name one hypothetical combo; neither provides session ordering, so combining either with a session mode is ambiguous. Index flags belong to another action. The CLI rejects these combinations instead of silently ignoring the extra flag.

Bare invocation (no mode flag) keeps today's default, and bare recipe mode stays allowed: there is no explicit session-ordering claim to contradict. The conflict exists only when `--all` or `--latest` is written out.

### Proposed outcome matrix (after the multi-agent flags become recognised)

Unrecognised-for-the-action cases (exit 2) are **not** conflicts and are listed in the parser section: `identify trailer`, `identify co-author`, `identify --json`, `trailer --json`, `trailer co-author assisted-by`, `found --all`, `index --all`, and every other token outside the selected action's vocabulary. They report `unrecognised argument: '<token>'`, not `conflicting argument`. The table below lists the **exit 3** conflicts (both tokens known to the selected action) plus the 4/0 outcomes.

| Invocation | Conflict / reason | Exit | Stderr detail (after `conflicting argument`) |
| --- | --- | --- | --- |
| `identify --all --latest` | mode vs mode | 3 | `--all and --latest are mutually exclusive` |
| `trailer assisted-by --all --latest` | mode vs mode | 3 | same |
| `identify --all --harness=H` (also `--provider=`, `--model=`, or all three) | a session mode is session-wide; a recipe names one hypothetical agent | 3 | `--all cannot be combined with --harness/--provider/--model` |
| `identify --latest --harness=H` (also `--provider=`, `--model=`, or all three) | explicit `--latest` asserts session ordering; a recipe does not provide it | 3 | `--latest cannot be combined with --harness/--provider/--model` |
| `trailer co-author --all --harness=H …` | same | 3 | same |
| `trailer co-author --latest --harness=H …` | same | 3 | same |
| `identify --agents=a,b --all` / `--all --agents=a,b` | two multi-agent modes | 3 | `--agents cannot be combined with --all` |
| `identify --agents=a,b --latest` / `--latest --agents=a,b` | session ordering vs an explicit list | 3 | `--agents cannot be combined with --latest` |
| `identify --agents=a,b --harness=H` (also `--provider=`, `--model=`) | `--agents` already names complete agents | 3 | `--agents cannot be combined with --harness/--provider/--model` |
| `trailer co-author --agents=a,b --harness=H …` | same | 3 | same |
| `trailer --all` / `trailer --agents=a,b` (no subtype) | missing required argument, not a conflict | 4 | existing missing-subtype message |
| `identify --agents=` / `--agents=a,,b` / trailing comma | empty list or empty entry | 4 | `--agents requires at least one agent id` |
| `--all --all` | duplicate same mode | 0 | accepted (idempotent) |
| `--latest --latest` | duplicate same mode | 0 | accepted (idempotent) |
| `--agents=a --agents=b` | repeatable list flag | 0 | appended `[a, b]` |
| `identify --agents=a,a` | duplicate id in the list | 0 | two lines, in place |
| `identify --all --help` / `-h` | help wins | 0 | usage on STDOUT |
| `identify --all --version` / `-V` | version wins | 0 | version on STDOUT |
| `--all` with no action | option without action | 0 | top-level usage (existing no-action behaviour) |

There is no trailer JSON mode: `trailer` always prints one text line per agent, and `identify` always prints JSON. `--json` / `--no-json` belong to `index` only (JSON is index's default; `--no-json` silences it). On `identify` or `trailer`, those flags are **unrecognised for the action** (exit 2), not conflicts.

Non-conflicts that look similar:

- Bare recipe mode (no explicit mode flag) is allowed: there is no session-order claim to contradict.
- Explicit `--latest` + recipe mode is a conflict; see the matrix.
- `--all` on a config-only harness is not a conflict; it returns one agent.
- `--all` on a session that used one model returns one line.
- `--agents` preserves order and duplicates; duplicates are not a conflict.
- `--agents` is repeatable and appends in command-line order.
- `--all` + `--help`/`--version` never reaches validation; help/version win (existing rule).

### Proposed validation order

This is the proposed precedence once `--all`/`--latest` are recognised, so every combination has one exit status. It is not today's parser order.

1. `--help` / `--version` → 0.
2. Unrecognised action word → 2.
3. No action → usage, 0.
4. Any token outside the selected action's vocabulary → 2 (first one): extra action/subtype words (`identify trailer`, `identify co-author`, `trailer co-author assisted-by`), other actions' flags (`identify --json`, `index --all`), and unknown flags (`--bogus`).
5. Known-but-incompatible combinations → 3: `--all` + `--latest`, session mode + recipe, session mode + `--agents`, index toggles, index entity + flag.
6. Missing `trailer` subtype → 4.
7. `--agents` empty list or empty entry → 4.
8. Partial recipe without `--all`/`--agents` → 4.
9. Full recipe with an unknown combo → 7.
10. Live detection unresolved → 8 / 6.
11. `--all` enumeration: unknown pair → 7; policy incomplete → 9.
12. `--agents` list: first unresolved id → 7; first policy-incomplete `identify` id → 9; prior successes stay on STDOUT.

Consequences worth stating:

- `trailer --all` / `trailer --agents=a,b` with no subtype exit 4 (the action is incomplete; no unknown token, no conflict).
- `trailer --json` exits 2 (unknown to trailer) even though the subtype is also missing; unknown tokens outrank missing arguments.
- `trailer --all --latest` exits 3 (both known to trailer) before the missing-subtype check.
- `identify --agents=a,b --all` and `identify --agents=a,b --latest` exit 3; the three multi-agent modes are mutually exclusive.
- `identify --agents=a --harness=H` exits 3 (agents + recipe), not 4 (partial combo).
- `identify --latest --harness=H` exits 3 (explicit session mode + recipe), while bare `identify --harness=H --provider=P --model=M` still resolves the recipe.
- `identify trailer` / `identify co-author` / `identify --json` / `trailer co-author assisted-by` exit 2, not 3.
- `identify --all --bogus` exits 2: an unknown token outranks the `--all` mode.
- `identify --agents=` exits 4 (empty list), before any resolution.
- `identify --agents=unknown` exits 7 at resolution, after any earlier successes have been written.
- `index --all` / `index --agents=a` exit 2; index has no multi-agent concept, so those are unrecognised for the action.
- `index --web --no-web` and `index agent X --agent=Y` exit 3; both tokens are known to index.

### Diagnostics

Existing conflicts print `conflicting argument\n` then usage. `--all` conflicts add one specific line before the usage:

```text
conflicting argument
--all cannot be combined with --latest
<usage>
```

Conflict detail lines (exit 3, both tokens known to the selected action):

- `--agents cannot be combined with --all`
- `--agents cannot be combined with --latest`
- `--latest cannot be combined with --agents`
- `--agents cannot be combined with --harness/--provider/--model`
- `--latest cannot be combined with --harness/--provider/--model`
- `--all and --latest are mutually exclusive`

Missing-argument detail (exit 4):

- `--agents requires at least one agent id`
- the existing bare-`trailer` subtype message
- the existing partial-recipe message

Unrecognised-for-the-action (exit 2):

- the existing `unrecognised argument: '<token>'` line + usage
- `identify trailer`, `identify co-author`, `identify --json`, `trailer --json`, `trailer co-author assisted-by`, `found --all`, `index --all`, `--bogus`

All diagnostics go to STDERR; usage stays on STDOUT. No partial JSON or trailer line is written on any **argument** error. Resolution failures during `--agents` are different: the successful prefix is already written and is intentionally kept (see "Explicit agent lists").

## Explicit agent lists (`--agents`)

### Grammar

`--agents=<agent-id>[,<agent-id>...]`

- Each entry is a complete agent id: exactly 3 dash-separated alphanumeric segments (`<harness>-<provider>-<model>`), optionally with a trailing `@local` (the trailer-email form) stripped.
- Case-insensitive; lowercased before resolution.
- Whitespace around commas is trimmed.
- Empty entries (`--agents=`, `--agents=a,,b`, a trailing comma) are **missing arguments** (exit 4), not unknown agents.
- Repeatable: `--agents=a --agents=b` appends to the list; order is the command-line order. No dedupe.
- Entries are agent ids, not display names/labels. (The index entity view accepts names for dims; `--agents` does not.)

### Resolution

For each entry:

1. Strip `@local`; trim and lowercase.
2. Validate the 3-segment alphanumeric shape. Malformed → exit 7 with the offending id and the expected shape.
3. Resolve each segment through `canonicalIdFor` (strict slug/name/label/alias matching) and `resolveRecipe`.
4. Unknown segment or combo → exit 7 with the offending id.

This is recipe mode: the resulting `Detection` has static rule fields and null instance settings (`*_setting`), because no live session exists for a named agent. That is the same semantics as `identify --harness=H --provider=P --model=M`.

### Order and duplicates

- Output follows the list exactly.
- Duplicate ids are emitted once per occurrence, in place. No dedupe.
- No sorting.

### Partial output on failure

The contract is **output until failure**:

- Process entries left to right.
- Write each success immediately.
- On the first failure, stop; STDOUT keeps the successful prefix; exit with the failure code (7 unknown, 9 policy incomplete for `identify`, etc.).
- If the first entry fails, STDOUT is empty.

This is the current behaviour. A future follow-up (only if users complain) will add explicit output modes:

| Future flag | Semantics |
| --- | --- |
| `--output-until-failure` | current behaviour; explicit spelling of the default |
| `--output-every-success` | continue past failures, write every success, exit with the first/any failure |
| `--output-if-success` | buffer everything; write only if no entry failed; otherwise no STDOUT and the failure exit |

These are not implemented now; they are recorded so the current contract is understood as a choice, not an accident.

### Examples

```console
$ agent-detect identify --agents=opencode-opencodego-deepseekv41flash,opencode-opencodego-glm53flash
{"harness_label":"OpenCode",...}
{"harness_label":"OpenCode",...}

$ agent-detect trailer assisted-by --agents=opencode-opencodego-glm53flash,opencode-opencodego-glm53flash
Assisted-by: OpenCode · GLM 5.3 Flash <opencode-opencodego-glm53flash@local>
Assisted-by: OpenCode · GLM 5.3 Flash <opencode-opencodego-glm53flash@local>

$ agent-detect trailer assisted-by --agents=opencode-opencodego-glm53flash,unknown-agent-id
Assisted-by: OpenCode · GLM 5.3 Flash <opencode-opencodego-glm53flash@local>
$ echo $?
7
```

## Complete `agent-detect --help` draft

This replaces the sparse top-level help. Section order is `ABOUT`, `USAGE`, `OPTIONS`, `ACTIONS`, `DIMS OPTIONS`, `MODES OPTIONS`, `EXIT STATUSES`, `EXAMPLES`: options, then actions, then the specialised shared options, then exit statuses, then examples. Inline options belong to one action; only `DIMS OPTIONS` and `MODES OPTIONS` are shared. Focused help is out of scope: the existing `trailer help` and `index --help` views, and the existing `help <command>` behaviour, stay unchanged.

````text
ABOUT:
Infer the harness, provider, and model of the current agent session, and query the rule registry that decides identity and reciprocity.

USAGE:
`agent-detect [...options] <action> [...arguments]`

OPTIONS:
--help | -h | help
    Show this help information.
--version | -V | version
    Print the agent-detect version.

ACTIONS:
& identify [...dims] [...modes]
    Print the canonical detection report as JSON: harness, provider, model, policy fields, and the resolved agent id.

& found [...dims]
    Print what the detection ladder observed, as JSON. Emits the observation trail even when identity is incomplete (the exit status mirrors the state).

& explain [...dims]
    Print why the determination resolved as it did: per-entity reasons, judged values, sources, and remediation actions, as JSON.

& trailer <type:co-author|assisted-by> [...dims] [...modes]
    Print a commit or post trailer for the detected agent, requires a type:
    co-author
        Outputs: `Co-authored-by: ...` for git commits (e.g. `bevry-vibes/skills#commits.md`).
    assisted-by
        Outputs: `Assisted-by: ...` for issue-tracker posts: issues, pull requests, discussions, and comments (e.g. the GCC AI policy).

& check-reciprocal [...dims]
    Check reciprocity compliance with Bevry's AI policy. Prints "is reciprocal" (exit [0]) or "not reciprocal" (exit [10]).

& index|registry|web [...dims]
    Output the rule index, or the rule for the selected entity and the ids of its associated dims.

    agent <agent> | --agent=<agent> | harness <harness> | provider <provider> | model <model>
        Output for this specific entity (one dim).
    --harness=<harness> | --provider=<provider> | --model=<model>
        Output for this specific entity (one dim), or its agent combination (three dims).
        ! Two dims are a conflict.

    These filters narrow the search view; on an entity view they gate it, and a filtered-out entity fails with exit [14].
    --[no-]free
        If enabled, require membership in the free axis (<provider_map_to_free_models>).
        If disabled, require non-membership.
        If omitted, do not filter.
    --[no-]reciprocal
        If enabled, require the reciprocity of record.
        If disabled, require non-reciprocity.
        If omitted, do not filter.
    --platform=<platform:darwin|macos|linux|windows>
        Captured on that platform. Aliases normalise like the site's `?platform=`.
    --email=<email>
        The trailer email of record (an agent's is its `id@local`).
    --search=<query>
        Site-side free text; passed through to the deep link.

    Index prints JSON by default.
    --[no-]web
        If enabled, also open the equivalent site route.
        If disabled or omitted, do not open.
    --[no-]json
        If enabled or omitted, print JSON.
        If disabled, print nothing: exit status only. A filtered-out entity's STDERR explanation always prints.

DIMS OPTIONS:
Name a harness, provider, or model. Each accepts its canonical id, name, or label; case and punctuation are normalised, so `kimicode`, `Kimi Code`, and `kimi-code` resolve alike. Model names may carry a provider namespace.

--harness=<harness>
    Harness id, name, or label.
--provider=<provider>
    Provider id, name, or label.
--model=<model>
    Model id, name, or label.

For identify, found, explain, trailer, and check-reciprocal, supply all three together to resolve that agent from the rule tables instead of live detection, or supply none for live detection. One or two are incomplete and fail (exit [4]). On index, dims name entities or act as filters; see index.

MODES OPTIONS:
Identify and trailer only. They control which agents the action reports.

--latest
    The agent of the latest message in the current session. The default when no mode flag is given.
--all
    Every agent observed in the current session, in first-observed order. Distinct agents only; duplicates collapse.
--agents=...<agent-id>
    An explicit ordered list of agent ids, split on commas. Order is preserved, duplicates are repeated, and the session is not read. Each id is `<harness>-<provider>-<model>`; the trailer-email form `id@local` is accepted. Repeat the flag to append more ids. With <all> or <agents>, identify prints JSONL (one compact JSON object per line) and trailer prints one line per agent. <agents> processes left to right, keeps the successful prefix, and exits with the first failure.
! [...dims], <agents>, <all> and <latest> are mutually exclusive.

EXIT STATUSES:
[0]  success
[1]  unrecognised error (unexpected/unclassified)
[2]  unrecognised argument (unknown action, flag, or token for the selected action)
[3]  conflicting argument (two recognised tokens that cannot be combined)
[4]  missing required arguments
[5]  incompatible environment refusing run
[6]  incomplete environment preventing run (e.g. missing sqlite3)
[7]  missing specified agent (unknown dims or agent id)
[8]  unable to detect unspecified agent (live detection incomplete)
[9]  agent data incomplete to make a determination
[10] agent data complete and requirement failed
[11] out of memory
[12] index store error (maintainer build)
[13] filesystem I/O error (maintainer build)
[14] found, filtered out (index entity view)

Full registry under `exit status registry` inside `DESIGN.md`

EXAMPLES:
`agent-detect identify`
    Identify the agent of the current session from live detection.
`agent-detect identify --harness=opencode --provider=opencode-go --model=glm-5.3-flash`
    Resolve that agent from the rule tables.
`agent-detect identify --all`
    List every agent observed in the current session.
`agent-detect trailer co-author`
    Print the Co-authored-by trailer for the current agent.
`agent-detect trailer assisted-by --all`
    Print one Assisted-by line for every agent in the current session.
`agent-detect check-reciprocal`
    Check the current agent against Bevry's AI policy.
`agent-detect index`
    Print the rule index.
`agent-detect index --harness=opencode --provider=opencode-go --model=glm-5.3-flash`
    Print the rule for that agent.

````

### Help implementation

**Source of truth.** Build the main help in `core.zig` from section and action-block constants:

| Constant | Used by |
| --- | --- |
| `aboutHelp`, `usageHelp`, `optionsHelp` | main |
| `identifyAction`, `foundAction`, `explainAction`, `trailerAction`, `checkReciprocalAction`, `indexAction` | main |
| `dimsHelp` | main |
| `modesHelp` | main |
| `exitStatusesHelp` | main |
| `examplesHelp` | main |

- `pub const usage = aboutHelp ++ usageHelp ++ optionsHelp ++ identifyAction ++ foundAction ++ explainAction ++ trailerAction ++ checkReciprocalAction ++ indexAction ++ dimsHelp ++ modesHelp ++ exitStatusesHelp ++ examplesHelp;`
- Focused help is out of scope. Leave `trailerUsage`/`indexUsage` and the existing `help <command>` behaviour unchanged. Do not add `helpTextFor` or per-command views in this change.
- Only `dimsHelp` and `modesHelp` are shared groups. Trailer subtypes and index filters/output appear inline under their action, because only that action uses them. If `++` is awkward for the long literals, build the string at runtime with an `ArrayList` in a `renderHelp()` helper; the group constants stay the single source.

**Routing** — unchanged:

- `--help` / `-h` prints the main help, except the existing trailer/index focused views when those actions are selected.
- `help` prints the main help; the existing `help trailer` / `help index` behaviour stays.
- `--version` / `-V` win over help.
- Unknown help topics keep exit [2].
- No arguments → main help, exit [0].

**Style** — no width wraps; one line per description or paragraph, indentation only for option/action bodies; commentary starts with a capital letter; when commentary introduces options, the first option follows immediately with no blank line; action lines start with `& ` (the echo-help marker, not part of the command); action group references live on the action line (`& identify [...dims] [...modes]`), never in the body; shared groups use `[...name]`; optional boolean pairs use `--[no-]flag`; enumerated value sets use `<name:value1|value2>` (`<type:co-author|assisted-by>`, `<platform:darwin|macos|linux|windows>`); multiple values use `...<name>` (`--agents=...<agent-id>`); placeholders use angle brackets (`<agent>`, `<provider_map_to_free_models>`); the literal email form uses backticks without brackets (`id@local`); code snippets use backticks (`Co-authored-by: ...`, `Assisted-by: ...`); the `USAGE` line and each `EXAMPLES` command line are backticked; literal values are backticked (`kimicode`, `Kimi Code`, `kimi-code`); STDOUT, STDERR, and TTY are uppercase in help, docs, and Markdown; exit statuses use `[n]`; square brackets mean optional or exit status; the existing UTF-8 console handling covers the middle dot and em dash.

### Echo-help compatibility

- The top-level help must remain parseable by `agent-detect --help | echo-help --stdin`.
- Follow the git-helper grammar: uppercase section labels; every action line starts with `& ` (the marker tells echo-help a command follows; `& emails` means `agent-detect emails`); action signatures carry `[...group]` references and `...<name>` for multiple values; indented option bodies; `--[no-]flag` for optional booleans; exit statuses in `[n]`.
- Backtick the `USAGE` line and each `EXAMPLES` command line.
- Do not implement or import echo-help in this change; rendering stays external until the Dorothy refactor.
- Verification: once echo-help is available, add the pipe check; for now, a grammar-shape unit test and a manual check.

**Tests**

- `src/help.test.zig` (add it to `build.zig`'s test list):
  - the main help has `ABOUT`/`USAGE`/`OPTIONS`/`ACTIONS`/`DIMS OPTIONS`/`MODES OPTIONS`/`EXIT STATUSES`/`EXAMPLES`, in that order;
  - every action line starts with `& `; `help` and `version` are options (`--help | -h | help`, `--version | -V | version`), not action blocks;
  - action group references are on the action lines (`& identify [...dims] [...modes]`, `& found [...dims]`, `& check-reciprocal [...dims]`), with no group-reference lines in the body;
  - the trailer signature is `& trailer <type:co-author|assisted-by> [...dims] [...modes]`;
  - the index action line is `& index|registry|web [...dims]`; all three are aliases and `[...dims]` applies to all of them;
  - the `USAGE` line and every `EXAMPLES` command line are backticked;
  - actions are separated by exactly one blank line; an action description and its body have no blank line between them;
  - `trailerUsage` and `indexUsage` keep their existing focused text; no new focused views are added;
  - every exit status reference uses `[n]` (for example `exit [14]`); the `EXIT STATUSES` rows are bracketed;
  - optional booleans use `--[no-]flag`; enumerated value sets use `<name:value1|value2>` (`<type:co-author|assisted-by>`, `<platform:darwin|macos|linux|windows>`); multiple values use `...<name>` (`--agents=...<agent-id>`);
  - placeholders are angled (`<agent>`, `<provider_map_to_free_models>`); the literal email form is backticked without brackets (`id@local`); no generic `<id>`; no `[topic]`; code snippets are backticked;
  - literal values are backticked: `kimicode`, `Kimi Code`, `kimi-code`, `id@local`, `DESIGN.md`, `exit status registry`, `bevry-vibes/skills#commits.md`;
  - STDOUT, STDERR, and TTY are uppercase in the help and docs;
  - the full-registry line is `Full registry under \`exit status registry\` inside \`DESIGN.md\``;
  - conflict lines start with `! `; the modes line is unindented: `! [...dims], <agents>, <all> and <latest> are mutually exclusive.`;
  - no view contains `--no-open`;
  - the main help is parseable by `echo-help --stdin` when the tool is available (manual check now).
- Manual CLI checks: `--help`, `-h`, no args, `help`, `help trailer`, `help index`, `help bogus`.

**Docs**

- README gets the per-action vocabulary table; the help remains the primary reference.
- `DESIGN.md`'s exit registry keeps 2/3/4 definitions and updates its examples for the parser reclassification.

## Output contracts

### `identify --all`

**JSONL** — one compact canonical object per line, LF-terminated, no array wrapper, no pretty printing, no blank lines, final newline. Each line is exactly today's `buildJson` object (the 29-field contract), unchanged.

```json
{"harness_label":"OpenCode","harness_name":"opencode","harness_id":"opencode",...,"agent_id":"opencode-opencodego-deepseekv41flash",...}
{"harness_label":"OpenCode","harness_name":"opencode","harness_id":"opencode",...,"agent_id":"opencode-opencodego-glm53flash",...}
```

Consumers read line-by-line and parse each independently. There is no envelope and no `observed_at` field; line order is the only ordering signal.

### `trailer --all`

One line per agent, same keyword, no blank separators:

```text
Assisted-by: OpenCode · DeepSeek V4.1 Flash <opencode-opencodego-deepseekv41flash@local>
Assisted-by: OpenCode · GLM 5.3 Flash <opencode-opencodego-glm53flash@local>
```

### `identify --agents` / `trailer … --agents`

- `identify` always emits JSONL for `--agents`, even with one id (unlike the single-agent default's pretty JSON).
- `trailer` always emits one text line per id, in list order.
- Duplicates are repeated in place; no dedupe.
- On failure, only the successful prefix is written; see "Explicit agent lists".

### `--latest` and the default

Byte-identical to today's output: one pretty-printed JSON document for `identify`, one trailer line for `trailer`.

## LDJSON vs JSONL — the decision

Searched every plan plus git history (`git log -S`, `-G`, commit messages, DESIGN/README/CONTRIBUTING):

- There is **no earlier LDJSON-vs-JSONL decision** in the plans. The `-S'ldjson'` hits are false positives: `ldjson` is a substring of `buildJson`.
- The repo consistently calls line-delimited files **JSONL** (session stores, the retired `known/index.jsonl` state store, dsh/claude/codex transcripts). LDJSON and NDJSON appear nowhere as decisions.

**Decision: JSONL.** One compact JSON object per line, LF newlines. Do not introduce LDJSON/NDJSON as alternate names in help or docs.

## Session agent discovery

### Per-harness sources

| Harness | Session store | Per-message model source | `--all` support |
| --- | --- | --- | --- |
| opencode (v2) | `session_message` | `data.model.providerID` / `data.model.id` | yes |
| opencode (legacy) | `message` + `part` | `data.providerID` / `data.modelID` | yes |
| kilo | `message` | `data.providerID` / `data.modelID` | yes |
| crush | `messages` | `provider`, `model` / `model_name` | yes |
| dsh | session JSONL | `request/header` per request | yes |
| zcode | rollout JSONL | `model-io` records (large-record reader) | yes |
| autoclaw | `sessions.json` transcript | assistant `message.provider/model` | yes |
| pi / qwen / reasonix | session JSONL | per-message model fields where present | verify per store |
| copilot | `session-store.db` | session `agent_name` only | one (latest) |
| cline / codewhale / goose / hermes / kimi-code / minimax-code / mmx / omp / vibe / cursor / zed | config/settings or session metadata | current model only | one (latest) |

Harnesses marked "one" are not failures: they have no per-message model history to enumerate, so `--all` equals `--latest`.

### Algorithm

1. Run the existing live detection to get the base `Detection` (harness, instance settings, latest provider/model, version).
2. Resolve the current session id exactly as single detection does: `OPENCODE_SESSION_ID`, the active session by cwd, or the harness's equivalent.
3. Enumerate distinct `(provider, model)` pairs from the session store, with their first and last observed timestamps.
4. For each pair, clone the base detection's harness/instance fields and apply the pair with the existing `setProvider` + `applyModel` helpers, then compose `agent_id` and reciprocity.
5. Deduplicate by resolved `agent_id`; sort by first observed, ties by `agent_id`.
6. If the store has no history, return the base detection only.
7. If a history-capable store cannot be read, fail with the existing environment/read error (exit 6 / 8) instead of silently returning one agent.

### Alternatives considered

| Option | Verdict |
| --- | --- |
| Enumerate pairs from the session store (chosen) | Authoritative: model is written at message creation time, including switches |
| Read only `model-switched` events | Rejected: not every store emits them, and message data is the source of truth |
| Read the harness config/settings | Rejected: records the current model only, which is exactly today's limitation |
| Scan every session in the cwd | Rejected: mixes separate sessions; the command is about the current session |
| Union of session summaries/compaction text | Rejected: derived data, not per-message truth |
| `--all` as a wrapper that runs `identify` repeatedly | Rejected: `identify` has no session history to select from |

## Failure semantics

- **`--all` unknown pair** (a triple observed in the session that is not in the rule tables): fail closed — no STDOUT, STDERR names the unresolved dims, exit 7. A session-derived set must not silently cite a partial set.
- **`--agents` unknown id**: process the list left to right; keep the successes already written; stop at the unknown id; exit 7 with that id on STDERR. This is the explicit-list partial-output contract, not a fail-closed set.
- **Identity complete, policy data incomplete**: `identify --all` writes every line, then the existing `agent data incomplete to make a determination` explainer on STDERR, exit 9. `identify --agents` writes the line for that id, then stops with 9 (successful prefix kept). `trailer --all` / `trailer --agents` keep today's rule: trailer lines are emitted once identity is complete; policy incompleteness does not block trailer output.
- **Store unreadable**: exit 6 when `sqlite3` is missing (existing behaviour), otherwise the harness's read error. `--agents` is store-independent and never hits this.
- **No history**: one line, exit 0 — identical to `--latest`.
- **No agents at all** (plain shell / undetectable): exit 8, STDERR only.

## Compatibility

- `--latest` is the explicit default; existing invocations are unchanged.
- `--all` is additive; single-agent sessions produce one line.
- `--agents` is additive and store-independent; one id still emits JSONL for `identify`.
- Bare recipe mode is unchanged and single-agent.
- Explicit `--latest` + recipe is a conflict; scripts that wrote that combination before received exit 3 as an unknown flag and still receive 3, now with a recognised-mode diagnostic.
- Unrecognised-for-action flags move from 3 to 2 (e.g. `identify --json`, `identify trailer`). Scripts keying on 3 for those must key on 2.
- Scripts that parse `identify` as one JSON document keep working unless they pass `--all` or `--agents` (both new).

## Implementation impact

| File | Change |
| --- | --- |
| `src/main.zig` | parse `--all` / `--latest` / `--agents=<csv>`; append repeated `--agents`; enforce conflicts; pass a mode + list into `runAction`; loop; leave help routing unchanged (focused help is out of scope) |
| `src/lib/core.zig` | `AgentId` parser/resolver (`resolveAgentId`, reusing the index entity-view shape check + `resolveRecipe`); `SessionAgent` struct; `collectSessionAgents(init)`; per-harness enumerators; `detectionForPair(base, provider, model)`; JSONL emitter; main-help section/action constants; tests |
| `src/lib/core.zig` (`usage`) | compose the complete draft above; `ABOUT`/`USAGE`/`OPTIONS`/`ACTIONS`/`DIMS OPTIONS`/`MODES OPTIONS`/`EXIT STATUSES`/`EXAMPLES`, with inline trailer subtypes and inline index filters/output |
| `src/lib/core.zig` (`trailerUsage` / `indexUsage`) | leave the existing focused views unchanged; focused help is out of scope |
| `README.md` | examples for `identify --all`, `identify --agents=…`, `trailer … --all`, `trailer … --agents=…`; add a per-action flag/vocabulary table (the top-level help is deliberately terse) |
| `DESIGN.md` | output-contract note (JSONL), partial-output contract, exit semantics |
| `build.zig` | add `src/help.test.zig` and any other new test file to the test list |
| `src/*.test.zig` | history enumeration, list order/duplicates, JSONL validity, partial output, conflict exits, one-agent fallback, main-help content |

## Tests

- **Unit** — dedupe by `agent_id` for `--all`; first-observed ordering; tie-break by id; a store with one model returns one.
- **Fixture DB** — an opencode session with DeepSeek, GLM, then DeepSeek again: two lines, DeepSeek first, GLM second; each line parses as JSON; each `agent_id` is correct.
- **Agents order** — `--agents=b,a,b`: `b, a, b` in both JSONL and trailer output; no dedupe, no sorting.
- **Agents grammar** — `@local` stripped; uppercase and surrounding whitespace accepted; malformed id exit 7; empty list/entry exit 4.
- **Agents repeatable** — `--agents=a --agents=b` yields `[a, b]`.
- **Agents partial failure** — `--agents=valid,unknown`: valid line on STDOUT, exit 7, STDERR names the unknown id.
- **Agents policy incomplete** — `--agents=valid,incomplete`: valid line and the incomplete line, then exit 9 (identify); trailer emits both lines.
- **Agents recipe fields** — `*_setting` fields are null, matching existing recipe-mode output.
- **Trailers** — two lines, both carry the requested keyword; order matches identify; no blank lines.
- **Latest** — `--latest` output is byte-identical to no flag.
- **Conflicts (3)** — `--all --latest`; `--all` + recipe; `--latest` + recipe; `--agents` + `--all`/`--latest`/`recipe`; `index --web --no-web`; `index agent X --agent=Y`.
- **Unrecognised (2)** — `identify trailer`, `identify co-author`, `identify --json`, `trailer --json`, `trailer co-author assisted-by`, `found --all`, `index --all`, `--bogus`.
- **Missing (4)** — bare `trailer`, `identify --agents=`, partial recipe, `index agent` with no id.
- **Bare recipe** — `identify --harness=H --provider=P --model=M` (no explicit `--latest`) still resolves the recipe; explicit `--latest` + the same recipe exits 3.
- **Unknown** — a fake pair not in the rules: no STDOUT, exit 7, STDERR names the dims.
- **No history** — a config-only harness: one line.
- **JSONL** — no `[` wrapper, no pretty indentation, final newline, one object per line.
- **Help** — the main help contains `ABOUT`, `USAGE`, `OPTIONS`, `ACTIONS`, `DIMS OPTIONS`, `MODES OPTIONS`, `EXIT STATUSES`, and `EXAMPLES`, in that order; every action line starts with `& `; action group references are on the action lines; trailer subtypes and index filters/output are inline under their actions, not separate sections; `help` and `version` are options (`--help | -h | help`, `--version | -V | version`), not action blocks; the `USAGE` line and `EXAMPLES` commands are backticked; optional booleans use `--[no-]flag`; multiple values use `...<name>` (`--agents=...<agent-id>`); `--json` is documented as index-only; every exit status uses `[n]`; placeholders and code references use angle brackets; code snippets use backticks; conflict lines start with `! `; no retired `--no-open`; each shared group is referenced by at least one action; the output is parseable by `echo-help --stdin`.

## Docs and follow-up

- `README.md`: show `agent-detect trailer assisted-by --all` as the plans workflow, and `agent-detect identify --agents=…` / `trailer … --agents=…` for named lists. Add the per-action vocabulary table so `--json`'s index-only scope (and every other action's flags) is discoverable without reading the parser.
- Focused help remains out of scope; `trailer --help` and `index --help` stay unchanged.
- The generic help ruleset lives at `$DOROTHY/docs/dorothy/help.md`; a Dorothy-specific agent reviews it against every Dorothy command before commit.
- `DESIGN.md` exit registry: note that `--all` can return 7 when any observed agent is unknown, and 9 when any policy axis is undeterminable; `--agents` returns the first failing entry's code after the successful prefix.
- `~/Projects/vibes/skills/plans.md`: once shipped, replace the single `agent-detect trailer assisted-by` with `--all` so a plan cites every agent used in its creation. That is the entire motivation for this change.

## Risks and open questions

- **History is only as good as the store.** Compaction, pruning, or a harness that writes only the latest model caps what `--all` can see. The command reports what the session store retains, never inferred history.
- **Subagents** are excluded in v1; decide whether a later `--include-subagents` is worth the session-model expansion.
- **Registry gaps block plans.** A single unlisted model aborts the whole `--all` (exit 7). That is deliberate, but it makes registry freshness part of the planning workflow. Alternative for later: `--skip-unknown` with a prominent STDERR warning.
- **`--latest` now conflicts with recipes and explicit lists.** That is the requested parity with `--all`: both claim session ordering, which neither a recipe nor a named list supplies. Bare recipe mode remains the escape hatch.
- **`--agents` partial output** is the deliberate default. Users who want all-or-nothing output or all-success output get the future `--output-if-success` / `--output-every-success` flags, not a silent change to this contract.
- **`--agents` is recipe mode.** Instance settings (`*_setting`) are null for every named agent because there is no live session. If a caller expects live settings for the current agent, they should use the bare command or `--latest`, not `--agents`.
- **Duplicates are intentional.** `--agents=a,a` emits two sections; dedupe would hide a caller's list error and break the "order specified" contract.
- **CSV simplicity.** Agent ids contain no commas, so a plain comma split is safe; there is no quoting layer. Empty entries are rejected (exit 4) rather than skipped.
- **One-id asymmetry.** `identify --agents=one` emits one compact JSONL line, while bare `identify` emits a pretty JSON document. This keeps the `--agents` contract uniform at the cost of a visible difference for a single id.
- **JSONL vs pretty JSON.** `identify` stays human-pretty for the single-agent case and becomes compact JSONL for `--all` and `--agents`. That asymmetry is intentional; document it.
- **Windows/Linux parity** — the per-harness enumeration must use the same store paths and SQL as single detection, including the Windows store roots.
- **Ordering** — first observed is chosen; if plans prefer most-recent-first (newest model first), that is a one-line change. Confirm during review.
