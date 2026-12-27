# AGENTS.md

This project conforms to Bevry's skills.
Reference their remote URLs only — do not pull their contents into this file.
When a referenced skill applies with this project's tweaks, the local `<name>.md` file at this repo root references the remote URL and lists the tweaks underneath;
this process is documented in the upstream repo's [local tweaks pattern](https://github.com/bevry-vibes/skills#local-tweaks-pattern).

- https://github.com/bevry-vibes/skills/blob/main/policy.md — **not applied to this project.**
  agent-detect is the enforcement mechanism that policy.md delegates to, so this project must run on all agents, including those that violate that policy; it cannot apply the policy to itself.
- https://github.com/bevry-vibes/skills/blob/main/secrets.md — **applies.** Secrets come only from their documented locations; never probe for them, print them, or commit them
- https://github.com/bevry-vibes/skills/blob/main/author.md — **applies.** Authorship: identities, the co-author and assisted-by trailers, and signing — human commits sign through 1Password, agent-made commits are never signed
- [commits.md](./commits.md) — **applies**, with this project's tweaks (zig build, generated co-author trailer).
- https://github.com/bevry-vibes/skills/blob/main/conventions.md — **applies** (the bevry/base config files stay verbatim above their CUSTOM segments, with this repo's overrides underneath;
  the splat-naming and wrapping rules live upstream in it).
- https://github.com/bevry-vibes/skills/blob/main/minimax.md — **applies** when the running agent is a MiniMax M3 model (its rules gate themselves on model and harness).
- [cloudflare.md](./cloudflare.md) — **applies**, with this project's tweaks (site/ registry deployment, wrangler dev restart after vite builds).
- https://github.com/bevry-vibes/skills/blob/main/plans.md — **applies to every harness** that writes a plan for this project (plans + `ai-export` `.companion.md` companions in `.plans/`; supersedes the `kilo.md` skill, now retired upstream, whose plan tweaks it absorbed).


## token cost

`agent-detect` consumes no model tokens: detection reads only local state (env markers, process ancestry, harness config/session files, the local Kilo DB) and performs no network I/O.
Token cost arises only from the session hosting it — e.g. a live `fixtures capture` runs inside a real agent session, and that session is a model conversation.

## powershell

The bevry-vibes [powershell.md](https://github.com/bevry-vibes/skills/blob/main/powershell.md) skill **applies** the 7.6+ mandate, modern-syntax preferences, the `Set-Content` line-ending traps, IndexOf splicing, and the sqlite3 CLI patterns live there.
This repo's and this host's tweaks — the `* -text` line-ending fact, the broken-tooling fallbacks, cleanup scoping — live in [powershell.md](./powershell.md).
Never round-trip a bulk rewrite through `Set-Content`.

## zig

Build with `./scripts/zig build` (released), `./scripts/zig build dev` (maintainer `fixtures` binary), and `./scripts/zig build test`.
`scripts/zig` reads `minimum_zig_version` from `build.zig.zon`, installs that exact compiler into the gitignored `vendor/zig/` on first use, and always runs that copy — never the host `zig` (Windows: `pwsh scripts/zig.ps1` or `scripts\zig.cmd`; `--check` prints the resolved version and path).
The bevry-vibes [zig.md](https://github.com/bevry-vibes/skills/blob/main/zig.md) skill carries the Zig API notes and general gotchas; this repo's patterns and gotchas live in [zig.md](./zig.md).
The project tracks the latest Zig release (currently 0.17.x); CI reads the same `minimum_zig_version` pin.
The source is split across five files
— `src/lib/rules.zig` (rule tables + pure name resolution)
- `src/lib/index_data.zig` (the embedded index file: parse, filters, regeneration)
- `src/lib/core.zig` (ladder + policy)
- `src/dev/dev.zig` (the dev-gated fixtures surface)
- `src/main.zig` (thin entry + re-exports)
in a strict no-cycles import DAG.

## website

The browsable registry lives at `agent-detect.bevry.me` in `site/` — its own deployment (Cloudflare Worker + static assets, `deno task deploy` from `site/`), never part of the zig binary; it consumes the committed rule tables, the index file (`fixtures/index-data.json`, the same data the released `index` action embeds), and the from-identity channel as data (the site shows declared identifications only). The `agent-detect.bevry.workers.dev` hostname and the `agentdetect.bevry.me` typo 308-redirect to the canonical domain.
Deno is the toolchain: `deno install` (node_modules), `deno task data` (regenerate `site/public/data/` — needs `pwsh` and git on PATH, and resolves the pinned Zig through `scripts/zig`; it also reads the annotated tags for the releases section), `deno task build` (data + vite), `deno task check` (tsc + deno check), `deno task dev` (wrangler dev on 127.0.0.1:8787).
Restart `deno task dev` after every vite build — a stale wrangler asset manifest serves the old bundle as the 942-byte index.html fallback and the page renders blank.

## harness configuration

Never create, modify, or overwrite a harness's config/auth files or set API keys on the user's machine — this includes anything under `~/.<harness>/`, `~/.config/<harness>/`, `%APPDATA%`, and credential stores.
Harness setup, logins, and API keys are the user's responsibility alone, and the user decides when configs change.
This is a hard rule; do not probe for, ask for, offer to set, or write credentials.
`agent-detect` reads these files read-only; the project performs no harness config writes — nothing lands in a sandboxed HOME or anywhere else.
