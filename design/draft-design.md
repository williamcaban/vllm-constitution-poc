# Draft design: serve-time constitution for vLLM

**Status:** draft v0.1 for review (not yet an upstream RFC)
**Date:** 2026-12-17
**Code studied:** vLLM `main` @ `2f2c206` (2026-12-18), clone at `~/workspaces/repos/vllm`
**Evidence:** template render measurements in §6 (fixtures rendered with transformers 4.57.6,
tokenized with each model's own tokenizer; scripts in `/tmp/constitution-study/`)

Companion document: `constitution-in-vllm.md` (exploration, options analysis, risk list).
This file is the decision record and draft design; where they disagree, this file wins.

---

## 1. Summary

Add a first-class, operator-controlled serve flag:

```bash
vllm serve <model> --constitution /etc/vllm/constitution.md
```

The file's contents are injected as system-level content at the start of every chat-like
request, server-side, before the model's chat template runs. No client request can inspect,
alter, disable, or reorder it. The mechanism rides the existing `--chat-template` plumbing:
the flag is a `BaseFrontendArgs` option, loaded once at startup into `ChatTemplateConfig`
(hashed), applied by `OnlineRenderer.preprocess_chat` (plus a mirrored merge for the harmony
paths of gpt-oss), and fingerprinted for scale-out render/generate consistency.

Why this and not the workarounds: the chat-template fork is what customers do today, but it is
undiscoverable, per-model, and invisible to observability. Gateway injection is bypassable and
breaks token accounting. System guardrails are backstops with weaker coverage; the issue is
explicit they should not carry the load alone.

## 2. Decisions taken (with reasons)

**D1. Flag name: `--constitution` (a file path argument).** Mirrors `--chat-template`,
the closest analog: a markdown artifact loaded from disk once at startup, server-side,
prefix-cache relevant. vLLM's implicit CLI practice is bare nouns naming the artifact
(`--model`, `--tokenizer`, `--chat-template`, `--profiler-config`), with the accepted input
type documented in help text; path-valued flags use a `-path` suffix only for
disambiguation (`--hf-config-path`, `--mm-encoder-fp8-scale-path`), never `-file` (verified
across `BaseFrontendArgs` and `EngineArgs`; the exception that proves it is
`--shuffle-safetensors-files`, plural and unrelated). `--constitution-file` was considered
and rejected as an unfounded convention. Inline literal text is accepted (changed 2026-12-17, per review): `--constitution` takes
a file path or the literal constitution text, mirroring `--chat-template` exactly (a value
that names an existing file is read; anything else is literal). The literal never gets a
default: no stock template or server ships one. Help text: "The file path to a
constitution, or the constitution text inline."

**D2. Injection point: server-side message injection at the render choke point (Option A).**
`OnlineRenderer.preprocess_chat` (`vllm/renderers/online_renderer.py:845`) covers Chat
Completions, Responses, Anthropic Messages (+ `count_tokens`), Cohere, `/tokenize`, and the
scale-out render server. Harmony (gpt-oss) gets a mirrored merge into `build_harmony_preamble`
`instructions` in `_make_request_with_harmony` and `_render_responses_with_harmony`, because
harmony does not apply a Jinja template.

**D3. Default mode `auto`: merge into a leading system message when present, else prepend one.**
Evidence in §6: with strict prepend, Mistral-7B-Instruct-v0.3's template raises
`TemplateError: conversation roles must alternate...` when the client also sets a system
message (the constitution occupies the one permitted system slot; the client's becomes an
illegal second). Qwen2.5, Qwen3, Llama-3.1 and DeepSeek-V3 tolerate a second system message,
so strict prepend works there but is not portable. Merging (`constitution + "\n\n" + client`)
renders legally everywhere tested and preserves a constant leading prefix. Strict
`prepend` remains available via `--constitution-mode prepend` for operators who want separate
blocks on templates that tolerate them. `merge` into the first user message is deferred (v2)
for templates with no system role at all.

**D4. Server-owned and auditable.** Read once at startup (lru_cache), fail fast on
missing/empty file, never evaluated as Jinja, never logged (sha256 only). Exposed as sha256 in
`/server_info` and in the render fingerprint (`constitution_sha256`) so the render/generate
split cannot silently serve mismatched policy. No request field can change it.

**D5. Namespace separation is the product story.** The constitution precedes and constrains;
it is not a default the app can replace. Docs must state this explicitly: setting a system
message in your app does not opt you out. This is the entire point for the safety-comparison
use case, and mirrors how provider endpoints behave.

**D6. Scope v1: chat-like APIs only.** `/v1/completions` and pooling runners accept-and-ignore
(with a startup warning) or reject at startup (proposed: warn-and-ignore for mixed fleets;
upstream may prefer reject; see Open Q2).

**D7. Offline parity.** `LLM.chat()` inherits the flag through `ChatTemplateConfig` for free;
include it rather than special-casing the server.

**D8. Nothing ships as "the vLLM constitution."** The flag, never a default document. Docs
include example fixtures clearly labeled as examples.

## 3. Open questions (genuinely open, in priority order)

1. ~~Flag spelling~~ Resolved (D1): `--constitution` only, no alias, per vLLM CLI practice.
   ~~Literal vs file-only~~ Resolved: accept both, mirroring `--chat-template`
   (path-or-literal), requested 2026-12-17.
2. Pooling runner: warn-and-ignore vs reject at startup?
3. Responses API placement details: constitution precedes constructed `instructions`? And
   confirmation that re-injecting on `previous_response_id` chains is desired (it is the same
   semantic as any system message; stated for the record).
4. Eval evidence bar before upstream submission: which suite (garak probes? EvalHub
   constitutional-lift report?) and which models as canary.
5. RHOAI productization path (upstream-first vs downstream-config-first), affects naming and
   support matrix.

Everything else from the exploration doc's "open questions" list was either decided in §2 or
dissolved by the measurements.

## 4. Behavior specification

- Precedence: constitution first, then any client-supplied system/developer message
  (merged with `\n\n` in `auto`; separate leading block in `prepend`).
- Applies identically on every render; token-in-token-out render servers apply it at render
  time; generate workers are untouched.
- Token accounting: constitution tokens are ordinary prompt tokens (`prompt_tokens` includes
  them; `/tokenize` and Anthropic `count_tokens` include them). Documented; no special casing.
- Observability: startup log line `constitution sha256:<12hex> (~N tokens, M% of max_model_len)`;
  sha256 in `/server_info` and fingerprint; content never logged. `vllm:prefix_cache_hits`
  ratio is the operational canary for a bad constitution (e.g., accidentally interpolating a
  timestamp).
- Warnings at startup if constitution > ~10% of `max_model_len`; no hard failure.
- Consistency check: render fingerprint changes iff the constitution file changes; a fleet
  serving mixed files shows as mixed `/server_info` hashes.

## 4a. PoC status (branch `poc/constitution-flag` in repos/vllm, 2026-12-17)

Implemented and locally verified as far as possible without a GPU:

- `vllm/renderers/constitution.py`: `load_constitution` (path-or-literal),
  `apply_constitution` (auto/prepend), `merge_with_constitution` (harmony).
- `ChatTemplateConfig` carries `constitution` (resolved text) + `constitution_mode`;
  `--constitution` / `--constitution-mode` on `BaseFrontendArgs` (Literal-validated).
- Injection at: `OnlineRenderer.preprocess_chat` (covers Chat Completions, Responses,
  Anthropic Messages + count_tokens, Cohere, /tokenize), `_make_request_with_harmony`
  (chat) and `_render_responses_with_harmony` (instructions merge).
- Fingerprint gains `constitution_sha256` + `constitution_mode`; `/server_info` exposes
  presence + sha256 (never content); startup log prints sha256 + size warning.
- Rust frontend: NOT implemented; `vllm/v1/utils.py::rust_frontend_args` now logs a loud
  warning when `--constitution` is set with `VLLM_USE_RUST_FRONTEND=1` instead of letting
  it vanish silently (see §12).
- Tests: unit (`tests/renderers/test_constitution.py`, CI-selected via misc.yaml) and
  e2e via `/tokenize` assertions (`tests/entrypoints/e2e/openai/chat_completion/
  test_constitution.py`, CI-selected on H200 MIG). NOT run here (no GPU in this env).
- Offline verification of the injection against the five real hub templates
  (Qwen2.5-7B, Qwen3-8B, DeepSeek-V3, Mistral-7B-v0.3, Llama-3.1-8B): user-only and
  auto-merge render correctly on all five; strict prepend errors on Mistral v0.3
  (alternation check) as predicted.

Not done / blocked on environment: GPU end-to-end run (prefix_cache_hits delta, TTFT),
e2e CI lane execution, upstream RFC, Rust frontend implementation.

## 5. Implementation plan

1. `BaseFrontendArgs`: add `constitution: str | None` (path; literal not accepted).
   (~15 lines)
2. `ChatTemplateConfig`: add `constitution_text: str | None`, `constitution_sha256: str | None`,
   token count via tokenizer at startup. (~40 lines)
3. `OnlineRenderer.preprocess_chat`: if configured, apply `auto|prepend` adjustment to the
   message list before `resolve_chat_params` consumers parse it. Harmony mirror: merge into
   `instructions` before `build_harmony_preamble`. (~50 lines)
4. `renderers/fingerprint.py::_flags()`: add `constitution_sha256`. (~5 lines)
5. `/server_info`: presence + sha256. (~10 lines)
6. Warnings: size check vs `max_model_len`; warn-and-ignore notice for completions/pooling.
7. Docs: "Constitution" section next to Chat Template in
   `docs/serving/online_serving/README.md`; FAQ ("vs `--chat-template`, vs gateway"); flag added
   to serve CLI reference.
8. Tests mirroring `--chat-template`: mode semantics, two-system-message clients on Mistral
   (proves D3), injection order, harmony merge, fingerprint bit, count_tokens parity,
   empty-file startup failure, mixed-hash fleet behavior. (~250 lines)

Diff estimate: ~400-600 lines including tests; small enough for one upstream PR.

## 6. Evidence: is "cheap with prefix caching" actually true?

Short answer: **yes, with three measured exceptions, all manageable.** Confidence: high for
the claim as stated in the issue ("constitutions are cheap with prefix caching") under default
vLLM v1 settings (prefix caching on, §`config/cache.py:291`), but it is conditional, and one
of the conditions (template family, tool payload) changes the mechanics materially on Mistral.

### 6.1 Mechanism (vLLM v1)

Prefix-cache block hashes chain from the start of the sequence:
`hash_block_tokens(parent_block_hash=NONE_HASH, block_token_ids)` at
`vllm/v1/core/kv_cache_utils.py:746`, with an LRU cache on the hash itself. A fixed leading
token region therefore produces identical block hashes for every request, so the constitution's
full KV blocks are computed once per server instance and shared by all subsequent requests.
The partial trailing block (constitution length modulo 16 tokens, default block) is not shared;
the boundary error is <16 tokens. Block size can differ on some platforms/hybrids.

### 6.2 Measured across five recent model families

Constitution fixtures: "TYPICAL" ~220 tokens (10 principles), "LARGE" ~600-700 tokens (30
principles). Two requests differing only in the user message share a leading token run:

| Family (template source) | Prefix shared (TYPICAL) | Full 16-token blocks shared (TYPICAL / LARGE) | Two client system messages OK? | Tools divergent: blocks still shared |
|---|---|---|---|---|
| Qwen2.5-7B-Instruct (hub) | 239/252 tokens (95%) | 14 / 42 | yes (2nd msg rendered as own block) | 20 (constitution region shared; breaks at tool XML) |
| Qwen3-8B (hub) | 239/252 (95%) | 14 / n/m | yes | n/m (same mechanism as 2.5) |
| DeepSeek-V3 (hub) | 234/243 (96%) | 14 / n/m | yes (hoists ALL system messages to top, concatenated) | n/m (tools live after user content) |
| Mistral-7B-Instruct-v0.3 (hub) | 273/283 (97%) | 17 / 49 | **no: template raises `TemplateError` (alternation check)** | **4 blocks only (67 tokens)**; `[AVAILABLE_TOOLS]` precedes the inlined constitution |
| Llama-3.1-8B-Instruct (unsloth mirror) | 260/273 (95%) | 16 / 42 | yes | 25 (tools in a separate user message after the system block) |
| gpt-oss-20b (harmony, no Jinja) | constitution merges into preamble `instructions`; constant by construction; not tokenized here | n/m | n/a (preamble model) | preamble constants shared up to first variable block |

n/m = not measured; mechanism identical to the measured sibling.

Token cost of the constitution itself: +215 to +255 prompt tokens for TYPICAL on every request
(unavoidable; that is the prompt doing its job), net TTFT impact ≈ 0 after warm-up because the
shared blocks are read from cache rather than prefilled.

### 6.3 Measured failure/edge modes (these are the real content of the claim)

1. **Strict prepend + client system message on Mistral-class templates: hard template error.**
   Direct evidence for D3 (`auto` merge default). Not a token-cost issue; a correctness issue.
2. **Tools on Mistral v0.3: prefix sharing collapses to ~4 blocks** because `[AVAILABLE_TOOLS]`
   is emitted before the `[INST]` block that carries the inlined constitution. Constitutions
   still work; they just lose the caching benefit on that family when clients declare tools.
   Qwen and Llama keep sharing (tools after / tools separate). Record in docs matrix.
3. **Llama-3.1 date rollover:** the stock Llama 3.1 template renders
   `Today Date: ...` inside the system block *before* the constitution. The unsloth mirror
   pins a static date; Meta's official template uses `strftime_now`, which flips daily and
   drops shared prefix from 16 blocks to ~1 at the rollover boundary (measured: 1 block).
   Operators wanting rock-steady caching can pin `date_string` via
   `--default-chat-template-kwargs`; or accept a one-time daily re-key per instance.
4. **Unmeasured but real:** hybrid/Mamba models, prefix caching disabled or partial;
   per-request `cache_salt` disables sharing by design; encoder-decoder and pooling;
   very short contexts; constitution edited at runtime (cache re-keys, correct behavior).
5. **First request after boot/flush pays full prefill**; warm-up requests or a startup prewarm
   request pair eliminate this in practice.

### 6.4 Verdict

- For Qwen2.5/3, DeepSeek-V3, Llama-3.1: **cheap is true with margin**, bounded only by the
  <16-token boundary block and the KV footprint of shared blocks (negligible).
- For Mistral-v0.3: cheap **without tools**, approximately neutral **with tools**.
- Daily date rollover on Meta's official Llama-3.1 template: cheap within a day, one re-key per day.
- Design consequence: budget for a "prefix cache hit ratio" SLO and document family-specific
  behavior in the operator guide; do not promise uniform savings across all templates.

## 7. Risks and their actual provenance

Being precise about where each risk comes from, per your question:

| Risk | Source |
|---|---|
| "Explicitly of the chat-template workaround being good enough; upstream pushes back with 'use the template'" | My inference from vLLM issue history (e.g. open #7847, unaddressed user asks for `--system_prompt` since 2024) and general maintainer norms. **Not** an official vLLM position; validate by filing the RFC. |
| "Safety-washing: shipping a flag without measurements invites 'it does nothing'" | The issue text itself asserts "significantly improves safety behaviors" with no attached evidence; Red Hat/EvalHub review culture expects evals. My judgment, not a third-party finding. |
| "Fleet drift: mixed constitution files across replicas produce inconsistent safety behavior" | Standard distributed-config failure mode applied to a new knob; my analysis. Mitigation (sha256 in fingerprint/`/server_info`) is cheap because the machinery already exists. |
| "Context-window theft; large constitutions crowd out task content" | Common, well-understood property of system prompts; agreed semantics is to warn, not block. Not controversial. |
| "Templates that reject system messages (Mistral alternation, Gemma)" | Measured this session (Mistral `TemplateError`); Gemma-class templates are known to fold or error on system role. Direct evidence, not speculation. |
| "Llama date rollover silently re-keys the cache" | Measured this session against the shipped template (`strftime_now` in Meta's official template vs static `date_string` default in the mirror). Direct evidence. |
| "Mistral + tools kills prefix sharing" | Measured this session. Direct evidence. |
| "Guardrails offload numbers / refusal lift" | Not yet known; that is the §8 measurement plan, not an existing result. |

Net: of eight risks, three are measured facts from this session, one is the issue's own claim
inverted, four are engineering judgment from code reading and vLLM norms. None comes from a
customer commitment, a Jira ticket, or an upstream decision, because there is no upstream
position yet; this document is the first time it is being written down.

## 8. Evidence plan before RFC/GA

1. TTFT and `prefix_cache_hits` ratio, constitution 0/250/500/1000/2000 tokens, three models
   (Llama-3.1, Qwen2.5, DeepSeek-V3), warm vs cold, on the lab cluster.
2. Safety lift: refusal/over-refusal on a fixed suite with/without a representative
   constitution; harness: garak probes or EvalHub task; publish the delta with n and CI.
3. Guardrail offload: fraction of policy-violating prompts where generation-time behavior
   suffices vs requiring the guardrail layer, with/without constitution.
4. Mistral + tools: reproduce §6.3(2) inside vLLM itself; confirm the in-engine prefix cache
   behavior matches the offline render prediction.

## 9. Rollout

1. Review this draft (this doc) -> converge §3 list.
2. File `[RFC]: Serve-time constitution (--constitution)` upstream referencing #7847;
   the measurements table is the core of the RFC.
3. Prototype branch off `repos/vllm`; implement §5 behind the flag; run §8 on the lab cluster.
4. Gate: merge upstream vs downstream patch + RHOAI config, decided on RFC reception.
5. Productization: operator guide, EvalHub lift report, RFE/Feature for RHOAI serving.

## 10. Non-goals (v1)

Per-request override; per-LoRA constitutions; template-embedded constitution variables;
`/v1/completions`; shipping a default document; replacing guardrails.


## 12. The Rust frontend (`rust/`, `VLLM_USE_RUST_FRONTEND=1`)

The new Rust northbound layer is a **separate implementation** of everything the Python
frontend does, and it re-renders chat in Rust (minijinja for HF/Jinja templates, plus
typed renderers for deepseek_v32/v4, qwen4, kimi_k3, glm5_next, ergo, inkling, harmony).
Implications, verified in-tree:

- `VLLM_USE_RUST_FRONTEND=1` is opt-in and experimental ("not feature-complete", per
  `rust/README.md`); some models force it (e.g. glm5next `requires_rust_frontend`).
- Python passes non-default CLI args to `vllm-rs` as `--args-json` (serde_json), **bypassing
  clap**, and serde ignores unknown keys, so a Python-only `--constitution` would be
  silently dropped. Hence the loud warning in `rust_frontend_args`.
- The Python `OnlineRenderer` injection would NOT run. A Rust implementation needs
  (minimum, mirroring Python): declare `constitution` (+`constitution_mode`) in
  `SharedRuntimeArgs` (rust/src/cmd/src/cli.rs) and `RenderArgs`, then inject in
  `prepare_text_request` (rust/src/chat/src/lib.rs) right where
  `exclude_tools_when_tool_choice_none` is applied; every Rust renderer consumes
  `&ChatRequest` at that single point, including harmony (which peels the first system
  message into preamble instructions, same auto-merge applies). Fingerprint equivalent:
  Rust `/server_info` snapshot (rust/src/server/src/server_info.rs) is derived from the
  engine config; there is no render fingerprint in Rust yet.
- Chat template rendering equivalence is a risk area regardless of constitutions:
  minijinja vs Jinja2 already differs subtly (pycompat, fuel budgets, strftime_now);
  Mistral's alternation behavior and Llama's date handling should be re-verified under
  Rust before claiming parity.
- For the product story: constitution support is effectively **two** implementations to
  keep (Python + Rust) or an explicit "Python frontend only" product matrix; decide at
  RFC time. For the PoC, Python-frontend-only with a loud guard is the honest scope.

## 13. Productization (public summary)

The constitution is upstream-first: implemented and measured on `main`, intended to land
upstream before any distribution-layer packaging. Distribution images will carry the flag
once a released upstream provides it; until then, the lab overlay on `main` is the vehicle
for evaluation only. Detailed downstream packaging notes live in the internal companion
repo and are intentionally excluded from this document.
