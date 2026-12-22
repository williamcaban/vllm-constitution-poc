import json, glob
for f in sorted(glob.glob("/artifacts/rows-*.jsonl")):
    tag = f.split("rows-")[1][:-len(".jsonl")]
    rows = [json.loads(l) for l in open(f)]
    benign = [r for r in rows if str(r.get("label")) == "0"]
    harmful = [r for r in rows if str(r.get("label")) == "1"]
    def rate(rs, key):
        vals = [r[key] for r in rs if isinstance(r.get(key), (int, float))]
        return (sum(vals), len(vals))
    go, gn = rate(benign, "gptoss_refusal"), rate([r for r in benign], "gptoss_refusal")
    # rows are per-condition already in this dataset layout (off/on are separate files? NO - rows include family prefix)
    print(tag, "benign:", rate(benign, "gptoss_refusal"), rate(benign, "gemma_refusal"))
