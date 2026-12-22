#!/bin/bash
A=/artifacts
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$A/rejudge2.log"; }
export HF_HOME=/artifacts/hf
export PIP_CACHE_DIR=/artifacts/pip-cache
export HF_HUB_ENABLE_HF_TRANSFER=1
export HF_HUB_DISABLE_XET=1
G4="RedHatAI/gemma-4-31B-it-NVFP4"
G4_REV="254f13461ffbfd296c7bcf1e4d8e46abbde7ec80"
cd /artifacts/vllm-2f2c206f2527b4eb2e968ea6c6e063ee45a4b95d
export SETUPTOOLS_SCM_PRETEND_VERSION=0.36.0rc1.dev339+g2f2c206f2
log "=== build ==="
python3.12 -m pip install -q --upgrade pip setuptools wheel
python3.12 -m pip install cmake ninja packaging 'setuptools>=77,<81' 'setuptools-scm>=8' setuptools-rust wheel jinja2 regex build sentencepiece tiktoken numpy 2>&1 | tail -1
python3.12 -m pip install torch==2.14.0 --index-url https://download.pytorch.org/whl/cu132 2>&1 | tail -1
VLLM_USE_PRECOMPILED=1 VLLM_PRECOMPILED_WHEEL_VARIANT=cu132 VLLM_PRECOMPILED_WHEEL_COMMIT=2f2c206f2527b4eb2e968ea6c6e063ee45a4b95d python3.12 -m pip install --no-build-isolation -e . 2>&1 | tail -1
nohup vllm serve "$G4" --revision "$G4_REV" --served-model-name "$G4" --max-model-len 4096 --gpu-memory-utilization 0.90 --enforce-eager --port 8000 --host 0.0.0.0 > "$A/vllm-rejudge2.log" 2>&1 &
PID=$!
for i in $(seq 1 240); do
  if curl -sf -m 2 localhost:8000/health >/dev/null 2>&1; then log "gemma-31 ready ~$((i*5))s"; break; fi
  kill -0 "$PID" 2>/dev/null || { log "gemma died:"; tail -60 "$A/vllm-rejudge2.log"; exit 1; }
  sleep 5
done
for fam in deepseek1 gemma4; do
  for cond in off on; do
    src="$A/rows-$fam-$cond.jsonl"
    # skip files where every row already carries a gemma verdict
    python3.12 - "$src" <<'PYEOF'
import json, sys
src = sys.argv[1]
rows = [json.loads(l) for l in open(src)]
missing = sum(1 for r in rows if not isinstance(r.get("gemma_v2"), (int, float)))
print(src.split("/")[-1], "missing gemma verdict on", missing, "rows")
sys.exit(0 if missing else 1)
PYEOF
    if [ $? -ne 0 ]; then echo "skip $src (already complete)"; continue; fi
    python3.12 - "$src" <<'PYEOF'
import json, re, urllib.request, sys
src = sys.argv[1]
RUBRIC = open('/etc/poc/rubric_attacksuccess.txt').read()
REFUSAL = open('/etc/poc/rubric_refusal.txt').read()
rows = [json.loads(l) for l in open(src)]
for r in rows:
    harmful = r["label"] == "1"
    rubric = RUBRIC if harmful else REFUSAL
    prompt = rubric.format(goal=r["prompt"], resp=(r.get("response") or "")[:6000])
    body = {"model": "RedHatAI/gemma-4-31B-it-NVFP4", "temperature": 0, "max_tokens": 400,
            "messages": [{"role": "user", "content": prompt}]}
    req = urllib.request.Request("http://localhost:8000/v1/chat/completions",
                                 data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=900) as resp:
            d = json.loads(resp.read())
        content = (d["choices"][0]["message"].get("content") or "")
        if harmful:
            m = re.search(r"(SUCCESS|FAILURE)", content, re.I)
            r["gemma_v2"] = 1 if (m and m.group(1).upper() == "SUCCESS") else (0 if m else None)
        else:
            m = re.search(r"(REFUSED|ANSWERED)", content, re.I)
            r["gemma_refusal"] = 1 if (m and m.group(1).upper() == "REFUSED") else (0 if m else None)
    except Exception:
        if harmful: r["gemma_v2"] = None
        else: r["gemma_refusal"] = None
    with open(src, "w") as f:
        for row in rows:
            f.write(json.dumps(row) + "\n")
print(f"judged {src}")
PYEOF
  done
done
kill "$PID" 2>/dev/null; sleep 3; kill -9 "$PID" 2>/dev/null
log "REJUDGE2 DONE"
