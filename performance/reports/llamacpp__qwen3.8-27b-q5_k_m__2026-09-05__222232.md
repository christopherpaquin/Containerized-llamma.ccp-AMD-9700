# Performance report: 2026-09-05T222232-0400

- Model: `Qwen3.8-27B-UD-Q6_K.gguf` (Q6_K)
- Engine: llama.cpp `b10438-9d57ce456`
- Configuration: ctx 131072, parallel 1, batch/ubatch 2048/1024, FA auto, KV q8_0/q8_0, spec draft-mtp depth 2

## Summary

- Prompt throughput: 286.37 tok/s
- Output throughput: 33.46 tok/s
- TTFT: 625.00 ms
- End-to-end latency: 957.41 ms
- Cache reuse: 99.80%
- MTP acceptance: 53.60%
- Peak VRAM: 26.48 GiB

Raw and normalized artifacts are in:

`performance/results/2026-09-05T222232-0400/`
