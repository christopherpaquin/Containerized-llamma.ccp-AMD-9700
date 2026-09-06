# Runbook

Operational reference for running this deployment day to day. See
`README.md` for install/uninstall and `docs/known-issues.md` for the
upstream risk tracker.

## Switching models

Only one profile runs at a time — the VRAM envelope can't hold more than one.

```bash
./scripts/deploy.sh qwen38-ud-q6k-128k # default: thinking mode, long context, higher-fidelity quant, c=131072
./scripts/deploy.sh qwen38-q5-128k    # thinking mode, long context, faster/lower-VRAM, c=131072
./scripts/deploy.sh qwen38-thinking   # thinking mode, lower VRAM, c=65536
./scripts/deploy.sh qwen36-daily      # daily-driver coding agent, c=32768
```

This downloads the GGUF if not already cached, runs the VRAM preflight and
flag-compatibility checks, brings the container up, and runs
`validate-model.sh`. If validation fails, the previously-validated profile
is automatically restored (see "Failure and restore behavior" below).

To persist the change as the default for future `install.sh`/`deploy.sh`
runs with no argument, edit `LLAMACPP_MODEL_PROFILE` in `.env`.

## Status and logs

```bash
./healthcheck.sh          # quick up/down check, exit code friendly for cron
./scripts/logs.sh          # tail the server logs
docker compose ps
curl -s http://localhost:8080/metrics   # Prometheus metrics (LLAMA_ARG_ENDPOINT_METRICS=1)
```

## Failure and restore behavior

`scripts/deploy.sh` only records a profile as "current known-good" (in
`$(dirname MODELS_DIR)/state/current-profile`) after
`scripts/validate-model.sh` passes all three guardrail checks (VRAM
postflight, known-answer fixture, tool-call determinism). If validation
fails:

- If a prior validated profile is recorded, `validate-model.sh`
  re-deploys it automatically to restore service.
- If there's no prior recorded profile (first-ever deploy), it brings the
  service down rather than leave an unvalidated model serving requests.

Check `./scripts/logs.sh` and re-run `./scripts/validate-model.sh <profile>`
standalone to see the specific failure again without a full redeploy.

## VRAM budget

`config/model-profiles.sh` estimates each profile's VRAM cost as
`weight_gib + est_ctx_gib`, checked against `VRAM_CAP_GIB` (30.0GiB) in
`deploy.sh` before starting. The context estimate is deliberately
conservative and lower than a naive "context_size × per-token KV-cache
cost" calculation would suggest, because the `qwen3_5` hybrid architecture
only uses full-attention KV-cache in 1 of every 4 transformer blocks (the
rest are Gated DeltaNet / SSM layers with fixed-size state that doesn't
grow with context length) — see `Qwen3.8-27B`'s model card for the exact
layer layout. `validate-model.sh`'s VRAM postflight check (via `rocm-smi`)
is what actually confirms this in practice; treat the preflight number as
a sanity check, not a substitute for it.

The 30.2 GiB ceiling (bumped from 30.0 on 2026-09-05 to admit
`qwen38-ud-q6k-128k` -- see `docs/BENCHMARKING.md`'s 2026-09-05 findings)
is specific to this dedicated headless host and leaves about 1.66 GiB of
physical VRAM for ROCm/runtime allocations. It is a safety ceiling, not a
utilization target: the measured production configuration peaks near
26.5 GiB (the current default, `qwen38-ud-q6k-128k`) because larger
batches and higher-precision KV did not provide a material benefit beyond
the quant choice itself.

## Container image

Pinned by digest in `VERSIONS` (`LLAMACPP_IMAGE_REF`) —
`docker-compose.yaml` hardcodes the same value; `scripts/verify-versions-pin.sh`
(a pre-commit hook) fails if they ever disagree.

`install.sh` looks up the pinned image's `Config.User` (via `docker
inspect`) and logs it to stdout on every run, for the record — it isn't
written into this file automatically. Run `docker inspect --format
'{{.Config.User}}' <image ref from VERSIONS>` yourself if you want it
outside of an `install.sh` run. This doesn't drive any permission logic —
`/var/lib/llamacpp/models` is world-readable (`0755`/`0644`) specifically
so it doesn't matter what UID the container runs as; only the host-side
`download-model.sh` process (running as whoever invoked `install.sh`)
needs write access, and it already has it via direct ownership.

## Troubleshooting

| Symptom | Likely cause | Check |
|---|---|---|
| `deploy.sh` fails at the VRAM preflight | Profile's estimated budget exceeds `VRAM_CAP_GIB` | `config/model-profiles.sh` weight/context estimates vs. `.env`'s `VRAM_CAP_GIB` |
| `deploy.sh` fails at the flag-compatibility check | Pinned image's `llama-server --help` no longer documents an env var this repo relies on | `docker run --rm $(source VERSIONS && echo "$LLAMACPP_IMAGE_REF") --help` and diff against `docker-compose.yaml`'s `LLAMA_ARG_*`/`LLAMA_API_KEY` list; the image entrypoint is already `llama-server` |
| `validate-model.sh` reports tool-call nondeterminism | Matches `ggml-org/llama.cpp#26817` — known, open | See `docs/known-issues.md`; not necessarily a bug in this repo |
| `validate-model.sh` reports a known-answer fixture failure | Possible GGUF conversion corruption (`ggml-org/llama.cpp#27019`) or a genuinely bad response | Re-run standalone; if it repeats, treat the profile as unverified and check `docs/known-issues.md` for the fix status |
| `rocm-smi` not found / VRAM postflight skipped | `rocm-smi` not installed on host | Install ROCm tools; check is skipped (not fatal) without it |
| Container can't access `/dev/kfd`/`/dev/dri` despite `install.sh` succeeding | Host `video`/`render` group not found, or GID resolution behaved unexpectedly | `deploy.sh` logs a WARNING if `getent group video`/`render` finds nothing; check `docker compose config` shows numeric GIDs under `group_add`, not the literal words `video`/`render` |
| `docker compose ps` shows the container unhealthy even though `curl` works manually | The `$$`-escaped healthcheck command in `docker-compose.yaml` isn't resolving as expected inside the container's shell | This was verified via `docker compose config` (Compose's documented `$$` escaping) but not against a running container in the environment this repo was built in — spot-check on first real deploy: `docker inspect llamacpp --format '{{.State.Health.Status}}'` |
| `/dev/kfd` missing at `install.sh` time | amdgpu/ROCm driver not loaded | Install/enable the driver, reboot if needed |
