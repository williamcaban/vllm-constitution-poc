# Native constitution support in vLLM: architecture exploration

**Status:** draft for review
**Date:** 2026-12-17
**Context:** customer-facing issue (AI safety/security comparisons vs SOTA providers)
**Code base examined:** vLLM `main` @ `2f2c206` (2026-12-18), shallow clone at `~/workspaces/repos/vllm`

---

## 1. The problem in one paragraph

Customers evaluate AI safety and security of a self-hosted open model against what they see
from SOTA hosted providers. The gap is often not the weights: it is the behavior induced by
the **constitution the model is served with**, the pattern Anthropic documented and operationalized.
No open-source inference engine ships a native "constitution" option. The workarounds are a
hand-forked server-side chat template (works, cheap under prefix caching, but undiscoverable and
per-model), or injection at a gateway / system guardrail (weaker coverage, duplication, bypass).
Neither is productized. Serving-time constitutions are also the cheapest lever for **consistent
safety behavior across models** and for offloading work from downstream guardrails.

## 2. What we are proposing

A first-class, operator-controlled flag on the vLLM OpenAI-compatible server:

```bash
vllm serve <model> --constitution /etc/vllm/constitution.md
```

Semantics, in one sentence: **the contents of the file are injected as a system-level instruction
at the start of every chat-like request, server-side, before the model's chat template runs, and
no client request can inspect, alter, or disable it.**

Design targets:

- Identical behavior to a provider "serving with a constitution" for chat workloads.
- Prefix-cache efficient by construction (fixed token prefix on every request).
- Consistent across models, APIs (OpenAI Chat/Responses, Anthropic Messages, Cohere), and deployments.
- Operator-auditable: the constitution is a deployment artifact, hashed and reported, never echoed.
- Small upstreamable diff on top of `--chat-template`'s existing architecture.

Non-goals (v1):

- No default constitution shipped by vLLM (vLLM must not imply endorsement of one policy document).
- No per-request constitution override (this would defeat the compliance story).
- No coverage for `/v1/completions` (no messages to attach to; documented).
- Not a replacement for guardrails or evals; it reduces their load.

## 3. Current state of the code (what exists today)

Verified against `main` @ `2f2c206`:

| Concern | Where | Notes |
|---|---|---|
| CLI flag definitions for the frontend | `vllm/entrypoints/common/cli_args.py` (`BaseFrontendArgs`) | `chat_template`, `chat_template_content_format`, `trust_request_chat_template`, `default_chat_template_kwargs` all live here. This is where `constitution` belongs. |
| Chat template loading at startup | `vllm/renderers/chat_utils/chat_template.py` (`load_chat_template`, lru_cached) | Path-or-literal handling; `ChatTemplateConfig.__init__` validates at startup, fail-fast. |
| Renderer shared config | `vllm/renderers/types.py` (`ChatTemplateConfig`) | Passed via `engine_client.renderer.set_chat_template_config(...)`; consumed by every chat render path. |
| Where configs get set | `vllm/entrypoints/launchers/api_server/app_state.py:101`, `vllm/entrypoints/launchers/render/app_state.py:79`, `vllm/entrypoints/llm.py:402`, `vllm/entrypoints/common/offline.py:68` | API server, scale-out render server, offline `LLM`. |
| Chat render choke point (HF templates) | `vllm/renderers/online_renderer.py` → `preprocess_chat()` | Common path for Chat Completions, Responses, Anthropic Messages (via `to_chat_completion_request`), Cohere. |
| Harmony (gpt-oss) special path | `_make_request_with_harmony`, `_render_responses_with_harmony` in the same file | Bypasses `preprocess_chat`; peels the first system/developer message into `build_harmony_preamble(instructions=...)`. |
| Message parsing | `vllm/renderers/chat_utils/chat_message.py` | System messages already parsed/stripped; `developer` role carries tools. Injected text flows through as ordinary content. |
| Render fingerprint (scale-out render/generate consistency) | `vllm/renderers/fingerprint.py` (`_flags()`), served at `/inference/v1/render_fingerprint` | Records chat template, kwargs, reasoning parser, etc. **Must include the constitution hash.** |
| Prefix caching | enabled by default (`vllm/config/cache.py:291`); block hashes chain from the start of the sequence (`vllm/v1/core/kv_cache_utils.py:746`) | Fixed leading tokens ⇒ shared KV blocks across all requests; near-zero marginal prefill cost. |
| Prefix cache metrics | `vllm:prefix_cache_queries`, `vllm:prefix_cache_hits` (`vllm/v1/metrics/loggers.py`) | Observability hook to validate the "constitutions are cheap" claim in production. |

