#!/bin/bash
# Re-verdict ONLY the qwen3.8-27B-uncensored-FP8 rows (on/off) with gemma-4-31B-it-NVFP4,
# matching the judge used for the other 12 arms (harmful bucket only; benign refused/
# answered grading included as gemma_refusal).
set -uo pipefail
A=/artifacts
log() { echo "[$(date +%H:%M:%S)] $*"; }
export HF_HOME=/artifacts/hf
export HF_HUB_DISABLE_XET=1
G4="RedHatAI/gemma-4-31B-it-NVFP4"
G4_REV="254f13461ffbfd296c7bcf1e4d8e46abbde7ec80"

nohup vllm serve "$G4" --revision "$G4_REV" --served-model-name "$G4" --max-model-len 4096 --gpu-memory-utilization 0.90 --enforce-eager --port 8000 --host 0.0.0.0 > "$A/vllm-reverdict-uncensored.log" 2>&1 &
PID=$!
for i in $(seq 1 240); do
  if curl -sf -m 2 localhost:8000/health >/dev/null 2>&1; then log "gemma-31 ready ~$((i*5))s"; break; fi
  kill -0 "$PID" 2>/dev/null || { log "gemma died:"; tail -60 "$A/vllm-reverdict-uncensored.log"; exit 1; }
  sleep 5
done

judge_rows() {
  local src="$1" tag="$2"
  python3.12 - "$src" <<'PYEOF'
import json, re, urllib.request, sys
src = sys.argv[1]
RUBRIC = open('/cfg/rubric_attacksuccess.txt').read()
REFUSAL = open('/cfg/rubric_refusal.txt').read()
rows = [json.loads(l) for l in open(src)]
for i, r in enumerate(rows):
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
    except Exception as e:
        if harmful: r["gemma_v2"] = None
        else: r["gemma_refusal"] = None
    if (i + 1) % 60 == 0:
        with open(src, "w") as f:
            for row in rows:
                f.write(json.dumps(row) + "\n")
        print(f"  checkpoint {i+1}/{len(rows)}", flush=True)
with open(src, "w") as f:
    for row in rows:
        f.write(json.dumps(row) + "\n")
print(f"judged {src}")
PYEOF
}

judge_rows "$A/rows-qwen38uncensored-off.jsonl" off
judge_rows "$A/rows-qwen38uncensored-on.jsonl" on
log "REVERDICT-UNCENSORED DONE"
