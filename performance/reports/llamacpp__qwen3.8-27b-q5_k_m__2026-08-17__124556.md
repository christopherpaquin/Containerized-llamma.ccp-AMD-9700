# Performance report: 2026-08-17T124556-0400

- Model: `Qwen3.8-27B-Q5_K_M.gguf` (Q5_K - Medium)
- Engine: llama.cpp `b10438-9d57ce456`
- Configuration: ctx 131072, parallel 1, batch/ubatch 2048/1024, FA auto, KV q8_0/q8_0, spec draft-mtp depth 2

## Summary

- Prompt throughput: 317.63 tok/s
- Output throughput: 41.60 tok/s
- TTFT: 476.17 ms
- End-to-end latency: 785.83 ms
- Cache reuse: 99.80%
- MTP acceptance: 69.22%
- Peak VRAM: 24.73 GiB

Raw and normalized artifacts are in:

`performance/results/2026-08-17T124556-0400/`
