# Phase 2: scaling to Qwen3-Coder-Next (80B MoE)

Not deployed yet. This documents the plan and ships a guarded draft script
(`phase2/deploy-qwen3-coder-next.sh`) that refuses to run against current
hardware — see "Why this stays a draft" below.

## What changes vs. Phase 1

Phase 1 runs a **dense** ~27.8B-parameter model entirely in VRAM.
`Qwen3-Coder-Next` is a **Mixture-of-Experts** model: 79.67B total
parameters, but only ~3B active per token (512 experts, a small subset
routed per token). At Q4_K_M quantization the full weight file is
**~45.2GiB** (verified via HuggingFace: `unsloth/Qwen3-Coder-Next-GGUF`,
`Qwen3-Coder-Next-Q4_K_M.gguf`, 48,528,320,544 bytes) — well past the
23.9GiB practical VRAM ceiling even before this repo's current 32GB
physical VRAM limit.

## `-ngl` partial offload: what actually unblocks this

llama.cpp's `-ngl` (`--n-gpu-layers` / `LLAMA_ARG_N_GPU_LAYERS`) flag
doesn't require all layers to fit in VRAM. Layers beyond what `-ngl`
specifies stay resident in **system RAM** and run on CPU; llama.cpp handles
the split transparently at inference time. This is why this repo's own
opening request framed Phase 2 as unblocked by "add[ing] more system RAM"
— that framing is correct. **A second GPU is not required.** More VRAM
would still help (a larger offloaded fraction runs faster, since GPU
compute vastly outpaces CPU for the same layer), but it's an optimization,
not a prerequisite, the way it would be for a model that has to fit
entirely in VRAM.

Concretely, once there's enough system RAM to hold the fraction of ~45GiB
that doesn't fit in the current 23.9GiB VRAM cap (roughly 22–25GiB
depending on how much VRAM the `-ngl` split leaves offloaded), Phase 2
becomes viable without any hardware change beyond RAM.

## Why MoE keeps the CPU-fallback penalty low

A dense 80B model with layers on CPU would be brutally slow — every token
touches every parameter, so any fraction of the model running on CPU
directly taxes every single forward pass. `Qwen3-Coder-Next`'s MoE routing
only activates ~3B parameters per token (its total-to-active ratio is
roughly 27:1). If the *unloaded* experts happen to be the ones a given
token doesn't route to, the CPU-fallback cost for that token is small; over
many tokens, only a fraction of forward passes pay the CPU-memory-bandwidth
penalty at all, rather than every pass paying it uniformly the way a dense
model would. This is the core reason MoE + partial offload is a
practically viable pattern for a home-desktop setup, where a dense model
this size would not be.

## Why this stays a draft, not a live deployment

- Not validated on this hardware — no VRAM/RAM split has been measured for
  real.
- No `-c`/`-ngl`/thread-count tuning has been empirically tested; the
  values in the draft script (`-c 16384`, conservative thread count) are
  starting points from the original spec, not verified optimal.
- Same architecture family as Phase 1's `qwen3_5` models but has a much
  longer track record (in the ecosystem since 2026-01-30, early bugs filed
  and closed by February) — safer, but still deserves its own
  `validate-model.sh`-style guardrail pass before being trusted, which
  hasn't been built yet (Phase 1's guardrails are model-specific to the
  `qwen3_5` risk profile).

`phase2/deploy-qwen3-coder-next.sh` therefore checks real host resources
(available RAM, disk) even when invoked with its explicit
`--i-know-this-is-a-draft` acknowledgment flag, and refuses to run if
they're insufficient — the flag means "I understand this is unvalidated,"
not "bypass the resource check too."
