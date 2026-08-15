# Known upstream issues

Tracked here so "add guardrails instead of avoiding the risk" (the decision
made when choosing Phase-1 models) stays durable instead of being a
one-time verbal warning. Both Phase-1 profiles (`qwen38-thinking`,
`qwen36-daily`) are marked **experimental** in the README until the first
item below is resolved and re-verified.

| # | Issue | Filed | Status (as of 2026-08-15) | Relevance |
|---|---|---|---|---|
| 1 | [ggml-org/llama.cpp#27019](https://github.com/ggml-org/llama.cpp/issues/27019) — GGUF conversion mishandles `qwen3_5` hybrid linear-attention tensors (`ssm_conv1d` kernel dim, `in_proj_a/b` expansion) | 2026-08-13 | Open. Fix [PR #27132](https://github.com/ggml-org/llama.cpp/pull/27132) opened 2026-08-15, unmerged. | Both `Qwen3.6-27B` and `Qwen3.8-27B` use this architecture. A silently-wrong-but-not-crashing conversion is possible; this is exactly what `scripts/validate-model.sh`'s known-answer fixture is designed to catch. |
| 2 | [ggml-org/llama.cpp#26817](https://github.com/ggml-org/llama.cpp/issues/26817) — temp-0 tool-calling nondeterministic for hybrid Qwen3.6-A3B on Vulkan, flips with prompt-cache mode and across restarts | 2026-08-09 | Open. | Directly relevant to Cline/Aider agent-loop reliability. `scripts/validate-model.sh`'s tool-call determinism check exercises the same axes (restart, cache on/off) specifically to catch this on our HIP/ROCm backend, which has no reported coverage either way. |
| 3 | No ROCm/HIP-specific issues found for the `qwen3_5` architecture at all (searched `ggml-org/llama.cpp` issue tracker 2026-08-15) | — | N/A — absence of coverage, not a filed bug | We're likely among the first real-world testers of this architecture on this backend. Treat early behavior as unproven until `validate-model.sh` has passed cleanly a few times in practice. |

## What to do when #1 (the conversion bug) is fixed

1. Confirm PR #27132 merged and shipped in a `ghcr.io/ggml-org/llama.cpp`
   ROCm build newer than `server-rocm-b10438` (the currently pinned build —
   see `VERSIONS`).
2. Re-pin: resolve the new build's digest and update `VERSIONS` +
   `docker-compose.yaml` (keep them in sync — `scripts/verify-versions-pin.sh`
   enforces this).
3. Check whether `unsloth/Qwen3.8-27B-GGUF` / `unsloth/Qwen3.6-27B-GGUF`
   have been re-uploaded with a `lastModified` date after the fix landed
   (or reconvert from source yourself with the fixed converter). Re-pin the
   sha256 checksums in `VERSIONS` and `config/model-profiles.sh` to match.
4. `./scripts/deploy.sh qwen36-daily && ./scripts/deploy.sh qwen38-thinking`
   — let `validate-model.sh` run clean on both before removing the
   "experimental" label from the README.
