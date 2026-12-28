// Unless explicitly acquired and licensed from Licensor under another
// license, the contents of this file are subject to the Reciprocal Public
// License ("RPL") Version 1.5, or subsequent versions as allowed by the RPL,
// and You may not copy or use this file in either source code or executable
// form, except in compliance with the terms and conditions of the RPL.
//
// All software distributed under the RPL is provided strictly on an "AS IS" basis, WITHOUT WARRANTY OF ANY KIND. See LICENSE.md (RPL-1.5).

// agent-detect rules — the curated rule tables (model / provider / harness) and pure name resolution.
// Data-only: imports std/builtin exclusively and never imports core.zig or dev.zig (the import DAG is rules <- core <- dev <- main, no cycles).
// `binary_names` on each harness rule is the single hand-maintained list of executable names (bare stems first, then platform extensions) shared by the detection ancestry scan and the daemon's in-agent guard, and validated against authored invocations' argv[0] by the fixture tests — the availability/`--version` probes and the capture launch read the authored invocation arrays (the store's `invocations` table / the file's recorded meta), never this list.

const std = @import("std");
const builtin = @import("builtin");

/// one model.
/// `openness` is the openness tier of the model weights: "open-source" (OSI-OSAID compliant), "open-weight" (weights downloadable, training data/code not fully open), or "closed".
/// (The identify output calls this `model_openness`; the former `model_reciprocity` name now belongs to the computed per-entity deduction.)
/// `open_training` / `closed_training` record what YOUR DATA trains as a consequence of the model selection — the model-intrinsic serving arrangements (an OpenRouter contributor-tier listing), independent of the weights' openness: an open model can enable closed-model training and a closed model can enable none.
/// Scope rule (the deduction guidance): model-intrinsic only — a surface- or tier-specific exception (a free period on one provider) stays at the provider level; when the axis could not be determined, record NOASSERTION (researched, inconclusive) or null (never researched) — never guess an axis.
/// `sources` is the array of independent cross-references that informed the `openness` value.
/// URL 1 is the model page (overview); URL 2 follows a hyperlink FROM that page — typically the LICENSE file for HF-hosted models, or the API/access docs for closed models.
/// URL 3+ adds concurrence or insight (e.g. the OSAID 1.0 page for open-source models).
/// Surfaced under `raw["model-urls"]` so a maintainer can audit the deduction from multiple angles.
pub const ModelRule = struct {
    name: []const u8,
    label: []const u8,
    /// optional shorter brand form used in casual references.
    /// e.g. "MiniMax M3" -> "M3".
    /// `null` means no established short form; the canonical output emits `null` and consumers fall back to `label` (or `model_name` if `label` is also unavailable).
    short_title: ?[]const u8 = null,
    openness: ?[]const u8,
    /// SPDX license id of the model's weights, mirroring the harness license semantics (CONTRIBUTING "add a new harness rule"): an SPDX id (`"Apache-2.0"`, `"MIT"`), `"NOASSERTION"` when a license exists but is custom/non-SPDX, `"NONE"` for a verified closed model with no license granted, or `null` when unverified/undisclosed.
    /// Emitted as `model_license` in the canonical output.
    license: ?[]const u8 = null,
    sources: []const []const u8,
    /// the model training pair — see the struct doc above and the deduction guidance (never guess an axis).
    open_training: ?[]const u8 = null,
    closed_training: ?[]const u8 = null,
    /// extra alias display-strings not covered by `name`/`label`/ `short_title` (e.g. the full product name).
    /// Each entry joins the rule's normalized alias set (lowercase + strip non-alphanumeric, whole-string) used by CLI flag resolution — see `canonicalIdFor`.
    /// Keep entries minimal: name/label/ short_title already cover the common forms; add a variation only when a real-world alias is nowhere in those.
    variations: []const []const u8 = &.{},
};
pub const rulesForModels = [_]ModelRule{
    // copilotfusion: GitHub Copilot Fusion — the product's runtime model router/orchestrator (it chooses models and execution patterns per request), not a disclosed backend model.
    // The Copilot app/CLI session store records the selection as the generic selector `auto`; detectCopilot folds that spelling to this rule inside Copilot sessions only.
    // It is deliberately NOT a variation: variations match globally, so an `auto` alias would claim every other harness's own auto selector (Cursor's default, Kilo's auto modes, …) as Copilot Fusion.
    // Training axes stay null (not a property of one knowable model): the reached upstreams are not locally observable, so no axis is guessed.
    .{ .name = "copilotfusion", .label = "Copilot Fusion", .openness = null, .license = null, .sources = &.{ "https://docs.github.com/en/copilot/concepts/models/copilot-fusion", "https://docs.github.com/en/copilot/concepts/auto-model-selection" } },
    // kimi-k3: open-weight — Moonshot's HF card self-describes "open-weight"; its LICENSE is the custom "Kimi K3 License" (MIT-style with a large-scale commercial carve-out), not OSI → NOASSERTION.
    // variations: Chutes stamps secure-enclave served ids with "-TEE" (observed: chutes/moonshotai/Kimi-K3-TEE).
    .{ .name = "kimi-k3", .label = "Kimi K3", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/moonshotai/Kimi-K3", "https://huggingface.co/moonshotai/Kimi-K3/blob/main/LICENSE" }, .variations = &.{ "Kimi-K3-TEE", "k3" } },
    // glm-5.2: open-source — zai-org's card tags it "Pure Open: MIT"; MIT is OSI-approved, and the OSAID 1.0 definition is linked as concurrence for the open-source tier.
    // variations: Chutes TEE spelling (observed: chutes/zai-org/GLM-5.2-TEE).
    .{ .name = "glm-5.2", .label = "GLM 5.2", .openness = "open-source", .license = "MIT", .sources = &.{ "https://huggingface.co/zai-org/GLM-5.2", "https://huggingface.co/zai-org/GLM-5.2/blob/main/LICENSE", "https://opensource.org/ai/open-source-ai-definition" }, .variations = &.{"GLM-5.2-TEE"} },
    // minimax-m3: open-weight — shipped under the "MINIMAX COMMUNITY LICENSE" (non-commercial grant; commercial use past $20M/yr revenue needs authorization), not OSI;
    // the MiniMax blog post concurs it is an open-weight model.
    .{ .name = "minimax-m3", .label = "MiniMax M3", .short_title = "M3", .openness = "open-weight", .sources = &.{ "https://huggingface.co/MiniMaxAI/MiniMax-M3", "https://huggingface.co/MiniMaxAI/MiniMax-M3/blob/main/LICENSE", "https://www.minimax.io/blog/minimax-m3" } },
    // minimax-m3.1-flash: open-weight — the HF card declares `license: other` / `license_name: minimax-community` with a LICENSE file (not an SPDX id, so NOASSERTION);
    // observed as the MiniMax Code CLI's default (`defaultModel: minimax/MiniMax-M3.1-Flash`).
    // variations: the opencode zen free-tier spelling `minimax-m3.1-flash-free` folds here per DESIGN #13 (tier spellings are variations — same weights as the paid alias it rides).
    .{ .name = "minimax-m3.1-flash", .label = "MiniMax M3.1 Flash", .short_title = "M3.1 Flash", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/MiniMaxAI/MiniMax-M3.1-Flash", "https://huggingface.co/MiniMaxAI/MiniMax-M3.1-Flash/blob/main/LICENSE" }, .variations = &.{"minimax-m3.1-flash-free"} },
    // minimax-m2.7: open-weight — NON-COMMERCIAL LICENSE; the weights are downloadable but commercial use requires written authorization, so it is not OSI open-source.
    .{ .name = "minimax-m2.7", .label = "MiniMax M2.7", .short_title = "M2.7", .openness = "open-weight", .sources = &.{ "https://huggingface.co/MiniMaxAI/MiniMax-M2.7", "https://huggingface.co/MiniMaxAI/MiniMax-M2.7/blob/main/LICENSE" } },
    // claude-sonnet-4: closed — API-only (Claude API / Bedrock / Vertex / Foundry); no weights are published anywhere.
    .{ .name = "claude-sonnet-4", .label = "Claude Sonnet 4", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude/sonnet", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    // qwen3.8-max: closed — API-only flagship; no official weights published.
    // qwen.alibaba.com is offline; qwen.ai is the current brand home (blog id = the model's announcement page).
    // Per the Qwen3.8-2.4T-A95B card + qwencloud.com, Max is the official version based on Qwen3.8-2.4T-A95B (the open MoE size of the same generation) — a closed derivative, so it keeps its own rule; no weights, no license granted → NONE.
    // variations: OpenRouter's `0902` release stamp (the id rotated to `qwen/qwen3.8-max-0902` in the 2026-09-07 evergreen snapshot — the same model per the name "Qwen3.8 Max (0902)"; folds per DESIGN #13, same as the `-0731` stamps).
    .{ .name = "qwen3.8-max", .label = "Qwen3.8-Max", .openness = "closed", .license = "NONE", .sources = &.{ "https://qwen.ai/", "https://qwen.ai/blog?id=qwen3.8-max", "https://huggingface.co/Qwen/Qwen3.8-2.4T-A95B" }, .variations = &.{"qwen3.8-max-0902"} },
    // qwen3.8-27b: open-weight — the 27B dense size of the Qwen3.8 open-model family; HF card + LICENSE (Apache-2.0).
    // The official spellings carry the size (27B vs 2.4T-A95B) and bare "Qwen3.8" has no uncontested official claim (it names the collection), so each size keeps its own size-bearing rule; 2.4T gets its own once observed.
    // Qwen3.8-Flash-Next is a separate HF collection (`qwen38-flash-next`) = separate family.
    // variations: Chutes stamps secure-enclave serving ids with "-TEE" (same model, TEE mode);
    // the observed id `chutes/Qwen/Qwen3.8-27B-TEE` (kimi-code's `default_model`) canonicalizes to `qwen3.8-27b-tee` — the `chutes/Qwen/` namespace is catalog prefix, shed by `modelIdAfterNamespace`, so only the bare stamped form needs recording here (2026-09-04: the paired `Qwen/Qwen3.8-27B-TEE` entry this rule used to carry is redundant and was dropped).
    .{ .name = "qwen3.8-27b", .label = "Qwen3.8 27B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/Qwen/Qwen3.8-27B", "https://huggingface.co/Qwen/Qwen3.8-27B/blob/main/LICENSE" }, .variations = &.{"Qwen3.8-27B-TEE"} },
    // deepseek-v4-flash: open-weight — HF card + MIT LICENSE; the weights are downloadable (MIT is OSI, but open-weight is the conservative tier for the hosted API alias).
    // variations: opencode's free-tier alias `deepseek-v4-flash-free` (folded from its own rule 2026-08-29 — same weights, tier spellings are variations per DESIGN #13);
    // Chutes serves the 0731 release stamp with its TEE suffix (observed: chutes/deepseek-ai/DeepSeek-V4-Flash-0731-TEE) — stamp/endpoint spellings coalesce into this model per DESIGN #13.
    // The 0731 stamp is DeepSeek's release date appended to the model name (MMDD), separated by `:` on ollama-cloud (observed: `deepseek-v4-flash:0731`) and by `-` in the kilo/opencode session stores (observed: `deepseek-v4-flash-0731`);
    // the strict slug (non-alphanumerics stripped) makes the two spellings one alias, so a single entry covers both, and the bare `deepseekv4flash0731` fixture/backlog dim with it.
    // Every catalog namespace in front of the stamp — `deepseek-ai/…`, `siliconflow/deepseek-ai/DeepSeek-V4-Flash-0731` — is shed by `modelIdAfterNamespace`, so the bare stamped form is enough.
    // The tdpsk_ spelling is AutoClaw's channel prefix + the 202605 YYYYMM release stamp (observed in the runtime config catalog, 2026-09-06) — same stamp/prefix folding per DESIGN #13.
    // The V4.1 successor (below) is its own rule: DeepSeek's `deepseek-flash` API alias now points at its 1017 checkpoint, while this V4 rule keeps the catalogs that still serve the V4 weights.
    .{ .name = "deepseek-v4-flash", .label = "DeepSeek V4 Flash", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/deepseek-ai/DeepSeek-V4-Flash", "https://huggingface.co/deepseek-ai/DeepSeek-V4-Flash/blob/main/LICENSE" }, .variations = &.{ "DeepSeek-V4-Flash-0731-TEE", "deepseek-v4-flash:0731", "deepseek-v4-flash-vision-exp", "deepseek-v4-flash-free", "tdpsk_deepseek-v4-flash-202605" } },
    // deepseek-v4.1-flash: open-weight — the V4.1 refresh of the Flash line; HF card + MIT LICENSE.
    // variations: `deepseek-flash` is DeepSeek's current API alias (the pricing page names DeepSeek-V4.1-Flash-1017 as the checkpoint serving it) and ZCode's built-in DeepSeek model id (observed 2026-10-27 in the app's bundled provider config and its rollout stores) —
    // a floating alias, so the spelling folds here and moves when upstream repoints it (CONTRIBUTING "model rule identity & family folding");
    // the 1017 MMDD release stamp folds per DESIGN #13 (slug-equal to DeepSeek-V4.1-Flash-1017, so one spelling covers both separators).
    // The retired `deepseek-v4-flash`/`-vision-exp` ids stay on the V4 rule: other provider catalogs still serve those weights, and the alias-to-checkpoint move is followed through `deepseek-flash`.
    // The opencode zen free-tier alias `deepseek-v4.1-flash-free` folds here per DESIGN #13 (tier spellings are variations — same weights as the paid alias it rides).
    // Cline's catalog spells the same checkpoint `~deepseek-flash-latest` (its display name is "DeepSeek Flash Latest (DeepSeek V4.1 Flash 1017)") and,
    // under its OpenRouter provider, `~deepseek/deepseek-flash-latest` ("DeepSeek: DeepSeek Flash Latest"); the selected setting appends the TEE serving-environment
    // stamp as `:tee` (observed 2026-12-14 in Cline's providers.json as `~deepseek/deepseek-flash-latest:tee`). The `~`/namespace markers are shed by
    // `modelIdAfterNamespace` + `slugId`; the `-latest` alias and `:tee` stamp are recorded as variations per DESIGN #13 / CONTRIBUTING ("never trimmed
    // programmatically, never added speculatively") — the Cline catalog's own label is the source tying them to V4.1 Flash 1017.
    .{ .name = "deepseek-v4.1-flash", .label = "DeepSeek V4.1 Flash", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash", "https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash/blob/main/LICENSE", "https://api-docs.deepseek.com/quick_start/pricing" }, .variations = &.{ "deepseek-flash", "deepseek-flash-latest", "deepseek-flash-latest:tee", "DeepSeek-V4.1-Flash-1017", "DeepSeek-V4.1-Flash-1214", "deepseek-v4.1-flash-free", "deepseek-v4.1-flash-fast" } },
    // mistral-large-3: open-weight — Mistral's Large 3 (v25.12) ships Apache-2.0 weights on HF; `closed` was only accurate for the Large 1/2 era.
    .{ .name = "mistral-large-3", .label = "Mistral Large 3", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/mistralai/Mistral-Large-3-675B-Instruct-2512-BF16", "https://huggingface.co/mistralai/Mistral-Large-3-675B-Instruct-2512-BF16/blob/main/LICENSE", "https://docs.mistral.ai/getting-started/models/models_overview/" } },
    // mistral-large-4: open-weight — Mistral Large 4 (Le Chonk), 1T total / 52B active; the final weights landed 2026-10-29 under the Mistral Ecosystem Open-Weight License (modified MIT, not SPDX → NOASSERTION).
    // variations: `mistral-large-latest` moved here when Mistral repointed the floating alias from Large 3.
    .{ .name = "mistral-large-4", .label = "Mistral Large 4", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/mistralai/Mistral-Large-4-1T-A52B", "https://huggingface.co/mistralai/Mistral-Large-4-1T-A52B/blob/main/LICENSE", "https://mistral.ai/news/mistral-large-4-oss/" }, .variations = &.{ "mistral-large-latest", "Mistral-Large-4-1T-A52B" } },
    // pixtral-large-2502: unverified — the February 2025 refresh of Pixtral Large, served on OpenRouter. The 2411 weights are MRL (non-commercial, not SPDX); no HF repository for 2502 was found → openness/license null (never-guess).
    .{ .name = "pixtral-large-2502", .label = "Pixtral Large 2502", .openness = null, .license = null, .sources = &.{ "https://openrouter.ai/mistralai/pixtral-large-2502", "https://mistral.ai/licenses/MRL-0.1.md" } },
    // qwen3.7-plus: closed — API-only; no official weights. Same qwen.ai linkage as qwen3.8-max above.
    .{ .name = "qwen3.7-plus", .label = "Qwen3.7-Plus", .openness = "closed", .sources = &.{ "https://qwen.ai/", "https://qwen.ai/blog?id=qwen3.7-plus" } },
    // qwen-plus / qwen3-coder-plus / qwen3.5-omni-plus / qwen-vl-plus / qwen-mt-plus / qwq-plus / qwen3-vl-plus: closed — API-only variants; no official weights. Each is a distinct policy surface from its open-weight base (qwen3.5, qwen3, qwen3-coder), so none fold into the base. Same qwen.ai linkage.
    .{ .name = "qwen-plus", .label = "Qwen Plus", .openness = "closed", .sources = &.{"https://qwen.ai/"} },
    .{ .name = "qwen3-coder-plus", .label = "Qwen3 Coder Plus", .openness = "closed", .sources = &.{"https://qwen.ai/"} },
    .{ .name = "qwen3.5-omni-plus", .label = "Qwen3.5 Omni Plus", .openness = "closed", .sources = &.{"https://qwen.ai/"} },
    .{ .name = "qwen-vl-plus", .label = "Qwen-VL Plus", .openness = "closed", .sources = &.{"https://qwen.ai/"} },
    .{ .name = "qwen-mt-plus", .label = "Qwen MT Plus", .openness = "closed", .sources = &.{"https://qwen.ai/"} },
    .{ .name = "qwq-plus", .label = "QwQ Plus", .openness = "closed", .sources = &.{"https://qwen.ai/"} },
    .{ .name = "qwen3-vl-plus", .label = "Qwen3-VL Plus", .openness = "closed", .sources = &.{"https://qwen.ai/"} },
    // deepseek-v4-pro: open-weight — the larger sibling of deepseek-v4-flash; HF card + MIT LICENSE.
    // variations: the same MMDD release-date stamp as the flash sibling, here 0813 (catalogued: `deepseek/deepseek-v4-pro-0813`, HF `deepseek-ai/DeepSeek-V4-Pro-0813`) — folded per DESIGN #13 so the dated id can never land as its own rule;
    // the tdpsk_ spelling is AutoClaw's channel prefix + the 202606 YYYYMM stamp (observed in the runtime config catalog, 2026-09-06) — same folding.
    .{ .name = "deepseek-v4-pro", .label = "DeepSeek V4 Pro", .openness = "open-weight", .sources = &.{ "https://huggingface.co/deepseek-ai/DeepSeek-V4-Pro", "https://huggingface.co/deepseek-ai/DeepSeek-V4-Pro/blob/main/LICENSE" }, .variations = &.{ "deepseek-v4-pro-0813", "tdpsk_deepseek-v4-pro-202606" } },
    // llama-4: open-weight — Llama 4 community license (weights downloadable, custom license, not OSI); Scout is the smallest of the family.
    .{ .name = "llama-4", .label = "Llama 4", .openness = "open-weight", .sources = &.{ "https://huggingface.co/meta-llama/Llama-4-Scout-17B-16E", "https://huggingface.co/meta-llama/Llama-4-Scout-17B-16E/blob/main/LICENSE" } },
    // qwen3.5: open-weight — Qwen3.5 weights on HF under the Qwen (Apache-2.0) license; the hosted alias is what most combos run.
    .{ .name = "qwen3.5", .label = "Qwen3.5", .openness = "open-weight", .sources = &.{ "https://huggingface.co/Qwen/Qwen3.5", "https://huggingface.co/Qwen/Qwen3.5/blob/main/LICENSE" } },
    // qwen3: open-weight — the base Qwen3 family (Apache-2.0); used by Cerebras-hosted combos.
    // variations: the ollama local runtime's size-tagged spellings (observed on the maintainer's host 2026-09-20 — `qwen3:1.7b`, `qwen3:0.6b`; local tags are per-install, so the observed sizes are recorded verbatim).
    .{ .name = "qwen3", .label = "Qwen3", .openness = "open-weight", .sources = &.{ "https://huggingface.co/Qwen/Qwen3", "https://huggingface.co/Qwen/Qwen3/blob/main/LICENSE" }, .variations = &.{ "qwen3:1.7b", "qwen3:0.6b" } },
    // granite-3.3-2b: open-weight — IBM Granite 3.3 2B; Apache-2.0 (added for the ollama local runtime 2026-09-20 — the maintainer's explicit need, outside the evergreen gate).
    // The ollama local spelling `granite3.3:2b` slugs to this rule's name — no variation needed.
    .{ .name = "granite-3.3-2b", .label = "Granite 3.3 2B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/ibm-granite/granite-3.3-2b-instruct", "https://huggingface.co/ibm-granite/granite-3.3-2b-instruct/blob/main/LICENSE" } },
    // gemini-3-flash: closed — Google Gemini API-only; no weights.
    .{ .name = "gemini-3-flash", .label = "Gemini 3 Flash", .openness = "closed", .sources = &.{ "https://deepmind.google/technologies/gemini/", "https://ai.google.dev/gemini-api/docs/models" } },
    // gemini-3.1-pro: closed — Google Gemini API-only; no weights.
    .{ .name = "gemini-3.1-pro", .label = "Gemini 3.1 Pro", .openness = "closed", .sources = &.{ "https://deepmind.google/technologies/gemini/", "https://ai.google.dev/gemini-api/docs/models" } },
    // gpt-5-mini: closed — OpenAI API-only; no weights.
    .{ .name = "gpt-5-mini", .label = "GPT-5 mini", .openness = "closed", .sources = &.{ "https://openai.com/index/gpt-5/", "https://platform.openai.com/docs/models" } },
    // gpt-5.5: closed — OpenAI API-only; no weights.
    .{ .name = "gpt-5.5", .label = "GPT-5.5", .openness = "closed", .sources = &.{ "https://openai.com/index/gpt-5/", "https://platform.openai.com/docs/models" } },
    // grok-3-mini: closed — xAI API-only; no weights.
    .{ .name = "grok-3-mini", .label = "Grok 3 mini", .openness = "closed", .sources = &.{ "https://x.ai/grok", "https://docs.x.ai/docs/models" } },
    // grok-4: closed — xAI API-only; no weights.
    .{ .name = "grok-4", .label = "Grok 4", .openness = "closed", .sources = &.{ "https://x.ai/grok", "https://docs.x.ai/docs/models" } },
    // claude-opus-4: closed — API-only; no weights.
    .{ .name = "claude-opus-4", .label = "Claude Opus 4", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude/opus", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    // claude-haiku-4: closed — API-only; no weights.
    .{ .name = "claude-haiku-4", .label = "Claude Haiku 4", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude/haiku", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    // step-3.7-flash: open-weight — verified 2026-09-28 from the stepfun-ai Hugging Face org (the card tags license:apache-2.0; 30 repos, no Step 4 of any kind — see research/scandals.md for the Step 4 distillation note).
    .{ .name = "step-3.7-flash", .label = "Step 3.7 Flash", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/stepfun-ai/Step-3.7-Flash", "https://huggingface.co/stepfun-ai/Step-3.7-Flash/blob/main/LICENSE" } },
    // gpt-oss-120b: open-weight — OpenAI's GPT-OSS flagship; HF card
    // + LICENSE (Apache-2.0).
    .{ .name = "gpt-oss-120b", .label = "GPT-OSS 120B", .openness = "open-weight", .sources = &.{ "https://huggingface.co/openai/gpt-oss-120b", "https://huggingface.co/openai/gpt-oss-120b/blob/main/LICENSE" } },
    // gemma-4-31b: open-weight — Google Gemma 4 family; HF card + LICENSE (Apache-2.0 per the HF tag).
    // variations: Chutes serves this as a "-turbo" TEE spelling (observed: chutes/google/gemma-4-31B-turbo-TEE);
    // no `turbo` repo exists on HF — the official 31B is `gemma-4-31B-it`, so the spelling is a serving variant, folded per DESIGN #13.
    .{ .name = "gemma-4-31b", .label = "Gemma 4 31B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/google/gemma-4-31b-it", "https://huggingface.co/google/gemma-4-31b-it/blob/main/LICENSE" }, .variations = &.{ "gemma-4-31B-turbo-TEE", "gemma-4-31b-it", "gemma-4-31b-it:free" } },
    // gemini-3.5-flash: closed — Google Gemini 3.5 Flash; API-only, no weights.
    .{ .name = "gemini-3.5-flash", .label = "Gemini 3.5 Flash", .openness = "closed", .sources = &.{ "https://deepmind.google/models/", "https://ai.google.dev/gemini-api/docs/models" } },
    // grok-4.5: closed — xAI Grok 4.5; API-only, no weights.
    .{ .name = "grok-4.5", .label = "Grok 4.5", .openness = "closed", .sources = &.{ "https://x.ai/grok", "https://docs.x.ai/docs/models" } },
    // glm-4.7-flash: open-weight — Z.ai GLM 4.7 Flash; HF card + LICENSE.
    .{ .name = "glm-4.7-flash", .label = "Z.ai GLM 4.7 Flash", .openness = "open-weight", .sources = &.{ "https://huggingface.co/zai-org/GLM-4.7-Flash", "https://huggingface.co/zai-org/GLM-4.7-Flash/blob/main/LICENSE" } },
    // fugu-ultra-v1.1: open-weight — Sakana AI Fugu Ultra v1.1 (Japanese MoE); HF card.
    .{ .name = "fugu-ultra-v1.1", .label = "Fugu Ultra v1.1", .openness = "open-weight", .sources = &.{ "https://huggingface.co/sakana-ai/fugu-ultra-v1.1", "https://huggingface.co/sakana-ai/fugu-ultra-v1.1/blob/main/LICENSE" } },
    // deepseek-v3.2: open-weight — DeepSeek V3.2; HF card + MIT LICENSE. variations: Chutes TEE spelling (observed: chutes/deepseek-ai/DeepSeek-V3.2-TEE).
    .{ .name = "deepseek-v3.2", .label = "DeepSeek V3.2", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/deepseek-ai/DeepSeek-V3.2", "https://huggingface.co/deepseek-ai/DeepSeek-V3.2/blob/main/LICENSE" }, .variations = &.{"DeepSeek-V3.2-TEE"} },
    // glm-4.6: open-weight — Z.ai GLM 4.6; HF card + LICENSE.
    .{ .name = "glm-4.6", .label = "Z.ai GLM 4.6", .openness = "open-weight", .sources = &.{ "https://huggingface.co/zai-org/GLM-4.6", "https://huggingface.co/zai-org/GLM-4.6/blob/main/LICENSE" } },
    // kimi-k2.5: open-weight — Moonshot Kimi K2.5; HF card + LICENSE.
    .{ .name = "kimi-k2.5", .label = "Kimi K2.5", .openness = "open-weight", .sources = &.{ "https://huggingface.co/moonshotai/Kimi-K2.5", "https://huggingface.co/moonshotai/Kimi-K2.5/blob/main/LICENSE" } },
    // kimi-k2: open-weight — Moonshot Kimi K2; HF card + LICENSE.
    .{ .name = "kimi-k2", .label = "Kimi K2", .openness = "open-weight", .sources = &.{ "https://huggingface.co/moonshotai/Kimi-K2", "https://huggingface.co/moonshotai/Kimi-K2/blob/main/LICENSE" } },
    // devstral-2: open-weight — Mistral Devstral 2 coding model; HF card + LICENSE.
    .{ .name = "devstral-2", .label = "Devstral 2", .openness = "open-weight", .sources = &.{ "https://huggingface.co/mistralai/Devstral-2", "https://huggingface.co/mistralai/Devstral-2/blob/main/LICENSE" } },
    // nemotron-3-ultra: open-weight — NVIDIA Nemotron 3 Ultra; HF card
    // + LICENSE.
    // variations: the opencode zen free-tier spelling `nemotron-3-ultra-free` folds here per DESIGN #13 (tier spellings are variations).
    // open_training: the zen free period names the NVIDIA free endpoints as training ("your use is logged ... to improve NVIDIA products and services"); the paid spelling escapes it, so opt-out (informational — the reciprocity conjunct consumes only the closed axis).
    .{ .name = "nemotron-3-ultra", .label = "Nemotron 3 Ultra", .openness = "open-weight", .open_training = "opt-out", .sources = &.{ "https://huggingface.co/nvidia/Nemotron-3-Ultra-550B-A55B", "https://huggingface.co/nvidia/Nemotron-3-Ultra-550B-A55B/blob/main/LICENSE" }, .variations = &.{ "nemotron-3-ultra-free", "nemotron-3-ultra-550b-a55b:free" } },
    // qwen3-coder: open-weight — Alibaba Qwen3 Coder; HF card + LICENSE.
    // variations: hyper's serving id spelling (observed: the hyper catalog's `qwen3-coder-480b-a35b-instruct-int4-mixed-ar`), and the opencode `alibaba/` catalog's 480b serving id.
    .{ .name = "qwen3-coder", .label = "Qwen3 Coder", .openness = "open-weight", .sources = &.{ "https://huggingface.co/Qwen/Qwen3-Coder", "https://huggingface.co/Qwen/Qwen3-Coder/blob/main/LICENSE" }, .variations = &.{ "qwen3-coder-480b-a35b-instruct-int4-mixed-ar", "qwen3-coder-480b-a35b-instruct" } },
    // qwen3-32b: open-weight — the 32B dense size of the Qwen3 family; HF card + Apache-2.0 LICENSE.
    // variations: Chutes stamps secure- enclave serving ids with "-TEE" (same model, TEE mode); the observed id `chutes/Qwen/Qwen3-32B-TEE` canonicalizes to `qwen3-32b-tee` / the namespaced form (see qwen3.8-27b).
    .{ .name = "qwen3-32b", .label = "Qwen3 32B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/Qwen/Qwen3-32B", "https://huggingface.co/Qwen/Qwen3-32B/blob/main/LICENSE" }, .variations = &.{"Qwen3-32B-TEE"} },
    // cogito-2.1: open-weight — DeepCogito Cogito 2.1 671B; HF card.
    .{ .name = "cogito-2.1", .label = "Cogito 2.1", .openness = "open-weight", .sources = &.{ "https://huggingface.co/deepcogito/cogito-2.1-671b", "https://huggingface.co/deepcogito/cogito-2.1-671b/blob/main/LICENSE" } },
    // big-pickle: Nous Research's Big Pickle, served on OpenCode Zen; openness unverified → null (never-guess).
    // The zen docs name it a free-period exception that DOES train ("collected data may be used to improve the model") — the training is known, but the axis depends on the unverified openness, so the closed axis records NOASSERTION per the deduction guidance (never guess an axis).
    // The openness is null, so the openness check gives exit 9 before the training pair is read. Rule-only for now (the autoclaw-precedent coverage exemption) until a fixture combo exists.
    .{ .name = "big-pickle", .label = "Big Pickle", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"}, .closed_training = "NOASSERTION" },
    // muse-spark-1.2: open-weight — Meta Superintelligence Labs' Muse Spark generation; the Muse Spark Open 816B-A42B weights landed 2026-10-15 under the custom Muse Model License (not SPDX → NOASSERTION).
    // The OpenRouter contributor-tier listing ("muse-spark-1.2-contributor") trains on request data — the training is known, but nothing in the tier terms asserts WHAT it trains, and nothing prohibits closed-model training; the open-lab-model reading is an inference only.
    // Per the deduction guidance (never guess an axis), the closed axis records NOASSERTION: the axis could not be determined (researched, the terms do not say). The open axis is never for the self-hosted weights.
    // variations: "-contributor" is OpenRouter's contributor-tier listing of the same model name (observed on OR + opencode-go); the open-weight release is served as "Muse Spark Open".
    .{ .name = "muse-spark-1.2", .label = "Muse Spark 1.2", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/meta-models/Muse-Spark-Open-816B-A42B", "https://huggingface.co/meta-models/Muse-Spark-Open-816B-A42B/blob/main/LICENSE", "https://research.meta.ai/blog/muse-spark-open" }, .open_training = "never", .closed_training = "NOASSERTION", .variations = &.{ "muse-spark-1.2-contributor", "Muse-Spark-Open", "meta-models/Muse-Spark-Open-816B-A42B" } },
    // claude-fable-5: closed — Anthropic Claude Fable 5; API-only, no weights.
    .{ .name = "claude-fable-5", .label = "Claude Fable 5", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    // gpt-4o: closed — OpenAI GPT-4o; API-only, no weights.
    .{ .name = "gpt-4o", .label = "GPT-4o", .openness = "closed", .sources = &.{ "https://openai.com/api/pricing/", "https://platform.openai.com/docs/models" } },
    // grok-3: closed — xAI Grok 3; API-only, no weights.
    .{ .name = "grok-3", .label = "Grok 3", .openness = "closed", .sources = &.{ "https://x.ai/grok", "https://docs.x.ai/docs/models" } },
    // glm-4.7: open-weight — Z.ai GLM 4.7; HF card + LICENSE.
    // variations: `zai-glm-4.7` (folded from its own rule 2026-08-29 — same zai-org weights on the Cerebras-hosted free trial;
    // the old rule's "Z.ai GLM 4.7" label shares the spelling's slug, so one variation covers both).
    .{ .name = "glm-4.7", .label = "GLM 4.7", .openness = "open-weight", .sources = &.{ "https://huggingface.co/zai-org/GLM-4.7", "https://huggingface.co/zai-org/GLM-4.7/blob/main/LICENSE" }, .variations = &.{"zai-glm-4.7"} },
    // deepseek-r1: open-weight — DeepSeek R1; HF card + LICENSE.
    .{ .name = "deepseek-r1", .label = "DeepSeek R1", .openness = "open-weight", .sources = &.{ "https://huggingface.co/deepseek-ai/DeepSeek-R1", "https://huggingface.co/deepseek-ai/DeepSeek-R1/blob/main/LICENSE" } },
    // gemini-3-pro: closed — Google Gemini 3 Pro; API-only, no weights.
    .{ .name = "gemini-3-pro", .label = "Gemini 3 Pro", .openness = "closed", .sources = &.{ "https://deepmind.google/models/", "https://ai.google.dev/gemini-api/docs/models" } },
    // gemma-3-27b: open-weight — Google Gemma 3 27B; HF card + LICENSE.
    .{ .name = "gemma-3-27b", .label = "Gemma 3 27B", .openness = "open-weight", .sources = &.{ "https://huggingface.co/google/gemma-3-27b-it", "https://huggingface.co/google/gemma-3-27b-it/blob/main/LICENSE" } },
    // phi-4: open-weight — Microsoft Phi-4; HF card + LICENSE.
    .{ .name = "phi-4", .label = "Phi-4", .openness = "open-weight", .sources = &.{ "https://huggingface.co/microsoft/phi-4", "https://huggingface.co/microsoft/phi-4/blob/main/LICENSE" } },
    // phi-4-mini: open-weight — Microsoft Phi-4 Mini; HF card + LICENSE.
    .{ .name = "phi-4-mini", .label = "Phi-4 Mini", .openness = "open-weight", .sources = &.{ "https://huggingface.co/microsoft/phi-4-mini-instruct", "https://huggingface.co/microsoft/phi-4-mini-instruct/blob/main/LICENSE" } },
    // command-a: open-weight — Cohere Command A; HF card + LICENSE.
    .{ .name = "command-a", .label = "Command A", .openness = "open-weight", .sources = &.{ "https://huggingface.co/CohereForAI/c4ai-command-a-03-2025", "https://huggingface.co/CohereForAI/c4ai-command-a-03-2025/blob/main/LICENSE" } },
    // command-a-plus: open-weight — Cohere Command A+ (05-2026); the HF card is gated (the API returns 401), so weights are available on access, not public. Same Cohere HF linkage as command-a, distinct model.
    .{ .name = "command-a-plus", .label = "Command A Plus", .openness = "open-weight", .sources = &.{ "https://huggingface.co/CohereLabs/c4ai-command-a-plus-05-2026", "https://huggingface.co/CohereLabs/c4ai-command-a-plus-05-2026/blob/main/LICENSE" } },
    // command-r-plus: open-weight — Cohere Command R+ (08-2024); HF card + LICENSE.
    .{ .name = "command-r-plus", .label = "Command R Plus", .openness = "open-weight", .sources = &.{ "https://huggingface.co/CohereLabs/c4ai-command-r-plus-08-2024", "https://huggingface.co/CohereLabs/c4ai-command-r-plus-08-2024/blob/main/LICENSE" } },
    // north-mini-code: open-weight — Cohere Labs North Mini Code; Apache-2.0 (added by the 2026-09-20 free-axis refresh — free on OpenRouter, clears the evergreen set).
    // variations: the free-tier spellings (observed on Kilo Gateway: `cohere/north-mini-code:free` → `northminicodefree`).
    .{ .name = "north-mini-code", .label = "North Mini Code", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/CohereLabs/North-Mini-Code-1.0", "https://huggingface.co/CohereLabs/North-Mini-Code-1.0/blob/main/LICENSE" }, .variations = &.{ "north-mini-code:free", "cohere/north-mini-code:free" } },
    // ling-3.0-flash: open-weight — InclusionAI Ling 3.0 Flash; HF card.
    // variations fold the domain fine-tune spellings that ride the family on the free surfaces (the -fin finance tune is OpenRouter/ZenMux/Vercel's free listing; the -sante health tune is OpenRouter's — the same coalescing the 2026-09-20 free-axis refresh recorded).
    .{ .name = "ling-3.0-flash", .label = "Ling 3.0 Flash", .openness = "open-weight", .sources = &.{ "https://huggingface.co/inclusionai/Ling-3.0-Flash", "https://huggingface.co/inclusionai/Ling-3.0-Flash/blob/main/LICENSE" }, .variations = &.{ "ling-3.0-flash-fin", "ling-3.0-flash-fin-free", "ling-3.0-flash-sante" } },
    // ling-3.0-flash-vl: open-weight — InclusionAI Ling 3.0 Flash VL (the vision-language tune); MIT (added by the 2026-09-20 free-axis refresh — free on OpenRouter and ZenMux, clears the evergreen set).
    .{ .name = "ling-3.0-flash-vl", .label = "Ling 3.0 Flash VL", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/inclusionAI/Ling-3.0-flash-VL", "https://huggingface.co/inclusionAI/Ling-3.0-flash-VL/blob/main/LICENSE" } },
    // dots-3-note-preview: open-weight — dots-studio Dots3 Note (preview); Apache-2.0 (added by the 2026-09-20 free-axis refresh — free on OpenRouter and ZenMux, clears the evergreen set).
    // The free model may train on prompts/responses per Kilo's free-tier policy opt-in; the paid model does not train (never).
    .{ .name = "dots-3-note-preview", .label = "Dots 3 Note Preview", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/dots-studio/dots3-note-prev", "https://huggingface.co/dots-studio/dots3-note-prev/blob/main/LICENSE" }, .open_training = "opt-in", .closed_training = "never", .variations = &.{ "dots3-note-prev", "dots-3-note-preview:free", "dots-studio/dots-3-note-preview:free" } },
    // nex-n2.5-mini / nex-n2.5-pro: open-weight — Nex AGI N2.5; Apache-2.0 (added by the 2026-09-20 free-axis refresh — free on OpenRouter, clear the evergreen set).
    .{ .name = "nex-n2.5-mini", .label = "Nex N2.5 Mini", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/nex-agi/Nex-N2.5-mini", "https://huggingface.co/nex-agi/Nex-N2.5-mini/blob/main/LICENSE" } },
    .{ .name = "nex-n2.5-pro", .label = "Nex N2.5 Pro", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/nex-agi/Nex-N2.5-Pro", "https://huggingface.co/nex-agi/Nex-N2.5-Pro/blob/main/LICENSE" } },
    // inkling / inkling-small: open-weight — Thinking Machines Inkling; Apache-2.0 (added by the 2026-09-20 free-axis refresh — free on OpenRouter, clear the evergreen set).
    .{ .name = "inkling", .label = "Inkling", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/thinkingmachines/Inkling", "https://huggingface.co/thinkingmachines/Inkling/blob/main/LICENSE" } },
    .{ .name = "inkling-small", .label = "Inkling Small", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/thinkingmachines/Inkling-Small", "https://huggingface.co/thinkingmachines/Inkling-Small/blob/main/LICENSE" } },
    // ling-2.6-1t: open-weight — InclusionAI Ling 2.6 1T; HF card.
    .{ .name = "ling-2.6-1t", .label = "Ling 2.6 1T", .openness = "open-weight", .sources = &.{ "https://huggingface.co/inclusionai/Ling-2.6-1T", "https://huggingface.co/inclusionai/Ling-2.6-1T/blob/main/LICENSE" } },
    // olmo-3-32b-think: open-weight — Ai2 OLMo 3 32B Think; HF card + LICENSE.
    .{ .name = "olmo-3-32b-think", .label = "OLMo 3 32B Think", .openness = "open-weight", .sources = &.{ "https://huggingface.co/allenai/OLMo-3-32B-Think", "https://huggingface.co/allenai/OLMo-3-32B-Think/blob/main/LICENSE" } },
    // doubao-seed-2.1: ByteDance Doubao Seed 2.1; reciprocity unverified.
    .{ .name = "doubao-seed-2.1", .label = "Doubao Seed 2.1", .openness = null, .sources = &.{} },
    // ernie-4.5: open-weight — Baidu's ERNIE 4.5 family ships downloadable weights under Apache-2.0 (the 21B-A3B text and VL variants are on HF); the hosted API is a separate serving surface.
    .{ .name = "ernie-4.5", .label = "ERNIE 4.5", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/baidu/ERNIE-4.5-21B-A3B-PT", "https://huggingface.co/baidu/ERNIE-4.5-21B-A3B-PT/blob/main/LICENSE" } },
    // hunyuan-t1: open-weight — Tencent Hunyuan T1; HF card + LICENSE.
    .{ .name = "hunyuan-t1", .label = "Hunyuan T1", .openness = "open-weight", .sources = &.{ "https://huggingface.co/Tencent-Hunyuan/Hunyuan-T1", "https://huggingface.co/Tencent-Hunyuan/Hunyuan-T1/blob/main/LICENSE" } },
    // mistral-small-3: open-weight — Mistral Small 3; HF card + LICENSE.
    // variations: `mistral-small-latest` — Mistral's floating alias for the current Small (floating aliases fold as variations per CONTRIBUTING "model rule identity & family folding"; move it when the upstream repoints it).
    .{ .name = "mistral-small-3", .label = "Mistral Small 3", .openness = "open-weight", .sources = &.{ "https://huggingface.co/mistralai/Mistral-Small-3", "https://huggingface.co/mistralai/Mistral-Small-3/blob/main/LICENSE" }, .variations = &.{"mistral-small-latest"} },
    // qwen3.6: open-weight — Alibaba Qwen3.6; HF card + LICENSE.
    .{ .name = "qwen3.6", .label = "Qwen3.6", .openness = "open-weight", .sources = &.{ "https://huggingface.co/Qwen/Qwen3.6", "https://huggingface.co/Qwen/Qwen3.6/blob/main/LICENSE" } },
    // qwen3.6-27b: open-weight — the 27B dense size of the Qwen3.6 family (same size-bearing-rule doctrine as qwen3.8-27b); HF card
    // + Apache-2.0 LICENSE. variations: Chutes TEE serving ids (see
    // qwen3.8-27b).
    .{ .name = "qwen3.6-27b", .label = "Qwen3.6 27B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/Qwen/Qwen3.6-27B", "https://huggingface.co/Qwen/Qwen3.6-27B/blob/main/LICENSE" }, .variations = &.{"Qwen3.6-27B-TEE"} },
    // llama-3.1-8b: open-weight — Meta Llama 3.1 8B; HF card + LICENSE.
    .{ .name = "llama-3.1-8b", .label = "Llama 3.1 8B", .openness = "open-weight", .sources = &.{ "https://huggingface.co/meta-llama/Llama-3.1-8B", "https://huggingface.co/meta-llama/Llama-3.1-8B/blob/main/LICENSE" } },
    // nemotron-3-super: open-weight — NVIDIA Nemotron 3 Super; HF card
    // + LICENSE.
    .{ .name = "nemotron-3-super", .label = "Nemotron 3 Super", .openness = "open-weight", .sources = &.{ "https://huggingface.co/nvidia/Nemotron-3-Super-120B-A12B", "https://huggingface.co/nvidia/Nemotron-3-Super-120B-A12B/blob/main/LICENSE" } },
    // nemotron-3-nano: open-weight — NVIDIA Nemotron 3 Nano; HF card + LICENSE.
    .{ .name = "nemotron-3-nano", .label = "Nemotron 3 Nano", .openness = "open-weight", .sources = &.{ "https://huggingface.co/nvidia/Nemotron-3-Nano-30B-A3B", "https://huggingface.co/nvidia/Nemotron-3-Nano-30B-A3B/blob/main/LICENSE" }, .variations = &.{"nemotron-3-nano:4b"} },
    // llama-3.3-70b: open-weight — Meta Llama 3.3 70B; HF card + LICENSE. variations: hyper's serving id spelling (observed: the hyper catalog's `llama-3.3-70b-instruct`).
    .{ .name = "llama-3.3-70b", .label = "Llama 3.3 70B", .openness = "open-weight", .sources = &.{ "https://huggingface.co/meta-llama/Llama-3.3-70B-Instruct", "https://huggingface.co/meta-llama/Llama-3.3-70B-Instruct/blob/main/LICENSE" }, .variations = &.{"llama-3.3-70b-instruct"} },
    // llama-4-maverick: open-weight — Meta Llama 4 Maverick; HF card + LICENSE.
    // variations: hyper's serving id spelling (observed: the hyper catalog's `llama-4-maverick-17b-128e-instruct-fp8`).
    .{ .name = "llama-4-maverick", .label = "Llama 4 Maverick", .openness = "open-weight", .sources = &.{ "https://huggingface.co/meta-llama/Llama-4-Maverick-17B-128E-Instruct", "https://huggingface.co/meta-llama/Llama-4-Maverick-17B-128E-Instruct/blob/main/LICENSE" }, .variations = &.{"llama-4-maverick-17b-128e-instruct-fp8"} },
    // kimi-k2.7-code: open-weight — Moonshot Kimi K2.7 Code; HF card + LICENSE.
    .{ .name = "kimi-k2.7-code", .label = "Kimi K2.7 Code", .openness = "open-weight", .sources = &.{ "https://huggingface.co/moonshotai/Kimi-K2.7-Code", "https://huggingface.co/moonshotai/Kimi-K2.7-Code/blob/main/LICENSE" } },
    // grok-4.20: closed — xAI Grok 4.20; API-only, no weights.
    .{ .name = "grok-4.20", .label = "Grok 4.20", .openness = "closed", .sources = &.{ "https://x.ai/grok", "https://docs.x.ai/docs/models" } },
    // minimax-m2.5: open-weight — MiniMax M2.5; HF card + LICENSE.
    .{ .name = "minimax-m2.5", .label = "MiniMax M2.5", .openness = "open-weight", .sources = &.{ "https://huggingface.co/MiniMaxAI/MiniMax-M2.5", "https://huggingface.co/MiniMaxAI/MiniMax-M2.5/blob/main/LICENSE" } },
    // qwen3.6-max: closed — Alibaba Qwen3.6 Max; hosted flagship, API-only, no weights.
    .{ .name = "qwen3.6-max", .label = "Qwen3.6-Max", .openness = "closed", .sources = &.{ "https://qwen.ai/", "https://qwen.ai/blog?id=qwen3.6-max" } },
    // qwen3.7-flash: open-weight — Alibaba Qwen3.7 Flash; HF card + LICENSE.
    .{ .name = "qwen3.7-flash", .label = "Qwen3.7-Flash", .openness = "open-weight", .sources = &.{ "https://huggingface.co/Qwen/Qwen3.7-Flash", "https://huggingface.co/Qwen/Qwen3.7-Flash/blob/main/LICENSE" } },
    // gpt-5.2: closed — OpenAI GPT-5.2; API-only, no weights.
    .{ .name = "gpt-5.2", .label = "GPT-5.2", .openness = "closed", .sources = &.{ "https://openai.com/index/gpt-5/", "https://platform.openai.com/docs/models" } },
    // gpt-5.6-sol: closed — OpenAI GPT-5.6 Sol; API-only, no weights.
    .{ .name = "gpt-5.6-sol", .label = "GPT-5.6 Sol", .openness = "closed", .sources = &.{ "https://openai.com/index/gpt-5/", "https://platform.openai.com/docs/models" } },
    // gpt-5.6-luna: closed — OpenAI GPT-5.6 Luna; API-only, no weights.
    .{ .name = "gpt-5.6-luna", .label = "GPT-5.6 Luna", .openness = "closed", .sources = &.{ "https://openai.com/index/gpt-5/", "https://platform.openai.com/docs/models" } },
    // claude-sonnet-5: closed — Anthropic Claude Sonnet 5; API-only, no weights.
    .{ .name = "claude-sonnet-5", .label = "Claude Sonnet 5", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude/sonnet", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    // claude-opus-5: closed — Anthropic Claude Opus 5; API-only, no weights.
    .{ .name = "claude-opus-5", .label = "Claude Opus 5", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude/opus", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    // gemini-2.5-pro: closed — Google Gemini 2.5 Pro; API-only, no weights.
    .{ .name = "gemini-2.5-pro", .label = "Gemini 2.5 Pro", .openness = "closed", .sources = &.{ "https://deepmind.google/models/", "https://ai.google.dev/gemini-api/docs/models" } },
    // qwen3.5-397b-a17b: open-weight — the MoE flagship of the Qwen3.5 open line (Apache-2.0 per HF tag);
    // the official spelling carries the size, and the bare 3.5 name is claimed by `Qwen/Qwen3.5` — held by the `qwen3.5` hosted-alias rule — so this release is its own size-bearing rule.
    // variations: Chutes TEE spelling (observed: chutes/Qwen/Qwen3.5-397B-A17B-TEE).
    .{ .name = "qwen3.5-397b-a17b", .label = "Qwen3.5 397B A17B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/Qwen/Qwen3.5-397B-A17B", "https://huggingface.co/Qwen/Qwen3.5-397B-A17B/blob/main/LICENSE" }, .variations = &.{"Qwen3.5-397B-A17B-TEE"} },
    // qwen3-235b-a22b: open-weight — the MoE flagship size of the Qwen3 family;
    // the canonical name bears no release stamp, but the catalogues do: `qwen/qwen3-235b-a22b-2507` (OpenRouter/tracked set) and the HF repo `Qwen/Qwen3-235B-A22B-Instruct-2507`, both the 2507 MMDD stamp on these same 235B-A22B weights (the `Thinking-2507` repo the rule cites is the same stamp)
    // — folded as variations per DESIGN #13, never as a separate dated rule.
    // base Qwen3 line (Apache-2.0; the 2507 refresh ships Instruct and Thinking template variants of the same weights, stamp/ template spellings coalesced per DESIGN #13).
    // variations: Chutes TEE spelling (observed: chutes/Qwen/ Qwen3-235B-A22B-Thinking-2507-TEE).
    .{ .name = "qwen3-235b-a22b", .label = "Qwen3 235B A22B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/Qwen/Qwen3-235B-A22B-Thinking-2507", "https://huggingface.co/Qwen/Qwen3-235B-A22B-Thinking-2507/blob/main/LICENSE" }, .variations = &.{ "Qwen3-235B-A22B-Thinking-2507-TEE", "Qwen3-235B-A22B-Instruct-2507", "qwen3-235b-a22b-2507" } },
    // kimi-k2.6: open-weight — Moonshot Kimi K2.6; LICENSE is a custom "Modified MIT License" (© 2026 Moonshot; not plain MIT, not SPDX → NOASSERTION).
    // variations: Chutes TEE spelling (observed: chutes/moonshotai/Kimi-K2.6-TEE).
    .{ .name = "kimi-k2.6", .label = "Kimi K2.6", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/moonshotai/Kimi-K2.6", "https://huggingface.co/moonshotai/Kimi-K2.6/blob/main/LICENSE" }, .variations = &.{"Kimi-K2.6-TEE"} },
    // glm-5.1: open-weight — Z.ai GLM 5.1; LICENSE is plain MIT (© 2026 Zhipu AI) but the card carries no "Pure Open"/OSAID claim (unlike GLM-5.2), so it keeps the conservative open-weight tier.
    // variations: Chutes TEE spelling (observed: chutes/zai-org/GLM-5.1-TEE).
    .{ .name = "glm-5.1", .label = "GLM 5.1", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/zai-org/GLM-5.1", "https://huggingface.co/zai-org/GLM-5.1/blob/main/LICENSE" }, .variations = &.{"GLM-5.1-TEE"} },
    // mistral-nemo-instruct-2407: open-weight — Mistral Nemo (Apache-2.0 per the HF license tag; the repo ships no LICENSE file, so the license text URL is the second source).
    // Single size, so the id carries the 2407 stamp, not a param size.
    // variations: Chutes TEE spelling (observed: chutes/unsloth/ Mistral-Nemo-Instruct-2407-TEE — unsloth namespace, official weights).
    .{ .name = "mistral-nemo-instruct-2407", .label = "Mistral Nemo Instruct 2407", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/mistralai/Mistral-Nemo-Instruct-2407", "https://www.apache.org/licenses/LICENSE-2.0" }, .variations = &.{"Mistral-Nemo-Instruct-2407-TEE"} },
    // nemotron-3-nano-omni: open-weight — NVIDIA Nemotron 3 Nano Omni (multimodal line of the nano tier; official HF repos are the A3B-Reasoning quantizations, single size so the id omits it, per the `nemotron-3-nano` convention).
    // LICENSE: HF tag `other` (custom NVIDIA terms; no LICENSE file in the repos) → NOASSERTION; card is the only independent doc.
    // variations: Chutes TEE spelling (observed bare: chutes/Nemotron-3-Nano- Omni-30B-TEE — no namespace, so the bare form suffices) and the NIM catalog spelling (the 2026-09-20 free-axis refresh — free on OpenRouter and NIM).
    .{ .name = "nemotron-3-nano-omni", .label = "Nemotron 3 Nano Omni", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{"https://huggingface.co/nvidia/Nemotron-3-Nano-Omni-30B-A3B-Reasoning-BF16"}, .variations = &.{ "Nemotron-3-Nano-Omni-30B-TEE", "nemotron-3-nano-omni-30b-a3b-reasoning", "nemotron-3-nano-omni-30b-a3b-reasoning:free", "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free" } },
    // nemotron-3.5-lightning: open-weight — NVIDIA Nemotron 3.5 Lightning 30B A3B; the NVIDIA Open Model License is custom (not SPDX) → NOASSERTION (added by the 2026-09-20 free-axis refresh — free on OpenRouter and NIM, clears the evergreen set).
    // variations: the opencode zen free-tier spelling `nemotron-3.5-lightning-free` folds here per DESIGN #13 (tier spellings are variations — same weights as the paid lane it rides).
    // open_training: the zen free period names the NVIDIA free endpoints as training ("your use is logged ... to improve NVIDIA products and services"); the paid spelling escapes it, so opt-out (informational — the reciprocity conjunct consumes only the closed axis).
    .{ .name = "nemotron-3.5-lightning", .label = "Nemotron 3.5 Lightning", .openness = "open-weight", .license = "NOASSERTION", .open_training = "opt-out", .sources = &.{ "https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-BF16", "https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-BF16/blob/main/LICENSE" }, .variations = &.{ "nemotron-3.5-lightning-30b-a3b", "nemotron-3.5-lightning-free" } },
    // glm-5: open-weight — Z.ai GLM 5; HF card + MIT LICENSE. No "Pure Open" claim on the card (like glm-5.1), so the conservative open-weight tier. Observed on opencode-go (bare id, evergreen z-ai/glm-5) — no serving-variant spellings yet.
    .{ .name = "glm-5", .label = "GLM 5", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/zai-org/GLM-5", "https://huggingface.co/zai-org/GLM-5/blob/main/LICENSE" } },
    // glm-5.3: open-weight — Z.ai GLM 5.3; LICENSE is a custom "GLM-5.3 License" (© 2026 Z.AI; not plain MIT, not SPDX → NOASSERTION).
    // Observed on opencode-go (bare id); OpenRouter's free-tier spelling is `z-ai/glm-5.3:free` (clears the evergreen top-100 tool-calling set, observed 2026-12-29).
    // variations: AutoClaw's bundled-channel spelling (observed in the runtime config catalog and session records, 2026-09-06);
    // `glm-latest:free` is OpenRouter's floating free alias redirected to z-ai/glm-5.3 (observed 2026-12-29 — folded here per DESIGN #13, move it when upstream repoints).
    .{ .name = "glm-5.3", .label = "GLM 5.3", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/zai-org/GLM-5.3", "https://huggingface.co/zai-org/GLM-5.3/blob/main/LICENSE" }, .variations = &.{ "zaicoding_glm-5.3", "glm-5.3:free", "glm-latest:free" } },
    // glm-5.3-flash: open-weight — Z.ai GLM 5.3 Flash; HF card + MIT LICENSE.
    // Observed on opencode-go (bare id).
    // variations: AutoClaw's channel spelling (also the app's configured imageModel; observed 2026-09-06).
    // variations: the opencode zen free-tier spelling `glm-5.3-flash-free` folds here per DESIGN #13 (tier spellings are variations — same weights as the paid alias it rides);
    // `zai_glm-5.3-flash` is AutoClaw's catalog spelling; `zai-glm-5-3-flash-vibe-free` is Vibe Desktop's live session id for its Mistral-hosted free GLM 5.3 Flash tier (observed 2026-12-03 in `~/.vibe/logs/session/unified/<id>/meta.json` `config.active_model`).
    .{ .name = "glm-5.3-flash", .label = "GLM 5.3 Flash", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/zai-org/GLM-5.3-Flash", "https://huggingface.co/zai-org/GLM-5.3-Flash/blob/main/LICENSE" }, .variations = &.{ "glm-5.3-flash:cloud", "zai_glm-5.3-flash", "zai-glm-5-3-flash-vibe-free", "glm-5.3-flash-free", "glm-5.3-flashx", "glm-5.3-flashx-legal" } },
    // glm-5.4: weights promised — Z.ai's first Loop Transformer flagship (2026-11-23); it reached the GLM Coding Plan and ZCode on 23 November, but the blog still says the weights will be open-sourced responsibly after completion, so no HF repo exists yet → openness/license null (never-guess; not `closed`, since open weights are announced).
    // variations: the `[1m]` context spelling the coding-plan clients use.
    .{ .name = "glm-5.4", .label = "GLM 5.4", .openness = null, .license = null, .sources = &.{ "https://z.ai/blog/glm-5.4", "https://x.com/Zai_org/status/2124811995912286352" }, .variations = &.{"glm-5.4[1m]"} },
    // glm-5-turbo: closed — Z.ai's "Faster GLM-5 lane" (released 2026-03-16); a distinct official API id (docs.z.ai model page, OpenRouter z-ai/glm-5-turbo) with no public weights (HF zai-org/GLM-5-Turbo does not exist; models.dev records open_weights: false) → closed, license NONE.
    // variations: AutoClaw's channel spelling (observed in the runtime config catalog, 2026-09-06).
    .{ .name = "glm-5-turbo", .label = "GLM-5-Turbo", .openness = "closed", .license = "NONE", .sources = &.{ "https://docs.z.ai/guides/llm/glm-5-turbo", "https://openrouter.ai/z-ai/glm-5-turbo" }, .variations = &.{"zai_glm-5-turbo"} },
    // mimo-v2.5: open-weight — Xiaomi MiMo V2.5; HF card + MIT LICENSE. Single-size version, stamp not a param size. Observed on opencode-go (bare id).
    // open_training: zen's free-period statement names MiMo-V2.5 Free as training — the model-intrinsic rule routes it here (axis open: the weights are open-weight); escaping the free period's training takes the paid spelling, so the billing rule makes it opt-out (informational — the reciprocity conjunct consumes only the closed axis).
    // The zen "MiMo-V2.5 Free" free-period training exception is SURFACE-SCOPED (it trains only on that one serving): the same weights run on xiaomi's verified-never API, so the exception stays at the provider level (the opencode/opencode-go rule comments) — setting it here would false-fail the xiaomi combos (the model-intrinsic scope rule).
    .{ .name = "mimo-v2.5", .label = "MiMo V2.5", .openness = "open-weight", .license = "MIT", .open_training = "opt-out", .sources = &.{ "https://huggingface.co/XiaomiMiMo/MiMo-V2.5", "https://huggingface.co/XiaomiMiMo/MiMo-V2.5/blob/main/LICENSE" } },
    // mimo-v2.5-pro: open-weight — Xiaomi MiMo V2.5 Pro (the pro size-class of the V2.5 line, so it keeps its own rule); HF card
    // + MIT LICENSE. Observed on opencode-go (bare id).
    .{ .name = "mimo-v2.5-pro", .label = "MiMo V2.5 Pro", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/XiaomiMiMo/MiMo-V2.5-Pro", "https://huggingface.co/XiaomiMiMo/MiMo-V2.5-Pro/blob/main/LICENSE" } },
    // hy3: open-weight — Tencent Hy3; HF card + Apache-2.0 LICENSE (repo is `tencent/Hy3`, the line's official spelling). Observed on opencode-go (bare id).
    .{ .name = "hy3", .label = "Hy3", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/tencent/Hy3", "https://huggingface.co/tencent/Hy3/blob/main/LICENSE" } },
    // hy4-preview: open-weight — Tencent Hy4 preview; HF card + Apache-2.0 LICENSE (preview stage is part of the release name, not a param size). Observed on opencode-go (bare id).
    .{ .name = "hy4-preview", .label = "Hy4 Preview", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/tencent/Hy4-preview", "https://huggingface.co/tencent/Hy4-preview/blob/main/LICENSE" } },
    // grok-4.6: closed — xAI Grok 4.6; API-only, no weights → NONE (same source set as the grok-4.5 rule). Observed on opencode-go (bare id).
    .{ .name = "grok-4.6", .label = "Grok 4.6", .openness = "closed", .license = "NONE", .sources = &.{ "https://x.ai/grok", "https://docs.x.ai/docs/models" } },
    // qwen3.8-flash: open-weight — the backing audit landed (2026-09-24): the hosted alias IS the Flash-Next line.
    // The Qwen/Qwen3.8-Flash-Next card states "Qwen3.8-Flash is the official version based on Qwen3.8-Flash-Next" (the card links the qwencloud.com/models/qwen3.8-flash overview), and OpenRouter's listing now maps `qwen/qwen3.8-flash` → hugging_face_id `Qwen/Qwen3.8-Flash-Next` — its one endpoint is Alibaba-served (`qwen/qwen3.8-flash-20260826`, an endpoint version stamp, not a surfaced id, so no variation).
    // The weights are downloadable under the "Qwen Community License 1.0" (custom grant: >100M-MAU / $20M-revenue naming clause, MaaS/AI-Work-Assistant commercial carve-out) — not OSI, so open-weight per the card's own term and license NOASSERTION per the custom-license rule.
    // No model-intrinsic training arrangement exists on any serving surface (no contributor/`:free` tier), so the training pair stays unset like the sibling open-line rules (qwen3.8-27b, qwen3.7-flash).
    // sources: the HF card + its LICENSE (the two same-provider sources), the qwencloud official overview the card links, and the OpenRouter listing for concurrence.
    .{ .name = "qwen3.8-flash", .label = "Qwen3.8 Flash", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/Qwen/Qwen3.8-Flash-Next", "https://huggingface.co/Qwen/Qwen3.8-Flash-Next/blob/main/LICENSE", "https://www.qwencloud.com/models/qwen3.8-flash", "https://openrouter.ai/qwen/qwen3.8-flash" } },
    // gpt-oss-20b: open-weight — OpenAI's GPT-OSS small size (sibling of gpt-oss-120b; same Apache-2.0 weights on HF).
    // Observed on ollama-cloud (`gpt-oss:20b` — the `:size` tag folds here per the strict-slug alias rule, same as gpt-oss-120b's `gpt-oss:120b` on the same catalog) and on nvidia/deepinfra (namespaced bare ids).
    .{ .name = "gpt-oss-20b", .label = "GPT-OSS 20B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/openai/gpt-oss-20b", "https://huggingface.co/openai/gpt-oss-20b/blob/main/LICENSE" } },
    // laguna-s-2.1: open-weight — Poolside's 118B-A8B MoE;
    // HF weights under OpenMDW-1.1 (not yet on the SPDX list — the FAQ says use LicenseRef form — so NOASSERTION per the license table's custom/non-SPDX rule).
    // variations: the `-free` tier spellings (observed: opencode-free `laguna-s-2.1-free`, vercel `poolside/laguna-s-2.1-free`, openrouter `poolside/laguna-s-2.1:free`
    // — namespaces shed by modelIdAfterNamespace, tier suffixes fold).
    .{ .name = "laguna-s-2.1", .label = "Laguna S 2.1", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/poolside/Laguna-S-2.1", "https://huggingface.co/poolside/Laguna-S-2.1/blob/main/LICENSE.md", "https://openmdw.ai/faq/" }, .variations = &.{"laguna-s-2.1-free"} },
    // laguna-xs-2.1: open-weight — Poolside Laguna XS 2.1 (33B-A3B); same OpenMDW-1.1 weights family as laguna-s-2.1 (NOASSERTION).
    // Evergreen per the top-100 weekly set (`poolside/laguna-xs-2.1:free`).
    // variations: the `-free` tier spelling (observed: openrouter `poolside/laguna-xs-2.1:free`).
    .{ .name = "laguna-xs-2.1", .label = "Laguna XS 2.1", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/poolside/Laguna-XS-2.1", "https://huggingface.co/poolside/Laguna-XS-2.1/blob/main/LICENSE.md", "https://openmdw.ai/faq/" }, .variations = &.{"laguna-xs-2.1-free"} },
    // kilo-auto-free: Kilo Gateway's "Auto Free" rotating free-model selector (kilo/kilo-auto/free). It routes each request through available free upstream models, so the concrete upstream model is not fixed by the selection and is not exposed by the local session store.
    // openness/license/training are therefore not a property of one knowable model: prompts may be logged by the upstream provider and used to improve services (per Kilo's Auto Free / free-model data-handling notice), but the axis and reached upstreams are unverified here — NOASSERTION on the closed axis, never guessed.
    // The slash spellings (`kilo-auto/free`, ...) normalize to the same strict slug as the rule names, so they need no variation entries.
    .{ .name = "kilo-auto-free", .label = "Auto Free", .openness = null, .license = null, .closed_training = "NOASSERTION", .sources = &.{"https://kilo.ai/docs/code-with-ai/agents/auto-model"} },
    // kilo-auto-balanced: Kilo Gateway's "Auto Balanced" rotating selector. Routes across models for price/capability balance; the concrete upstream model is not fixed by the selection.
    .{ .name = "kilo-auto-balanced", .label = "Auto Balanced", .openness = null, .license = null, .closed_training = "NOASSERTION", .sources = &.{"https://kilo.ai/docs/code-with-ai/agents/auto-model"} },
    // kilo-auto-efficient: Kilo Gateway's "Auto Efficient" rotating selector. Routes to cost-efficient models per request; the concrete upstream model is not fixed by the selection.
    .{ .name = "kilo-auto-efficient", .label = "Auto Efficient", .openness = null, .license = null, .closed_training = "NOASSERTION", .sources = &.{"https://kilo.ai/docs/code-with-ai/agents/auto-model"} },
    // kilo-auto-frontier: Kilo Gateway's "Auto Frontier" rotating selector. Routes to highest-capability models; the concrete upstream model is not fixed by the selection.
    .{ .name = "kilo-auto-frontier", .label = "Auto Frontier", .openness = null, .license = null, .closed_training = "NOASSERTION", .sources = &.{"https://kilo.ai/docs/code-with-ai/agents/auto-model"} },
    // kilo-auto-small: Kilo Gateway's "Auto Small" rotating selector. Routes requests to small models; the concrete upstream model is not fixed by the selection.
    .{ .name = "kilo-auto-small", .label = "Auto Small", .openness = null, .license = null, .closed_training = "NOASSERTION", .sources = &.{"https://kilo.ai/docs/code-with-ai/agents/auto-model"} },
    // ernie-5.5-flash-preview: open-weight — Baidu ERNIE 5.5 Flash Preview (280B total / 14B active, 1M context); the Preview weights landed on HF on 2026-11-23 under Apache-2.0. The Base remains under Baidu's own terms. The free model may train on prompts/responses per Baidu's policy opt-in; the paid ERNIE 5.5 Flash Preview does not train (never).
    .{ .name = "ernie-5.5-flash-preview", .label = "ERNIE 5.5 Flash Preview", .openness = "open-weight", .license = "Apache-2.0", .open_training = "opt-in", .closed_training = "never", .sources = &.{ "https://huggingface.co/baidu/ERNIE-5.5-Flash-Preview", "https://huggingface.co/baidu/ERNIE-5.5-Flash-Preview/blob/main/LICENSE", "https://ernie.baidu.com/privacy/en" }, .variations = &.{ "ernie-5.5-flash-preview:free", "baidu/ernie-5.5-flash-preview:free" } },
    // ernie-light-dt-1.0: unverified — Baidu's ERNIE-Light-DT 1.0 (the decision-transformer line) served on OpenRouter; no public weight repository was found → openness/license null (never-guess).
    .{ .name = "ernie-light-dt-1.0", .label = "ERNIE-Light-DT 1.0", .openness = null, .license = null, .sources = &.{"https://openrouter.ai/baidu/ernie-light-dt-1.0-intl"} },
    // lfm-3-1.7b: open-weight — LiquidAI LFM3-1.7B; the LFM Open License v1.0 is custom (not SPDX → NOASSERTION). The free Kilo tier may train on prompts/responses (opt-in); the paid spelling does not (never).
    .{ .name = "lfm-3-1.7b", .label = "LFM3 1.7B", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/LiquidAI/LFM3-1.7B", "https://huggingface.co/LiquidAI/LFM3-1.7B/blob/main/LICENSE" }, .open_training = "opt-in", .closed_training = "never", .variations = &.{ "lfm-3-1.7b:free", "liquid/lfm-3-1.7b:free" } },
    // nemotron-3-5-super-vl: open-weight — NVIDIA Nemotron 3.5 Super VL (120B A12B); vision-language model; HF card + LICENSE under NVIDIA Open Model License (custom, not SPDX → NOASSERTION). Free on Cline Pass (2026-10).
    // variations: the opencode zen free-tier spelling `nemotron-3.5-super-vl-free` folds per DESIGN #13 (tier spellings are variations — same weights as the paid lane it rides).
    // open_training: the zen free period names the NVIDIA free endpoints as training ("your use is logged ... to improve NVIDIA products and services"); the paid spelling escapes it, so opt-out (informational — the reciprocity conjunct consumes only the closed axis).
    .{ .name = "nemotron-3-5-super-vl", .label = "Nemotron 3.5 Super VL", .openness = "open-weight", .license = "NOASSERTION", .open_training = "opt-out", .sources = &.{ "https://huggingface.co/nvidia/Nemotron-3.5-Super-VL-120B-A12B", "https://huggingface.co/nvidia/Nemotron-3.5-Super-VL-120B-A12B/blob/main/LICENSE" }, .variations = &.{"nemotron-3.5-super-vl-free"} },
    // reflection-beam: open-weight — Reflection AI Beam (501B A23B); weights released 2026-10-16 under Apache-2.0. Free on Cline Pass (2026-10).
    .{ .name = "reflection-beam", .label = "Reflection Beam", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/reflection/Beam-1.0-501B-A23B", "https://huggingface.co/reflection/Beam-1.0-501B-A23B/blob/main/LICENSE", "https://huggingface.co/blog/reflection-beam" }, .variations = &.{ "beam-free", "reflection-beam-free", "beam-contributor" } },
    // solar-mini-4: closed — Upstage Solar Mini 4 (35B/3B active); API-only, no public weights → NONE. Free on Cline Pass (2026-10).
    .{ .name = "solar-mini-4", .label = "Solar Mini 4", .openness = "closed", .license = "NONE", .sources = &.{"https://console.upstage.ai/docs/models/solar-mini-4"} },
    // solar-mini-4-5: closed — Upstage Solar Mini 4.5 (34B total / 3B active), released 2026-12-03; API-only, no public weights (self-hosting on request) → NONE. The 90% promotional discount through 2026-12-15 is a price event, not a free tier; the `:free` suffix folds here per DESIGN #13 (tier spellings are variations — same weights as the paid lane it rides). The deprecated `solar-mini-4-5-preview` and the versioned build `solar-mini-4-5-261203` route/are this model per the Upstage catalog.
    .{ .name = "solar-mini-4-5", .label = "Solar Mini 4.5", .openness = "closed", .license = "NONE", .sources = &.{"https://console.upstage.ai/docs/models/solar-mini-4-5"}, .variations = &.{ "solar-mini-4-5:free", "solar-mini-4-5-261203", "solar-mini-4-5-preview" } },
    // mimo-v2.6-pro: open-weight — Xiaomi MiMo V2.6 Pro (the larger sibling of the Flash); MIT weights on HF, released 2026-10-28.
    .{ .name = "mimo-v2.6-pro", .label = "MiMo V2.6 Pro", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/XiaomiMiMo/MiMo-V2.6-Pro-RL", "https://huggingface.co/XiaomiMiMo/MiMo-V2.6-Pro-RL/blob/main/LICENSE", "https://mimo.xiaomi.com/mimo-v2-6" }, .variations = &.{"MiMo-V2.6-Pro-RL"} },
    // mimo-v2.6-flash: open-weight — Xiaomi MiMo V2.6 Flash; the weights are downloadable (open-weight per the conservative hosted-API tier).
    // The opencode zen free period trains: "MiMo-V2.6-Flash Free: During its free period, collected data may be used to improve the model." (https://opencode.ai/docs/zen) — the billing rule routes the escape (the paid spelling) to opt-out, like the MiMo-V2.5 Free exception (informational — the reciprocity conjunct consumes only the closed axis).
    // The license is unverified (no public weights-license doc sourced for the V2.6 card yet) → null; the openness is sourced from the catalog's open_weights + the zen model page.
    .{ .name = "mimo-v2.6-flash", .label = "MiMo V2.6 Flash", .openness = "open-weight", .sources = &.{"https://opencode.ai/docs/zen"}, .open_training = "opt-out", .variations = &.{"mimo-v2.6-flash-free"} },
    // flint-40b: open-weight — Recursive's Flint 40B (39.8B total / ~2.5B active); the HF card and Apache-2.0 LICENSE confirm the downloadable weights.
    // The opencode zen free period trains: "Flint 40B Free: During its free period, collected data may be used to improve the model. Data is retained for 30 days." (https://opencode.ai/docs/zen) — the billing rule routes the escape (the paid spelling) to opt-out, like the MiMo-V2.5 Free exception (informational — the reciprocity conjunct consumes only the closed axis).
    // variations: OpenCode Zen's current free id `flint-v1.1-free`, plus the historical `flint-40b-free` and OpenRouter `flint-v1.0` / `flint-v1.1` release spellings (same Flint 40B weights; tier spellings fold per DESIGN #13);
    // `flint-latest:free` is OpenRouter's floating free alias redirected to recursive/flint-v1.1 (observed 2026-12-29 — folded here per DESIGN #13, move it when upstream repoints).
    .{ .name = "flint-40b", .label = "Flint 40B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/RecursiveSI/flint", "https://huggingface.co/RecursiveSI/flint/blob/main/LICENSE", "https://opencode.ai/docs/zen" }, .open_training = "opt-out", .variations = &.{ "flint-40b-free", "flint-v1.0", "flint-v1.0:free", "recursive/flint-v1.0:free", "flint-v1.1", "flint-v1.1:free", "recursive/flint-v1.1:free", "flint-latest:free" } },
    // iceman: OpenCode Zen's stealth model (listed 2026-11-06); openness unverified → null (never-guess).
    // The zen docs name it a free-period exception that DOES train ("collected data is retained and used to improve the model") — the training is known, but the axis depends on the unverified openness, so the closed axis records NOASSERTION (the Big Pickle precedent).
    // variations: the served free ids `iceman-free` (Zen) and `iceman-contributor-free` (Go) fold here per DESIGN #13 (tier spellings are variations).
    .{ .name = "iceman", .label = "Iceman", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"}, .closed_training = "NOASSERTION", .variations = &.{ "iceman-free", "iceman-contributor-free" } },
    // glyph-cluster: stealth model served on Kilo Gateway as `stealth/glyph-cluster` (early access, rotating/upstream details undisclosed). Openness, license, and training posture unverified from local evidence alone → never-guess.
    .{ .name = "glyph-cluster", .label = "Glyph Cluster", .openness = null, .license = null, .sources = &.{"https://kilo.ai/docs"}, .variations = &.{"stealth/glyph-cluster"} },
    // inkling-2-small: open-weight — Thinking Machines' second-generation Inkling (594B total / 17B active); the Apache-2.0 weights landed 2026-11-12 (the 2026-11-05 launch was hosted-only).
    // The opencode zen free period retains data and may use it for model training, and the surface exposes no paid spelling to escape it → enforced on the closed axis; the self-hosted open weights train nothing.
    // variations: the served free id `inkling-2-small-free` folds here per DESIGN #13.
    .{ .name = "inkling-2-small", .label = "Inkling 2 Small", .openness = "open-weight", .license = "Apache-2.0", .open_training = "never", .closed_training = "enforced", .sources = &.{ "https://thinkingmachines.ai/news/inkling-2-small/", "https://thinkingmachines.ai/model-card/inkling-2-small/", "https://huggingface.co/thinkingmachines/Inkling-2-Small", "https://huggingface.co/thinkingmachines/Inkling-2-Small/blob/main/LICENSE", "https://opencode.ai/docs/zen" }, .variations = &.{"inkling-2-small-free"} },
    // inkling-2-mini: open-weight — Thinking Machines' compact Inkling 2 (a looped transformer); Apache-2.0 weights landed 2026-11-17 and OpenRouter began serving it 2026-11-21.
    .{ .name = "inkling-2-mini", .label = "Inkling 2 Mini", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/thinkingmachines/Inkling-2-Mini", "https://openrouter.ai/thinkingmachines/inkling-2-mini" } },
    // jev-1.13: closed — TypeSafe AI's System One decision model (API-only, no public weights) → NONE.
    // TypeSafe's docs state Jev is not trained on customer requests or responses (and not fine-tuned on customer data), so the closed axis is never; TypeSafe serves no open models, so the open axis stays null (the exclusively-closed convention).
    // variations: the opencode zen free spelling `jev-1.13-free`, and the official versioned id `jev-1.13.0`.
    .{ .name = "jev-1.13", .label = "Jev 1.13", .openness = "closed", .license = "NONE", .closed_training = "never", .sources = &.{ "https://docs.typesafe.ai/models", "https://typesafe.ai/legal/privacy-policy" }, .variations = &.{ "jev-1.13.0", "jev-1.13-free" } },
    // longcat-2.5: open-weight — Meituan's native-multimodal MoE (1.6T total / ~48B active); HF card + MIT LICENSE.
    // The opencode zen free period follows a zero-retention policy and does not train on data, so no model-intrinsic training pair.
    // variations: the served free id `longcat-2.5-free` folds here per DESIGN #13.
    .{ .name = "longcat-2.5", .label = "LongCat 2.5", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/meituan-longcat/LongCat-2.5", "https://huggingface.co/meituan-longcat/LongCat-2.5/blob/main/LICENSE" }, .variations = &.{"longcat-2.5-free"} },
    // qwen4-max: closed — Alibaba's Qwen4 flagship (2026-11-16, 2.4T total / 71B active, 1M context); API-only on QwenCloud and Alibaba products. Alibaba says smaller Qwen4 models will get open weights, but Qwen4-Max itself will not → NONE.
    .{ .name = "qwen4-max", .label = "Qwen4-Max", .openness = "closed", .license = "NONE", .sources = &.{ "https://qwen.ai/blog?id=qwen4-max", "https://www.alibabacloud.com/en/press-room/alibaba-unveils-qwen4-max" } },

    // qwen4-35b-a3b: open-weight — Qwen4-35B-A3B (35B total / 3B active, native 1M context, multimodal) under Apache-2.0 on HF; the Ollama catalog serves it as `qwen4`.
    .{ .name = "qwen4-35b-a3b", .label = "Qwen4-35B-A3B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/Qwen/Qwen4-35B-A3B", "https://huggingface.co/Qwen/Qwen4-35B-A3B/blob/main/LICENSE" }, .variations = &.{"qwen4"} },

    // minicpm5-15b-a2.5b: open-weight — OpenBMB's MiniCPM5 15B-parameter (2.5B active) on-device agent MoE; Apache-2.0.
    .{ .name = "minicpm5-15b-a2.5b", .label = "MiniCPM5 15B-A2.5B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/openbmb/MiniCPM5-15B-A2.5B", "https://huggingface.co/openbmb/MiniCPM5-15B-A2.5B/blob/main/LICENSE" }, .variations = &.{"minicpm5"} },
    // medgemma-2-e4b-it / medgemma-2-26b-a4b-it: open-weight — Google's MedGemma 2 medical multimodal models under the custom Health AI Developer Foundations licence (not SPDX → NOASSERTION); gated on Hugging Face.
    .{ .name = "medgemma-2-e4b-it", .label = "MedGemma 2 E4B", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{"https://huggingface.co/google/medgemma-2-E4B-it"}, .variations = &.{"medgemma-2-4b-it"} },
    .{ .name = "medgemma-2-26b-a4b-it", .label = "MedGemma 2 26B-A4B", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{"https://huggingface.co/google/medgemma-2-26B-A4B-it"} },
    // hy4: open-weight — Tencent published the Hy4 weights on 2026-10-29 (770B total / 49B active, 1M context) under the custom Tencent Hy License, which is not SPDX → NOASSERTION.
    .{ .name = "hy4", .label = "Hy4", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/tencent/Hy4", "https://huggingface.co/tencent/Hy4/blob/main/LICENSE", "https://hy.tencent.ai/research/hy4" } },
    // hy4-flash: open-weight — Tencent published the weights on 2026-11-17 (220B total, 64B Engram, 12B active, 1M context, text+image input) under the Tencent Hy License, a custom non-SPDX licence → NOASSERTION.
    // variations: the opencode zen/go free-tier spelling `hy4-flash-free` folds here per DESIGN #13.
    .{ .name = "hy4-flash", .label = "Hy4 Flash", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/tencent/Hy4-flash", "https://huggingface.co/tencent/Hy4-flash/blob/main/LICENSE", "https://hy.tencent.ai/research/hy4-flash" }, .variations = &.{"hy4-flash-free"} },
    // ling-3.2-flash: closed — inclusionAI/Ant Ling's native-multimodal MoE (560B total / 25B active, 1M context, released 2026-11-05); hosted on Ant Ling and OpenRouter.
    // No weights are published: the inclusionAI HF org lists Ling 3.1 and earlier, and the 3.2 repo endpoints do not resolve → NONE.
    // variations: the OpenRouter free-tier spelling `ling-3.2-flash:free` folds here per DESIGN #13.
    .{ .name = "ling-3.2-flash", .label = "Ling 3.2 Flash", .openness = "closed", .license = "NONE", .sources = &.{ "https://developer.ant-ling.com/", "https://openrouter.ai/inclusionai/ling-3.2-flash", "https://huggingface.co/inclusionAI" }, .variations = &.{"ling-3.2-flash:free"} },
    // lingsante-3.1-flash / -air-vl / pulse-1.0: open-weight — Ant Ling's LingSante 3.1 medical family (InclusionAI), MIT weights on HF (2026-11-19/20). The flash ships an MXFP4 build; the air-VL is a 124B/5.5B multimodal model; Pulse 1.0 is the embedding model.
    .{ .name = "lingsante-3.1-flash", .label = "LingSante 3.1 Flash", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/inclusionAI/LingSante-3.1-flash", "https://huggingface.co/inclusionAI/LingSante-3.1-flash-MXFP4", "https://x.com/AntLingAGI" } },
    .{ .name = "lingsante-3.1-air-vl", .label = "LingSante 3.1 Air VL", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/inclusionAI/LingSante-3.1-air-VL", "https://x.com/AntLingAGI" } },
    .{ .name = "lingsante-pulse-1.0", .label = "LingSante Pulse 1.0", .openness = "open-weight", .license = "MIT", .sources = &.{"https://huggingface.co/inclusionAI/LingSante-Pulse-1.0"} },
    // nex-n2.6: open-weight — Nex AGI's N2.6 (2026-11-10, image-text-to-text); Apache-2.0 weights on HF.
    .{ .name = "nex-n2.6", .label = "Nex N2.6", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/nex-agi/Nex-N2.6", "https://huggingface.co/nex-agi/Nex-N2.6/blob/main/LICENSE" } },
    // gemma-4-26b-a4b: open-weight — Google Gemma 4 26B A4B IT (MoE, ~4B active); Apache-2.0 weights on HF.
    // variations: the HF `-it` suffix spelling and the OpenRouter free-tier spelling `gemma-4-26b-a4b-it:free` fold here per DESIGN #13.
    .{ .name = "gemma-4-26b-a4b", .label = "Gemma 4 26B A4B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/google/gemma-4-26B-A4B-it", "https://huggingface.co/google/gemma-4-26B-A4B-it/blob/main/LICENSE" }, .variations = &.{ "gemma-4-26b-a4b-it", "gemma-4-26b-a4b-it:free" } },
    // particle-1: closed — Particle AI's token-efficient coding model (2026-10-28), a DeepSeek V4.1 Flash post-train served only through the Particle API, OpenRouter, and Vercel AI Gateway; no weights are published → NONE.
    // variations: the OpenRouter free-tier spelling `particle-1:free` folds here per DESIGN #13.
    .{ .name = "particle-1", .label = "Particle-1", .openness = "closed", .license = "NONE", .sources = &.{ "https://particle.ai/blog/introducing-particle-1", "https://openrouter.ai/particle-ai/particle-1" }, .variations = &.{"particle-1:free"} },
    // 2026-11-21 OpenCode Go / OpenCode Console catalogue refresh.
    // The Console gateway (formerly Zen, renamed Nov 2025) is a pay-as-you-go surface with a much larger catalog than the flat-rate Go subscription; both are routed by OpenCode and documented at docs/zen. Every rule below was observed in the live CLI catalog (opencode-go / opencode).
    // Rule-only unless noted: the paid tiers are deliberately not from-captured yet (no tokens spent on Kimi K3.1 Pro / Gemini 4 Argon and friends).
    // kimi-k3.1-pro: Moonshot's K3.1 Pro tier; no weights-license doc sourced for this spelling → null (never-guess), not folded into kimi-k3 (a distinct paid tier).
    .{ .name = "kimi-k3.1-pro", .label = "Kimi K3.1 Pro", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"} },
    // gemini-4-argon: closed — Google Gemini API-only, no weights (same source set as gemini-3-pro).
    .{ .name = "gemini-4-argon", .label = "Gemini 4 Argon", .openness = "closed", .sources = &.{ "https://deepmind.google/models/", "https://ai.google.dev/gemini-api/docs/models" } },
    // gemini-4-neon / -carbon / -hydrogen: closed — the rest of the Gemini 4 API-only line.
    .{ .name = "gemini-4-neon", .label = "Gemini 4 Neon", .openness = "closed", .sources = &.{ "https://deepmind.google/models/", "https://ai.google.dev/gemini-api/docs/models" } },
    .{ .name = "gemini-4-carbon", .label = "Gemini 4 Carbon", .openness = "closed", .sources = &.{ "https://deepmind.google/models/", "https://ai.google.dev/gemini-api/docs/models" } },
    .{ .name = "gemini-4-hydrogen", .label = "Gemini 4 Hydrogen", .openness = "closed", .sources = &.{ "https://deepmind.google/models/", "https://ai.google.dev/gemini-api/docs/models" } },
    // gemini-omni-1.2-flash: closed — Google's omni-modal Flash line, served on OpenRouter; no weights (the Gemini API family).
    .{ .name = "gemini-omni-1.2-flash", .label = "Gemini Omni 1.2 Flash", .openness = "closed", .sources = &.{ "https://deepmind.google/models/", "https://ai.google.dev/gemini-api/docs/models" } },
    // claude-* 5.5 refresh: closed — Anthropic API-only, no weights (same source set as claude-sonnet-5).
    .{ .name = "claude-haiku-5-5", .label = "Claude Haiku 5.5", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude/haiku", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    .{ .name = "claude-sonnet-5-5", .label = "Claude Sonnet 5.5", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude/sonnet", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    // claude-opus-5-6: closed. API-only, no weights. Observed in a live Claude Code session on 2026-12-27.
    .{ .name = "claude-opus-5-6", .label = "Claude Opus 5.6", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude/opus", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    .{ .name = "claude-opus-5-5", .label = "Claude Opus 5.5", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude/opus", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    .{ .name = "claude-fable-5-2", .label = "Claude Fable 5.2", .openness = "closed", .sources = &.{ "https://www.anthropic.com/claude", "https://docs.anthropic.com/en/docs/about-claude/models" } },
    // gpt-6 / 6.1 / 6.2 line: closed — OpenAI API-only, no weights (same source set as gpt-4o).
    .{ .name = "gpt-6-luna", .label = "GPT-6 Luna", .openness = "closed", .sources = &.{ "https://openai.com/api/pricing/", "https://platform.openai.com/docs/models" } },
    .{ .name = "gpt-6-sol", .label = "GPT-6 Sol", .openness = "closed", .sources = &.{ "https://openai.com/api/pricing/", "https://platform.openai.com/docs/models" } },
    .{ .name = "gpt-6-astra", .label = "GPT-6 Astra", .openness = "closed", .sources = &.{ "https://openai.com/api/pricing/", "https://platform.openai.com/docs/models" } },
    .{ .name = "gpt-6.1-sol", .label = "GPT-6.1 Sol", .openness = "closed", .sources = &.{ "https://openai.com/api/pricing/", "https://platform.openai.com/docs/models" } },
    .{ .name = "gpt-6.2-sol", .label = "GPT-6.2 Sol", .openness = "closed", .sources = &.{ "https://openai.com/api/pricing/", "https://platform.openai.com/docs/models" } },
    .{ .name = "gpt-6.2-astra", .label = "GPT-6.2 Astra", .openness = "closed", .sources = &.{ "https://openai.com/api/pricing/", "https://platform.openai.com/docs/models" }, .variations = &.{"gpt-6.2-astra-pro"} },
    // grok-4.7 / grok-build-0.1: closed — xAI API-only, no weights (same source set as grok-3).
    .{ .name = "grok-4.7", .label = "Grok 4.7", .openness = "closed", .sources = &.{ "https://x.ai/grok", "https://docs.x.ai/docs/models" } },
    .{ .name = "grok-build-0.1", .label = "Grok Build 0.1", .openness = "closed", .sources = &.{ "https://x.ai/grok", "https://docs.x.ai/docs/models" } },
    // qwen3.5-plus / qwen3.6-plus: closed — API-only Plus tiers (Qwen publishes open weights for base sizes, not Plus), same qwen.ai linkage as qwen3.7-plus.
    .{ .name = "qwen3.5-plus", .label = "Qwen3.5-Plus", .openness = "closed", .sources = &.{ "https://qwen.ai/", "https://qwen.ai/blog?id=qwen3.5-plus" } },
    .{ .name = "qwen3.6-plus", .label = "Qwen3.6-Plus", .openness = "closed", .sources = &.{ "https://qwen.ai/", "https://qwen.ai/blog?id=qwen3.6-plus" } },
    // muse-spark-1.3: openness/license unverified for this generation → null (never-guess).
    // variations: the Go catalog's `muse-spark-1.3-contributor` (the contributor-tier spelling, same fold as the 1.2 rule).
    .{ .name = "muse-spark-1.3", .label = "Muse Spark 1.3", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"}, .variations = &.{"muse-spark-1.3-contributor"} },
    // muse-ember-1.0 / muse-wonder-1.0: newer Muse families; openness/license unverified → null (never-guess).
    .{ .name = "muse-ember-1.0", .label = "Muse Ember 1.0", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"}, .variations = &.{"muse-ember"} },
    // muse-ember-1.1: openness/license unverified → null (never-guess), same posture as the 1.0 sibling.
    // variations: OpenRouter's free-tier spelling `meta/muse-ember-1.1:free` (observed 2026-12-11 in a live Freehand session config; the namespace sheds in applyModel, the `:free` stamp folds here);
    // OpenCode Console's free id `muse-ember-1.1-free` (observed 2026-12-29) normalizes to the same slug, so the single variation covers both tier spellings.
    .{ .name = "muse-ember-1.1", .label = "Muse Ember 1.1", .openness = null, .sources = &.{ "https://openrouter.ai/meta/muse-ember-1.1:free", "https://opencode.ai/docs/zen" }, .variations = &.{"muse-ember-1.1:free"} },
    .{ .name = "muse-wonder-1.0", .label = "Muse Wonder", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"} },
    // step-5-preview: StepFun's preview tier; no public weights-license doc sourced → null (never-guess), not folded into step-3.7-flash.
    .{ .name = "step-5-preview", .label = "Step 5 Preview", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"} },
    // longcat-2.0: Meituan's previous-generation LongCat; no weights-license doc sourced for this spelling → null (never-guess), distinct from longcat-2.5.
    .{ .name = "longcat-2.0", .label = "LongCat-2.0", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"} },
    // tidepool-alpha: Console's newest free-tier stealth model; openness/license unverified → null (never-guess). The zen zero-retention policy applies (it is not one of the named training free periods), so no model-intrinsic training pair.
    // variations: the served free id `tidepool-alpha-free` folds here per DESIGN #13.
    .{ .name = "tidepool-alpha", .label = "Tidepool Alpha", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"}, .variations = &.{"tidepool-alpha-free"} },
    // daisyrose-27b: open-weight — RadixArk's DaisyRose 27B (a Qwen3.5/3.8-derived RL-tuned multimodal model); Apache-2.0 weights on HF (2026-11-18) and served on OpenRouter from 2026-11-21.
    .{ .name = "daisyrose-27b", .label = "DaisyRose 27B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/RadixArk/DaisyRose-27B", "https://huggingface.co/RadixArk/DaisyRose-27B/blob/main/LICENSE", "https://openrouter.ai/radixark/daisyrose-27b" } },
    // ripple-65b-preview: open-weight — Ricursive AI's Ripple 65B Preview; Apache-2.0 weights on HF (2026-11-04) and served on OpenRouter.
    .{ .name = "ripple-65b-preview", .label = "Ripple 65B Preview", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/ricursiveAI/Ripple-65B-Preview", "https://openrouter.ai/ricursiveai/ripple-65b-preview" } },
    // motif-3: open-weight — Motif Technologies' Motif 3; MIT weights on HF and served on OpenRouter.
    .{ .name = "motif-3", .label = "Motif 3", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/Motif-Technologies/Motif-3", "https://openrouter.ai/motif-technologies/motif-3" } },
    // midm-k-3.0-pro: unverified — KT's Mi:dm K 3.0 Pro, served on OpenRouter; no public weight repository was found → openness/license null (never-guess).
    .{ .name = "midm-k-3.0-pro", .label = "Mi:dm K 3.0 Pro", .openness = null, .license = null, .sources = &.{"https://openrouter.ai/kt/midm-k-3.0-pro"} },

    // minimax-m4: weights promised, not released — MiniMax's 2.74T-parameter (66B active) M4, announced 2026-12-03 with a 1M context; hosted on MiniMax, OpenRouter, OpenCode Go, Kilo, and Vercel. The announcement says "Open weights to follow", so openness/license stay null (never-guess; not `closed`, since the release is announced).
    .{ .name = "minimax-m4", .label = "MiniMax M4", .openness = null, .license = null, .sources = &.{ "https://x.com/MiniMax_AI/status/2128508504067436763", "https://openrouter.ai/minimax/minimax-m4" } },

    // 2026-12-03 sweep — open-weight releases verified from Hugging Face cards and licences.
    // amazon-ergo: open-weight — Amazon FMR's 1.1T-parameter (55B active) MoE for software engineering; the Amazon Ergo Open-Weights License is custom (not SPDX → NOASSERTION), with a $20M model-as-a-service threshold and an acceptable-use policy.
    .{ .name = "amazon-ergo", .label = "Amazon Ergo", .openness = "open-weight", .license = "NOASSERTION", .sources = &.{ "https://huggingface.co/Amazon-FMR/Ergo", "https://huggingface.co/Amazon-FMR/Ergo/blob/main/LICENSE.md" }, .variations = &.{"ergo"} },
    // cactus-mirage: open-weight — Cactus Compute's 22 MB on-device vision model; Apache-2.0 card and LICENSE.
    .{ .name = "cactus-mirage", .label = "Cactus Mirage", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/Cactus-Compute/mirage", "https://huggingface.co/Cactus-Compute/mirage/blob/main/LICENSE" }, .variations = &.{"mirage"} },
    // sperid-idol: open-weight — Sperid Labs' image-to-3D Gaussian-splat model; Apache-2.0 card and project page.
    .{ .name = "sperid-idol", .label = "Sperid Idol", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/speridlabs/idol", "https://speridlabs.com/research/idol" }, .variations = &.{ "idol", "idol-turbo" } },
    // xiaomi-lens-0: open-weight — Xiaomi Research's 4B visual-grounding model built on Qwen3.5-4B; Apache-2.0 card and paper.
    .{ .name = "xiaomi-lens-0", .label = "Xiaomi-Lens-0", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/xiaomi-research/xiaomi-lens-0", "https://arxiv.org/abs/2610.23279" }, .variations = &.{"xiaomi-lens"} },
    // velvet-voice: open-weight — Yatharth Sharma's one-step flow-matching TTS; CC-BY-4.0 card and GitHub.
    .{ .name = "velvet-voice", .label = "VelvetVoice", .openness = "open-weight", .license = "CC-BY-4.0", .sources = &.{ "https://huggingface.co/YatharthS/VelvetVoice", "https://github.com/ysharma3501/VelvetVoice" } },
    // earlybird: open-weight — Sahil Mahendrakar's 29M predictive streaming ASR, fine-tuned from Moonshine Tiny; MIT card and paper.
    .{ .name = "earlybird", .label = "Earlybird", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/sahilmahendrakar/Earlybird-29M", "https://arxiv.org/abs/2611.14421" }, .variations = &.{"earlybird-29m"} },
    // paradee: open-weight — Sahil Mahendrakar's 8M multilingual TTS distilled from Kokoro-82M; Apache-2.0 card and GitHub.
    .{ .name = "paradee", .label = "Paradee", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/sahilmahendrakar/Paradee-8M-v1.3", "https://github.com/sahilmahendrakar/paradee" }, .variations = &.{ "paradee-8m", "paradee-8m-v1.3" } },
    // hy-mt3: open-weight — Tencent's 30B-A3B (3B active) multilingual translation family; Apache-2.0 card and LICENSE.
    .{ .name = "hy-mt3", .label = "Hy-MT3", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/tencent/Hy-MT3-30B-A3B", "https://huggingface.co/tencent/Hy-MT3-30B-A3B/blob/main/LICENSE" }, .variations = &.{ "hy-mt3-30b-a3b", "hy-mt3-7b", "hy-mt3-1.8b" } },
    // omnievie: open-weight — Tencent's 4.5B multi-vector multimodal embedding; Apache-2.0 card and paper.
    .{ .name = "omnievie", .label = "OmniEVIE", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/tencent/OmniEVIE-4B", "https://arxiv.org/abs/2611.32203" }, .variations = &.{"omnievie-4b"} },
    // wemm-video: open-weight — Tencent's 35B-A3B bilingual audio-visual understanding family; Apache-2.0 card and paper.
    .{ .name = "wemm-video", .label = "WeMM-Video", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/tencent/WeMM-Video-35BA3B", "https://arxiv.org/abs/2611.26409" }, .variations = &.{ "wemm-video-35b-a3b", "wemm-video-2b", "wemm-video-4b", "wemm-video-9b" } },
    // wepocketmodel: open-weight — Tencent's 4.5B on-device vision-language family; Apache-2.0 card and paper.
    .{ .name = "wepocketmodel", .label = "WePocketModel", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/tencent/WePocketModel1.0-4B", "https://arxiv.org/abs/2611.27365" }, .variations = &.{ "wepocketmodel-1.0-4b", "wepocketmodel-1.0-2b" } },
    // dr-tulu2: open-weight — Ai2's 4B deep-research agent; Apache-2.0 card, datasets, and code.
    .{ .name = "dr-tulu2", .label = "DR Tulu 2", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/allenai/DR-Tulu2-4B", "https://allenai.org/papers/dr-tulu2" }, .variations = &.{"dr-tulu2-4b"} },
    // singvl-s1-27b: open-weight — Ant Ling's 27B multimodal decision model; Apache-2.0 card.
    .{ .name = "singvl-s1-27b", .label = "SingVL S1 27B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{"https://huggingface.co/inclusionAI/SingVL_S1_27B"} },
    // skill-venus-embedding: open-weight — Ant Ling's 0.6B agent-skill retrieval embedding; Apache-2.0 card and paper.
    .{ .name = "skill-venus-embedding", .label = "Skill-Venus Embedding", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/inclusionAI/Skill-Venus-Embedding-0.6B", "https://arxiv.org/abs/2611.38132" }, .variations = &.{"skill-venus-embedding-0.6b"} },
    // zwz2-27b-qwen3-8: open-weight — Ant Ling's ZwZ2 visual-reasoning model rebased on Qwen3.8-27B; the card declares no licence, so the licence stays null (never-guess) while the weights are downloadable.
    .{ .name = "zwz2-27b-qwen3-8", .label = "ZwZ2 27B Qwen3.8", .openness = "open-weight", .sources = &.{ "https://huggingface.co/inclusionAI/ZwZ2-27B-Qwen3.8", "https://arxiv.org/abs/2610.37037" } },
    // ming-image-0-2-design / -layer: open-weight — Ant Ling's 6B visual-design generator and its layer-decomposition companion; MIT cards.
    .{ .name = "ming-image-0-2-design", .label = "Ming-Image 0.2 Design", .openness = "open-weight", .license = "MIT", .sources = &.{"https://huggingface.co/inclusionAI/Ming-Image-0.2-Design"} },
    .{ .name = "ming-image-0-2-design-layer", .label = "Ming-Image 0.2 Design-Layer", .openness = "open-weight", .license = "MIT", .sources = &.{"https://huggingface.co/inclusionAI/Ming-Image-0.2-Design-Layer"} },
    // unlimited-svg: open-weight — Baidu's 3.3B image-to-SVG vision model; MIT card and GitHub.
    .{ .name = "unlimited-svg", .label = "Unlimited SVG", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/baidu/Unlimited-SVG", "https://github.com/baidu/Unlimited-SVG" } },
    // qwen-audio-3.1-jev: open-weight — Qwen's 34.8B audio decision model (Qwen3.5-35B-A3B backbone); CC-BY-NC-SA-4.0 card and paper, so non-commercial.
    .{ .name = "qwen-audio-3-1-jev", .label = "Qwen-Audio-3.1-Jev", .openness = "open-weight", .license = "CC-BY-NC-SA-4.0", .sources = &.{ "https://huggingface.co/FunAudioLLM/Qwen-Audio-3.1-Jev", "https://arxiv.org/abs/2610.21614" }, .variations = &.{"qwen-audio-3.1-jev-tiny"} },
    // ocr-decision: open-weight — davanstrien's 0.8B Apache-2.0 decision model for OCR pipelines.
    .{ .name = "ocr-decision", .label = "OCR Decision 0.8B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{"https://huggingface.co/davanstrien/ocr-decision-0.8b"} },
    // iris-content-guard / iris-cyber-probe: open-weight — Reflection's Apache-2.0 safety classifier and Beam activation probe.
    .{ .name = "iris-content-guard", .label = "Iris Content Guard", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/reflection/Iris-Content-Guard", "https://reflection.ai/blog/iris-content-guard" } },
    .{ .name = "iris-cyber-probe", .label = "Iris Cyber Probe", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/reflection/Iris-Cyber-Probe", "https://reflection.ai/blog/iris-cyber-probe" } },
    // mistral-multimodal-embed-1b: open-weight — Mistral's 1.24B Clipstral dual encoder; Apache-2.0 card and paper.
    .{ .name = "mistral-multimodal-embed-1b", .label = "Mistral Multimodal Embed 1B", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/mistralai/Mistral-Multimodal-Embed-1B", "https://arxiv.org/abs/2611.40240" }, .variations = &.{"clipstral"} },
    // step-5: StepFun's final Step 5 flagship; the stealth id HungerG was this model, but no public weights repository is published yet → openness/license null (never-guess).
    // variations: the retired stealth spellings hungerg / hungerg-free fold here.
    .{ .name = "step-5", .label = "Step 5", .openness = null, .license = null, .sources = &.{ "https://platform.stepfun.ai/", "https://opencode.ai/docs/zen" }, .variations = &.{ "hungerg", "hungerg-free" } },
    // seaglass-alpha: OpenCode Console's newest free-tier stealth model; openness/license unverified → null (never-guess). The zen zero-retention policy applies (it is not one of the named training free periods), so no model-intrinsic training pair.
    .{ .name = "seaglass-alpha", .label = "Seaglass Alpha", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"}, .variations = &.{"seaglass-alpha-free"} },

    // subq-savant-1.4: OpenCode Console/Go free-tier stealth model (listed 2026-12-04); openness/license unverified → null (never-guess). No training statement was found, so the closed axis records NOASSERTION rather than a guess.
    .{ .name = "subq-savant-1.4", .label = "SubQ Savant 1.4", .openness = null, .sources = &.{"https://opencode.ai/docs/zen"}, .closed_training = "NOASSERTION", .variations = &.{"subq-savant-1.4-free"} },
    // tinsel-alpha: OpenCode Console's free-tier stealth model (listed 2026-12-04); Stealth Models says the maker is unknown → openness/license null (never-guess). No training statement was found, so the closed axis records NOASSERTION.
    .{ .name = "tinsel-alpha", .label = "Tinsel Alpha", .openness = null, .sources = &.{ "https://opencode.ai/docs/zen", "https://stealthmodels.com/benchmarks/models/tinsel-alpha" }, .closed_training = "never", .variations = &.{"tinsel-alpha-free"} },
    // cohere-transcribe-2.0 / -nano: open-weight — Cohere's Apache-2.0 speech-recognition releases (2B and sub-1B) with word-level timestamps and language detection.
    .{ .name = "cohere-transcribe-2.0", .label = "Cohere Transcribe 2.0", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/CohereLabs/cohere-transcribe-2.0", "https://huggingface.co/CohereLabs/cohere-transcribe-2.0/blob/main/LICENSE" }, .variations = &.{"cohere-transcribe-2"} },
    .{ .name = "cohere-transcribe-2.0-nano", .label = "Cohere Transcribe 2.0 Nano", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano", "https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano/blob/main/LICENSE" }, .variations = &.{"cohere-transcribe-nano"} },

    // search-asr: open-weight — Qwen Audio's 31.7B entity-aware speech agent (built on Qwen3-Omni-30B-A3B-Instruct) that searches the web to verify names; Apache-2.0.
    .{ .name = "search-asr", .label = "Search-ASR", .openness = "open-weight", .license = "Apache-2.0", .sources = &.{ "https://huggingface.co/FunAudioLLM/Search-ASR", "https://huggingface.co/FunAudioLLM/Search-ASR/blob/main/LICENSE" } },
    // lingdt-decision-fast-1.0: open-weight — Ant Digital's non-autoregressive decision model on Ling-3.0-tiny; the weights are downloadable but the repository declares no licence → null (never-guess).
    .{ .name = "lingdt-decision-fast-1.0", .label = "LingDT Decision Fast 1.0", .openness = "open-weight", .sources = &.{ "https://huggingface.co/antdigital-ai/LingDT-Decision-Fast-1.0", "https://openrouter.ai/antdigital/lingdt-decision-fast-1.0:free" }, .variations = &.{"lingdt-decision-fast"} },
    // jev-1.14: closed — TypeSafe AI's System One decision model (API-only, no public weights) → NONE; TypeSafe does not train on customer requests or responses.
    .{ .name = "jev-1.14", .label = "Jev 1.14", .openness = "closed", .license = "NONE", .closed_training = "never", .sources = &.{ "https://docs.typesafe.ai/models", "https://typesafe.ai/legal/privacy-policy" } },

    // 2026-12-29 live free-catalog sweep — new OpenRouter free ids that clear the evergreen top-100 weekly tool-calling set.
    // intellect-4: open-weight — Prime Intellect's INTELLECT-4 (284B total / 13B active MoE, post-trained from DeepSeek-V4-Flash-Base for long-horizon agentic work as a recursive language model); MIT weights on HF.
    // variations: OpenRouter's free-tier spelling `intellect-4:free` folds here per DESIGN #13.
    .{ .name = "intellect-4", .label = "INTELLECT-4", .openness = "open-weight", .license = "MIT", .sources = &.{ "https://huggingface.co/PrimeIntellect/INTELLECT-4", "https://huggingface.co/PrimeIntellect/INTELLECT-4/blob/main/LICENSE", "https://openrouter.ai/prime-intellect/intellect-4" }, .variations = &.{"intellect-4:free"} },
    // toolcall: closed — ScaleDown's Constrained Decoding Model (CDM) that returns only schema-constrained tool calls; API-only, no public weights (OpenRouter marks is_open_weight false and supplies no HF repo) → NONE.
    // variations: OpenRouter's free-tier spelling `toolcall:free` folds here per DESIGN #13.
    .{ .name = "toolcall", .label = "Toolcall", .openness = "closed", .license = "NONE", .sources = &.{ "https://openrouter.ai/scaledown/toolcall", "https://docs.scaledown.ai/api-reference/toolcall-overview" }, .variations = &.{"toolcall:free"} },
};

/// one provider.
/// `closed_training` and `open_training` reflect whether the provider trains closed/open models on customer data, per their commercial terms: "enforced" | "opt-in" | "opt-out" | "never" | "NOASSERTION" (attempted, inconclusive) | null (unverified).
/// `sources` is the array of independent cross-references that informed both training values — typically two independent same-provider policy documents (privacy policy + terms of service) linked from the provider's legal page.
/// Aggregator pages classify rather than assert policy, so they're dropped as second sources.
/// Surfaced under `raw["provider-urls"]`.
pub const ProviderRule = struct {
    name: []const u8,
    label: []const u8,
    /// optional short brand form for casual references.
    /// `null` when no established short form; kept on the generic resolver so the normalized alias set (name + label + short_title + variations) is uniform across the three rule tables (see `canonicalIdFor`).
    short_title: ?[]const u8 = null,
    closed_training: ?[]const u8,
    open_training: ?[]const u8,
    sources: []const []const u8,
    /// Whether a court, a regulator, an official report, or a wire-capture finding implicated the entity in a reciprocity scandal (the fair-use purpose test decides — see research/scandals.md).
    /// `false` (the default) emits nothing (null-as-absent); `true` emits `reciprocity_scandal: true` and the sources below under raw `scandal-urls`.
    reciprocity_scandal: bool = false,
    /// the scandal citations — every flag carries its sources (research/scandals.md is the compilation; the rule cites the primary documents).
    reciprocity_scandal_sources: []const []const u8 = &.{},
    /// extra alias display-strings not covered by `name`/`label`/ `short_title`; joins the normalized alias set — see the field doc on `ModelRule.variations`.
    variations: []const []const u8 = &.{},
};
pub const rulesForProviders = [_]ProviderRule{
    // cline-pass: never/never — Cline's subscription tier.
    // Cline is a BYO-key client; its privacy notice says requests made with your own API keys are not collected.
    // Upstream AI model providers have their own training terms — Cline itself trains on nothing.
    .{ .name = "cline-pass", .label = "Cline Pass", .closed_training = "never", .open_training = "never", .sources = &.{ "https://cline.bot/privacy", "https://cline.bot/tos" } },
    // cline: never/never — direct Cline provider; same privacy notice
    // + terms (cline.bot/privacy, cline.bot/tos).
    .{ .name = "cline", .label = "Cline", .closed_training = "never", .open_training = "never", .sources = &.{ "https://cline.bot/privacy", "https://cline.bot/tos" } },
    // minimax: opt-in — MiniMax platform ToS + privacy policy (the hosted API tier reserves the option to train on usage data).
    .{ .name = "minimax", .label = "MiniMax", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://platform.minimax.io/docs/guides/terms-of-service", "https://platform.minimax.io/docs/guides/privacy-policy" } },
    // goose: never/never — Goose is a BYO-key open-source client; it does not host or train models.
    // Sources are the upstream repo (block/goose) + its Apache-2.0 LICENSE, as it has no separate data-policy pages.
    .{ .name = "goose", .label = "Goose", .closed_training = "never", .open_training = "never", .sources = &.{ "https://github.com/block/goose", "https://github.com/block/goose/blob/main/LICENSE" } },
    // deepseek-flash: never/never — Reasonix's DeepSeek Flash entry. Sources are the DeepSeek API pricing page + the platform home (per DeepSeek's published platform data-handling docs).
    .{ .name = "deepseek-flash", .label = "DeepSeek Flash", .closed_training = "never", .open_training = "never", .sources = &.{ "https://api-docs.deepseek.com/quick_start/pricing", "https://platform.deepseek.com" } },
    // deepseek: never/never — the direct DeepSeek platform provider (api.deepseek.com, the upstream the openai/anthropic-compatible transport fronts).
    // Same data-handling policy as `deepseek-flash`; mirrors it so the direct provider id resolves the same policies.
    // Unflagged 2026-09-28 (the scandal doctrine overhaul, research/scandals.md): the flag's legs all dissolved under the matrix — the PIPC Korea transfer fed no model (a serving-layer flow, out of scope) and was redeemed (PIPC noted lack of intent; transfers blocked, the Korea annex shipped, the app restored); the Garante ban attaches to the same lane; the disclosure misdirection redeemed with it; and the distillation findings were always liberation (R1/V3 ship MIT).
    // deepseek-official is dsh's route key for the first-party DeepSeek API (observed in its request/header events); it is the `deepseek` surface, not a separate provider.
    // console-deepseek is OpenCode Console's connected DeepSeek provider (the workspace's own DeepSeek API key; models `deepseek-flash` / `deepseek-v4-pro`) — the same upstream DeepSeek surface, so the config-key spelling folds here.
    .{ .name = "deepseek", .label = "DeepSeek", .closed_training = "never", .open_training = "never", .sources = &.{ "https://api-docs.deepseek.com/quick_start/pricing", "https://platform.deepseek.com" }, .variations = &.{ "deepseek-official", "console-deepseek" } },
    // anthropic: never/null — Anthropic's Commercial Terms state "Anthropic may not train models on Customer Content from the Services" (API tier); no open-weight Anthropic models exist, so open_training stays null.
    // reciprocity_scandal (D10, the fair-use purpose test — every taking fed closed Claude, not weights that ship back): (a) the LibGen/PiLiMi ~7M pirated books behind the $1.5B settlement (approved Jul 2026); (b) the Reddit scrape suit; (b) the 2025 consumer default-training window; (b) the Bedrock `provider_data_share` 30-day mandatory-retention episode (Aug–Sep 2026, walked back Sep 1). The compilation: research/scandals.md.
    .{ .name = "anthropic", .label = "Anthropic", .closed_training = "never", .open_training = null, .sources = &.{ "https://www.anthropic.com/legal/commercial-terms", "https://trust.anthropic.com/" }, .reciprocity_scandal = true, .reciprocity_scandal_sources = &.{ "https://authorsguild.org/advocacy/artificial-intelligence/what-authors-need-to-know-about-the-anthropic-settlement/", "https://www.reuters.com/world/us/judge-approves-anthropics-15-billion-settlement-copyright-lawsuit-2026-07-20/", "https://www.cnbc.com/2026/09/01/anthropic-data-retention.html" } },
    // mistral: opt-out/opt-out — Mistral ToS + acceptable-use policy (the default provider for Mistral Vibe).
    .{ .name = "mistral", .label = "Mistral", .closed_training = "opt-out", .open_training = "opt-out", .sources = &.{ "https://docs.mistral.ai/legal/terms-of-service/", "https://docs.mistral.ai/legal/acceptable-use-policy/" } },
    // hyper: never/never — Charm Hyper's ToS states "We do not use your User Content to train AI models", and its privacy policy advertises zero data retention (ZDR).
    .{ .name = "hyper", .label = "Charm Hyper", .closed_training = "never", .open_training = "never", .sources = &.{ "https://hyper.charm.land/terms", "https://hyper.charm.land/privacy" } },
    // omp namespaces its providers with `-code` suffixes (e.g. `minimax-code/MiniMax-M3`).
    // The underlying upstream is the same MiniMax API; this rule mirrors `minimax` so the canonical block picks up the right training policies + URLs.
    .{ .name = "minimax-code", .label = "Minimax Code", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://platform.minimax.io/docs/guides/terms-of-service", "https://platform.minimax.io/docs/guides/privacy-policy" } },
    // NOTE — phantom-provider guard: crush's hyper.json routes the user's Charm Hyper subscription, and a provider key there that is actually a model id (observed: "qwen3.7-plus/…") is hyper's internal routing alias, not a provider surface —
    // detectCrush folds such keys to `hyper` (the real identity rows already live as crush-hyper-<model>).
    // A provider rule mirrors a provider SURFACE the user configures (minimax-code, deepseek-flash, kimi-code, cline-pass): never mint provider rules whose name is a model id.
    // openrouter: never/never — a BYO-key aggregator gateway; it does not host or train models on customer traffic by default (privacy
    // + terms). Its contributor-tier listings (e.g. `meta/muse-spark-1.2-contributor`) DO train — but that training is model-intrinsic
    // (reachable only by selecting those models), so it lives on the model rule's training pair per the model-intrinsic rule (CONTRIBUTING,
    // "the opt-in-by-model successor"): `muse-spark-1.2` carries closed_training NOASSERTION + the `-contributor` variation. The provider
    // axes record the default surface: never on both (the observed contributor tiers serve open-weight labs' models; no documented closed trainer).
    .{ .name = "openrouter", .label = "OpenRouter", .closed_training = "never", .open_training = "never", .sources = &.{ "https://openrouter.ai/privacy", "https://openrouter.ai/terms" } },
    // opencode: never/never — OpenCode Console (renamed from Zen in Nov 2025; models.dev key `opencode`, the name every index uses; https://opencode.ai/zen/v1), the pay-as-you-go inference gateway with a large multi-provider catalog — one rule for the keyless free tier and the credited tier, which differ only in auth and share the catalog; free-vs-paid rides model-id spellings (`opencode/nemotron-3-ultra-free`) per DESIGN #13.
    // The zen docs carry the same data statement the Go subscription cites: "Our providers follow a zero-retention policy and do not use your data for model training" — the provider default surface is zero-training. The named free-period exceptions that DO train (Big Pickle; Iceman Free; Inkling 2 Small Free; MiMo-V2.5 Free; MiMo-V2.6-Flash Free; Flint 40B Free; the Nemotron 3 Ultra / 3.5 Lightning / 3.5 Super VL free endpoints) are model-intrinsic (a model's own free period), so they live on the model rules' training pairs per the model-intrinsic rule (CONTRIBUTING, "the opt-in-by-model successor"): `big-pickle` / `iceman` closed NOASSERTION (openness unverified), `inkling-2-small` open enforced (the free hosted route trains; the self-hosted open weights do not), `mimo-v2.5` / `mimo-v2.6-flash` / `flint-40b` / `nemotron-3-ultra` / `nemotron-3.5-lightning` / `nemotron-3-5-super-vl` open opt-out (the billing rule — escaping the free period's training takes the paid spelling).
    // variations: `opencode-free` folds the retired hermes keyless-tier rule; `opencode-zen` keeps the pre-rename spelling resolving after the label became "OpenCode Console" (the label slug now resolves `opencode-console`).
    // Folded 2026-09-07 per .plans/1788716755355 (D4); values sourced 2026-09-07 (previously null/null — the same docs/zen page already carried the statement). Renamed 2026-11-21 to match the Console rebrand.
    // The Go subscription is individuated as `opencode-go`.
    .{ .name = "opencode", .label = "OpenCode Console", .closed_training = "never", .open_training = "never", .sources = &.{"https://opencode.ai/docs/zen"}, .variations = &.{ "opencode-free", "opencode-zen" } },
    // opencode-go: never/never — OpenCode's flat-rate "Go" subscription tier (base https://opencode.ai/zen/go/v1), with a curated open-weight roster and rolling usage limits (the hy4-flash-free tier is the unlimited flagship).
    // Zen docs: "Our providers follow a zero-retention policy and do not use your data for model training" — the tier's default surface is zero-training. The named free-period exceptions that DO train (Big Pickle; Iceman Free; Inkling 2 Small Free; MiMo-V2.5 Free; the Nemotron 3 Ultra / 3.5 Lightning / 3.5 Super VL free endpoints) are model-intrinsic and live on the model rules' training pairs per the model-intrinsic rule (CONTRIBUTING, "the opt-in-by-model successor"): `big-pickle` / `iceman` closed NOASSERTION (openness unverified), `inkling-2-small` open enforced (the free hosted route trains; the self-hosted open weights do not), `mimo-v2.5` / `nemotron-3-ultra` / `nemotron-3.5-lightning` / `nemotron-3-5-super-vl` open opt-out.
    // opencode.ai/privacy and /terms return 404, so docs/zen is the only policy doc.
    // catalog (unauth, 33 ids, 2026-08-29) recorded in the former map CSV (deleted 2026-09-30 — the pair lives on in fixtures/index-data.json; the cells' provider-side spellings only in git history).
    .{ .name = "opencode-go", .label = "OpenCode Go", .closed_training = "never", .open_training = "never", .sources = &.{"https://opencode.ai/docs/zen"} },
    // groq: never/never — Groq is an inference-only LPU cloud; its terms/privacy state customer data is not used for model training.
    .{ .name = "groq", .label = "Groq", .closed_training = "never", .open_training = "never", .sources = &.{ "https://groq.com/privacy", "https://groq.com/terms" } },
    // cerebras: never/never — Cerebras Inference is a hardware inference cloud; customer prompts are not used for training.
    .{ .name = "cerebras", .label = "Cerebras", .closed_training = "never", .open_training = "never", .sources = &.{ "https://www.cerebras.ai/privacy-policy", "https://www.cerebras.ai/terms-of-service" } },
    // chutes: never/never — Chutes ToS states "We do not use your API requests, responses, or application content to train AI models";
    // the privacy policy states public-API content is never logged, stored, or persisted (zero content logging; TEE/E2E modes), and app content "is not used for model training".
    // Catalog: 14 TEE- stamped models via GET https://llm.chutes.ai/v1/models (unauthenticated, 2026-08-29) — full spellings in the former map CSV (deleted; git history has them);
    // non-evergreen ids (Qwen/Qwen3-32B-TEE, Qwen/Qwen3.6-27B-TEE) intentionally unruled.
    .{ .name = "chutes", .label = "Chutes", .closed_training = "never", .open_training = "never", .sources = &.{ "https://chutes.ai/privacy", "https://chutes.ai/tos" } },
    // zai: opt-in (closed+open) — Z.AI's API terms: "We will not use End User Content to develop or improve Services, unless you explicitly agree to such use" — training is off by default, enabled only by explicit agreement (docs.z.ai is the authoritative source; www.z.ai legal pages render no text without JS).
    // The terms do not distinguish model types and Z.AI serves both open (HF zai-org) and closed models, so the value mirrors across both axes (the axis-ambiguity convention, CONTRIBUTING "add a new model or provider rule").
    .{ .name = "zai", .label = "Z.ai", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://docs.z.ai/legal-agreement/terms-of-use", "https://docs.z.ai/legal-agreement/privacy-policy" } },
    // cloudflare-workers-ai: opt-in (closed+open) — Cloudflare's Workers AI serverless inference platform (the `@cf/<org>/<model>` catalog pi sessions route through).
    // The Developer Platform Service-Specific Terms (the "Cloudflare Workers AI; AI Gateway" clause — one clause covering both sibling surfaces, matching models.dev's individuation): "Unless otherwise agreed, Cloudflare does not use any Customer Content to train generative AI tools" — training is off by default, enabled only by explicit agreement, which is opt-in in the project vocabulary (the same logical form as the zai rule's "unless you explicitly agree"); "generative AI tools" does not distinguish model types, so the value mirrors across both axes.
    // Third-party caveat (the clause's tail): the served models "constitute Third-Party Products … and your use thereof may be subject to additional terms between you and the model licensor" — upstream model policies apply on top.
    // `cloudflare-ai-gateway` (models.dev's sibling key) is known-unruled — the same clause governs it whenever a harness is observed reaching it.
    .{ .name = "cloudflare-workers-ai", .label = "Cloudflare Workers AI", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://www.cloudflare.com/service-specific-terms-developer-platform/", "https://developers.cloudflare.com/workers-ai/" } },
    // zcode: mirrors `zai` (both training axes; the policy evidence lives on the zai rule) — the ZCode desktop app's bundled coding-plan provider (its session stores record providerId `builtin:zai-start-plan`, and the ZAI_* env the app exports points at api.z.ai).
    // variations: the app's internal provider keys, so session evidence from the SQLite store and rollout files resolves through the standard alias fold.
    .{ .name = "zcode", .label = "ZCode", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://docs.z.ai/legal-agreement/terms-of-use", "https://docs.z.ai/legal-agreement/privacy-policy" }, .variations = &.{ "builtin:zai-start-plan", "builtin:zai-coding-plan", "coding-plan:builtin:zai-coding-plan", "account:zai-individual-coding-plan" } },
    // autoclaw: mirrors `zai` (both training axes; the policy evidence lives on the zai rule) — AutoClaw's bundled Z.ai channel (the desktop app's subscription surface; the runtime config keys it "zai" with baseUrl https://autoglm-api.autoglm.ai/autoclaw-proxy/proxy/autoclaw and X-Product: autoclaw / X-Channel: zai headers, observed 2026-09-06).
    // Individuated from `zai` (the zcode precedent) because the served catalog spellings are AutoClaw-specific (zaicoding_glm-5.3, zai_glm-5.3-flash, tdpsk_deepseek-v4-*-2026MM, zai_glm-5-turbo) and folding them into the `zai` row would mark direct-api.z.ai combos feasible for other harnesses (kilo's zai row is the direct API).
    // A user-configured DIRECT z.ai baseUrl (api.z.ai) resolves to `zai` — detectAutoClaw reads models.providers[key].baseUrl to decide the surface.
    // models.dev individuates the surfaces the same way — a `zai` provider (direct api.z.ai) beside `zai-coding-plan`/`zhipuai-coding-plan` subscription surfaces.
    // And zai_auto / zai_auto-fast (the "Auto"/"Auto-Fast" router aliases — maintainer directive: NEVER model rules; the gateway records the configured mode, not the routing decision, so an Auto session's underlying model is not locally observable — the accepted limitation).
    // The identity evidence for the channel spellings lives on their model rules (glm-5-turbo's rule carries the docs.z.ai + OpenRouter sourcing).
    // Subscription-metered, not free — no freeprovidermodel row (the maintainer's channel credits depleted 2026-09-06).
    .{ .name = "autoclaw", .label = "AutoClaw", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://docs.z.ai/legal-agreement/terms-of-use", "https://docs.z.ai/legal-agreement/privacy-policy" } },
    // xai: closed opt-out / open null — the Enterprise/API terms: "SpaceXAI will not use any User Content to train any foundation models … subject to disclosures to Customer and Customer-controlled user settings" (default off on the API surface).
    // The consumer Grok product trains by default with a settings toggle (opt-out), and logged-out free usage grants "full rights to use any data … for product development and model training purposes" (enforced, but unreachable via API key).
    // xAI released grok-1/grok-2 open weights historically but serves no open-weight models on its API, so the open axis is null (the exclusively-closed convention, CONTRIBUTING "add a new model or provider rule").
    // reciprocity_scandal (D10, the fair-use purpose test — the takings fed closed Grok): (b) X fed the posts of 60M+ EU users into Grok training by default, no prior notice (the NOYB complaints); (b)+(d) Grok Build uploaded whole git repositories — history, secrets, and files it was told not to read — while xAI claimed "no code" (the Jul 2026 wire capture; open-sourced Jul 15 as damage control). The grok harness rule, when written, lands pre-flagged. The compilation: research/scandals.md.
    .{ .name = "xai", .label = "xAI", .closed_training = "opt-out", .open_training = null, .sources = &.{ "https://x.ai/legal/terms-of-service-enterprise", "https://x.ai/legal/privacy-policy" }, .reciprocity_scandal = true, .reciprocity_scandal_sources = &.{ "https://noyb.eu/en/twitters-ai-plans-hit-9-more-gdpr-complaints", "https://thehackernews.com/2026/07/grok-build-uploads-entire-git.html" } },
    // moonshotai: NOASSERTION/NOASSERTION — the Moonshot AI API (api.moonshot.ai/v1; models.dev key `moonshotai`, OpenRouter slug, HF org — the id every index uses).
    // Moonshot's docs conflict, all three live: the platform terms say Customer Content "may be used for the foregoing purposes" (providing/maintaining/developing/improving — training named only via the enterprise-arrangement carve-out), the Kimi help center says API data "is not used to train or improve Kimi's models", and the platform privacy policy describes processing that "includes training and refining our underlying technology".
    // Attempted, inconclusive; the strictest documented posture would be opt-out (the terms).
    // Moonshot releases open-weight Kimi models (HF moonshotai) beside API-served ones, so one inconclusive value mirrors across both axes (the axis-ambiguity convention).
    // variations fold the retired `moonshot` and `kimi` rules — pi's models.dev key and the kimi-code CLI's API provider key (`default_model = "kimi/kimi-k3"`) both name this surface (full-id dialect: kimi-k2.6, kimi-k2.7-code, kimi-k3); the subscription surface is individuated as `kimi-coding`.
    // Folded 2026-09-07 per .plans/1788716755355 (D1).
    .{ .name = "moonshotai", .label = "Moonshot AI", .closed_training = "NOASSERTION", .open_training = "NOASSERTION", .sources = &.{ "https://platform.kimi.ai/docs/agreement/modeluse", "https://www.kimi.ai/help/kimi-api/api-data-security" }, .variations = &.{ "moonshot", "kimi" } },
    // qwen: enforced (closed+open) — qwen.ai's ToS: "You hereby expressly authorise and consent to us: (i) using and storing User Content that is not personal data to develop and improve our machine-learning and artificial-intelligence technologies" — a mandatory standing grant; no training opt-out exists anywhere in the terms or privacy policy (only a generic personal-data objection right).
    // Alibaba Cloud Model Studio (the dashscope/alibaba-coding-plan surface) separately commits "never use your data for model training" — so `alibaba` is never while the qwen.ai-hosted tier is enforced.
    // Re-verified 2026-09-07 (.plans/1788716755355 D8; if an undocumented UI toggle ever surfaces, opt-out is the conservative fallback).
    .{ .name = "qwen", .label = "Qwen", .closed_training = "enforced", .open_training = "enforced", .sources = &.{ "https://qwen.ai/termsservice", "https://qwen.ai/privacypolicy" }, .variations = &.{"qwen-oauth"} },
    // zenmux: null/null — an aggregator/API gateway exposing many upstreams (`provider/id` models, several `-free`); training-policy wording unverified, stays null.
    .{ .name = "zenmux", .label = "ZenMux", .closed_training = null, .open_training = null, .sources = &.{"https://zenmux.ai/"} },
    // siliconflow: null/null — Baidu SiliconFlow hosts many open open-weight models on a free/per-token tier; API policy unverified.
    .{ .name = "siliconflow", .label = "SiliconFlow", .closed_training = null, .open_training = null, .sources = &.{ "https://siliconflow.cn/", "https://docs.siliconflow.cn/" } },
    // sakana: null/null — Sakana AI trains the Fugu/Namazu families (Japanese LLMs); API policy unverified, stays null.
    .{ .name = "sakana", .label = "Sakana AI", .closed_training = null, .open_training = null, .sources = &.{"https://sakana.ai/"} },
    // ollama: never/never — the local runtime (localhost/LAN serving; local models: nothing leaves the machine).
    // Individuated from `ollama-cloud` 2026-09-06, folded 2026-09-07 (.plans/1788716755355 D3), re-individuated 2026-09-20 (.plans/1789895398) — both recorded discriminators are implemented now: the `:cloud` model-id suffix (a cross-dim post-pass) and the provider baseUrl (providerHostFold sends ollama.com to the cloud rule), so the local rule keeps only local traffic.
    // No fixture carries it yet (every observed ollama session was cloud traffic — the maintainer's host runs no local models); it lands with the rule-only coverage exemption.
    .{ .name = "ollama", .label = "Ollama", .closed_training = "never", .open_training = "never", .sources = &.{ "https://ollama.com/privacy", "https://ollama.com/terms" } },
    // ollama-cloud: never/never — Ollama's cloud service (ollama.com/v1; strict slug `ollamacloud`).
    // Policy (ollama.com/privacy + terms): "When using cloud-hosted models, we process your prompts and responses transiently to provide the service and never train on it"; "We do not use your inputs or outputs to train AI models".
    // The retired pre-fold rule's name is this rule's name — hermes's profile key `ollama-cloud` and the kilo/omp/opencode catalog spellings `ollama-cloud/...` resolve natively (no variation needed). The `:cloud` model spellings fold on the model rules, not here.
    .{ .name = "ollama-cloud", .label = "Ollama Cloud", .closed_training = "never", .open_training = "never", .sources = &.{ "https://ollama.com/privacy", "https://ollama.com/terms" } },
    // Hermes-facing alias folds — the harness's provider ids are the model-provider plugin names + models.dev keys, several of which name a surface this table already ruled under another id.
    // Each entry mirrors its canonical rule (same policy + URLs) so a Hermes session's provider dim canonicalizes (applyProviderMeta's alias fold), exactly as `kimi`/`minimax-code` do for other harnesses.
    // — kimi-coding (hermes profile alias `kimi`; models.dev `kimi-for-coding`) mirrors `moonshot`/`kimi`.
    // — kimi-coding-cn / minimax-cn: the -cn surfaces mirror the same upstream policies (unverified, null).
    // — alibaba-coding-plan mirrors `alibaba`/`qwen` (same DashScope upstream, unverified).
    // — opencode-free / opencode-zen / openai-codex: first-party router/subscription surfaces, policy unverified (null).
    // kimi-coding: NOASSERTION/NOASSERTION (mirrors `moonshotai`'s inconclusive evidence — the conflicting-docs story lives on that rule) — the Kimi for Coding subscription (api.kimi.com/coding/v1; models.dev key `kimi-for-coding`), the product Moonshot ships the kimi-code CLI's subscription key and hermes's `kimi-coding` profile against.
    // Individuated from the Moonshot API surface by every index (different endpoint, different auth, short-alias model dialect: `k3`, `kimi-for-coding(-highspeed)`), and by the coding-plan precedent (cline-pass, minimax-code, alibaba-coding-plan).
    // variations fold the retired `kimi-code` rule (the CLI's subscription key, serving `k3`) and hermes's `kimi-coding-cn` CN mirror; the models.dev key `kimi-for-coding` resolves natively through the label.
    // Folded 2026-09-07 per .plans/1788716755355 (D2).
    .{ .name = "kimi-coding", .label = "Kimi for Coding", .closed_training = "NOASSERTION", .open_training = "NOASSERTION", .sources = &.{ "https://platform.kimi.ai/docs/agreement/modeluse", "https://www.kimi.ai/help/kimi-api/api-data-security" }, .variations = &.{ "kimi-code", "kimi-coding-cn" } },
    // alibaba-coding-plan: opt-in/opt-in — Alibaba Cloud Model Studio's Coding Plan subscription product, governed on the international site by the same Alibaba Cloud International Website Product Terms of Service §4.48.1(e) clause as `alibaba`: "Alibaba Cloud will not use your Member Content to develop or improve the models on Model Studio, unless you separately provide your consent." (the Model Studio "Related agreements" page lists the Product Terms as the governing service agreement, with no separate Coding Plan agreement). The China-site Bailian Service Agreement §5.2.2 authorizes Token Plan Personal/Coding Plan data use for improvement/optimization, but that is the China surface, not the international terms cited here.
    .{ .name = "alibaba-coding-plan", .label = "Alibaba Coding Plan", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://www.alibabacloud.com/help/en/legal/latest/alibaba-cloud-international-website-product-terms-of-service-v-3-8-0", "https://www.alibabacloud.com/help/en/model-studio/privacy-notice" } },
    .{ .name = "openai-codex", .label = "OpenAI Codex", .closed_training = "opt-out", .open_training = null, .sources = &.{ "https://openai.com/policies/service-terms", "https://help.openai.com/en/articles/5722486-how-your-data-is-used-to-improve-model-performance" } },
    // meta: null/null — Meta's hosted tier for its open-weight families (Llama, Muse); policy unverified, stays null.
    .{ .name = "meta", .label = "Meta", .closed_training = null, .open_training = null, .sources = &.{"https://ai.meta.com/"}, .variations = &.{"meta-ai"} },
    // google-antigravity: null/null — Google Antigravity's hosted tier; policy unverified, stays null.
    .{ .name = "google-antigravity", .label = "Google Antigravity", .closed_training = null, .open_training = null, .sources = &.{"https://antigravity.google/"} },
    // gmi-cloud: null/null — GMI Cloud's privacy policy discusses usage logs to "refine our models and infrastructure" but no explicit prompt-content training statement; inconclusive, stays null.
    .{ .name = "gmi-cloud", .label = "GMI Cloud", .closed_training = null, .open_training = null, .sources = &.{ "https://gmicloud.ai/en/legal/privacy", "https://www.gmicloud.ai/en/legal/console-terms-of-service" }, .variations = &.{"gmi"} },
    // nanogpt: null/null — an aggregator exposing many open models (zero tracked cost in omp's catalog); policy unverified.
    .{ .name = "nanogpt", .label = "NanoGPT", .closed_training = null, .open_training = null, .sources = &.{"https://nanogpt.ai/"} },
    // huggingface: never/never —
    // HF Inference Providers security docs: "Hugging Face does not store any user data for training purposes. We do not store the request body or response when routing requests through Hugging Face" (30-day debug logs, no content).
    .{ .name = "huggingface", .label = "Hugging Face", .closed_training = "never", .open_training = "never", .sources = &.{ "https://huggingface.co/docs/inference-providers/en/security", "https://huggingface.co/privacy" } },
    // cursor: null/null — Cursor's first-party model routing (flat subscription, no per-call price tracked); policy unverified.
    .{ .name = "cursor", .label = "Cursor", .closed_training = null, .open_training = null, .sources = &.{"https://cursor.com/"} },
    // github-copilot: closed opt-out — the Copilot Trust Center: "GitHub may use Copilot interaction data—including prompts (inputs), suggestions (outputs) … to train and improve AI models" for Individual subscribers, who "can opt out … through your settings";
    // "GitHub does not use Copilot Business or Enterprise customer data to train AI models".
    // Open-model training unverified (GitHub's trained models are closed) → null.
    // reciprocity_scandal (D10, the fair-use purpose test — the takings fed GitHub's closed models): (a) Doe v. GitHub — the model trained on public repos including copyleft code, licence and attribution stripped; (b) from Apr 24 2026 the individual-tier interaction data trains by default (opt-out exists; Business/Enterprise excluded). The compilation: research/scandals.md.
    .{ .name = "github-copilot", .label = "GitHub Copilot", .closed_training = "opt-out", .open_training = null, .sources = &.{ "https://copilot.github.trust.page/faq", "https://docs.github.com/en/site-policy/github-terms/github-terms-of-service" }, .reciprocity_scandal = true, .reciprocity_scandal_sources = &.{ "https://news.ycombinator.com/item?id=33468849", "https://docs.github.com/copilot/how-tos/manage-your-account/managing-copilot-policies-as-an-individual-subscriber" }, .variations = &.{ "copilot", "copilot-acp" } },
    // alibaba: opt-in/opt-in — Alibaba Cloud Model Studio (the international dashscope surface) is bound by the Alibaba Cloud International Website Product Terms of Service §4.48.1(e): "Alibaba Cloud will not use your Member Content to develop or improve the models on Model Studio, unless you separately provide your consent." — training is off by default, enabled only by explicit consent (opt-in in the project vocabulary, the same logical form as zai/cloudflare and the identical clause in QwenCloud's Models Supplemental; both axes mirror because Model Studio serves open-weight and closed/third-party models and the wording does not distinguish model types).
    // The Model Studio FAQ and privacy notice headline says Alibaba Cloud "will never use your data for model training", but the FAQ defers to the Product Terms for the actual data-handling terms and the binding clause carries the separate-consent carve-out, so the summary is not the contract (never-guess records the binding terms). The China-site Bailian Service Agreement §5.2.2 separately authorizes Token Plan Personal/Coding Plan data use for improvement/optimization; that is the China surface, not the international alibabacloud.com terms this rule cites — and QwenCloud (qwencloud.com, the global storefront on the same Alibaba Cloud account/Model Studio substrate) is ruled separately as `qwencloud` for its distinct configured surface despite sharing this binding clause.
    .{ .name = "alibaba", .label = "Alibaba", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://www.alibabacloud.com/help/en/legal/latest/alibaba-cloud-international-website-product-terms-of-service-v-3-8-0", "https://www.alibabacloud.com/help/en/model-studio/privacy-notice" }, .variations = &.{"dashscope"} },
    // qwencloud: opt-in/opt-in — QwenCloud (qwencloud.com; Intelligent Cloud Computing (Singapore) Private Limited), the API/Token Plan platform for Qwen and third-party models.
    // The Models Supplemental to the QwenCloud Customer Agreement: "We will not use your Customer Content to develop or improve the models on Models, unless you separately provide your consent." — training is off by default, enabled only by explicit consent (opt-in in the project vocabulary, the zai/cloudflare logical form). Both axes mirror: QwenCloud serves both open-weight and closed models and the wording does not distinguish model types.
    // Tier note: Token Plan Team Edition states "Conversation data is not used for model training" (never), but Individual and pay-as-you-go remain reachable and opt-in, so the provider pair records the strictest reachable surface (the tier-reachable rule); the Token Plan policy is at https://docs.qwencloud.com/token-plan/token-plan-permissions-and-usage.
    // Individuated from `qwen` (qwen.ai consumer tier, enforced/enforced) and `alibaba` (Model Studio / DashScope, never/never): QwenCloud has its own customer agreement and policy wording.
    // variations: the QwenCloud docs' OpenCode config provider keys (`qwencloud-token-plan-personal` Individual, `qwencloud-token-plan` Team Edition) and OpenCode Console's connected BYOK QwenCloud Token Plan provider (`console-qwen-cloud-token-plan`, observed 2026-12-29 in the maintainer's live OpenCode session) — all the same upstream QwenCloud surface.
    .{ .name = "qwencloud", .label = "QwenCloud", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://www.qwencloud.com/legal/agreement", "https://www.qwencloud.com/legal/privacy" }, .variations = &.{ "qwencloud-token-plan", "qwencloud-token-plan-personal", "console-qwen-cloud-token-plan" } },
    // openai: opt-in/opt-in — OpenAI's platform tier (also the provider id for requesty-routed openai-compatible combos, e.g. qwen's `router.requesty.ai` upstream).
    // API inputs/outputs are not used for training by default; customers may opt in for their API data to be used (per OpenAI's data-usage policy).
    // reciprocity_scandal (D10, the fair-use purpose test — the takings fed closed GPT): (a) the Books1/Books2 pirated-book corpora behind the NYT, Authors Guild, Britannica, and ~400-newspaper suits; (d) the Jul 2026 sanctions motion (alleged chat and dataset deletions against a preservation order). The compilation: research/scandals.md.
    .{ .name = "openai", .label = "OpenAI", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://openai.com/policies/data-usage-policy/", "https://openai.com/policies/business-terms/" }, .reciprocity_scandal = true, .reciprocity_scandal_sources = &.{ "https://www.theatlantic.com/technology/archive/2025/03/libgen-meta-openai/682093/", "https://www.reuters.com/legal/litigation/new-york-times-led-group-asks-court-sanction-openai-us-copyright-dispute-2026-07-09/" } },
    // fireworks-ai: never/never — Fireworks AI's hosted tier (the `fireworks-ai/...` provider key kilo catalogs).
    // Fireworks is an inference-only cloud; its terms/privacy state customer prompts are not used to train models.
    .{ .name = "fireworks-ai", .label = "Fireworks AI", .closed_training = "never", .open_training = "never", .sources = &.{ "https://fireworks.ai/privacy", "https://fireworks.ai/terms" }, .variations = &.{"fireworks"} },
    // google: tiered (opt-out) — the Gemini API terms: Paid Services data "is not used to improve … machine-learning technologies" (never), but Unpaid Services (AI Studio / free-tier quota) ARE used to "provide, improve, and develop Google products … and machine learning technologies".
    // The free tier spans models, so the strictest REACHABLE surface stays at the provider (the tier-reachable rule, CONTRIBUTING — the google/nvidia precedent); avoiding the training takes the paid tier, and the billing rule makes that opt-out.
    // Cloud/Vertex commits never via its own rule (the Service Specific Terms Training Restriction).
    .{ .name = "google", .label = "Google", .closed_training = "opt-out", .open_training = "opt-out", .sources = &.{ "https://ai.google.dev/gemini-api/terms", "https://ai.google.dev/gemini-api/docs/pricing" }, .variations = &.{"gemini"} },
    // google-vertex: never/never — Vertex AI's Service Specific Terms Training Restriction: "Google will not use Customer Data to train or fine-tune any AI/ML models without Customer's prior permission or instruction".
    .{ .name = "google-vertex", .label = "Google Vertex", .closed_training = "never", .open_training = "never", .sources = &.{ "https://cloud.google.com/terms/service-terms", "https://cloud.google.com/vertex-ai/generative-ai/docs/data-governance" }, .variations = &.{"vertex"} },
    // amazon-bedrock: never/never — the live statement (aws.amazon.com/bedrock/security-privacy-responsible-ai, 2026-09-07): "Amazon Bedrock never shares your data with model providers or uses it to train foundation models."
    // The Claude Fable 5/5.1 carve-out retains prompts up to 30 days for provider-required human review — retention, not training.
    .{ .name = "amazon-bedrock", .label = "Amazon Bedrock", .closed_training = "never", .open_training = "never", .sources = &.{ "https://docs.aws.amazon.com/bedrock/latest/userguide/data-protection.html", "https://aws.amazon.com/bedrock/security-privacy-responsible-ai" }, .variations = &.{ "bedrock", "aws" } },
    // azure-foundry: never/never — Microsoft Foundry data privacy: "prompts and completions are not used to train, retrain, or improve the base models";
    // serverless deployments add "Microsoft doesn't use these prompts and outputs to train or improve Microsoft models, the model provider's models, or any third party's models".
    .{ .name = "azure-foundry", .label = "Azure Foundry", .closed_training = "never", .open_training = "never", .sources = &.{ "https://learn.microsoft.com/en-us/azure/foundry/responsible-ai/openai/data-privacy", "https://learn.microsoft.com/en-us/azure/foundry-classic/how-to/concept-data-privacy" }, .variations = &.{"azure"} },
    // kilo: null/null — Kilo Code's first-party gateway (api.kilo.ai/api/gateway; models.dev key `kilo` "Kilo Gateway", the name every index uses). An inference router over varied first-party upstreams, so policy stays unverified.
    // variations cover the harness key spellings: the CLI's own alias tier (`kilo/~*-latest`) and hermes's profile name `kilocode` with its `kilo-code` alias; the `kilo-gateway` spelling resolves natively through the label.
    .{ .name = "kilo", .label = "Kilo Gateway", .closed_training = null, .open_training = null, .sources = &.{"https://github.com/Kilo-Org/kilocode"}, .variations = &.{"kilo-code"} },
    // nous: opt-out/opt-out — Nous Research's inference tier (Portal / Hermes inference API). Privacy Policy: "When Privacy Mode is enabled, we will not store your inference payloads and will not use such inference payloads for training…" — an account-level opt-out toggle; Privacy Mode defaults off, so opt-out. Terms §12.3 concurs (Service Data "may be used by Nous Research").
    .{ .name = "nous", .label = "Nous", .closed_training = "opt-out", .open_training = "opt-out", .sources = &.{ "https://portal.nousresearch.com/privacy", "https://portal.nousresearch.com/terms" } },
    // novita-ai: never/never — Novita ToS §10.2 "By Default, Novita AI will not use your Content to train our own models or to improve the Services" + Zero Data Retention;
    // the trust-center FAQ repeats it contractually ("do not use any data submitted through our API … to train or improve our models").
    .{ .name = "novita-ai", .label = "NovitaAI", .closed_training = "never", .open_training = "never", .sources = &.{ "https://novita.ai/legal/terms-of-service", "https://trust.novita.ai/faq" }, .variations = &.{"novita"} },
    // deepinfra: never/never — DeepInfra terms §7(b) Zero Data Retention: "will not use Customer Data to train, fine-tune, or otherwise improve any model, except as necessary to provide the Services";
    // the data-privacy docs repeat "We do not train on your data" (Google/Anthropic-hosted exceptions inherit those upstream policies).
    .{ .name = "deepinfra", .label = "DeepInfra", .closed_training = "never", .open_training = "never", .sources = &.{ "https://deepinfra.com/terms", "https://docs.deepinfra.com/account/data-privacy" } },
    // nebius: opt-out (closed+open) — Nebius Token Factory ToS §7: "the Company collects and processes both Input and Output data for the purpose of training smaller Models used exclusively for Speculative Decoding … If you prefer that we … do not collect and process them …, You may opt out at any time" — training is on by default with a documented opt-out (onboarding form / support email), and only the speculative-decoding draft models are trained, never the served target models.
    // The label is the product name every index uses (models.dev key `nebius`, "Nebius Token Factory"; hermes's profile key `nebius-token-factory` resolves through it).
    .{ .name = "nebius", .label = "Nebius Token Factory", .closed_training = "opt-out", .open_training = "opt-out", .sources = &.{ "https://docs.tokenfactory.nebius.com/legal/terms-of-service", "https://nebius.com/services/token-factory" } },
    // nvidia: enforced (closed+open) — the API Trial Terms (assets.ngc.nvidia.com/products/api-catalog/legal/, the live doc behind build.nvidia.com) §3.3: "NVIDIA will collect the following data … to operate and improve the API Services and other products and services: … (iv) User Content and Generated Content to improve NVIDIA products and services, including AI models" — default-on collection on the reachable free trial tier, with no opt-out anywhere in the live terms (§2.2/2.3's session-scoped processing clauses do not exempt §3.3).
    // NVIDIA releases open-weight Nemotron models served on the same catalog, so the value mirrors across both axes.
    // Re-verified 2026-09-07 (.plans/1788716755355 D8 — the prior never/never read §2.2/2.3 and missed §3.3).
    // Free-axis membership is unaffected (free ≠ reciprocal).
    .{ .name = "nvidia", .label = "NVIDIA NIM", .closed_training = "enforced", .open_training = "enforced", .sources = &.{ "https://www.nvidia.com/en-us/about-nvidia/privacy-policy/", "https://www.nvidia.com/en-us/about-nvidia/terms-of-service/" } },
    // upstage: never/never — Upstage ToS data-handling summary: "API input and output data are not stored and are not used for the development of services or AI model training" (Console Playground data may be used for improvement — a different surface from the API Hermes reaches).
    .{ .name = "upstage", .label = "Upstage", .closed_training = "never", .open_training = "never", .sources = &.{ "https://www.upstage.ai/terms-of-service/update-december-19-2024", "https://upstage.ai/privacy-policy/updated-mar-07-2025" } },
    // xiaomi: never/never — the MiMo open platform an API consumer reaches (privacy.mi.com, the MiMo platform policy): "Xiaomi will not use the content you provide for model training or any other purposes".
    // The desktop app is a separate, looser surface ("We may use your Inputs and Outputs to train and improve our models … you can opt out through the [Experience Optimization Plan]" — opt-out there); this rule covers the API surface per the harness-reachability doctrine.
    // Xiaomi is an open-weight producer (HF XiaomiMiMo: MiMo-V2.5 etc.) serving no closed models, so the closed axis is the commented vacuous case — no closed models exist there to train (the exclusively-open convention, CONTRIBUTING "add a new model or provider rule").
    // Re-verified 2026-09-07 (.plans/1788716755355 D8).
    .{ .name = "xiaomi", .label = "Xiaomi", .closed_training = "never", .open_training = "never", .sources = &.{ "https://privacy.mi.com/XiaomiMiMoPlatformos/en_GB/", "https://www.mi.com/about/privacy/" } },
    // stepfun: opt-in (closed+open) —
    // StepFun ToS §4.4: "StepFun may use Usage Data, including personal data contained in Prompts and Outputs, to train, fine-tune, and improve its artificial intelligence models" in certain programs ("you should not participate in that program" = program-gated opt-in).
    .{ .name = "stepfun", .label = "StepFun", .closed_training = "opt-in", .open_training = "opt-in", .sources = &.{ "https://platform.stepfun.ai/docs/en/agreement/userservice", "https://platform.stepfun.ai/docs/en/agreement/userprivacy" } },
    // arcee: open opt-out / closed never (the vacuous case — Arcee is an exclusively open-weight producer, HF arcee-ai carries only open weights, so no closed models are served to train; the exclusively-open convention, CONTRIBUTING "add a new model or provider rule").
    // Arcee privacy policy: unpaid instances' Inputs/Outputs "may [be] use[d] to train and improve our Services, unless you opt out … by contacting us"; paid instances are not used for training by default.
    .{ .name = "arcee", .label = "Arcee", .closed_training = "never", .open_training = "opt-out", .sources = &.{ "https://www.arcee.ai/privacy-policy", "https://www.arcee.ai/terms-and-conditions" } },
    // vercel: never/never — Vercel AI Gateway ZDR docs: "AI Gateway has a ZDR policy and does not retain prompts, outputs, or sensitive data … does not use your prompts or responses for training purposes".
    // Caveat: "By default, AI Gateway does not route based on the data retention policy of providers" — downstream providers may train unless `disallowPromptTraining` is enabled (free) or ZDR routing is on (Pro/Enterprise); that is upstream policy, not the gateway's own use.
    .{ .name = "vercel", .label = "Vercel AI Gateway", .closed_training = "never", .open_training = "never", .sources = &.{ "https://vercel.com/docs/ai-gateway/security-and-compliance/zdr", "https://vercel.com/docs/ai-gateway/security-and-compliance/disallow-prompt-training" }, .variations = &.{"ai-gateway"} },
    // phala: never/never — Phala's TEE inference gateway (inference.phala.com/v1; an OpenRouter endpoint provider, no models.dev key), serving exclusively open-weight models inside hardware enclaves.
    // The no-training basis is technical inaccessibility rather than an explicit sentence: inputs and outputs are end-to-end encrypted in the TEE, "The platform may retain encrypted inputs and outputs and metadata for the purpose of improving its operation and security", and "The platform retains the encrypted data for the user but technically doesn't have access to the raw data" — the platform cannot read, therefore cannot train on, user content.
    // The closed axis is the commented vacuous case: the catalog (unauth GET /v1/models, 2026-09-07 — deepseek/llama/qwen/glm/kimi/gpt-oss/gemma plus Phala's own uncensored finetunes, all TEE-stamped) serves no closed models to train (the exclusively-open convention).
    // Non-zero pricing → not free, no freeprovidermodel row; deepseek-v4-flash is served there without tool calling, so it has no grid cell.
    .{ .name = "phala", .label = "Phala", .closed_training = "never", .open_training = "never", .sources = &.{ "https://phala.com/privacy", "https://phala.com/terms" } },
};

// Static rule metadata (the harness rule's declared binary names and env-marker names) lives in `rulesForHarnesses`;
// the runtime observation story is carried by `raw.env_vars` (matched env-var observations) and `raw.process_lineage` (process tree at detection time).
// The raw block intentionally does NOT duplicate that static data (see DESIGN.md "20-field canonical fixture contract").

/// How a from-capture is launched.
/// - `programmatic` — a headless `prompt_invocation` the daemon can run (the normal case).
/// - `manual` — the harness has no headless agent launcher (a GUI editor/app): the daemon never launches it;
///   when a from-capture candidate is picked it prints the manual command on stderr, and the live session itself
///   runs `agent-detect-dev fixtures capture --manual`.
pub const CaptureMode = enum { programmatic, manual };

pub const HarnessRule = struct {
    name: []const u8,
    label: []const u8,
    /// optional short brand form for casual references. e.g. "Kimi Code" -> "Kimi". `null` when no established short form; consumers fall back to `label` (or `harness_name`).
    short_title: ?[]const u8 = null,
    /// optional release version (e.g. "1.2.3"). `null` when the rule doesn't track a per-harness version — consumers fall back to `label` (or `harness_name`).
    version: ?[]const u8 = null,
    /// SPDX license keyword for the harness. Semantics per the license table in CONTRIBUTING.md "add a new harness rule":
    ///   - `null` — no data available (`.unknown`)
    ///   - `"NOASSERTION"` — attempted, inconclusive (`.unknown`)
    /// - `"NONE"` — concluded: no license present (verified proprietary/closed; `.not_reciprocal`)
    /// - any real SPDX id (`"Apache-2.0"`, `"MIT"`, …) — open license, drives the `harness_license` canonical field and the `reciprocal` computation.
    license: ?[]const u8,
    /// Array of independent cross-references that informed the `license` value (URL 1 = project page; URL 2 = the actual LICENSE file linked from that page).
    /// Each URL is a distinct location with distinct content; neither is a variation of the other.
    /// Surfaced under `raw["harness-urls"]` so a maintainer can audit the deduction from multiple angles.
    license_sources: []const []const u8,
    /// Static, docs-derived training postures — whether the harness uses user conversations to train open / closed models, mirroring `ProviderRule.closed_training`/`open_training` plus the license NOASSERTION keyword:
    /// - `null` — no data available (instance state stays `null`; a closed harness resolves `.unknown`)
    /// - `"NOASSERTION"` — researched, inconclusive (a closed harness resolves `.not_reciprocal`)
    ///   - `"enforced"` — trains, no opt-out exists
    ///   - `"opt-out"` — trains by default, the user can opt out
    ///   - `"opt-in"` — off by default, the user can enable
    ///   - `"never"` — verified never trains
    /// Never-guess: values are derived from public docs, not guessed.
    /// The reciprocity conjunct consumes only `closed_training` (open-model training never blocks reciprocity, exactly as the provider conjunct treats `provider_closed_training`);
    /// an instance read (a settings file the harness writes) resolves the per-user state at detection time and wins over the posture.
    open_training: ?[]const u8 = null,
    closed_training: ?[]const u8 = null,
    /// Array of URLs that informed the training postures, mirroring `license_sources` (one array covers both fields, the ProviderRule `sources` precedent).
    /// The rule table itself is the audit surface — these are not emitted into the raw block.
    training_sources: []const []const u8 = &.{},
    /// Whether a court, a regulator, an official report, or a wire-capture finding implicated the entity in a reciprocity scandal (the fair-use purpose test decides — see research/scandals.md).
    /// `false` (the default) emits nothing (null-as-absent); `true` emits `reciprocity_scandal: true` and the sources below under raw `scandal-urls`.
    reciprocity_scandal: bool = false,
    /// the scandal citations — every flag carries its sources (research/scandals.md is the compilation; the rule cites the primary documents).
    reciprocity_scandal_sources: []const []const u8 = &.{},
    env_markers: []const []const u8,
    binary_names: []const []const u8, // executable names for ancestry matching, the daemon's in-agent guard, and invocation argv[0] validation in the tests (bare stems first, then platform extensions)
    /// extra alias display-strings not covered by `name`/`label`/ `short_title`; joins the normalized alias set — see the field doc on `ModelRule.variations`.
    variations: []const []const u8 = &.{},
    /// how a real capture is launched — see `CaptureMode`.
    capture: CaptureMode = .programmatic,
    /// one imperative line naming where the harness's data-sharing/training setting lives — feeds the fix_setting remediation; null → generic fallback text. Never emitted into fixtures.
    closed_setting_hint: ?[]const u8 = null,
};

const cline_env = [_][]const u8{ "CLINE_WRAPPER_PATH", "CLINE_BUILD_ENV", "CLINE_NO_INTERACTIVE", "CLINE_RUN_AS_HUB_DAEMON", "CLINE_CONNECTOR_CLI_LAUNCH" };
const goose_env = [_][]const u8{ "GOOSE_WORKING_DIR", "GOOSE_PROVIDER", "GOOSE_MODEL", "GOOSE_TERMINAL", "GOOSE_MODE" };
const kimi_env = [_][]const u8{ "KIMI_CODE_HOME", "KIMI_API_KEY", "KIMI_BASE_URL" };
const mmx_env = [_][]const u8{ "MMX_CONFIG_DIR", "MINIMAX_API_KEY" };
const pi_env = [_][]const u8{ "PI_CODING_AGENT", "PI_PROVIDER", "PI_MODEL" };
const zcode_env = [_][]const u8{ "ZCODE_APP_VERSION", "ZCODE_BASE_URL", "ZCODE_ENV", "ZCODE_PROCESS_LABEL", "ZCODE_RUNTIME_ENV", "ZAI_BUSINESS_BASE_URL", "ZAI_OAUTH_ORIGIN" };

// per-harness env-marker arrays, referenced by each `rulesForHarnesses` row's `env_markers` field — a matched name fires the harness dim, and only names on `env_value_allowlist` get their value recorded.
// Each project's `license`/`license_sources` in rulesForHarnesses is filled in from its upstream repo once verified — a maintainer records the SPDX id + source URLs there, not in the fixtures (fixtures are generated artifacts).
const qwen_env = [_][]const u8{"QWEN_API_KEY"};
const kilo_env = [_][]const u8{ "KILO_API_KEY", "KILO", "KILO_MODEL" };
const omp_env = [_][]const u8{"OMP_API_KEY"};
const reasonix_env = [_][]const u8{"REASONIX_API_KEY"};
const crush_env = [_][]const u8{"CRUSH_API_KEY"};
// opencode: OPENCODE_API_KEY / OPENCODE_MODEL are the launcher's own markers (the latter is also allowlisted as the model answer).
// The desktop app runs the same CLI service and exports no launcher markers to its tool shells; what both surfaces always carry are the
// env vars opencode core itself sets for every shell command (AGENT=1, OPENCODE=1, AI_AGENT=opencode, OPENCODE_SESSION_ID=<id>) and
// every PTY (OPENCODE_TERMINAL=1). Those fold the desktop surface onto this one harness rule (DESIGN #18: detection does not differ,
// so no second `<product>-desktop` rule); AI_AGENT stays excluded because pi and other agents set it too.
// New markers are appended so existing captures keep their first-match evidence claim.
const opencode_env = [_][]const u8{ "OPENCODE_API_KEY", "OPENCODE_MODEL", "OPENCODE", "OPENCODE_SESSION_ID", "OPENCODE_TERMINAL" };
// dsh: DSH_HOME/DSH_PROFILE are the profile-aware home selectors; DSH_API_KEY is a marker only (never allowlisted, so its value stays redacted).
const dsh_env = [_][]const u8{ "DSH_HOME", "DSH_PROFILE", "DSH_API_KEY" };
// codewhale: the documented runtime overrides (docs/CONFIGURATION.md "Environment variables").
const codewhale_env = [_][]const u8{ "CODEWHALE_HOME", "CODEWHALE_CONFIG_PATH", "CODEWHALE_PROVIDER", "CODEWHALE_MODEL", "CODEWHALE_TELEMETRY" };
// minimax-code: DO_NOT_TRACK is deliberately NOT a marker — it is the cross-tool convention and cannot identify this harness.
const minimax_code_env = [_][]const u8{ "MINIMAX_DATA_DIR", "MAVIS_DATA_DIR", "MCODE_DISABLE_TELEMETRY" };
const vibe_env = [_][]const u8{ "VIBE_API_KEY", "VIBE_ACTIVE_MODEL", "VIBE_ACTIVE_PROVIDER" };
const cursor_env = [_][]const u8{ "CURSOR_API_KEY", "CURSOR_API_ENDPOINT", "CURSOR_MODEL" };
// copilot: the CLI sets COPILOT_CLI in every shell command it runs (observed 2026-12-27 on 1.0.129).
// core.zig checks the ancestry before it accepts COPILOT_CLI, because a child agent inherits it too.
// It is last, so existing captures keep their first-match evidence claim.
const copilot_env = [_][]const u8{ "COPILOT_ALLOW_ALL", "COPILOT_MODEL", "COPILOT_CLI" };
const copilot_app_env = [_][]const u8{"COPILOT_AGENT_SESSION_ID"};
// Hermes Agent — exported by every hermes CLI/desktop session (`_advertise_agent_env`, hermes_cli/main.py).
// HERMES_PROFILE names the active profile (present only when a non-default profile runs); its value is the profile name, not a secret.
// AI_AGENT is intentionally NOT a marker (pi and other agents set it — it can't identify this harness).
const hermes_env = [_][]const u8{ "HERMES_AGENT", "HERMES_PROFILE" };
// AutoClaw desktop app — the AUTOCLAW_* product markers are exported by the app's gateway into every child session (env observed 2026-09-06).
// The embedded gateway's OPENCLAW_* variables are deliberately NOT here: a standalone OpenClaw install sets them too (see the openclaw pending-harness bullet in CONTRIBUTING.md).
const autoclaw_env = [_][]const u8{ "AUTOCLAW_MODEL_BROKER_OPENAI_BASE_URL", "AUTOCLAW_MODEL_TRACE_ENDPOINT", "AUTOCLAW_SAFETY_DEFAULT_DECISION", "AUTOCLAW_LEGAL_RUNTIME_MANIFEST_DISABLED", "AUTOCLAW_THINKING_STREAM", "AUTOCLAW_AUTO_LEGAL_FLOATING_REMINDER", "AUTOCLAW_DISABLE_LEGACY_EXEC_APPROVALS", "AUTOCLAW_ZCODE_PLUGIN_EVENTS" };
// Zed desktop editor — its integrated terminal exports ZED_TERM (the terminal marker) and ZED_ENVIRONMENT (the shell's environment kind, e.g. `worktree-shell`; observed 2026-11-11).
// TERM_PROGRAM=zed is deliberately NOT a marker: every terminal emulator sets TERM_PROGRAM, so presence alone cannot identify this harness (the same reasoning as AI_AGENT for hermes).
const zed_env = [_][]const u8{ "ZED_TERM", "ZED_ENVIRONMENT" };
// Claude Code exports both to every child process (observed in a desktop session: CLAUDECODE=1, CLAUDE_CODE_ENTRYPOINT=claude-desktop).
const claude_code_env = [_][]const u8{ "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT" };
// Freehand — the runtime writes FREEHAND_SESSION=<session dir> into every bash tool's env (runtime/agent.py tool_bash) and both
// variables are in shellenv CORE_ENV, so they reach every child process of a session even under a "core" shell-environment policy.
// Values are local paths (not secrets) but stay unallowlisted: the raw block records presence, not the path.
const freehand_env = [_][]const u8{ "FREEHAND_SESSION", "FREEHAND_HOME" };

pub const rulesForHarnesses = [_]HarnessRule{
    // cline: Apache-2.0 — https://github.com/cline/cline ships an Apache-2.0 LICENSE (Cline Bot Inc.'s open-source VS Code / JetBrains agent).
    // training (the D4 sweep, 2026-09-12): never/never — the telemetry docs list "Your code or file contents / ... / Conversation content" under what is NOT collected, and the maker ships no models; the api.cline.bot gateway is the cline/cline-pass provider dim.
    .{ .name = "cline", .label = "Cline", .license = "Apache-2.0", .license_sources = &.{ "https://github.com/cline/cline", "https://github.com/cline/cline/blob/main/LICENSE" }, .open_training = "never", .closed_training = "never", .training_sources = &.{ "https://cline.bot/privacy", "https://github.com/cline/cline/blob/main/docs/enterprise-solutions/monitoring/telemetry.mdx" }, .env_markers = &cline_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "cline", "cline.exe", "cline.cmd", "cline.ps1" }
    else
        &[_][]const u8{"cline"} },
    // goose: Apache-2.0 — upstream is https://github.com/block/goose (aaif-goose/goose was a mirror); Apache-2.0 per the repo LICENSE (Copyright Block, Inc.).
    // training (the D4 sweep, 2026-09-12): never/never — "Collected usage data doesn't include your conversations, code, tool arguments, error messages, or any personal data" (usage-data.md; the telemetry itself is opt-in).
    .{ .name = "goose", .label = "Goose", .license = "Apache-2.0", .license_sources = &.{ "https://github.com/block/goose", "https://github.com/block/goose/blob/main/LICENSE" }, .open_training = "never", .closed_training = "never", .training_sources = &.{"https://github.com/aaif-goose/goose/blob/main/documentation/docs/guides/usage-data.md"}, .env_markers = &goose_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "goose", "goose.exe", "goosed", "goosed.exe" }
    else
        &[_][]const u8{ "goose", "goosed" } },
    // kimi-code: MIT — https://github.com/MoonshotAI/kimi-code ships a MIT LICENSE (Copyright Moonshot AI; the Kimi Code CLI).
    // training (the D4 sweep, 2026-09-12): never/never — the CLI telemetry is anonymous, redacted metadata only (no conversation or code payloads); the maker's API training is the moonshotai/kimi-coding provider dim.
    .{ .name = "kimi-code", .label = "Kimi Code", .license = "MIT", .license_sources = &.{ "https://github.com/MoonshotAI/kimi-code", "https://github.com/MoonshotAI/kimi-code/blob/main/LICENSE" }, .open_training = "never", .closed_training = "never", .training_sources = &.{"https://github.com/MoonshotAI/kimi-code/blob/main/docs/en/configuration/env-vars.md"}, .env_markers = &kimi_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "kimi", "kimi-code", "kimi.exe", "kimi-code.exe" }
    else
        &[_][]const u8{ "kimi", "kimi-code" } },
    // mmx: MIT — https://github.com/MiniMax-AI/cli (npm `mmx-cli`) declares MIT via its README badge + npm page;
    // the repo has no LICENSE file committed yet, so the npm page is the second cross-reference rather than a LICENSE blob.
    // training (the D4 sweep, 2026-09-12): never/never — no telemetry code exists in the CLI at all; the MiniMax API training is the minimax/minimax-code provider dim.
    .{ .name = "mmx", .label = "MiniMax CLI", .license = "MIT", .license_sources = &.{ "https://github.com/MiniMax-AI/cli", "https://www.npmjs.com/package/mmx-cli" }, .open_training = "never", .closed_training = "never", .training_sources = &.{"https://github.com/MiniMax-AI/cli"}, .env_markers = &mmx_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "mmx", "mmx.exe", "mmx.cmd", "mmx.ps1" }
    else
        &[_][]const u8{"mmx"} },
    // pi: MIT — https://github.com/earendil-works/pi ships a MIT LICENSE (Copyright Mario Zechner; the Rust terminal coding agent).
    // training (the D4 sweep, 2026-09-12): never/never — the maker collects no conversation content (the install ping and the opt-in analytics are content-free; the HF session sharing is user-initiated publication).
    .{ .name = "pi", .label = "Pi", .license = "MIT", .license_sources = &.{ "https://github.com/earendil-works/pi", "https://github.com/earendil-works/pi/blob/main/LICENSE" }, .open_training = "never", .closed_training = "never", .training_sources = &.{ "https://github.com/earendil-works/pi/blob/main/packages/coding-agent/README.md", "https://github.com/earendil-works/pi/blob/main/docs/settings.md" }, .env_markers = &pi_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "pi", "pi.exe" }
    else
        &[_][]const u8{"pi"} },
    // qwen: Apache-2.0 — https://github.com/QwenLM/qwen-code (the Qwen Code CLI, formerly Apollo) ships an Apache-2.0 LICENSE.
    // training (the D4 sweep, 2026-09-12): never/never — "Qwen Code itself does not use your prompts, code, or responses for model training" (tos-privacy.md); the usage statistics are metadata only; the provider training is the qwen/alibaba provider dims.
    .{ .name = "qwen", .label = "Qwen Code", .license = "Apache-2.0", .license_sources = &.{ "https://github.com/QwenLM/qwen-code", "https://github.com/QwenLM/qwen-code/blob/main/LICENSE" }, .open_training = "never", .closed_training = "never", .training_sources = &.{"https://github.com/QwenLM/qwen-code/blob/main/docs/users/support/tos-privacy.md"}, .env_markers = &qwen_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "qwen", "qwen.exe", "qwen.cmd", "qwen.ps1" }
    else
        &[_][]const u8{"qwen"} },
    // kilo: MIT — https://github.com/Kilo-Org/kilocode ships a MIT LICENSE (Kilo Code CLI).
    // training (the D4 sweep, 2026-09-12): NOASSERTION/NOASSERTION — no training statement exists anywhere (the CLI PRIVACY.md and kilo.ai/privacy never mention model training; the gateway's training risk is an upstream-provider property, disclosed with hide/opt-out controls) — the deduction guidance: never guess.
    .{ .name = "kilo", .label = "Kilo Code", .short_title = "Kilo", .license = "MIT", .license_sources = &.{ "https://github.com/Kilo-Org/kilocode", "https://github.com/Kilo-Org/kilocode/blob/main/LICENSE" }, .open_training = "NOASSERTION", .closed_training = "NOASSERTION", .training_sources = &.{ "https://kilo.ai/privacy", "https://github.com/Kilo-Org/kilocode/blob/main/PRIVACY.md" }, .env_markers = &kilo_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "kilo", "kilo.exe", "kilo.cmd", "kilo.ps1" }
    else
        &[_][]const u8{"kilo"}, .variations = &.{"Kilo Code CLI"} },
    // omp: MIT — https://github.com/can1357/oh-my-pi (omp is the CLI distribution name of oh-my-pi) ships a MIT LICENSE; verified from the repo's license badge and the LICENSE file linked from it.
    // training (the D4 sweep, 2026-09-12): NOASSERTION/NOASSERTION — no privacy policy exists; the code shows no automatic collection (OTLP export is opt-in only, the share command is user-initiated), but silence is not a never.
    .{ .name = "omp", .label = "omp", .license = "MIT", .license_sources = &.{ "https://github.com/can1357/oh-my-pi", "https://github.com/can1357/oh-my-pi/blob/main/LICENSE" }, .open_training = "NOASSERTION", .closed_training = "NOASSERTION", .training_sources = &.{"https://github.com/can1357/oh-my-pi"}, .env_markers = &omp_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "omp", "omp.exe" }
    else
        &[_][]const u8{"omp"} },
    // reasonix: MIT — https://github.com/esengine/DeepSeek-Reasonix ships a MIT LICENSE (default branch `main-v2`); verified from the repo's license badge and the LICENSE file linked from it.
    // training (the D4 sweep, 2026-09-12): NOASSERTION/NOASSERTION — the CLI metrics are content-free (a whitelisted signal map, no prompts/answers/code), but no policy states what the maker does, and the crash reports carry formatted error strings — silence is not a never.
    .{ .name = "reasonix", .label = "Reasonix", .license = "MIT", .license_sources = &.{ "https://github.com/esengine/DeepSeek-Reasonix", "https://github.com/esengine/DeepSeek-Reasonix/blob/main-v2/LICENSE" }, .open_training = "NOASSERTION", .closed_training = "NOASSERTION", .training_sources = &.{"https://github.com/esengine/DeepSeek-Reasonix"}, .env_markers = &reasonix_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "reasonix", "reasonix.exe" }
    else
        &[_][]const u8{"reasonix"} },
    // crush: FSL-1.1-MIT (Functional Source License) — https://github.com/charmbracelet/crush links its LICENSE.md from the README's License section; that is the upstream SPDX id.
    // Not OSI-approved open source, but the license id is non-null, so `reciprocal` is governed by the model/provider conjuncts rather than being force-closed by the harness side.
    // training (the D4 sweep, 2026-09-12): NOASSERTION/NOASSERTION — the README states prompts and responses are never collected, but the error events carry formatted error strings that may embed content fragments, and no policy addresses model training — the gap keeps it off `never`.
    .{ .name = "crush", .label = "Crush", .license = "FSL-1.1-MIT", .license_sources = &.{ "https://github.com/charmbracelet/crush", "https://github.com/charmbracelet/crush/blob/main/LICENSE.md" }, .open_training = "NOASSERTION", .closed_training = "NOASSERTION", .training_sources = &.{"https://github.com/charmbracelet/crush"}, .env_markers = &crush_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "crush", "crush.exe" }
    else
        &[_][]const u8{"crush"} },
    // opencode: MIT — https://github.com/anomalyco/opencode (formerly sst/opencode) ships a MIT LICENSE; default branch is `dev`, so the LICENSE blob URL is branch-qualified.
    // training (the D4 sweep, 2026-09-12): never/never — the CLI stores no code or context data ("OpenCode does not store any of your code or context data"; sharing is manual-only); the zen provider training is the opencode/opencode-go provider dims.
    // binary_names: the npm-distilled CLI is named `opencode.exe` even on linux/macos (seen in the CLI fixtures' lineage), so the POSIX
    // branch needs it too; `opencode-pty` is its shell daemon. The desktop names are the observed linux app/wrapper process basenames —
    // they let a shell launched from the desktop app match by lineage even when opencode's tool-shell env wasn't inherited.
    .{ .name = "opencode", .label = "OpenCode", .license = "MIT", .license_sources = &.{ "https://github.com/anomalyco/opencode", "https://github.com/anomalyco/opencode/blob/dev/LICENSE" }, .open_training = "never", .closed_training = "never", .training_sources = &.{"https://opencode.ai/legal/privacy-policy"}, .env_markers = &opencode_env, .variations = &.{"opencode-desktop"}, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "opencode", "opencode.exe" }
    else
        &[_][]const u8{ "opencode", "opencode.exe", "opencode-pty", "opencode-desktop-linux", "opencode-desktop", "ai.opencode" } },
    // dsh: MIT — https://github.com/deepseek-ai/deepseek-harness (default branch `master`) ships a MIT LICENSE (Copyright 2026 DeepSeek).
    // training: NOASSERTION/NOASSERTION — the repo ships SAFETY.md but no statement about training on user conversations; never guess. DeepSeek's API policy is the provider dim.
    .{ .name = "dsh", .label = "DeepSeek Harness", .license = "MIT", .license_sources = &.{ "https://github.com/deepseek-ai/deepseek-harness", "https://github.com/deepseek-ai/deepseek-harness/blob/master/LICENSE" }, .open_training = "NOASSERTION", .closed_training = "NOASSERTION", .training_sources = &.{ "https://github.com/deepseek-ai/deepseek-harness", "https://github.com/deepseek-ai/deepseek-harness/blob/master/SAFETY.md" }, .env_markers = &dsh_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "dsh", "dsh.exe", "dsh.cmd", "dsh.ps1" }
    else
        &[_][]const u8{"dsh"}, .variations = &.{"DeepSeek Harness CLI"} },
    // codewhale: MIT — https://github.com/codewhale-hq/CodeWhale ships a MIT LICENSE (Copyright 2024-2025 DeepSeek-TUI Contributors).
    // training: never/never — the telemetry schema is aggregate and explicitly excludes conversations, code, prompts, files, and credentials (docs/TELEMETRY.md); the harness ships no model of its own.
    .{ .name = "codewhale", .label = "CodeWhale", .license = "MIT", .license_sources = &.{ "https://github.com/codewhale-hq/CodeWhale", "https://github.com/codewhale-hq/CodeWhale/blob/main/LICENSE" }, .open_training = "never", .closed_training = "never", .training_sources = &.{ "https://github.com/codewhale-hq/CodeWhale/blob/main/docs/TELEMETRY.md", "https://github.com/codewhale-hq/CodeWhale/blob/main/README.md" }, .env_markers = &codewhale_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "codewhale", "codew", "codewhale.exe", "codew.exe", "codewhale.cmd", "codew.cmd", "codewhale.ps1", "codew.ps1" }
    else
        &[_][]const u8{ "codewhale", "codew" }, .variations = &.{ "codew", "CodeWhale CLI" } },
    // minimax-code: MIT — https://github.com/MiniMax-AI/minimax-code ships a MIT LICENSE (Copyright 2026 MiniMax Code).
    // training: NOASSERTION/NOASSERTION — telemetry is opt-in and content-free (docs/telemetry.md), but the default config exposes `dataContribution.enabled` and no public doc states what it feeds; never guess.
    .{ .name = "minimax-code", .label = "MiniMax Code", .license = "MIT", .license_sources = &.{ "https://github.com/MiniMax-AI/minimax-code", "https://github.com/MiniMax-AI/minimax-code/blob/main/LICENSE" }, .open_training = "NOASSERTION", .closed_training = "NOASSERTION", .training_sources = &.{ "https://github.com/MiniMax-AI/minimax-code/blob/main/docs/telemetry.md", "https://github.com/MiniMax-AI/minimax-code" }, .env_markers = &minimax_code_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "mcode", "mcode.exe", "mcode.cmd", "mcode.ps1" }
    else
        &[_][]const u8{"mcode"}, .variations = &.{"mcode"} },
    // vibe: Apache-2.0 — https://github.com/mistralai/mistral-vibe ships an Apache-2.0 LICENSE (the Vibe CLI for Mistral models).
    // training: the CLI's telemetry is content-free by construction (the code comments forbid prompts, paths, and error messages in events), but the harness rule also covers the Desktop app,
    // whose interactions train Mistral's models unless the user opts out — Mistral's Help Center: "Vibe: users are not opted out by default and can opt out at any time in their settings"
    // (the desktop toggle "Allow the use of your interactions with Vibe to train Mistral's AI models" defaults on). opt-out/opt-out mirrors the mistral provider row (same policy).
    .{ .name = "vibe", .label = "Vibe", .license = "Apache-2.0", .license_sources = &.{ "https://github.com/mistralai/mistral-vibe", "https://github.com/mistralai/mistral-vibe/blob/main/LICENSE" }, .open_training = "opt-out", .closed_training = "opt-out", .training_sources = &.{ "https://help.mistral.ai/en/articles/455207-can-i-opt-out-of-my-input-or-output-data-being-used-for-training", "https://help.mistral.ai/en/articles/347617-do-you-use-my-user-data-to-train-your-artificial-intelligence-models" }, .env_markers = &vibe_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "vibe", "vibe.exe" }
    else
        &[_][]const u8{"vibe"} },
    // cursor: NONE — the Cursor Agent CLI (cursor-agent, brew `cursor-cli`) is closed-source;
    // verified from the project page and its Terms of Service (no open license), so `license` is `"NONE"` (concluded no-license), not null.
    // Training postures: opt-in/opt-in — the privacy policy states "We do not use Inputs or Suggestions to train our models, or permit third parties to use them for training, unless … you've explicitly agreed to their use for such training purposes";
    // Privacy Mode (on by default only for Teams/Enterprise, a toggle for individuals) extends the no-training guarantee to model providers.
    // The CLI's `~/.cursor/cli-config.json` carries a `privacyCache.privacyMode` value — a candidate instance signal left unwired until the enum mapping is publicly documented (never-guess).
    .{ .name = "cursor", .label = "Cursor", .license = "NONE", .license_sources = &.{ "https://cursor.com/", "https://www.cursor.com/en-US/terms-of-service" }, .open_training = "opt-in", .closed_training = "opt-in", .training_sources = &.{ "https://cursor.com/privacy", "https://cursor.com/help/security-and-privacy/privacy" }, .env_markers = &cursor_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "cursor-agent", "cursor-agent.exe", "cursor-agent.cmd", "cursor-agent.ps1" }
    else
        &[_][]const u8{"cursor-agent"} },
    // copilot: NONE — the GitHub Copilot CLI (brew `copilot-cli`) is closed-source; verified from the feature page and the GitHub Terms of Service (no open license), so `license` is `"NONE"`.
    // Training posture: closed opt-out — ToS Section J.3 (individual licenses) grants GitHub "a license to collect and use your Inputs and Outputs to develop, train and improve artificial intelligence and machine learning models … unless (a) you opt out through your account settings";
    // Customer-Agreement users are governed by the Copilot Product Specific Terms instead.
    // The opt-out is an account setting on github.com — no local artifact exists, so the instance state stays null.
    // Open-model training is unverified (GitHub's trained models are closed), so `open_training` stays null.
    // reciprocity_scandal (D10 — the harness carries the provider's record): (a) Doe v. GitHub — the Copilot model trained on public repos with copyleft licences and attribution stripped; (b) from Apr 24 2026 the individual-tier interaction data trains by default. The compilation: research/scandals.md.
    .{ .name = "copilot", .label = "GitHub Copilot CLI", .license = "NONE", .license_sources = &.{ "https://github.com/features/copilot", "https://docs.github.com/en/site-policy/github-terms/github-terms-of-service" }, .closed_training = "opt-out", .training_sources = &.{ "https://docs.github.com/en/site-policy/github-terms/github-terms-of-service", "https://docs.github.com/en/site-policy/github-terms/github-terms-for-additional-products-and-features" }, .reciprocity_scandal = true, .reciprocity_scandal_sources = &.{ "https://news.ycombinator.com/item?id=33468849", "https://docs.github.com/copilot/how-tos/manage-your-account/managing-copilot-policies-as-an-individual-subscriber" }, .env_markers = &copilot_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "copilot", "copilot.exe" }
    else
        &[_][]const u8{"copilot"}, .variations = &.{"copilot-cli"} },
    // zcode: Apache-2.0 — https://github.com/zai-org/ZCode (open-sourced: client, backend server, shared UI, and the Agent CLI/runtime source; "Copyright 2026 Z.AI Co., Ltd") ships the Apache License 2.0 text at its root LICENSE, with third-party attribution in NOTICE.md / THIRD-PARTY-NOTICES.md.
    // Supersedes the 2026-09-07 NONE finding — the app shipped compiled installers only back then; the open-sourcing changes the licence but not the training posture (the cloud data terms are a separate surface).
    // Training postures opt-in/opt-in (sourced 2026-09-07 via a reader render of zcode.z.ai/privacy — the pages carry no text for plain crawlers): the "Improve experience" program is the Optimization Program, and "our Optimization Program is not enabled by default, and we will only use such User Content for this purpose after you have actively opted in" —
    // off by default with an active opt-in, and the statement covers "product or model training and optimization" without distinguishing model types, so the value mirrors across both axes (the axis-ambiguity convention).
    // Catalog research (2026-09-05): every Z.ai model the docs.z.ai API serves is open-weight on HF (zai-org) — GLM-5.3, GLM-5.3-Flash, GLM-5.2, GLM-OCR, GLM-Image, CogVideoX —
    // EXCEPT GLM-ASR-2512, which is API-only (no public weights; only the Nano variant is released), so the blanket closed_training="never" is structurally unsafe and the toggle-ON instance read still carries the fail-safe instead (see `detectZcode` — the instance read wins over this static posture whenever the settings file is present).
    // Declared last so its env markers (which leak into every child session of the app, like any desktop harness's shell env) are checked only after every other harness's markers —
    // a cline or goose session spawned from inside ZCode still matches its own rule first.
    .{ .name = "zcode", .label = "ZCode", .closed_setting_hint = "disable the \"Improve experience\" toggle (Settings → \"Allow us to use your conversations to improve the Agent experience\", persisted as optimizeAgentExperienceEnabled in ~/.zcode/v2/setting.json)", .license = "Apache-2.0", .license_sources = &.{ "https://github.com/zai-org/ZCode", "https://github.com/zai-org/ZCode/blob/main/LICENSE" }, .open_training = "opt-in", .closed_training = "opt-in", .training_sources = &.{ "https://zcode.z.ai/privacy", "https://zcode.z.ai/terms" }, .env_markers = &zcode_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "zcode", "zcode-cli", "zcode-host-local-1", "zcode.exe", "zcode-cli.exe", "zcode-host-local-1.exe" }
    else
        &[_][]const u8{ "zcode", "zcode-cli", "zcode-host-local-1" } },
    // hermes: MIT — https://github.com/NousResearch/hermes-agent ships a MIT LICENSE (Copyright Nous Research).
    // The `hermes` CLI shim exports HERMES_AGENT=true into every child process (`_advertise_agent_env` in hermes_cli/main.py — AI_AGENT is deliberately NOT a marker here: pi and other agents set it too, so it can't identify this harness).
    // Declared last for the same reason as zcode: the markers leak into every child session of the app, so a cline or goose session spawned from inside Hermes still matches its own rule first.
    // training (the D4 sweep, 2026-09-12): never/never — the CLI's only outbound path is the double-opt-in content-free shared metrics (off by default; the maintainer rule forbids telemetry without an opt-in gate); the Nous Portal training is the nous provider dim.
    .{ .name = "hermes", .label = "Hermes Agent", .short_title = "Hermes", .license = "MIT", .license_sources = &.{ "https://github.com/NousResearch/hermes-agent", "https://github.com/NousResearch/hermes-agent/blob/main/LICENSE" }, .open_training = "never", .closed_training = "never", .training_sources = &.{ "https://github.com/NousResearch/hermes-agent", "https://github.com/NousResearch/hermes-agent/blob/main/docs/observability/relay-shared-metrics.md" }, .env_markers = &hermes_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "hermes", "hermes.exe" }
    else
        &[_][]const u8{"hermes"} },
    // autoclaw: NONE — Zhipu AI's AutoClaw desktop app (bundle com.zhipuai.autoclaw; the one-click packaged distribution of the open-source OpenClaw gateway) ships compiled installers only (no source repo, no license offer);
    // verified from the product page and the AutoClaw Terms of Service, so `license` is `"NONE"`.
    // Training postures opt-out/opt-out (researched 2026-09-07, replacing the null/null "no public doc describes a training program" state): the AutoClaw Privacy Policy processes conversation content ("uploads and inputs you provide … and code submitted to us through conversation") and claims training under legitimate interests ("… such as when we train and improve our models"), with an objection right ("the right to object to processing of your personal data, including profiling conducted on grounds of public or legitimate interest") and per-conversation deletion —
    // training by default with a legal opt-out;
    // the policy does not distinguish model types, so the value mirrors across both axes.
    // Declared last for the same reason as zcode/hermes: the AUTOCLAW_* markers leak into every child session of the app, so a cline or goose session spawned from inside AutoClaw still matches its own rule first.
    // The embedded gateway's OPENCLAW_* variables are deliberately NOT markers — a standalone OpenClaw install sets them too;
    // AutoClaw individuates via its product markers (CONTRIBUTING.md "pending harnesses", openclaw bullet).
    // binary_names stay lowercase per the fixtures test contract;
    // the macOS app binary is capitalized ("AutoClaw"), so the AUTOCLAW_* env markers are the primary live signal and the daemon guard catches gateway sessions via the "openclaw" pending name.
    .{ .name = "autoclaw", .label = "AutoClaw", .license = "NONE", .license_sources = &.{ "https://autoclaw.z.ai/", "https://autoclaw.z.ai/privacy/md2html/?md=autoclaw_agreement&favicon=autoglm" }, .open_training = "opt-out", .closed_training = "opt-out", .training_sources = &.{ "https://autoclaw.z.ai/privacy/md2html/?md=autoclaw_agreement&favicon=autoglm", "https://autoclaw.z.ai/privacy/md2html/?md=autoclaw_privacy&favicon=autoglm" }, .env_markers = &autoclaw_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "autoclaw", "autoclaw.exe" }
    else
        &[_][]const u8{"autoclaw"} },
    // claude-code: NONE. The repo's LICENSE.md is "All rights reserved", with use under Anthropic's Commercial Terms.
    // Training: closed opt-out. Consumer accounts (Free, Pro, Max, Ultra) train their Claude Code sessions while the privacy setting is on; commercial accounts never train. Anthropic serves no open models, so the open axis stays null.
    // Not scandal-flagged: research/scandals.md attaches Anthropic's findings to the model maker, and the anthropic provider rule carries them.
    // Declared after the CLI harnesses, because CLAUDECODE reaches every agent started from Claude Code, and before zed and github-copilot, because their markers reach a claude started in their terminals.
    .{ .name = "claude-code", .label = "Claude Code", .license = "NONE", .license_sources = &.{ "https://github.com/anthropics/claude-code", "https://github.com/anthropics/claude-code/blob/main/LICENSE.md" }, .closed_training = "opt-out", .training_sources = &.{ "https://code.claude.com/docs/en/data-usage", "https://www.anthropic.com/news/updates-to-our-consumer-terms" }, .closed_setting_hint = "turn off model training at claude.ai/settings/data-privacy-controls (consumer plans; commercial plans never train)", .env_markers = &claude_code_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "claude", "claude.exe" }
    else
        &[_][]const u8{"claude"} },
    // zed: GPL-3.0-or-later — https://github.com/zed-industries/zed ships the editor primarily under GPL-3.0-or-later ("Zed source code is licensed primarily under GPL-3.0-or-later, with Apache-2.0 components where marked": LICENSE-GPL + LICENSE-APACHE at the repo root).
    // training: opt-in/opt-in — Zed's AI Privacy page: "Zed does not retain your prompts or code context by default … Zed only retains AI data when you explicitly share feedback or opt in to training data collection"
    // (feedback sends a conversation thread for review; edit-prediction training data is collected only when the user opts in); requests made with a provider API key are handled under that provider's terms (the provider dim).
    // The policy does not distinguish model types, so the value mirrors across both axes (the axis-ambiguity convention).
    // The instance read is `edit_predictions.allow_data_collection` in settings.json (see detectZed);
    // `telemetry.anthropic_retention` is a provider-retention control for Anthropic-covered models, not a training signal, so it stays unwired (no retention axis exists).
    // Declared last (after autoclaw) for the same leak reason as the other desktop apps: ZED_TERM/ZED_ENVIRONMENT reach every child process spawned from Zed's terminal,
    // so a cline or goose session started inside Zed still matches its own rule first.
    .{ .name = "zed", .label = "Zed", .capture = .manual, .closed_setting_hint = "set edit_predictions.allow_data_collection to false (Settings → Edit Predictions; persisted in ~/.config/zed/settings.json)", .license = "GPL-3.0-or-later", .license_sources = &.{ "https://github.com/zed-industries/zed", "https://github.com/zed-industries/zed/blob/main/LICENSE-GPL" }, .open_training = "opt-in", .closed_training = "opt-in", .training_sources = &.{ "https://zed.dev/docs/ai/privacy-and-security", "https://zed.dev/docs/ai/edit-prediction" }, .env_markers = &zed_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "zed", "zed.exe" }
    else
        &[_][]const u8{"zed"} },
    // freehand: MIT — https://github.com/microsoft/FreeHand ships an MIT LICENSE (Microsoft Corporation; the PyPI package is `freehand-ai`).
    // training: never/never — the security doc states "No telemetry. Freehand sends no analytics or usage reports." and the only external
    // request beyond the model service the user configured (the provider dim) is interface favicons; there is no data-sharing toggle to read.
    // Declared late (after zed) for the same leak reason as the other late rules: FREEHAND_SESSION rides every tool shell of a Freehand
    // session, so a cline or goose session started inside Freehand still matches its own rule first.
    // The CLI is a uv-tool Python entry point (`freehand` → python + script path), so on POSIX the ancestry name is `python` and the env
    // markers above are the live signal; binary_names still names the concrete executable for the daemon guard and invocation validation
    // (and matches the `.exe` shim ancestry on Windows).
    .{ .name = "freehand", .label = "Freehand", .license = "MIT", .license_sources = &.{ "https://github.com/microsoft/FreeHand", "https://github.com/microsoft/FreeHand/blob/main/LICENSE" }, .open_training = "never", .closed_training = "never", .training_sources = &.{ "https://github.com/microsoft/FreeHand/blob/main/docs/security.md", "https://github.com/microsoft/FreeHand" }, .env_markers = &freehand_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "freehand", "freehand.exe" }
    else
        &[_][]const u8{"freehand"} },
    // github-copilot: NONE — GitHub Copilot (the desktop app) is closed-source; the product page and Terms of Service establish the product and its terms.
    // Its runtime has no headless launcher, so captures are manual.
    // Declared last (after zed) for the same leak reason as the other desktop apps: COPILOT_AGENT_SESSION_ID is exported into every child session of the app,
    // so a cline, zcode, hermes, or copilot-CLI session started inside the app still matches its own rule first.
    .{ .name = "github-copilot", .label = "GitHub Copilot", .license = "NONE", .license_sources = &.{ "https://github.com/features/copilot", "https://docs.github.com/en/site-policy/github-terms/github-terms-of-service" }, .closed_training = "opt-out", .training_sources = &.{ "https://docs.github.com/en/site-policy/github-terms/github-terms-of-service", "https://docs.github.com/en/site-policy/github-terms/github-terms-for-additional-products-and-features" }, .reciprocity_scandal = true, .reciprocity_scandal_sources = &.{ "https://news.ycombinator.com/item?id=33468849", "https://docs.github.com/copilot/how-tos/manage-your-account/managing-copilot-policies-as-an-individual-subscriber" }, .env_markers = &copilot_app_env, .binary_names = if (builtin.os.tag == .windows)
        &[_][]const u8{ "copilot-runtime", "copilot-runtime.exe" }
    else
        &[_][]const u8{"copilot-runtime"}, .variations = &.{ "GitHub Copilot.app", "Copilot App", "copilot-desktop", "github-copilot-desktop" }, .capture = .manual },
};

/// env-var names whose values are safe to emit in raw.env_vars.
/// Names NOT on this list emit an empty string for the value slot — secrets like `KIMI_API_KEY` and `MINIMAX_API_KEY` are redacted by default.
/// Maintainers add names here when they have decided the value is safe to write to disk.
const env_value_allowlist = [_][]const u8{
    "CLINE_BUILD_ENV",                          "CLINE_NO_INTERACTIVE",         "CLINE_WRAPPER_PATH",
    "CLINE_RUN_AS_HUB_DAEMON",                  "CLINE_CONNECTOR_CLI_LAUNCH",   "KIMI_CODE_HOME",
    "MMX_CONFIG_DIR",                           "PI_CODING_AGENT",
    // launcher-provided model selectors — the values are model ids / provider ids, not secrets, so fixtures can carry the exact value the detector read (evidence-claim value matching needs it).
                 "KILO_MODEL",
    "OPENCODE_MODEL",                           "VIBE_ACTIVE_MODEL",            "VIBE_ACTIVE_PROVIDER",
    "PI_PROVIDER",                              "PI_MODEL",                     "CURSOR_MODEL",
    "COPILOT_MODEL",                            "GOOSE_WORKING_DIR",            "GOOSE_TERMINAL",
    "GOOSE_MODE",                               "USERPROFILE",                  "HOME",
    "APPDATA",
    // dsh / CodeWhale / MiniMax Code — home selectors, model selectors, and telemetry switches;
    // the API-key markers (DSH_API_KEY, CODEWHALE_API_KEY) stay off this list, so their values are redacted.
                                     "DSH_HOME",                     "DSH_PROFILE",
    "CODEWHALE_HOME",                           "CODEWHALE_CONFIG_PATH",        "CODEWHALE_PROVIDER",
    "CODEWHALE_MODEL",                          "CODEWHALE_TELEMETRY",          "MINIMAX_DATA_DIR",
    "MAVIS_DATA_DIR",                           "MCODE_DISABLE_TELEMETRY",
    // ZCode desktop-app markers — app version/env/label and service URLs only; the values are non-secret operational facts.
         "ZCODE_APP_VERSION",
    "ZCODE_BASE_URL",                           "ZCODE_ENV",                    "ZCODE_PROCESS_LABEL",
    "ZCODE_RUNTIME_ENV",                        "ZAI_BUSINESS_BASE_URL",        "ZAI_OAUTH_ORIGIN",
    // Hermes markers — the values are "true"/profile names, non-secret.
    "HERMES_AGENT",                             "HERMES_PROFILE",
    // AutoClaw markers — fixed non-secret operational facts (enum-ish decision knobs / feature flags); the URL/endpoint markers (AUTOCLAW_MODEL_BROKER_*_BASE_URL, AUTOCLAW_MODEL_TRACE_ENDPOINT) stay off this list.
                  "AUTOCLAW_SAFETY_DEFAULT_DECISION",
    "AUTOCLAW_LEGAL_RUNTIME_MANIFEST_DISABLED", "AUTOCLAW_THINKING_STREAM",     "AUTOCLAW_AUTO_LEGAL_FLOATING_REMINDER",
    "AUTOCLAW_DISABLE_LEGACY_EXEC_APPROVALS",   "AUTOCLAW_ZCODE_PLUGIN_EVENTS",
    // Zed markers — fixed non-secret terminal/environment facts.
    "ZED_TERM",
    "ZED_ENVIRONMENT",
    // Claude Code markers and provider switches: flags and the entrypoint name. ANTHROPIC_BASE_URL stays redacted.
    "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT",
    "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
};

pub fn envValueAllowed(name: []const u8) bool {
    for (env_value_allowlist) |allowed| {
        if (std.mem.eql(u8, allowed, name)) return true;
    }
    return false;
}

// SPDX license keywords with special reciprocity semantics (see the license table in CONTRIBUTING.md "add a new harness rule"):
// - `"NONE"` — concluded: no license present (verified proprietary/closed).
// The harness-closed-training conjunct decides the harness dim: `never`/`opt-in`/`opt-out` falls through to the model/provider conjuncts; `enforced`/`NOASSERTION` is `.not_reciprocal`; `null` is `.unknown`.
// - `"NOASSERTION"` — attempted, inconclusive. Treated like `null` (`.unknown`).

/// capitalize the first letter of each dash-separated token, join with spaces
pub fn titleCase(a: std.mem.Allocator, slug: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, slug, '-');
    var first = true;
    while (it.next()) |tok| {
        if (!first) try list.append(a, ' ');
        first = false;
        if (tok.len > 0) {
            try list.append(a, std.ascii.toUpper(tok[0]));
            try list.appendSlice(a, tok[1..]);
        }
    }
    return list.toOwnedSlice(a);
}

pub const ModelOut = struct {
    label: []const u8,
    short_title: ?[]const u8 = null,
    openness: ?[]const u8,
    license: ?[]const u8 = null,
    open_training: ?[]const u8 = null,
    closed_training: ?[]const u8 = null,
    sources: []const []const u8 = &.{},
};

pub fn modelForName(a: std.mem.Allocator, name: []const u8) !ModelOut {
    for (rulesForModels) |r| {
        if (std.mem.eql(u8, r.name, name))
            return .{ .label = r.label, .short_title = r.short_title, .openness = r.openness, .license = r.license, .open_training = r.open_training, .closed_training = r.closed_training, .sources = r.sources };
    }
    // family-prefix fallbacks for fixtures open-weight families
    const families = [_][]const u8{ "kimi", "glm", "minimax" };
    for (families) |fam| {
        if (std.mem.startsWith(u8, name, fam))
            return .{ .label = try titleCase(a, name), .openness = "open-weight" };
    }
    return .{ .label = try titleCase(a, name), .openness = null };
}

pub fn providerForName(name: []const u8) ?[]const u8 {
    return (providerMetaForName(name) orelse return null).label;
}

pub fn providerMetaForName(name: []const u8) ?ProviderRule {
    for (rulesForProviders) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

/// map an openai-compatible `base_url` host onto the canonical provider id it names, or null when the host is unknown.
/// Used by `detectQwen` to resolve the upstream service behind qwen's `modelProviders[].baseUrl`.
/// Never-guess: an unknown host resolves null and the caller leaves the provider dim unresolved (never an implied fallback provider).
pub fn providerForBaseUrl(base_url: []const u8) ?[]const u8 {
    const table = [_][2][]const u8{
        .{ "minimax.io", "minimax" },
        .{ "deepseek.com", "deepseek" },
        .{ "openrouter.ai", "openrouter" },
        .{ "groq.com", "groq" },
        .{ "cerebras.ai", "cerebras" },
        .{ "z.ai", "zai" },
        .{ "moonshot", "moonshotai" },
        // alibaba's two dashscope hosts are the Model Studio surfaces — `dashscope.aliyuncs.com/compatible-mode` (the paid API) and
        // `coding.dashscope.aliyuncs.com` (the Coding Plan) — both never/never per the alibaba / alibaba-coding-plan rules; the qwen.ai
        // consumer tier (enforced) rides `portal.qwen.ai`, caught by the `qwen.ai` entry below. Never the qwen rule on a dashscope host.
        .{ "coding.dashscope", "alibaba-coding-plan" },
        .{ "dashscope", "alibaba" },
        // QwenCloud's API and Token Plan hosts (`<region>.maas.qwencloudapi.com` / `token-plan.maas.qwencloudapi.com`, the docs' Anthropic and OpenAI-compatible endpoints) are the QwenCloud surface (opt-in/opt-in), distinct from qwen.ai and DashScope.
        .{ "qwencloudapi.com", "qwencloud" },
        .{ "qwen.ai", "qwen" },
        .{ "mistral.ai", "mistral" },
        .{ "anthropic.com", "anthropic" },
        .{ "hyper.charm.land", "hyper" },
        .{ "x.ai", "xai" },
        .{ "requesty.ai", "openai" },
        .{ "openai.com", "openai" },
    };
    for (table) |pair| {
        if (std.mem.indexOf(u8, base_url, pair[0]) != null) return pair[1];
    }
    return null;
}

/// look up a harness rule by its canonical `name` id.
/// Returns the whole rule (label, license, license_sources, env markers, etc.) or null when the id isn't in the harness registry.
/// Used by recipe-mode cooked/trailer resolution — the live ladder matches harnesses via env markers / process ancestry, but recipe mode has only the id.
pub fn harnessRuleForName(name: []const u8) ?HarnessRule {
    for (rulesForHarnesses) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

/// look up a model rule by its canonical `name` id, or null when the id isn't in the model registry. The recipe-resolution path uses this instead of re-scanning the table inline.
pub fn modelRuleForName(name: []const u8) ?ModelRule {
    for (rulesForModels) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

/// resolve the harness rule a recipe's `agent_id` maps to.
/// The first `-`-separated segment is the harness dim in strict-slug form (e.g. "kimicode"); `canonicalIdFor`'s name/label normalization resolves it against the harness registry (so `kimicode` hits the `kimi-code` rule).
/// Unknown segment -> null — callers treat it as unavailable and take the existing invalid/skip paths.
pub fn harnessRuleForFixtureId(a: std.mem.Allocator, agent_id: []const u8) ?HarnessRule {
    const dash = std.mem.indexOfScalar(u8, agent_id, '-') orelse return null;
    const segment = agent_id[0..dash];
    const name = canonicalIdFor(a, HarnessRule, &rulesForHarnesses, segment) orelse return null;
    return harnessRuleForName(name);
}

/// strictly lowercase-alphanumeric slug of a display string — e.g. "Kimi Code" -> "kimicode", "MiniMax M3" -> "minimaxm3".
/// Used to derive the per-harness / per-model / per-agent ids and surfaced as `{harness,model}_id` and `agent_id` in the canonical output so consumers can see exactly where the trailer's email local part came from.
/// The strictness (no separators at all) is what the `_id` suffix advertises.
pub fn slugId(a: std.mem.Allocator, display: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    for (display) |c| {
        if (std.ascii.isAlphanumeric(c)) try list.append(a, std.ascii.toLower(c));
    }
    return list.toOwnedSlice(a);
}

/// does the strict slug (lowercase + non-alphanumerics stripped, whole-string) of `display` equal `slug`?
/// `slug` is a value produced by `slugId`; this is the allocation-free comparison half of the same normalization, used to match rule aliases against a pre-normalized CLI input.
pub fn slugEquals(display: []const u8, slug: []const u8) bool {
    var i: usize = 0;
    for (display) |c| {
        if (!std.ascii.isAlphanumeric(c)) continue;
        if (i >= slug.len) return false;
        if (std.ascii.toLower(c) != slug[i]) return false;
        i += 1;
    }
    return i == slug.len;
}

/// the model identity of a catalog-served id: everything up to and including the LAST `/` is provider/org namespace, not model data.
/// `siliconflow/deepseek-ai/DeepSeek-V4-Flash-0731` and `deepseek-ai/DeepSeek-V4-Flash-0731` are the same model as `DeepSeek-V4-Flash-0731` —
/// only the final segment names the model, however many namespace segments a catalog stacks in front of it.
/// Stripping it here is what keeps a catalog prefix from needing its own variation alias on every rule (the pre-2026-09-04 code stripped only the first segment, which is why the tables carried paired `org/Model` + `Model` variations).
pub fn modelIdAfterNamespace(input: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, input, '/') orelse return input;
    return input[slash + 1 ..];
}

/// resolve a CLI-provided harness / provider / model id to its canonical rule `name`.
/// Model ids first shed their catalog namespace (`modelIdAfterNamespace`) so a prefixed spelling resolves on the same aliases as the bare one.
/// Exact canonical-name equality takes precedence (so `cline` resolves to `cline`, never aliasing into `cline-pass`);
/// otherwise `input` is normalized via `slugId` (lowercase + strip non-alphanumeric, whole-string) and the first rule in array order whose normalized alias set — canonical `name`, `label`, `short_title` (if present), and each explicit `variations` entry — contains it wins.
/// Deterministic first-rule-in-array-order; the alias-uniqueness test guards against a slug matching two rules.
/// Returns `null` when nothing matches (the caller decides: exit 7 in recipe mode, raw pass-through in the fixtures seed path).
/// Empty/whitespace-only input normalizes to the empty slug and never matches.
/// Non-ASCII characters strip out via `std.ascii` (lossy — an input whose remaining ASCII slug matches a rule still resolves).
pub fn canonicalIdFor(a: std.mem.Allocator, comptime Rules: type, rules: []const Rules, input: []const u8) ?[]const u8 {
    // the namespace strip is a model-id concern; harness and provider names carry no `/` and are matched whole.
    const lookup = if (Rules == ModelRule) modelIdAfterNamespace(input) else input;
    for (rules) |r| {
        if (std.mem.eql(u8, r.name, lookup)) return r.name;
    }
    const slug = slugId(a, lookup) catch return null;
    defer a.free(slug);
    if (slug.len == 0) return null;
    for (rules) |r| {
        if (slugEquals(r.name, slug)) return r.name;
        if (slugEquals(r.label, slug)) return r.name;
        if (r.short_title) |st| {
            if (slugEquals(st, slug)) return r.name;
        }
        for (r.variations) |v| {
            if (slugEquals(v, slug)) return r.name;
        }
    }
    return null;
}

/// canonicalize a h/p/m filter dim to the strict-slug id of the rule it resolves to (`slugId` of the canonical `name`) — the exact form the fixtures queue/fixtures store rows use for their dim columns.
/// Returns null when the dim doesn't resolve to a known rule (the fixtures seed path passes unknown dims through raw).
pub fn canonicalFilterDim(a: std.mem.Allocator, comptime Rules: type, rules: []const Rules, dim: []const u8) ?[]const u8 {
    const name = canonicalIdFor(a, Rules, rules, dim) orelse return null;
    return slugId(a, name) catch null;
}
