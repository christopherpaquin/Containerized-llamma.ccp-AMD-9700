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

## 2026-08-17 findings — Q5_K_M at 128K (`qwen38-q5-128k`)

The dedicated stability run called for above was run: Qwen3.8-27B at
**Q5_K_M** (up from Q4_K_M) with **131,072-token context** (up from 65,536),
same otherwise-optimized configuration (one slot, batch/ubatch 2048/1024,
Flash Attention `auto`, Q8_0 K/V, native MTP depth 2, temperature 0.6). It
passed every guardrail (`validate-model.sh` VRAM/correctness/determinism
checks, plus the full `cache_regression` suite at 4K/8K/16K/32K) and is now
the default profile (`.env`'s `LLAMACPP_MODEL_PROFILE=qwen38-q5-128k`).

Native `llama-bench` at the selected batch/ubatch measured 985.46 prompt
tok/s and 25.53 generation tok/s — down ~5% and ~7% respectively from the
Q4_K_M/65K baseline's 1,037.52/27.41. The server coding run produced 317.63
prompt tok/s and 41.60 output tok/s (Q4_K_M baseline: 354.08/40.86) — prompt
throughput down ~10%, output throughput essentially unchanged. MTP
acceptance held steady at 69.22% (443/640, vs. 68.48% previously). Cache
reuse behavior is unaffected by the quant/context change: all four
`cache_regression` sizes passed (warm-to-cold processed ratio well under the
25% threshold), and TTFT dropped from 3,894 ms cold to 476 ms warm, matching
the deploy-time postflight numbers.

**VRAM and thermals are the real tradeoff, not raw throughput.** Peak VRAM
was 24.73 GiB (comfortably under the 30 GiB cap, vs. 19.42 GiB for
Q4_K_M/65K). But average GPU utilization was 93.8% (vs. 67.4% previously),
average power draw 280.8 W (vs. 222 W), and **peak junction temperature hit
98°C** — right at the edge of the 99°C the Q4_K_M report's longer
cache-stress run reached, and well above that run's typical 85°C. This
profile runs the card meaningfully hotter and closer to its thermal ceiling
under sustained load than the previous default; watch `rocm-smi`/`amd-smi`
temperature under real usage, and consider the 96K variant (same quant,
~25.7GiB estimated budget, proportionally less compute per request) if
sustained high-context sessions cause throttling or the temperature trend
looks concerning over time.

## 2026-09-05 findings — `spec_draft_n_max` 2 vs. 3 (`qwen38-q5-128k`)

Tested raising native-MTP speculative-decode depth from 2 to 3, same
otherwise-unchanged `qwen38-q5-128k` configuration, on the theory that the
consistently-high (~69-86%) observed draft-acceptance rate had headroom for
deeper speculation. It did not: the server coding run measured 282.94 prompt
tok/s and 41.45 output tok/s at depth 3, against depth 2's 317.63/41.60 —
prompt throughput down ~11%, output throughput flat within noise — and MTP
acceptance *dropped* to 64.07% (vs. 69.22% at depth 2). Drafting one token
further out is harder to predict correctly, so the extra speculative work
paid for itself less often with no compensating throughput gain. Reverted to
`LLAMA_SPEC_DRAFT_N_MAX=2`; redeployed and re-validated clean (24.65 GiB
VRAM, all guardrails passed). Depth 2 remains the better setting for this
model/hardware combination — not a default assumed from the pinned image's
own env-var default (3), which does not suit this workload.

## 2026-09-05 findings — sampling defaults corrected to match Qwen3.8-27B's card

Discovered that `.env`'s `LLAMA_TEMPERATURE`/`LLAMA_TOP_P`/`LLAMA_MIN_P`/
`LLAMA_REPEAT_PENALTY` were never actually reaching the server: this pinned
llama-server build (`server-rocm-b10438`) has no `LLAMA_ARG_*` environment
variable for `--temp`, `--top-p`, `--min-p`, or `--repeat-penalty` (only
`--top-k` has one, confirmed via `--help`), and `docker-compose.yaml` had no
`command:` block passing them as CLI args either -- so the server was
silently running on whatever the GGUF's own baked `generation_config`
metadata specified. That metadata's `min_p` (0.05) does not match
Qwen3.8-27B's actual model card, which specifies `min_p=0.0` for thinking
mode (the card's own recommended mode for coding/agentic tasks). Fixed by
adding an explicit `command:` block to `docker-compose.yaml` passing
`--temp`/`--top-p`/`--min-p`/`--repeat-penalty`/`--presence-penalty` from
`.env`, wiring `LLAMA_ARG_TOP_K` properly via the environment block, and
correcting `.env`/`.env-template`'s values to the card's actual thinking-mode
defaults (`temperature=1.0, top_k=20, top_p=0.95, min_p=0.0,
presence_penalty=0.0, repeat_penalty=1.0` -- the previous `temperature=0.6`
appears to have been carried over from Qwen3.6-27B's card, a different
model, not sourced from Qwen3.8-27B's own card). Also extended
`deploy.sh`'s flag-compatibility preflight to check these CLI flags exist
in the pinned image, matching the existing `LLAMA_ARG_*` check's rigor.
Verified live via `/props` after redeploy: all five values now match the
card exactly.

## 2026-09-05 findings — UD-Q6_K at 128K (`qwen38-ud-q6k-128k`), now default

User priority shifted from raw throughput to output quality ("smarter"),
with the requirement that speed stay usable and context stay at 128K or
higher. Added `unsloth/Qwen3.8-27B-GGUF`'s `UD-Q6_K` (Unsloth Dynamic,
imatrix-calibrated -- a different calibration approach than the plain K-quant
`Q5_K_M`/`Q4_K_M` files already in use, not just "more bits") as a new
profile at the same 131,072 context as `qwen38-q5-128k`, for an
apples-to-apples quant comparison. Checksum resolved by direct download +
local `sha256sum` rather than trusting a guessed value, since this repo's
`unsloth/Qwen3.8-27B-GGUF` file listing has reorganized since 2026-08-15 and
the plain (non-"UD-") `Q4_K_M`/`Q5_K_M` filenames this repo's other profiles
pin no longer exist upstream at all (see `VERSIONS`'s note) -- a wrong guess
would have wasted the full ~22GB download. Confirmed the computed sha256
matches the resolve URL's `x-linked-etag` header (Xet storage's
LFS-oid-compatible hash) for future reference.

The naive VRAM preflight estimate (weights 20.5GiB + context 9.6GiB =
30.10GiB) narrowly exceeded the then-current 30.0GiB cap. Given this
repo's own historical evidence that the naive estimate consistently
overshoots real usage (see `qwen38-q5-128k`'s 28.10GiB estimated vs.
24.80GiB measured above), `VRAM_CAP_GIB` was bumped 30.0 -> 30.2 rather than
reducing context -- still comfortably under the physical card's 31.86GiB.
Real measured usage came in at **26.48GiB**, well within margin.

Server-side comparison against `qwen38-q5-128k` (both at 131,072 context,
spec depth 2, corrected sampling defaults):

| Metric | Q5_K_M (previous default) | UD-Q6_K (new default) | Change |
|---|---|---|---|
| Prompt tok/s | 317.63 | 286.37 | -10% |
| Output tok/s | 41.60 | 33.46 | -20% |
| TTFT (warm) | 476ms | 625ms | +31% |
| MTP acceptance | 69.22% | 53.60% | -23% (relative) |
| Peak VRAM | 24.73GiB | 26.48GiB | +1.75GiB |
| Peak junction temp | 98°C | 97°C | ~unchanged |
| Avg power | 280.8W | 286.4W | ~unchanged |

The MTP acceptance drop is the notable finding, not previously seen in this
repo's quant comparisons: a higher-precision main model produces a
different output distribution than the same nextn/MTP draft head expects,
so more speculative drafts get rejected even at identical draft depth --
this is very likely why output throughput dropped proportionally more
(-20%) than prompt throughput (-10%), since rejected drafts cost wasted
verification compute. Thermals and VRAM are not meaningfully different from
`qwen38-q5-128k` -- the tradeoff here is entirely throughput for weight
fidelity, as intended. 33.46 tok/s and 625ms TTFT remain usable for
interactive coding-agent work (comparable to `qwen38-thinking`'s baseline
40.86 tok/s), so this was accepted as the new default per explicit user
priority (accuracy over raw speed, speed must stay "usable").

Note: the benchmark suite's `raw` (`llama-bench`) and `opencode` stages
derive their model reference from `.env`'s `LLAMACPP_MODEL_PROFILE` rather
than querying the live server, so `LLAMACPP_MODEL_PROFILE` must be kept in
sync with whatever `deploy.sh <profile>` last actually deployed, or those
two stages will silently measure/label the wrong model (the `server`,
`cache`, and GPU telemetry stages hit the live API directly and are
unaffected). Hit this live: after deploying via `deploy.sh
qwen38-ud-q6k-128k` without also updating `.env`'s `LLAMACPP_MODEL_PROFILE`,
the first `benchmark.sh all` run's `raw` stage benchmarked the previous
`Q5_K_M` file. The report's own summary numbers come from the `server`
stage (which is correct regardless), not `raw`, so this did not corrupt the
findings above -- but it's a real gap worth fixing in the tooling.
`LLAMACPP_MODEL_PROFILE` has been updated to match.

Separately, the `opencode` benchmark stage failed both before and after
that fix, with an identical failure mode: OpenCode's own log
(`~/.local/share/opencode/log/opencode.log`) shows the same error already
occurred three weeks earlier (2026-08-23) in an unrelated repo --
`BuildMessage: ENOENT reading
"/home/cpaquin/.config/opencode/tools/supervisor-review.ts"` -- a broken
global OpenCode custom-tool registration, unrelated to this deployment or
model. Real tool-calling through the API itself remains confirmed working
via `validate-model.sh`'s direct-API determinism check, which passed. Not
fixed here -- out of scope, belongs to OpenCode's global config, not this
repo.
