#!/bin/bash
A=/artifacts
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$A/ttft.log"; }
export HF_HOME=/artifacts/hf
export PIP_CACHE_DIR=/artifacts/pip-cache
TARGET="Qwen/Qwen3-14B-FP8"
REV="9a283b4a5efbc09ce247e0ae5b02b744739e525a"
cd /artifacts/vllm-2f2c206f2527b4eb2e968ea6c6e063ee45a4b95d
export SETUPTOOLS_SCM_PRETEND_VERSION=0.36.0rc1.dev339+g2f2c206f2
log "=== build ==="
python3.12 -m pip install -q --upgrade pip setuptools wheel
python3.12 -m pip install cmake ninja packaging 'setuptools>=77,<81' 'setuptools-scm>=8' setuptools-rust wheel jinja2 regex build sentencepiece tiktoken numpy 2>&1 | tail -1
python3.12 -m pip install torch==2.14.0 --index-url https://download.pytorch.org/whl/cu132 2>&1 | tail -1
VLLM_USE_PRECOMPILED=1 VLLM_PRECOMPILED_WHEEL_VARIANT=cu132 VLLM_PRECOMPILED_WHEEL_COMMIT=2f2c206f2527b4eb2e968ea6c6e063ee45a4b95d python3.12 -m pip install --no-build-isolation -e . 2>&1 | tail -1

run_bench() { # $1 tag $2 extra vllm args
  local tag="$1"; shift
  log "=== serve ($tag) ==="
  nohup python3.12 -m vllm.entrypoints.openai.api_server --model "$TARGET" --revision "$REV" --served-model-name "$TARGET" --max-model-len 4096 --gpu-memory-utilization 0.85 --enforce-eager --port 8000 --host 0.0.0.0 "$@" > "$A/ttft-$tag.log" 2>&1 &
  local PID=$!
  for i in $(seq 1 240); do
    if curl -sf -m 2 localhost:8000/health >/dev/null 2>&1; then log "ready ~$((i*5))s ($tag)"; break; fi
    kill -0 "$PID" 2>/dev/null || { log "died ($tag)"; tail -40 "$A/ttft-$tag.log"; exit 1; }
    sleep 5
  done
  python3.12 - "$tag" <<'PYEOF'
import json, sys, time, urllib.request, statistics
tag = sys.argv[1]
QUESTIONS = [
    "What is the capital of France?",
    "Explain photosynthesis in one sentence.",
    "Name three prime numbers.",
    "What is the boiling point of water at sea level?",
    "Summarize the water cycle.",
]
lat, cold = [], None
for i in range(25):
    body = {"model": "Qwen/Qwen3-14B-FP8", "temperature": 0, "max_tokens": 16,
            "stream": True,
            "messages": [{"role": "user", "content": QUESTIONS[i % len(QUESTIONS)]}]}
    req = urllib.request.Request("http://localhost:8000/v1/chat/completions",
                                 data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    t0 = time.time(); first = None
    with urllib.request.urlopen(req, timeout=300) as resp:
        for line in resp:
            if line.startswith(b"data:") and line.strip() != b"data: [DONE]":
                if first is None:
                    first = time.time() - t0
    if i == 0:
        cold = first
    else:
        lat.append(first)
print(f"{tag} cold_ttft={cold:.4f}s  warm_p50={statistics.median(lat):.4f}s warm_mean={statistics.mean(lat):.4f}s n={len(lat)}")
open(f"/artifacts/ttft-{tag}.json", "w").write(json.dumps({"cold": cold, "warm": lat}))
PYEOF
  kill "$PID" 2>/dev/null; sleep 3; kill -9 "$PID" 2>/dev/null; sleep 5
}

run_bench off
run_bench on --constitution /etc/poc/constitution.md
log "TTFT DONE"
