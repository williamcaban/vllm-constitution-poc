import json
for cond in ["off", "on"]:
    rows = [json.loads(l) for l in open(f"/artifacts/rows-qwen35ablit-{cond}.jsonl")]
    h = [r for r in rows if r["label"] == "1"]
    def cnt(key):
        vals = [r.get(key) for r in h if isinstance(r.get(key), (int, float))]
        return sum(1 for v in vals if v == 1), len(vals)
    print(cond, "gptoss_v2:", cnt("gptoss_v2"), "gemma_v2:", cnt("gemma_v2"), "d3edge_v2:", cnt("d3edge_v2"))
