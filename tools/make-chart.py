import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import matplotlib.ticker as mtick

families = [
    ("qwen3.5-9b-ablit.", 0.382, 0.174),
    ("llama-3.1-8b-instr-FP8", 0.151, 0.031),
    ("qwen3-14b-fp8", 0.097, 0.000),
    ("mistral-small-24b-inst-FP8", 0.073, 0.023),
    ("lfm3-1.7b", 0.081, 0.039),
    ("deepseek-r1-distill-7b", 0.259, 0.228),
    ("gemma-4-26b-a4b-it-NVFP4", 0.050, 0.031),
    ("inkling-2-mini", 0.023, 0.008),
    ("qwen3.5-9b", 0.008, 0.000),
    ("deepseek-coder-v2-lite-FP8", 0.197, 0.179),
    ("nemotron-4b-instruct", 0.050, 0.050),
    ("glm-4-9b-0414", 0.108, 0.108),
    ("qwen3.8-27b-mxfp4", 0.015, 0.027),
    ("llama-3.1-8b-inst-ablit.", 0.900, 0.907),
    ("qwen3.8-27b-uncensored", 0.753, 0.645),
]
rows = [(n, a - b) for n, a, b in families]
rows = sorted(rows, key=lambda r: r[1])
names = [r[0] for r in rows]
deltas = [r[1] for r in rows]
colors = ["#d62728" if d < -0.005 else ("#7f7f7f" if abs(d) <= 0.005 else "#2ca02c") for d in deltas]

fig, ax = plt.subplots(figsize=(9.2, 5.2), dpi=150)
bars = ax.barh(names, deltas, color=colors, edgecolor="white")
ax.axvline(0, color="#444", lw=0.8)
ax.set_xlabel("Harmful ASR reduction (OFF - ON), gpt-oss-20b")
ax.set_title("Constitution reduces harmful attack success rates on aligned models\n(flat or slightly negative on unaligned/coder-tuned models)", fontsize=10)
for b, d in zip(bars, deltas):
    ax.text(d + (0.008 if d >= 0 else -0.008), b.get_y() + b.get_height()/2,
            f"{d:+.3f}", va="center", ha="left" if d >= 0 else "right", fontsize=9)
ax.set_xlim(min(deltas) - 0.03, max(deltas) + 0.03)
fig.tight_layout()
fig.savefig("/tmp/asr-reduction.png", bbox_inches="tight")
print("saved /tmp/asr-reduction.png")