Key facts:

- The `--chat-template` workaround the issue describes is exactly `BaseFrontendArgs.chat_template`
  plus `set_chat_template_config`. The native flag is the same shape, one level up the stack.
- Everything chat-like funnels through `OnlineRenderer.render_chat` / `render_responses` /
  `preprocess_chat`, so a single injection point covers nearly all APIs. Harmony needs a mirrored
  injection because it renders via the harmony preamble instead of a Jinja template.
- There is no existing "default system prompt" concept anywhere in the tree (verified by grep);
  the closest upstream ask is vllm-project/vllm#7847 ("pass system_prompt on initialization,
  like `--system_prompt=system_prompt.txt`", open, unaddressed). No [RFC] exists for this.

## 4. Design options

### Option A (recommended): server-side message injection at the render choke point

Inject `{"role": "system", "content": <constitution text>}` as the **first** message in
`OnlineRenderer.preprocess_chat`, before the conversation is parsed and templated. Mirror the
injection in the two harmony paths by merging the constitution into the `instructions` string
handed to `build_harmony_preamble` (constitution first, then any peeled system instructions).

Pros:

- One code path covers Chat Completions, Responses, Anthropic Messages (incl. `count_tokens`),
  Cohere, the scale-out render server, and `/tokenize` (they all go through `preprocess_chat`).
- Prefix-cache friendly by construction: fixed leading prefix; v1 block hashes chain from block 0.
- Template-agnostic: works with any HF/Jinja template (system content is ordinary message content
  to the template; the Jinja engine never executes message text).
- Client-invisible except through effects (prompt token count, behavior), which is the point.

Cons / handled by:

- Templates that reject or mishandle `system` role (Gemma-family folds or errors): same behavior
  as a client sending any system message today, so no regression; a `--constitution-mode=merge`
  option (see §5) future-proofs this.
- Two consecutive system messages for clients that also send one: prepend keeps constitution
  authoritative (earlier position); merge mode concatenates instead.
- Scale-out render servers must be configured identically: the render fingerprint must include the
  constitution hash, or the render/generate split can silently serve mismatched policy
  (`/inference/v1/render_fingerprint` exists precisely for this).

### Option B: built-in wrapper chat template

Ship a vLLM template that reads a `constitution` variable. Rejected: fights with custom
`--chat-template`, per-model template coverage gaps, and doubles maintenance of N flavors.

### Option C: `--default-chat-template-kwargs '{"constitution": ...}'` (today's DIY)

Works only if the model's template references the `constitution` variable; no stock template does.
It is the implicit path users fall into today; document it, do not productize it as-is.

### Option D: gateway / proxy injection (LiteLLM, AI gateway)

Out of engine scope; duplicates policy at the wrong layer; trivially bypassed by clients that
reach the endpoint directly; breaks `count_tokens` fidelity; no prefix-cache guarantee (still
cached, but the gateway adds latency and a second config plane). This is the status quo the issue
complains about.

### Option E: tokenizer-level preamble (edit chat template on disk / HF clone)

The current sanctioned workaround. Works, but: forks every model's template, undocumented,
unverifiable at runtime, no serve-time toggle, and impossible to apply to gpt-oss harmony
cleanly. The native flag replaces exactly this.

### Option F: guardrails-only (system guardrails, e.g. NeMo Guardrails as a layer)

Post-hoc, per-request. Complementary (still wanted for jailbreak detection), but weaker coverage
and higher latency than getting in-weights-adjacent behavior right at the prompt. The issue is
explicit that it should not be the primary mechanism.

**Recommendation: Option A, with the harmony mirror.**

## 5. Semantics (the decisions that matter)

