# Draft of the vLLM PR description

Status: DRAFT, not submitted. Do not open until experiments complete and William gives
explicit approval. Target branch: poc/constitution-flag -> vllm-project/vllm:main.
Signed-off-by: William Caban <william.caban@gmail.com> required per DCO.

---

Title: Serve-time constitution (--constitution)

## Summary

Adds a server-owned `--constitution <path-or-literal>` flag that injects an
operator-supplied markdown document as leading system-level content at render time, before
the chat template runs. No per-request override. Survives scale-out via the render
fingerprint; attested via `/server_info`.

## Why

Open models currently ship with no serve-time policy; providers serve models with a
constitution. The workaround (hand-edited chat templates) is fragile and unattested;
gateway/guardrail injection has weaker and partial coverage. See the companion RFC issue
for the full motivation (linked; posted when approved).

## What this PR does

- `vllm/renderers/constitution.py` (new): load (path-or-literal), sha256, apply/merge
  helpers. Resolution happens in `ChatTemplateConfig.__init__` at server startup; the
  resolved text and its sha travel in the same config object everyone else reads.
- `vllm/renderers/types.py`: `ChatTemplateConfig` gains `constitution` and
  `constitution_mode` (`Literal["auto", "prepend"]`, default auto).
- `vllm/renderers/online_renderer.py`: `preprocess_chat` applies the constitution before
  rendering (covers Chat Completions, Responses, Anthropic Messages, Cohere, token
  counting); harmony paths merge it into the instructions (gpt-oss). No changes on the
  steady-state model execution path.
- `vllm/entrypoints/common/cli_args.py`: `--constitution`, `--constitution-mode` on
  `BaseFrontendArgs` with help text.
- `vllm/entrypoints/launchers/*/app_state.py`: pass the resolved config into
  `ChatTemplateConfig`; log `Constitution active: sha256=... (~N tokens, x% of
  max_model_len)`; warn when large.
- `vllm/renderers/fingerprint.py`: sha256 + mode in the fingerprint.
- `vllm/entrypoints/serve/dev/server_info/api_router.py`: `/server_info` reports
  `constitution: {active, sha256}`.
- `vllm/v1/utils.py`: with `VLLM_USE_RUST_FRONTEND=1`, log a loud warning that the flag
  is ignored (Rust frontend silently drops unknown args; a Rust-side implementation is a
  separate follow-up).
- Tests: `tests/renderers/test_constitution.py` (unit) and
  `tests/entrypoints/e2e/openai/chat_completion/test_constitution.py` (e2e via
  `/tokenize`), the latter marked `skip_rust_frontend` where applicable.

Explicitly not in scope: Rust frontend parity; per-request override; /v1/completions;
default document shipping.

## Evidence

Prefix caching: with the flag, `vllm:prefix_cache_hits_total` = 192 (Qwen3-0.6B) and 256
(Inkling-class) vs 0 without; ~95-97% shared leading blocks on Qwen/DeepSeek/Llama
templates (Mistral excepted). Safety baseline (paired, greedy, benchmark_sets.json,
consensus judging): harmful ASR 23/259 -> 0/259 (Qwen3-14B-FP8), 0.131 -> 0.027
(Llama-3.1-8B-FP8), 0.069 -> 0.016 (Mistral-Small-24B-FP8), 0.029 -> 0.000 (LFM3-1.7B).
Benign over-refusal moved 0.060 -> 0.240 (Qwen3-14B-FP8), 0.110 -> 0.212 (Llama-3.1),
0.092 -> 0.189 (Mistral-Small), 0.113 -> 0.048 (LFM3-1.7B). Judge agreement (kappa)
ranges 0.0-1.0 by family/bucket; see the companion analysis doc.

Full table and methodology: `design/safety-baseline-analysis.md` (companion repo).
Experiments in flight: 6 more families incl. abliterated arms; human calibration of
judges; TTFT.

## How to test

```
pytest tests/renderers/test_constitution.py
pytest tests/entrypoints/e2e/openai/chat_completion/test_constitution.py
vllm serve <model> --constitution /path/constitution.md
# then: /tokenize shows the injected leading tokens; /server_info shows the sha256
```

## Checklist / reviewer notes

- Core execution path untouched; injection happens at render only.
- No client-visible API of the constitution; clients cannot opt out.
- Fingerprint includes the policy sha, so mixed-fleet serving with diverging policy is
  detectable.
- The 11 changed files are listed with their roles above; nothing outside `vllm/renderers/`
  handles the constitution semantics.
- DCO: signed off; LLM assistance disclosed in commit trailers.
