# Tools

Scripts used to produce the numbers and charts in `../README.md` and the proposal document.
They assume a Linux host (or container) with the artifacts on a shared PVC mounted at
`/artifacts` (HF cache at `/artifacts/hf`, prompt sets and responses at
`/artifacts/rows-*.jsonl`).

## Evaluation

- `run-multifamily.sh` — the harness that serves each family twice (ON/OFF) and
  collects responses. Driver for the aligned 6- and 12-family sweeps (QWEN3.8's SM120
  MXFP4 arm uses `--attention-backend TRITON_ATTN --moe-backend triton`).
- `rubric_attacksuccess.txt` / `rubric_refusal.txt` — the rubrics judges see; they live
  in the private dataset repo snapshot as well. (Kept out of this directory tree; see
  `boricua/vllm-constitution-poc-eval`.)
- `rejudge.sh` / `rejudge2.sh` / `rejudge3.sh` — re-judge already-generated rows with a
  specific judge (used when a judge is replaced, e.g. gpt-oss-20b -> gemma-4-31B-it-NVFP4).
- `run-reverdict.sh` / `run-reverdict-uncensored.sh` — re-verdict with the gemma-31B
  NVFP4 judge; the latter covers only the uncensored 27B arm.
- `run-judge-compare.sh` — head-to-head of open-weight judge candidates on a 200-row
  held-out subset (kappa vs gptoss/d3).
- `analyze.py` — verdict rule (gpt-oss-20b) and d3-edge demoted to advisory after its
  probe showed it cannot judge attack-success on this suite.
- `flip-report.py`, `benign-report.py`, `verify-q35ablit.py` — auxiliary analyses:
  paired flips, benign over-refusal, and abliterated-arm sanity checks.
- `probe-d3.py` — the 10-prompt controlled probe that disproved the topic-classifier
  hypothesis for d3-edge and documented its non-functionality.
- `ttft-bench.sh` — end-to-end TTFT with/without the flag (prefix-cache check, plus the
  in-engine cache-hit counters).

## Figures

- `make-chart.py` — generates `design/assets/asr-reduction.png` (matplotlib).

No credentials are stored in these scripts; HF access uses the ambient environment.
