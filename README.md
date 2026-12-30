# agent-detect

Infers the current agent's **harness**, **provider**, and **model** — multi-harness, multi-OS, multi-arch — so AI agents can identify themselves accurately, as required by various AI policies and skills.

## usage

### installation

There is no npm or crates.io package — agent-detect ships as the prebuilt binaries below, so `npx agent-detect` and friends will 404.

Identify the binary for your platform from the [latest release](https://github.com/bevry-vibes/agent-detect/releases/latest):

| binary                                                                                                                                      | os                   | arch   |
| ------------------------------------------------------------------------------------------------------------------------------------------- | -------------------- | ------ |
| [`agent-detect-windows-x86_64.exe`](https://github.com/bevry-vibes/agent-detect/releases/latest/download/agent-detect-windows-x86_64.exe)   | Windows              | x86_64 |
| [`agent-detect-windows-aarch64.exe`](https://github.com/bevry-vibes/agent-detect/releases/latest/download/agent-detect-windows-aarch64.exe) | Windows              | ARM64  |
| [`agent-detect-macos-x86_64`](https://github.com/bevry-vibes/agent-detect/releases/latest/download/agent-detect-macos-x86_64)               | macOS                | x86_64 |
| [`agent-detect-macos-aarch64`](https://github.com/bevry-vibes/agent-detect/releases/latest/download/agent-detect-macos-aarch64)             | macOS                | ARM64  |
| [`agent-detect-linux-x86_64`](https://github.com/bevry-vibes/agent-detect/releases/latest/download/agent-detect-linux-x86_64)               | Linux (static, musl) | x86_64 |
| [`agent-detect-linux-aarch64`](https://github.com/bevry-vibes/agent-detect/releases/latest/download/agent-detect-linux-aarch64)             | Linux (static, musl) | ARM64  |

> If your platform is not supported, skip ahead to [contributing](#contributing).

Download the binary for your platform using whichever tool is appropriate:

```sh
# example: linux x86_64 (sh) — substitute your platform's asset name from the table above
curl -fLo agent-detect https://github.com/bevry-vibes/agent-detect/releases/latest/download/agent-detect-linux-x86_64
chmod +x agent-detect
```

```powershell
# example: windows x86_64 (powershell 7.6)
Invoke-WebRequest https://github.com/bevry-vibes/agent-detect/releases/latest/download/agent-detect-windows-x86_64.exe -OutFile agent-detect.exe
```

The `-f` flag is load-bearing: without it, a mistyped asset name saves GitHub's "Not Found" page as the binary, which then fails to execute with a baffling error instead of a clear download failure.
(`Invoke-WebRequest` already fails on HTTP errors.)

**Scoop (Windows).** Install with [Scoop](https://scoop.sh/); the manifest includes both Windows x86_64 and ARM64 assets and installs `main/sqlite` as a dependency for live session-store detection:

```powershell
scoop bucket add bevry https://github.com/bevry-vibes/scoop-bucket
scoop install bevry/agent-detect
```

**Homebrew (macOS Apple silicon and Linux).** Install with [Homebrew](https://brew.sh/); the formula includes the macOS arm64 and Linux x86_64/arm64 assets and installs `sqlite` as a dependency for live session-store detection:

```sh
brew trust bevry-vibes/tap
brew install bevry-vibes/tap/agent-detect
```

Homebrew requires non-official taps to be trusted before loading their formulae, and installing only the fully qualified formula does not trust its dependencies; trust the tap first as shown. The formula supports Apple silicon macOS (macOS 15 Sequoia or newer) and Linux on x86_64 and arm64 via [Homebrew on Linux](https://docs.brew.sh/Homebrew-on-Linux) (Tier 1: Ubuntu 24.04 or newer, glibc 2.39 or newer). Intel macOS is not supported by the tap; use the raw `agent-detect-macos-x86_64` binary above. The wrapper adds Homebrew's keg-only `sqlite` to `PATH` for live session-store detection.

**Optional dependencies.** The binary has no required runtime dependencies.
Live detection inside some harnesses (Kilo Code, OpenCode, GitHub Copilot CLI, Crush, Hermes, MiniMax Code) reads that harness's local session store via the `sqlite3` CLI; when it is absent from `PATH` there, `identify`/`trailer`/`check-reciprocal` exit `6` (incomplete environment preventing run) instead of guessing — every other code path never spawns it, so a store-less environment needs nothing else installed.
Zed is the exception: its `settings.json` resolves the pair, so it never needs `sqlite3`.
`index` (and its `registry`/`web` aliases) similarly need the platform's URL opener (`xdg-open` on linux, `open` on macOS, the shell's `start` on Windows) — only when `--web` is given; when it is absent or fails there, they exit `6` too. Every action is offline and prints its JSON by default, so nothing spawns unless asked.

Once downloaded, the use cases:

### identification

Identify your agent (harness, model, provider) via:

```sh
# sh (linux, macos)
./agent-detect identify   # machine-readable JSON report
```

```powershell
# powershell (windows)
.\agent-detect.exe identify   # machine-readable JSON report
```

To see every agent that has appeared in the current session, in first-observed order:

```sh
./agent-detect identify --all   # compact JSONL: one object per line
```

To resolve an explicit ordered list without reading the session (duplicates repeat, order is preserved):

```sh
./agent-detect identify --agents=opencode-opencodego-deepseekv41flash,opencode-opencodego-glm53flash
```

`--latest` is the explicit spelling of the default single-agent mode. `--all` collapses duplicate agents; `--agents` does not deduplicate. An explicit list is resolved from the rule tables (recipe mode), so it works in a plain shell. Harnesses that store only their current model (no per-message history) return that single agent for `--all`.

### actions and flags

The top-level `--help` is the complete reference; this table is the quick vocabulary check.

| action | dims options | modes options | action-only options |
| --- | --- | --- | --- |
| `identify` | `--harness` `--provider` `--model` (all three or none) | `--latest` `--all` `--agents=` | — |
| `found` | same dims | — | — |
| `explain` | same dims | — | — |
| `check-reciprocal` | same dims | — | — |
| `trailer co-author` / `trailer assisted-by` | same dims | `--latest` `--all` `--agents=` | — |
| `index` / `registry` / `web` | one or all three dims | — | `--agent=` `--email=` `--platform=` `--search=` `--[no-]free` `--[no-]reciprocal` `--[no-]web` `--[no-]json` |

Dims name a harness, provider, or model by id, name, or label. Outside `index`, a partial recipe is a missing-argument error; `index` accepts one dim (that entity) or all three (the agent). The index filters and output flags are index-only; every other action treats them as unrecognised.

`identify` prints pretty JSON for the default/`--latest` case and compact JSONL for `--all`/`--agents`. `trailer` always prints one text line per agent, and policy incompleteness does not block it.

### reciprocity compliance

Check your agent (harness, model, provider)'s reciprocity compliance via:

```sh
# sh (linux, macos)
./agent-detect check-reciprocal   # prints "is reciprocal" (0) or "not reciprocal" (10)
```

```powershell
# powershell (windows)
.\agent-detect.exe check-reciprocal   # prints "is reciprocal" (0) or "not reciprocal" (10)
```

A closed-source harness's `harness_open_training` / `harness_closed_training` identify fields mirror the provider pair: the closed-training conjunct passes on a `never`/`opt-in`/`opt-out` value (capability-based, exactly as providers are treated) and fails on `enforced` (verified training) or `NOASSERTION` (a settings read with no clear answer);
an undeterminable state is policy data incomplete so you can correct the data (for zcode: the "Improve experience" toggle) rather than failing silently.

Exit codes — 0 = reciprocal, 10 = not reciprocal, 9 = policy data incomplete, 8 = undetectable, 7 = unknown combo — follow the registry in DESIGN.md "exit status registry"; see it for what each means and what to do.

### failure introspection

When a determination fails or stalls, two actions explain it:

```sh
# sh (linux, macos)
./agent-detect explain   # why the verdict resolved as it did — per-entity reasons, judged values, sources, remediation actions, as JSON
./agent-detect found     # what the detection ladder observed on this machine — the observation trail, as JSON
```

```powershell
# powershell (windows)
.\agent-detect.exe explain   # reasons + remediation, as JSON
.\agent-detect.exe found     # observations, as JSON
```

`explain` never gates on a successful detection — exit-8/9/10 states yield their reasons (which entity, which ladder rung, what to do: fix the setting, switch the entity with suggested reciprocal alternatives, verify a candidate combo first via recipe mode, or contribute the missing sourced value).
`found` is the observation trail for debugging detection and for contributing — the failure actions refer to both `agent-detect found` (gather the evidence now) and [CONTRIBUTING.md](./CONTRIBUTING.md) (the submission workflow).
Both accept a recipe-mode combo (`--harness=H --provider=P --model=M`) to introspect a hypothetical switch before making it.
Their exit codes mirror the state (0/8/9/10) exactly like `check-reciprocal`, so wrappers gate on them identically.

### choosing a trailer

Exactly **one** trailer per artifact — never both on the same commit, and never both on the same issue/PR/discussion/comment.
Precedence: **your org's or harness's instructions win** when they name a trailer type; the table below is the default for when nothing specifies one.

| artifact | trailer | conventions |
| --- | --- | --- |
| git commits | `trailer co-author` | Bevry [commits.md](https://github.com/bevry-vibes/skills/blob/main/commits.md) ("commit identities and verification"); also matches GitHub's native `Co-authored-by` rendering |
| issue-tracker posts — issues, PRs, discussions, comments | `trailer assisted-by` | Bevry commits.md §"github issues, pull requests, discussions, and comments"; the GCC AI policy's `Assisted-by` |

Never guess or cache the identity — generate it fresh for each artifact. Never post the artifact without the resolved trailer; if generation fails, fix it (see [contributing](#contributing)) rather than skip it.

### co-author trailer

For git commits:

```sh
# sh (linux, macos)
git commit --trailer "$(./agent-detect trailer co-author)"
```

```powershell
# powershell (windows)
git commit --trailer "$(.\agent-detect.exe trailer co-author)"
```

### assisted-by trailer

For issue-tracker posts (issues, PRs, discussions, comments):

```sh
# sh (linux, macos)
git commit --trailer "$(./agent-detect trailer assisted-by)"
```

```powershell
# powershell (windows)
git commit --trailer "$(.\agent-detect.exe trailer assisted-by)"
```

For a plan, changelog, or issue covering work from several agents in the current session, emit one line per agent:

```sh
./agent-detect trailer assisted-by --all
```

For a named list, preserve its order and duplicates:

```sh
./agent-detect trailer co-author --agents=opencode-opencodego-deepseekv41flash,opencode-opencodego-glm53flash
```

`--agents` writes the successful prefix before exiting with the first failure (for example exit `7` for an unknown id), so keep the lines already printed. `--all` fails closed instead: an observed agent that is not in the rule tables exits `7` with no lines.

### the registry website

The browsable registry of every known agent (a harness × provider × model combination) — policy fields, reciprocity verdict, and the exact CLI outputs — lives at [agent-detect.bevry.me](https://agent-detect.bevry.me).
Open it from the CLI (the same command on every platform):

```sh
./agent-detect index                                      # the search view — the filtered rule index
./agent-detect index --reciprocal=false --free --platform=linux --web   # filters + open the site
./agent-detect index agent cline-chutes-kimik3            # the agent's view — the result page's facts
./agent-detect index agent cline-chutes-kimik3@local      # the trailer-email form works too
./agent-detect index harness cline --free                 # a dim entity view, gated on the free axis
./agent-detect index --harness=kimi-code --provider=chutes --model=glm-5.2 --web   # all three dims = the agent, opened
```

`index` maps onto the site's routes: no entity is the search view (`/?<filters>`), `index agent|provider|model <id>` the entity views (`/agent/<id>` et al). Dims resolve exactly like the flags (names, labels, and aliases accepted); the urls carry the canonical strict-slug ids the site uses. On an entity view the filters are predicates, never slices — a filter the entity fails exits 14 with each filter's match state on stderr and the structured match report on stdout (unknown agents/dims exit 7). `registry` and `web` are aliases of `index` — the same command, kept for older scripts and fingers.

## contributing

If your platform is not detected, or the `agent-detect` CLI failed, you will need to contribute a patch.
See [CONTRIBUTING.md](./CONTRIBUTING.md) for refresh / add-rule / cut-a-release workflows.

<!-- LICENSE/ -->

## License

Unless stated otherwise all works are:

- Copyright &copy; [Benjamin Lupton](https://balupton.com)

and licensed under:

- [Reciprocal Public License 1.5](http://spdx.org/licenses/RPL-1.5.html)

<!-- /LICENSE -->
