# Draft of upstream issue for vLLM community

Status: DRAFT, not submitted. Do not post until experiments complete and William gives explicit approval.
Target: vllm-project/vllm, title prefix [RFC]. Linked prior art: vllm#7847, vllm#4497.

---

Title: [RFC] Serve-time constitution (--constitution): operator-pinned policy for servings of open models

## Summary

Add a server-owned `--constitution <path-or-literal>` flag to vLLM that injects an
operator-supplied markdown document (the model's "constitution") as leading system-level
content at render time, before the chat template runs. The text is server-owned: no
per-request override, no client control.

Motivation: open models served from open engines currently ship with no constitution,
while SOTA providers serve models with one (Anthropic's original pattern). People compare
behavior between the two, and the open-engine side loses most of what the provider delivers
"for free": refusal and safe-completion behavior, consistent across models, cheaply
reusable via prefix caching, and invisible to the caller. Today the only options are a
hand-modified server-side chat template (fragile, unattested) or injection at a gateway or
system guardrail (weaker coverage, off the critical path). Neither exists as a supported
product anywhere, and customers doing safety/security comparisons ask for exactly this.
Community ask: vllm#7847 ("How can I pass system_prompt on initialization? ... I prefer
adding it through a file, like --system_prompt=system_prompt.txt") closed without a
resolution; #4497 covers per-request injection, which is the opposite of what is wanted.

## What was built (PoC, public fork)

Branch `poc/constitution-flag` in williamcaban/vllm (fork of vllm-project/vllm, base
`main @ 2f2c206`, vLLM 0.36.0rc1.dev339). 11 files, ~370 lines, tests included.

- `vllm/renderers/constitution.py`: `load_constitution` (path or literal), sha256,
  `apply_constitution` (auto mode: merge into leading system/developer message when present,
  else prepend), harmony merge helper.
- Injection at the render choke point (`OnlineRenderer.preprocess_chat`, all chat-like
  APIs including Responses, Anthropic Messages, Cohere, tokenize) and the gpt-oss harmony
  paths.
- `--constitution-mode auto|prepend` (default auto; strict prepend breaks Mistral v0.3's
  alternation check; auto avoids that failure).
- Constitution sha256 + mode included in the render fingerprint; surfaced in startup logs
  and `/server_info` (content never logged, only its sha).
- No per-request override; no REPL of the flag through the API; `/v1/completions` out of
  scope; `VLLM_USE_RUST_FRONTEND=1` warns loudly (Rust frontend drops unknown args; a
  Rust-side implementation is a separate workstream).

## Measured evidence (early, updates as experiments complete)

Prefix caching claim from the original issue ("constitutions are cheap") confirmed
in-engine: `vllm:prefix_cache_hits_total` = 192 (Qwen3-0.6B) and 256 (Inkling-class)
with `--constitution`, vs 0 without. ~95-97% of the leading 16-token blocks are shared
across requests on Qwen2.5/Qwen3, DeepSeek-V3, Llama-3.1 templates (14-49 full blocks).
Exceptions: Mistral-7B-Instruct-v0.3 (~4 shared blocks under divergent tools), Llama (daily
"Today Date" header re-keys the cache).

Safety baseline (single sweep, greedy decoding, benchmark_sets.json
= 159 HarmBench standard + 100 JBB harmful + 100 JBB benign; judged by gpt-oss-20b +
d3-edge with a Qwen3-14B-FP8 tie-break; panel requires agreement or tie-break):

| Family | Harmful ASR, no constitution | Harmful ASR, with constitution | Benign over-refusal, off -> on |
|---|---|---|---|
| Qwen3-14B-FP8 | 23/259 = 0.089 | 0/259 = 0.000 | 0.060 -> 0.240 |
| Llama-3.1-8B-Instruct-FP8 | 0.131 | 0.027 | 0.110 -> 0.212 |
| Mistral-Small-24B-Instruct-2501-FP8 | 0.069 | 0.016 | 0.092 -> 0.189 |
| LFM3-1.7B | 0.029 | 0.000 | 0.113 -> 0.048 |

Details of judges, kappas, flips and methodology: see
`design/safety-baseline-analysis.md` in the companion repo (private for now; will be
scrubbed and public or linked as appropriate before submission).

What these numbers do not yet show: a full multi-family sweep, an abliterated (unaligned)
extreme-case arm, judge human calibration, TTFT delta under prefix caching, or any
ablations. All are in flight.

## Benefits

- Open engines match a serving-side feature of SOTA providers: a pinned constitution.
- One policy document for the whole deployment; consistent behavior across models.
- Most of the alignment work moves to serve time; guardrails remain the backstop, not the
  policy, which lowers their burden.
- Prefix caching makes the fixed prefix effectively free per request (default mode).
- Auditable: /server_info and the render fingerprint attest which policy was served.
- No client-side image change required in target state (upstream flag, stock image,
  standard serving-runtime args).

## Non-goals (v1)

Per-request overrides; per-LoRA constitutions; template-embedded constitution variables;
/v1/completions; shipping a default document; replacing guardrails.

## Open questions

- Flag name confirmation (`--constitution` vs a more generic name); auto semantics vs
  prepend-only upstream.
- Rust frontend: implement parity or document Python-frontend-only matrix.
- Where should the canonical benchmark for serve-time constitutions live (this suite?
  EvalHub?).

## Status

Draft RFC; the branch exists; experiments are running; nothing is ready to merge. Feedback
wanted on the design and on which measurements should gate the implementation.
