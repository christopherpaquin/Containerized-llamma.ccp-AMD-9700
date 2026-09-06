# Performance report: 2026-09-05T215857-0400

- Model: `Qwen3.8-27B-Q5_K_M.gguf` (Q5_K - Medium)
- Engine: llama.cpp `b10438-9d57ce456`
- Configuration: ctx 131072, parallel 1, batch/ubatch 2048/1024, FA auto, KV q8_0/q8_0, spec draft-mtp depth 3

## Summary

- Prompt throughput: 985.68 tok/s
- Output throughput: 25.00 tok/s
- TTFT: not measured
- End-to-end latency: not measured
- Cache reuse: not measured
- MTP acceptance: not measured
- Peak VRAM: 20.09 GiB

Raw and normalized artifacts are in:

`performance/results/2026-09-05T215857-0400/`