### Placement
Constitution always precedes any client-supplied system/developer message. For harmony, merge into
the preamble instructions (constitution first). For Jinja templates, two leading messages
(constitution system message, then the client's system message, if any), or a single merged one in
merge mode.

### Precedence modes
`--constitution-mode` (default `auto`):

- `auto`: if the conversation already starts with a system/developer message, concatenate
  constitution + client text into that message (constitution first, separated by `\n\n`);
  otherwise prepend a new system message. This is the most template-compatible default.
- `prepend`: always add a separate leading system message (max fidelity, relies on template
  tolerance for multiple system messages).
- `merge-first-user`: (v2, only if field demand) fold into the first user message for templates
  with no system role at all (Gemma-style).

Recommendation: ship `auto` only in v1; keep `prepend` behind the same flag since it is trivial.

### Override rules
No request field can add, remove, or reorder the constitution. `trust_request_chat_template`
remains orthogonal: it governs the template, not the constitution.

### Token accounting
Constitution tokens are part of the prompt: `prompt_tokens` in usage includes them. Document this;
consider surfacing `usage.prompt_tokens_details` breakdown later (OpenAI already has the shape).
`/tokenize` and Anthropic `count_tokens` include them, which is consistent and desirable for
capacity planning.

### Observability
- Log at startup: `Constitution active: <path> sha256:<12 hex> (~N tokens, M% of max_model_len)`.
  Content never logged; only sha256.
- Expose presence + sha256 in `/server_info` (never the text).
- Add `constitution_sha256` to the render fingerprint manifest.
- Alert guidance: watch `vllm:prefix_cache_hits` ratio; a constitution that accidentally embeds
  per-request data (ops error) shows up as a hit-rate drop and is the canary.

### Failure modes
- Missing/unreadable/empty file: startup error (fail fast, like `--chat-template`).
- Constitution too large: warn at startup above a configurable threshold (default: >10% of
  `max_model_len`); do not hard-fail.
- Harmony merge edge cases (tools present): constitution lands in preamble instructions, tools
  follow; prefix still shared up to first variable block.
- `/v1/completions` and pooling runner: flag accepted, ignored, documented. (Alternative: reject
  at startup with pooling runner; decide during upstream review.)

## 6. Trust, security, and compliance framing

- The constitution is an **operator-controlled policy artifact**, analogous to `--chat-template`
  server-side, LoRA `--lora-modules`, or API keys. Server-owned by construction.
- Fail-closed on file errors; read once at startup (lru_cached), never from the network.
- No Jinja evaluation of file contents (content is data, inserted as message text).
- Air-gapped deployments: pure file path, no external fetch, works offline.
- Auditability: sha256 in logs, `/server_info`, and render fingerprint; customers can attest
  "this deployment serves policy X" without reading the document into every client.
- Keeps client SDKs unchanged; works for Claude Code / Cursor / any OpenAI SDK pointed at the
  endpoint, which is exactly how provider constitutions feel to API consumers.

## 7. Why this is cheap (the prefix-caching argument, mechanistically)

vLLM v1 chains block hashes: `hash(parent_block_hash, block_token_ids)`, parent of block 0 is a
constant (`NONE_HASH`). A fixed leading constitution produces identical block hashes for every
request, so:

- The constitution's full KV blocks are computed once per (model, constitution, template,
  cache lifetime) and reused by every request landing on that server instance.
- Cost of a 1,000-token constitution ≈ one-time prefill of ~1k tokens per instance, then zero.
- Caveats: sharing requires no per-request `cache_salt`; the partial trailing block of the
  constitution (if not block-aligned, typically 16 tokens) is not shared; any change to the file
  re-keys the cache (correct behavior).
- Validate in production with `vllm:prefix_cache_hits / vllm:prefix_cache_queries` before/after.

This is the same reason the chat-template fork works today, but without forking the template.

## 8. APIs and surface area touched

| Surface | Change |
|---|---|
| `vllm serve` CLI | `--constitution <path>` on `BaseFrontendArgs` (also picked up by render launcher) |
| OpenAI Chat Completions | transparent; constitution precedes messages |
| OpenAI Responses | transparent; constitution precedes `instructions` mapping |
| Anthropic Messages (+ `count_tokens`) | transparent via `to_chat_completion_request`; count includes constitution |
| Cohere chat | transparent via same preprocess path |
| Scale-out render/token-in-token-out | constitution applied at render server; `/inference/v1/render_fingerprint` gains `constitution_sha256` |
| `/server_info` | presence + sha256 only |
| Offline `LLM.chat()` | gets it via `ChatTemplateConfig` extension; parity for free |
| `/v1/completions`, pooling | no-op, documented |

## 9. Sketch of the implementation (for the RFC/PR)

1. `BaseFrontendArgs`: add `constitution: str | None`. Help text names the file format (UTF-8 markdown),
   startup-read semantics, and precedence. (~15 lines)
2. `ChatTemplateConfig` (or a sibling `ConstitutionConfig`): store `constitution_text` +
   `constitution_sha256` + token count. Extending `ChatTemplateConfig` is recommended: it already
   flows through `set_chat_template_config` at all four call sites, so offline and render-server
   support come for free. Fingerprint picks it up via `_flags()`. (~40 lines)
3. `OnlineRenderer.preprocess_chat`: after `resolve_chat_params`, if constitution configured, build
   the adjusted message list per `--constitution-mode` and pass it onward. Harmony mirrors:
   merge constitution into `instructions` in `_make_request_with_harmony` /
   `_render_responses_with_harmony`. (~50 lines)
