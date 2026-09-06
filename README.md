# Containerized-llamma.ccp-AMD-9700

One-click Docker deployment of [llama.cpp](https://github.com/ggml-org/llama.cpp)
(ROCm/HIP build) on an AMD Radeon AI PRO R9700 (RDNA4), replacing a vLLM
deployment on `scar.lab`.

![License](https://img.shields.io/badge/license-Apache--2.0-blue)
![Platform](https://img.shields.io/badge/platform-Ubuntu%2024.04-orange)
![GPU](https://img.shields.io/badge/GPU-AMD%20RDNA4%20R9700-red)
![Status](https://img.shields.io/badge/Phase%201-experimental-yellow)

## 📋 Table of contents

- [🎯 Overview](#-overview)
- [⚠️ Status: experimental](#️-status-experimental)
- [📦 Requirements](#-requirements)
- [🏗️ Architecture](#️-architecture)
- [🚀 Installation](#-installation)
- [🗑️ Uninstall](#️-uninstall)
- [▶️ Usage](#️-usage)
- [⚙️ Configuration](#️-configuration)
- [🩺 Troubleshooting](#-troubleshooting)
- [🔒 Security notes](#-security-notes)
- [📚 Documentation](#-documentation)
- [License](#license)

## 🎯 Overview

Migrates local model serving from vLLM to llama.cpp for three reasons:
`-ngl` partial layer offload replaces vLLM's static VRAM allocation,
mmap'd GGUF loading avoids the host-RAM staging spikes that previously
triggered kernel OOM kills, and llama.cpp's unified architecture loader
avoids vLLM's brittle, layout-sensitive AWQ/Quark loaders. AMD treats
llama.cpp as a tier-1 HIPBLAS optimization target on RDNA4.

Runs entirely inside a hard practical VRAM ceiling of **30.2GiB** (out of
32GB physical, headroom reserved for ROCm/runtime overhead — `scar.lab` is
a headless, CLI-only host), switching between four model profiles on
demand:

| Profile | Model | Quant | Context | Role |
|---|---|---|---|---|
| `qwen38-ud-q6k-128k` (default) | Qwen3.8-27B | UD-Q6_K (~20.5GiB) | 131072 | Thinking-mode, long-context, higher-fidelity quant — measured 26.48GiB actual VRAM. Trades ~10-20% throughput vs. `qwen38-q5-128k` for better accuracy (imatrix-calibrated); see docs/BENCHMARKING.md |
| `qwen38-q5-128k` | Qwen3.8-27B | Q5_K_M (~18.5GiB) | 131072 | Thinking-mode, long-context, faster/lower-VRAM than the Q6_K default — measured 24.67GiB actual VRAM |
| `qwen38-thinking` | Qwen3.8-27B | Q4_K_M (~15.9GiB) | 65536 | Thinking-mode, lower-VRAM fallback |
| `qwen36-daily` | Qwen3.6-27B | Q5_K_M (~18.2GiB) | 32768 | Daily-driver coding agent (Cline/Aider) |

A Phase-2 blueprint (not deployed) targets `Qwen3-Coder-Next` (80B MoE) via
`-ngl` partial offload once more system RAM is available — see
[`docs/phase2-scaling-blueprint.md`](docs/phase2-scaling-blueprint.md).

## ⚠️ Status: experimental

Both Phase-1 models use a new hybrid linear-attention architecture
(`qwen3_5`) with:

- ✅ Real, verified models and GGUF artifacts (checked directly against
  the HuggingFace Hub API and llama.cpp's issue tracker, not assumed)
- ⚠️ An **open, unmerged upstream llama.cpp bug** in GGUF conversion for
  this architecture ([#27019](https://github.com/ggml-org/llama.cpp/issues/27019))
- ⚠️ A **reported tool-calling nondeterminism** issue on the sibling
  hybrid model ([#26817](https://github.com/ggml-org/llama.cpp/issues/26817))
- ❌ **No prior ROCm/HIP-specific testing found** for this architecture —
  this deployment is among the first

This repo doesn't avoid that risk, it guards it: every deploy runs a
VRAM postflight, a known-answer correctness fixture, and a tool-call
determinism check (across a container restart and cache on/off) before a
profile is trusted — see [`docs/known-issues.md`](docs/known-issues.md) and
`scripts/validate-model.sh`. Remove the "experimental" label once that doc
says the upstream fix has landed and been re-verified.

## 📦 Requirements

- [ ] Ubuntu 24.04 (or similar; Docker/Compose-based, not Podman Quadlets)
- [ ] Docker with the `compose` plugin
- [ ] AMD Radeon AI PRO R9700 with ROCm/amdgpu driver loaded (`/dev/kfd` present)
- [ ] `curl`, `python3`, `flock`, `sha256sum`, `df` (all stock on Ubuntu 24.04)
- [ ] `rocm-smi` (recommended — VRAM postflight checks are skipped without it, not fatal)
- [ ] `bats-core` (only needed to run `tests/deploy.bats`)
- [ ] ~20GiB free disk per model profile downloaded (`/var/lib/llamacpp/models`)

## 🏗️ Architecture

```text
                     ┌─────────────────────────────┐
                     │   Cline / Aider / any        │
                     │   OpenAI-compatible client    │
                     └───────────────┬───────────────┘
                                     │ HTTP :8080 (LAN)
                     ┌───────────────▼───────────────┐
                     │   llamacpp (Docker container)  │
                     │   ghcr.io/ggml-org/llama.cpp   │
                     │   @sha256:96320a5e... (pinned) │
                     │                                 │
                     │   -ngl 99  -c <profile>         │
                     │   HSA_OVERRIDE_GFX_VERSION      │
                     │   /metrics (Prometheus)         │
                     └───────┬─────────────────┬───────┘
                             │                 │
                  /dev/kfd,/dev/dri     /models (ro bind mount)
                             │                 │
                     ┌───────▼──────┐  ┌───────▼────────────────┐
                     │  R9700 GPU    │  │ /var/lib/llamacpp/models│
                     │  (30GiB       │  │ (GGUF weights, host FS, │
                     │   practical   │  │  world-readable, owner- │
                     │   VRAM cap)   │  │  writable)               │
                     └──────────────┘  └─────────────────────────┘
```

`scripts/deploy.sh <profile>` orchestrates: VRAM preflight → download +
checksum-verify GGUF → pinned-image flag compatibility check → `docker
compose up` → wait for `/health` → `scripts/validate-model.sh` (VRAM
postflight, known-answer fixture, tool-call determinism). Only a profile
that passes all of this gets recorded as the current known-good
deployment; a failed deploy auto-restores the prior one (see
[`docs/runbook.md`](docs/runbook.md)).

## 🚀 Installation

- [ ] Clone this repo
- [ ] `./install.sh`

That's it — `install.sh` is idempotent (safe to re-run) and:

1. Checks for Docker, the compose plugin, and `/dev/kfd`
2. Copies `.env-template` → `.env` if you don't already have one
3. Creates `/var/lib/llamacpp/{models,state}` (owned by you, world-readable
   — see [Security notes](#-security-notes) for why)
4. Deploys the default profile from `.env` (`LLAMACPP_MODEL_PROFILE`)

## 🗑️ Uninstall

```bash
./uninstall.sh              # stops the container, keeps downloaded weights
./uninstall.sh --purge-data # also deletes /var/lib/llamacpp/{models,state}
```

## ▶️ Usage

```bash
./scripts/deploy.sh qwen38-ud-q6k-128k # switch to the default, long-context, higher-fidelity-quant profile
./scripts/deploy.sh qwen38-q5-128k    # switch to the faster/lower-VRAM Q5_K_M long-context profile
./scripts/deploy.sh qwen36-daily      # switch to the daily-driver profile
./scripts/deploy.sh qwen38-thinking   # switch to the lower-VRAM thinking-mode profile
./healthcheck.sh                       # quick health check (cron-friendly)
./scripts/logs.sh                      # tail server logs
curl http://localhost:8080/v1/chat/completions -H 'Content-Type: application/json' -d '{
  "model": "local",
  "messages": [{"role": "user", "content": "Hello"}]
}'
curl http://localhost:8080/metrics     # Prometheus metrics
```

Exposing thinking mode: the Qwen3.8-27B profiles' (`qwen38-ud-q6k-128k`,
`qwen38-q5-128k`, `qwen38-thinking`) chat template turns thinking on by default and accepts
`reasoning_effort` (`xhigh`/`medium`/`low`) and `preserve_thinking` fields
in the request body — see the model's chat template (embedded in the
GGUF) for exact behavior.

## ⚙️ Configuration

All configuration is via `.env` (copied from `.env-template`) — **never
hand-edit anything on the running system directly**; change `.env` and
re-run `./scripts/deploy.sh`. The pinned container image digest lives in
`VERSIONS`, not `.env` (see that file's header for why).

| Variable | Purpose | Default |
|---|---|---|
| `LLAMACPP_MODEL_PROFILE` | Which profile `deploy.sh` uses with no argument | `qwen38-ud-q6k-128k` |
| `MODELS_DIR` | Host path for GGUF weights | `/var/lib/llamacpp/models` |
| `HSA_OVERRIDE_GFX_VERSION` | RDNA4 gfx override | `12.0.1` |
| `HIP_VISIBLE_DEVICES` | Which GPU(s) HIP sees | `0` |
| `LLAMACPP_HOST` / `LLAMACPP_PORT` | Server bind address/port | `0.0.0.0` / `8080` |
| `LLAMACPP_API_KEY` | Optional bearer-token auth (mapped to llama-server's `LLAMA_API_KEY`) | empty (see Security notes) |
| `LLAMA_CACHE_TYPE_K` / `LLAMA_CACHE_TYPE_V` | KV cache quantization data type (`q8_0`, `q4_0`, `f16`) | `q8_0` |
| `LLAMA_PARALLEL` | Independent server slots; one is preferred for an interactive single user | `1` |
| `LLAMA_BATCH_SIZE` / `LLAMA_UBATCH_SIZE` | Logical/physical prompt batches | `2048` / `1024` |
| `LLAMA_FLASH_ATTN` | Flash Attention policy (`auto`, `on`, `off`) | `auto` |
| `LLAMA_CACHE_PROMPT` / `LLAMA_CACHE_REUSE` | Safe per-slot prefix reuse and minimum reusable chunk | `1` / `256` |
| `LLAMA_SPEC_TYPE` / `LLAMA_SPEC_DRAFT_N_MAX` | Native MTP speculative mode/depth, validated against this exact GGUF/build | `draft-mtp` / `2` |
| `LLAMA_TEMPERATURE` and sampler variables | Client/benchmark coding defaults; the pinned server does not expose every sampler as a global env option | `0.6` |
| `VRAM_CAP_GIB` | Headless-host ceiling enforced at deploy time (about 1.9 GiB remains free) | `30.0` |

Benchmarking uses the pinned image's upstream `llama-bench`, upstream
SPEED-Bench, and native server metrics/slot APIs through a thin orchestrator.
See [the benchmark guide](docs/BENCHMARKING.md).

## 🩺 Troubleshooting

See [`docs/runbook.md`](docs/runbook.md) for the full table (VRAM preflight
failures, flag-compatibility failures, tool-call nondeterminism, known-answer
fixture failures, missing `rocm-smi`/`/dev/kfd`).

## 🔒 Security notes

- **No authentication by default.** `LLAMACPP_HOST=0.0.0.0` exposes the
  OpenAI-compatible API and `/metrics` to anything on the local network
  with no auth. This is an intentional choice for this home-network-only
  deployment, not an oversight — set `LLAMACPP_API_KEY` in `.env` if that
  ever changes (e.g. broader network exposure).
- **Pinned-image compatibility is checked before startup.** The deploy script
  runs the image's existing `llama-server` entrypoint with `--help` and
  verifies every environment variable used by Compose against that exact
  digest's documented flag surface.
- **Model weights are treated as public, non-sensitive data.**
  `/var/lib/llamacpp/models` is created world-readable (`0755`/`0644`),
  owned by the installing user — this sidesteps a Docker-container-UID
  guessing problem entirely (see `docs/runbook.md`) and is safe because
  GGUF weights aren't secrets.
- **Container image is pinned by immutable digest**, not a floating or
  even a build-numbered tag — see `VERSIONS`.

## 📚 Documentation

- [`docs/runbook.md`](docs/runbook.md) — day-to-day operations, VRAM budget derivation, troubleshooting
- [`docs/known-issues.md`](docs/known-issues.md) — tracked upstream llama.cpp issues and what unblocks "experimental" removal
- [`docs/phase2-scaling-blueprint.md`](docs/phase2-scaling-blueprint.md) — Qwen3-Coder-Next (80B MoE) scaling plan

## License

[Apache-2.0](LICENSE)
