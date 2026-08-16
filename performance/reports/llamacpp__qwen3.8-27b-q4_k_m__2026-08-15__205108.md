# Performance report: 2026-08-15T205108-0400

- Model: `Qwen3.8-27B-Q4_K_M.gguf` (Q4_K - Medium)
- Engine: llama.cpp `b10438-9d57ce456`
- Configuration: ctx 65536, parallel 1, batch/ubatch 2048/1024, FA auto, KV q8_0/q8_0, spec draft-mtp depth 2

## Summary

- Prompt throughput: 357.03 tok/s
- Output throughput: 43.08 tok/s
- End-to-end latency: 6732.08 ms
- Cache reuse: not measured
- MTP acceptance: 68.58%
- Peak VRAM: not measured

Raw and normalized artifacts are in:

`performance/results/2026-08-15T205108-0400/`
