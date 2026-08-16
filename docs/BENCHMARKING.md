# Benchmarking and prompt-cache diagnostics

This repository follows an upstream-first rule: use llama.cpp's benchmark
engine, server benchmark client, metrics, and slot APIs before adding local
logic. Native output is retained; local code only orchestrates tools and fills
the OpenCode/cache-regression gaps those tools cannot observe.

## Tooling assessment

| Requirement | Existing tool | Upstream? | Suitable? | Remaining gap |
|---|---|---:|---:|---|
| Raw prompt tok/s | `llama-bench` (`/app/llama bench`) | Yes | Yes | None |
| Raw generation tok/s | `llama-bench` | Yes | Yes | Sampling/tokenization are intentionally excluded |
| Raw parameter sweeps | `llama-bench` | Yes | Yes | None: batch, ubatch, KV, FA, depth, GPU layers, repetitions and JSON are native |
| Server prefill/decode | SPEED-Bench | Yes | Yes | Server must be configured/restarted separately |
| End-to-end API latency | SPEED-Bench | Yes | Yes | It reports request latency, not streamed first-byte TTFT |
| MTP acceptance | SPEED-Bench and `/metrics` | Yes | Yes | None |
| Slot inspection | `/slots` | Yes | Yes | Point-in-time data must be correlated with a request |
| Prompt cache reuse | `/slots`, `/metrics`, streamed `prompt_progress` | Yes | Mostly | A small deterministic sequence is needed to classify cold/hit/miss behavior |
| Slot persistence | `/slots/{id}?action=save|restore|erase` | Yes | Yes | Requires `--slot-save-path`; not needed for ordinary in-memory reuse |
| OpenCode cache behavior | server logs/metrics plus OpenCode diagnostics | Partial | Partial | Tokenized LCP across real consecutive OpenCode requests is not emitted as a historical record |
| Historical comparison | native JSON/JSONL plus SPEED-Bench JSON | Yes | Mostly | Thin manifest/index normalization for the dashboard |
| Dashboard integration | management portal on `scar.lab:8088` | Local | Pending | Portal is a separate deployment; it should consume stored summaries only |

## Existing tools evaluated

### llama-bench — selected for raw inference

Upstream: <https://github.com/ggml-org/llama.cpp/tree/master/tools/llama-bench>

The pinned image exposes the tool through `/app/llama bench`. It measures
prompt processing (`pp`), generation (`tg`), and combined prompt/generation
(`pg`) with native multi-value sweeps and repetitions. JSON includes build,
CPU/GPU/backend, model metadata, batch/ubatch, K/V types, GPU layers, FA,
prompt/generation sizes, average throughput, standard deviation, and each
repetition. Model load time, HTTP latency, tokenization, and sampling time are
outside its measurement scope.

### SPEED-Bench — selected for server/speculative performance

Upstream: <https://github.com/ggml-org/llama.cpp/tree/master/tools/server/bench/speed-bench>

The pinned source revision contains `speed_bench.py` and
`speed_bench_compare.py`. It drives the OpenAI-compatible API with qualitative
categories or fixed 1K–32K input-length datasets. Its JSON records per-request
server prefill/decode rates, client-observed end-to-end latency, and speculative
draft acceptance. It does not report streamed first-token arrival and is not a
cache correctness test.

### llama-server metrics and slots — selected for cache diagnostics

Upstream: <https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md>

The pinned server exposes exact cumulative counters for processed and cached
prompt tokens, prompt/generation seconds, request queue/processing state,
decode concurrency, and MTP drafted/accepted tokens. `/slots` additionally
reports `id`, `n_prompt_tokens`, `n_prompt_tokens_processed`, and
`n_prompt_tokens_cache`. These are authoritative evidence and take precedence
over latency-based inference. Native streamed requests can also ask for
`return_progress`, whose `prompt_progress` contains `total`, `cache`,
`processed`, and `time_ms`.

### Slot save/restore — available, not a replacement for automatic reuse

The save/restore/erase endpoints report exact token and byte counts, but are
for explicit persistence. Ordinary append-only OpenCode turns should reuse the
in-memory prompt cache without an external cache manager. Persistence is useful
for controlled validation and future session restore, not as a workaround for
unstable request prefixes.

## Current upstream cache-risk assessment

