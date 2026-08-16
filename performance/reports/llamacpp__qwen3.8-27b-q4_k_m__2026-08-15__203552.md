# Performance report: 2026-08-15T203552-0400

- Model: `Qwen3.8-27B-Q4_K_M.gguf` (Q4_K - Medium)
- Engine: llama.cpp `b10438-9d57ce456`
- Configuration: ctx 65536, parallel 1, batch/ubatch 2048/1024, FA auto, KV q8_0/q8_0, spec draft-mtp depth 2

## Summary

⚠️ The first cache run reused a shared prefix between nominally cold sizes.
Exact-prefix and multi-turn measurements are valid; use the subsequent rerun
for cold/miss comparisons.

- Prompt throughput: not measured
- Output throughput: not measured
- End-to-end latency: not measured
- Cache reuse: 99.80%
- MTP acceptance: not measured
- Peak VRAM: not measured

Raw and normalized artifacts are in:

`performance/results/2026-08-15T203552-0400/`
