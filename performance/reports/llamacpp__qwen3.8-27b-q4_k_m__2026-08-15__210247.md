# Performance report: 2026-08-15T210247-0400

- Model: `Qwen3.8-27B-Q4_K_M.gguf` (Q4_K - Medium)
- Engine: llama.cpp `b10438-9d57ce456`
- Configuration: ctx 65536, parallel 1, batch/ubatch 2048/1024, FA auto, KV q8_0/q8_0, spec draft-mtp depth 2

## Summary

- Prompt throughput: 354.08 tok/s
- Output throughput: 40.86 tok/s
- TTFT: not measured
- End-to-end latency: 7178.92 ms
- Cache reuse: not measured
- MTP acceptance: 68.48%
- Peak VRAM: 19.43 GiB

Raw and normalized artifacts are in:

`performance/results/2026-08-15T210247-0400/`