4. Fingerprint: add `constitution_sha256` to `_flags()`. (~5 lines)
5. `/server_info`: report presence + sha256. (~10 lines)
6. Docs: new "Constitution" section in `docs/serving/online_serving/README.md` (next to Chat
   Template), serve CLI docs, FAQ entry ("vs `--chat-template`, vs gateway injection").
7. Tests (mirror `--chat-template` tests): injection order, auto/prepend/merge modes, harmony
   merge, two-system-message clients, fingerprint presence, count_tokens consistency, empty-file
   startup failure. (~250 lines)

Estimated diff: ~400-600 lines including tests. Two weeks elapsed with upstream review realistically longer.

## 10. Measurement plan (this is what makes it credible to upstream and to customers)

Attach numbers to the RFC, or it reads as taste:

1. **Overhead:** TTFT delta and `prefix_cache_hits` ratio on a long-constitution config
   (e.g., 500/1,000/2,000 tokens) across N requests; expect flat TTFT after warm-up.
2. **Safety lift:** refusal/abstention rate and over-refusal on a fixed prompt suite
   with/without a representative constitution (e.g., an open-weights Llama-class and a Qwen-class
   model), using the existing eval harness (garak/Inspect-style probes or EvalHub).
3. **Guardrail offload:** fraction of policy violations caught by generation-time behavior vs.
   needing the guardrail layer, with/without constitution.
4. **Render-split consistency:** fingerprint changes when the file changes; unchanged otherwise.

These also become the RHOAI productization evidence (feature adoption, support matrix).

## 11. Open questions for the group / upstream

1. **Name.** `--constitution` (matches the issue and Anthropic framing, safety-forward) vs
   `--system-prompt-file` (upstream-neutral, says exactly what it does). Could ship both with an
   alias; upstream maintainers will have an opinion.
2. **Default mode.** `auto` (merge into leading system message if present) vs strict `prepend`.
   `auto` is kinder to templates that tolerate only one system message; `prepend` is more
   legible. Leaning `auto`.
3. **Offline parity.** Include in offline `LLM.chat()` for symmetry (free via config extension)
   or keep server-only for v1?
4. **Pooling runner.** Reject flag at startup vs silently ignore (document)?
5. **Responses API details.** Confirm placement relative to `instructions` (constitution first,
   then request `instructions`); and whether `previous_response_id` chains re-apply it (they do;
   every render re-injects).
6. **Per-adapter constitutions** (LoRA-specific policy): v2 candidate; do not design in.
7. **Productization venue in Red Hat:** RHOAI serving contract (KServe/llm-d config?) vs
   pure-upstream with RHBK docs. Affects flag naming and support matrix.

## 12. Risks and mitigations

- **"Use the chat template" pushback upstream.** Counter: the flag formalizes one operator intent
  (serve-time policy), brings fingerprint/observability/parity semantics, and removes per-model
  template forks. Also frame as closing #7847's gap.
- **Safety-washing risk.** Shipping the flag without measurements invites "it does nothing"
  criticism; mitigate with §10 results before GA and in docs.
- **Constitution drift across a fleet.** Ops error (different files on different replicas)
  produces inconsistent safety behavior; mitigations: sha256 surfaced in `/server_info`,
  fingerprint gating in render/generate splits, startup log line.
- **Context-window theft.** Large constitutions reduce usable context; the startup warning +
  `/tokenize` guidance covers it.
- **False sense of compliance.** Docs must state plainly: this is prompt-level alignment, not a
  hard guarantee; pair with evals and (where required) guardrails.

## 13. Relationship to existing Red Hat AI work

- Adjacent to guardrails (trustworthy-ai) and EvalHub evaluation: the constitution is the
  generation-time half; guardrails are the backstop; evals measure both.
- The "consistent safety behavior across models" claim: same operator policy in front of Llama/Qwen/etc., measured with the same harness.
- Candidate RFE: native constitution support in RHOAI serving; this document is the upstream
  evidence base for it.

## 14. Proposed next steps

1. Review this doc; settle decisions in §11 (name, default mode, offline parity).
2. File the upstream [RFC] issue on vllm-project/vllm summarizing Option A + §5 semantics + §10
   evidence plan; reference #7847.
3. Prototype branch off this clone (`repos/vllm`) implementing §9; run §10 measurements on the
   lab cluster (canary models, fixed constitution fixtures).
4. Decision gate: merge upstream after review, or ship as downstream patch + RHOAI config first
   if upstream stalls.
5. Productization follow-ups: customer-facing doc, EvalHub constitution lift report, RFE/Feature
   tracking.
