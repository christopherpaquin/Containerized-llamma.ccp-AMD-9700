# Performance report: 2026-08-15T210153-0400

- Model: `Qwen3.8-27B-Q4_K_M.gguf` (Q4_K - Medium)
- Engine: llama.cpp `b10438-9d57ce456`
- Configuration: ctx 65536, parallel 1, batch/ubatch 2048/1024, FA auto, KV q8_0/q8_0, spec draft-mtp depth 2

## Summary

- Prompt throughput: not measured
- Output throughput: not measured
- TTFT: 485.08 ms
- End-to-end latency: 784.95 ms
- Cache reuse: 99.67%
- MTP acceptance: not measured
- Peak VRAM: 19.42 GiB

Raw and normalized artifacts are in:

`performance/results/2026-08-15T210153-0400/`
