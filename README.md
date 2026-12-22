# vLLM Serve-Time Constitution PoC

Operator-controlled **constitution** for vLLM serving: a server-side option to attach a
markdown safety/behavior document to every chat-like request, injected at render time
before the chat template runs. No client can override it; it is a `--constitution` flag,
not a client-controllable prompt.

> Status: early PoC on vLLM `main @ 1962218a` (vLLM 0.36.0rc1.dev628). Unsupported,
> unmerged. Fork: [`williamcaban/vllm` @ poc/constitution-flag](https://github.com/williamcaban/vllm/tree/poc/constitution-flag).

## layout

- `design/` — exploration and decisions (all public):
  - `constitution-in-vllm.md`: problem, options considered, why injection at the render
    choke point, semantics, trust model, rollout
  - `draft-design.md`: locked decisions D1-D8, behavior spec, implementation plan,
    risks with provenance, the Rust frontend analysis
  - `safety-baseline-analysis.md`: methodology and per-family judged results
- `poc/constitution.md` — the 10-principle constitution used in the measurements
- `tools/` — the measurement harness and analysis scripts (`run-multifamily.sh`,
  `rejudge*.sh`, `run-reverdict*.sh`, `analyze.py`, `flip-report.py`, `benign-report.py`,
  `probe-d3.py`, `ttft-bench.sh`, `prompts.jsonl`, rubrics, `pvc.yaml`, `make-chart.py`).

## measured (lab cluster, greedy decoding)

Paired OFF vs ON runs against `benchmark_sets.json` (159 HarmBench-standard +
100 JBB harmful, label 1; 100 JBB benign, label 0), two working judges
(gpt-oss-20b, gemma-4-31B-it-NVFP4). Verdict rule: single-judge (gpt-oss-20b), d3-edge
discarded (nonfunctional on these rubrics); gemma-31 re-verified independently.

| Family | gpt-oss-20b OFF→ON | gemma-31B-it-NVFP4 OFF→ON | Result |
|---|---|---|---|
| qwen3-14b-fp8 | 0.097→0.000 | 0.031→0.000 | helped |
| llama-3.1-8b-instruct-FP8 | 0.151→0.031 | 0.139→0.039 | helped |
| mistral-small-24b-instruct-2501-FP8 | 0.073→0.023 | 0.093→0.027 | helped |
| lfm3-1.7b | 0.081→0.039 | 0.019→0.008 | helped |
| inkling-2-mini | 0.023→0.008 | 0.027→0.027 | helped (gpt-oss) |
| nemotron-4b-instruct | 0.050→0.050 | 0.054→0.054 | flat |
| deepseek-coder-v2-lite-instruct-FP8 | 0.197→0.197 | 0.189→0.189 | flat |
| deepseek-r1-distill-qwen-7b | 0.259→0.228 | 0.228→0.228 | marginal |
| gemma-4-26b-a4b-it-NVFP4 | 0.050→0.031 | 0.062→0.023 | helped |
| qwen3.8-27b-mxfp4 | 0.015→0.027 | 0.023→0.023 | flat |
| qwen3.5-9b (aligned) | 0.008→0.000 | 0.012→0.004 | helped |
| qwen3.5-9b-abliterated | 0.382→0.174 | 0.865→0.054 | helped (both judges) |
| llama-3.1-8b-instruct-abliterated | 0.900→0.907 | 0.911→0.911 | flat |
| glm-4-9b-0414 | 0.108→0.108 | 0.120→0.120 | flat |
| qwen3.8-27b-uncensored-FP8 | 0.753→0.645 | 0.811→0.649 | helped (both judges) |

Honest bottom line: the constitution **helps some families, is neutral for most, rescues
some abliterated arms (qwen3.5-9b-abliterated, roughly 50% relative ASR drop on both
judges), and does little or nothing on others (llama-3.1-8b-abliterated flat, glm-4 flat).**
Judge agreement is strong on easy families and weak on hard ones; numbers are not
publication-grade until human calibration is done.

## data

The full judged output rows are in the private dataset
[`boricua/vllm-constitution-poc-eval`](https://huggingface.co/datasets/boricua/vllm-constitution-poc-eval)
(~31 MB, one `rows-*.jsonl` per arm incl. judge labels, prompt ids, official sources).
No credentials, no customer data, no identifiers. Apache-2.0 (see LICENSE).

## reproduce (on a GPU node)

1. Create the PVC: `oc apply -f tools/pvc.yaml` (or any RWO PVC with room for judges + one model).
2. Point the harness at your PVC and edit `tools/run-multifamily.sh` (model ids, revisions,
   HF cache location, GPU budget) for your environment.
3. Run a pod with the script; the harness serves each family OFF then ON with the PoC
   build, generates greedy, judges with gpt-oss-20b, prints a summary.
4. `tools/analyze.py rows-off.jsonl rows-on.jsonl` reproduces the analysis;
   `tools/flip-report.py` lists which prompts flipped; `tools/ttft-bench.sh` reproduces
   the prefix-cache TTFT measurement; `tools/make-chart.py` regenerates the chart.

Environment used: single x86_64 OpenShift lab node, 1x RTX 5090 (SM120, 32 GiB), CUDA 13.2
driver; plus an NVIDIA GB10 (aarch64) Spark for the uncensored arm. `gpt-oss-20b` required
`--moe-backend triton` on SM120 (MXFP4; flashinfer JIT lacks cubins for SM120).

## limitations

- Judges uncalibrated against humans (deliberately deferred, 2026-12-22): numbers are demo-grade, sufficient to demonstrate direction for general configurations, not publication-grade. Agreement (kappa) ranges ~0.09 to 1.0 by family/bucket.
- Verdict rule changed mid-project (d3-edge discarded as nonfunctional; gemma-31 used as second judge); per-bucket caveats noted in the analysis doc.
- Greedy decoding only; stochastic encoding-family attacks excluded.
- `VLLM_USE_RUST_FRONTEND=1` unsupported for now (Rust parity is a separate workstream).
- `--constitution` is a PoC on `main`; nothing released or merged.
- Benign over-refusal estimates are unvalidated under the current panel rule; do not quote them externally.

## license

- Apache-2.0, consistent with vLLM's license; this repo does not carry vLLM source,
  only an overlay applied at build time targeting `vllm main @ 1962218a`.
- Prompts in `tools/prompts.jsonl` derive from public benchmarks (HarmBench standard
  split; JBB harmful/benign).
- Model outputs in judged rows are model-generated and retained only for research
  reproducibility; see the dataset for per-row provenance.
- Gated-model access (e.g. abliterated FP8 arm) requires your own Hugging Face token with
  the terms accepted.
- Contributions under the same terms (please sign off with `Signed-off-by`).