- Issue [#22942](https://github.com/ggml-org/llama.cpp/issues/22942) described
  multi-slot cache locality. PR
  [#24190](https://github.com/ggml-org/llama.cpp/pull/24190) merged on 2026-06-09;
  the pinned 2026-08-14 build contains it. `parallel=1` remains the simplest
  deterministic single-user policy and gives each slot the full configured
  65K context.
- Issue [#19794](https://github.com/ggml-org/llama.cpp/issues/19794) covers
  hybrid Qwen checkpoint invalidation and was closed stale, not fixed. Reports
  specifically observed that `parallel=1` avoided the concurrent-call failure.
- Issue [#22746](https://github.com/ggml-org/llama.cpp/issues/22746) directly
  involves Qwen3.6 plus OpenCode and recurrent-state reprocessing. Some fixes
  landed, but the recurrent shrink/expand PR
  [#24785](https://github.com/ggml-org/llama.cpp/pull/24785) is still open as of
  2026-08-15. The pinned build therefore cannot be assumed fully fixed; the
  direct append-only cache regression test is required for Qwen3.8.

## Architecture

```text
scripts/benchmark.sh
├── raw       → pinned `/app/llama bench` JSON
├── server    → pinned-revision upstream SPEED-Bench JSON
├── cache     → /metrics + /slots + return_progress, minimal assertions
├── opencode  → safe metadata/log correlation; bodies off by default
└── all       → the four stages plus an environment manifest
```

Generated native output and the small environment manifest belong under
`performance/results/<run-id>/`. No benchmark changes the recorded
known-good deployment. Configuration sweeps that require server restarts must
be scheduled during an exclusive idle window; concurrent OpenCode traffic
invalidates performance measurements.

`scripts/benchmark.sh history` lists normalized runs. `compare <run1> <run2>`
writes an engine-neutral JSON comparison under `performance/comparisons/`,
including absolute and relative changes; changes below 3% are labelled noise.
This same normalized schema can represent future vLLM results without forcing
llama.cpp-only concepts into the common metadata.

## 2026-08-15 findings

The selected production configuration is 65,536 context, one slot,
batch/ubatch 2048/1024, Flash Attention `auto`, Q8_0 K/V, and native MTP depth
2. The exact GGUF and pinned build support MTP: server initialization finds
the model's `blk.64.nextn` tensors, and SPEED-Bench/native metrics measured
68.48% accepted draft tokens (441/644). The server coding run produced 354.08
prompt tok/s, 40.86 output tok/s, and 7.179 s average end-to-end latency. Native
`llama-bench` measured 1,037.52 prompt tok/s and 27.41 generation tok/s at the
selected batch/ubatch; raw generation intentionally excludes MTP/server work.

Direct cache validation is healthy. A repeatable cold/warm run measured zero
cached tokens for fresh 4K and 8K prefixes, then 99.57% and 99.78% reuse for
append-only follow-ups. Streamed TTFT dropped from 3,492 ms cold to 485 ms warm.
The full earlier 4K/8K/16K/32K run reached 99.95% reuse at 32K. Parallel 2 and
4 retained correct reuse for sizes that fit, but divide the configured context
per slot; one slot is recommended for a single interactive OpenCode user.

The real OpenCode two-turn run preserved reusable token prefixes. Its observed
warm steps reused 78.10%, 89.14%, and 99.89% as the agent completed tool work
and continued the conversation. This does not prove that every OpenCode tool
schema/history transformation is append-only, so the `opencode` suite remains
the regression check after client or llama.cpp upgrades.

Telemetry recorded 19.43 GiB peak VRAM in both cache and server workloads.
Server benchmarking averaged 67.4% GPU utilization, 41.9% memory activity,
222 W, and peaked at 85°C junction. A longer cache stress run peaked at 99°C;
cooling and sustained thermals should be checked before pursuing additional
VRAM allocation. Larger batches and F16 KV did not deliver a material (>3%)
gain, so unused VRAM is currently headroom rather than a performance target.

Flash Attention `off` is invalid with the selected Q8_0 V cache in this build.
Explicit `on` was not faster than `auto`. Contexts of 96K and 128K remain
practical candidates only with one slot and a dedicated stability run; they
were deliberately not promoted because the optimized 65K configuration has
not demonstrated a workload need for them.
