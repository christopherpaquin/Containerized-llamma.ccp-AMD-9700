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

For the Qwen3.8 27B Q4_K_M coding deployment, use one 65K slot,
batch/ubatch 2048/1024, Flash Attention `auto`, Q8_0 K/V, MTP depth 2, and
temperature 0.6. The evidence and thermal caveats are summarized in the
[benchmarking guide](../docs/BENCHMARKING.md#2026-08-15-findings).
