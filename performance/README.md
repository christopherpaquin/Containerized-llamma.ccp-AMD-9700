# Performance history

This directory is the durable index for evidence produced by
`scripts/benchmark.sh`. Native upstream output is preserved locally; compact
normalized JSON and Markdown reports are intended for Git.

## Commands

```bash
./scripts/benchmark.sh raw
./scripts/benchmark.sh server
./scripts/benchmark.sh cache
./scripts/benchmark.sh opencode
./scripts/benchmark.sh all
./scripts/benchmark.sh history
./scripts/benchmark.sh compare <run1> <run2>
```

Parallel-slot cache comparisons are explicit, reproducible runs:

```bash
CACHE_PARALLEL=1 ./scripts/benchmark.sh cache
CACHE_PARALLEL=2 ./scripts/benchmark.sh cache
CACHE_PARALLEL=4 ./scripts/benchmark.sh cache
```

The configured 65,536 tokens are divided among slots in this pinned build, so
cases too large for a slot are recorded as skipped rather than truncated.

`raw` gives the pinned image's native `llama-bench` exclusive GPU access.
`server` uses upstream SPEED-Bench from the pinned llama.cpp commit. `cache`
uses native metrics, slots, tokenization, and streaming progress with a small
assertion layer. `opencode` records safe hashes/counts and server evidence; it
never captures authorization headers or full prompts by default.

## Storage

- `results/<run-id>/metadata.json` — complete reproducibility metadata.
- `results/<run-id>/normalized.json` — stable, engine-neutral summary.
- `reports/<engine>__<model>__<date>__<time>.md` — concise findings.
- `comparisons/` — generated historical comparisons.

Run IDs use local time with the numeric UTC offset. Differences below 3% are
labelled noise. See [the detailed assessment](../docs/BENCHMARKING.md).

## Current recommendation

The default deployment is now Qwen3.8-27B **UD-Q6_K at 128K context**
(`qwen38-ud-q6k-128k`): one slot, batch/ubatch 2048/1024, Flash Attention
`auto`, Q8_0 K/V, MTP depth 2, sampling per the model's own card
(temperature 1.0, top_k 20, top_p 0.95, min_p 0.0). Chosen over the prior
default (`qwen38-q5-128k`, Q5_K_M) for better weight fidelity
(imatrix-calibrated) at the user's explicit request to prioritize output
quality over raw speed, provided speed stays usable. It trades ~10-20%
throughput and a lower MTP draft-acceptance rate (53.6% vs. 69.2% -- a
real quantization/speculative-decoding interaction, not a regression) for
that fidelity, with VRAM (26.48GiB / 30.2GiB) and thermals (97°C peak,
essentially unchanged from Q5_K_M) still comfortable. See the
[2026-09-05 UD-Q6_K findings](../docs/BENCHMARKING.md#2026-09-05-findings--ud-q6_k-at-128k-qwen38-ud-q6k-128k-now-default)
for the full comparison. `qwen38-q5-128k` remains the faster/lower-VRAM
fallback at the same 128K context if throughput becomes the priority again
(see the
[2026-08-17 findings](../docs/BENCHMARKING.md#2026-08-17-findings--q5_k_m-at-128k-qwen38-q5-128k)),
and `qwen38-thinking` (Q4_K_M/65K) remains the lowest-VRAM,
lowest-thermal-load fallback; see the
[2026-08-15 findings](../docs/BENCHMARKING.md#2026-08-15-findings).
