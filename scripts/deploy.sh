#!/usr/bin/env bash
# One-click (re)deploy of a model profile.
#
# Usage: deploy.sh [profile]
#   profile defaults to LLAMACPP_MODEL_PROFILE in .env if omitted.
#
# Order of operations, each one failing loudly and stopping before the
# next: VRAM budget preflight -> download+verify GGUF -> pinned-image flag
# compatibility check -> docker compose up -> wait for /health ->
# validate-model.sh (VRAM postflight, known-answer fixture, tool-call
# determinism guardrail).
#
# Internal: when validate-model.sh needs to restore a prior known-good
# profile after a failed deploy, it re-invokes this script with
# DEPLOY_IS_RESTORE=1 set, which skips the state-file update and skips
# re-running validate-model.sh's restore path again (no recursion).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

log() { echo "[deploy] $*" >&2; }
die() {
  log "ERROR: $*"
  exit 1
}

[[ -f "$REPO_ROOT/.env" ]] || die ".env not found -- copy .env-template to .env first (install.sh does this for you)"
# shellcheck source=/dev/null
set -a
source "$REPO_ROOT/.env"
source "$REPO_ROOT/VERSIONS"
set +a

# shellcheck source=../config/model-profiles.sh
source "$REPO_ROOT/config/model-profiles.sh"

profile="${1:-${LLAMACPP_MODEL_PROFILE:-}}"
[[ -n "$profile" ]] || die "no profile given and LLAMACPP_MODEL_PROFILE is unset in .env"

model_profile_fields "$profile" || exit 2

: "${MODELS_DIR:?MODELS_DIR must be set in .env}"
: "${VRAM_CAP_GIB:?VRAM_CAP_GIB must be set in .env}"

STATE_DIR="$(dirname "$MODELS_DIR")/state"
STATE_FILE="$STATE_DIR/current-profile"
mkdir -p "$STATE_DIR"

log "deploying profile '$profile' (${MP_HF_FILE})"

# --- 1. VRAM budget preflight -----------------------------------------
budget_gib=$(awk -v w="$MP_WEIGHT_GIB" -v c="$MP_EST_CTX_GIB" 'BEGIN{printf "%.2f", w+c}')
within_cap=$(awk -v b="$budget_gib" -v cap="$VRAM_CAP_GIB" 'BEGIN{print (b<=cap)?1:0}')
log "VRAM budget estimate: weights ${MP_WEIGHT_GIB}GiB + context ${MP_EST_CTX_GIB}GiB = ${budget_gib}GiB (cap ${VRAM_CAP_GIB}GiB)"
if [[ "$within_cap" != "1" ]]; then
  die "profile '$profile' estimated VRAM budget (${budget_gib}GiB) exceeds VRAM_CAP_GIB (${VRAM_CAP_GIB}GiB) -- refusing to start"
fi

# --- 2. Download + verify GGUF ------------------------------------------
"$SCRIPT_DIR/download-model.sh" "$profile"

# --- 3. Pre-start flag compatibility check ------------------------------
# Every LLAMA_ARG_* env var this compose file sets must be documented in
# this exact pinned build's --help output. Checked BEFORE the real service
# starts, so an unsupported flag surfaces as a clear failure here rather
# than a silently-ignored setting or a startup crash caught only after the
# fact.
log "checking pinned image's llama-server flag support (build ${LLAMACPP_IMAGE_TAG})..."
help_output="$(docker run --rm "$LLAMACPP_IMAGE_REF" --help 2>&1 || true)"
required_env_flags=(
  LLAMA_ARG_MODEL LLAMA_ARG_N_GPU_LAYERS LLAMA_ARG_CTX_SIZE
  LLAMA_ARG_N_PARALLEL LLAMA_ARG_BATCH LLAMA_ARG_UBATCH LLAMA_ARG_FLASH_ATTN
  LLAMA_ARG_HOST LLAMA_ARG_PORT LLAMA_ARG_ENDPOINT_METRICS
  LLAMA_ARG_CACHE_TYPE_K LLAMA_ARG_CACHE_TYPE_V
  LLAMA_ARG_CACHE_PROMPT LLAMA_ARG_CACHE_REUSE LLAMA_ARG_SPEC_TYPE
  LLAMA_ARG_SPEC_DRAFT_N_MAX
  LLAMA_API_KEY
)
missing_flags=()
for flag in "${required_env_flags[@]}"; do
  if ! grep -q "$flag" <<< "$help_output"; then
    missing_flags+=("$flag")
  fi
done
if ((${#missing_flags[@]} > 0)); then
  die "pinned image $LLAMACPP_IMAGE_TAG does not recognize: ${missing_flags[*]} -- flag surface has drifted from what this repo assumes, refusing to start. Re-check docker-compose.yaml against 'docker run --rm $LLAMACPP_IMAGE_REF --help'."
fi

# Sampler CLI flags docker-compose.yaml's `command:` block passes directly
# (no LLAMA_ARG_* env-var form exists for these in this pinned build, unlike
# the flags checked above).
required_cli_flags=(--temp --top-p --min-p --repeat-penalty --presence-penalty)
missing_cli_flags=()
for flag in "${required_cli_flags[@]}"; do
  if ! grep -q -- "$flag" <<< "$help_output"; then
    missing_cli_flags+=("$flag")
  fi
done
if ((${#missing_cli_flags[@]} > 0)); then
  die "pinned image $LLAMACPP_IMAGE_TAG does not recognize: ${missing_cli_flags[*]} -- docker-compose.yaml's command: block assumes these exist, refusing to start. Re-check against 'docker run --rm $LLAMACPP_IMAGE_REF --help'."
fi
log "flag compatibility check passed"

# --- 4. Bring the service up --------------------------------------------
export MODEL_FILE="$MP_HF_FILE"
export CTX_SIZE="$MP_CTX_SIZE"
export UBATCH_SIZE="${LLAMA_UBATCH_SIZE:-$MP_UBATCH_SIZE}"

# Resolve host GPU group GIDs numerically -- group_add by NAME only works
# if the pinned image's /etc/group happens to define the same names, which
# isn't guaranteed. Numeric GIDs match the host device files' owning group
# regardless of the container's own /etc/group contents. Falls back to the
# name (docker-compose.yaml's ${VIDEO_GID:-video} default) if not found on
# this host, which is no worse than the previous name-only behavior.
video_gid="$(getent group video 2> /dev/null | cut -d: -f3 || true)"
render_gid="$(getent group render 2> /dev/null | cut -d: -f3 || true)"
[[ -z "$video_gid" ]] && log "WARNING: host 'video' group not found -- GPU device access may fail (see docs/runbook.md)"
[[ -z "$render_gid" ]] && log "WARNING: host 'render' group not found -- GPU device access may fail (see docs/runbook.md)"
export VIDEO_GID="$video_gid"
export RENDER_GID="$render_gid"

log "starting container..."
(cd "$REPO_ROOT" && docker compose --env-file .env up -d --force-recreate)

log "waiting for /health..."
health_url="http://localhost:${LLAMACPP_PORT}/health"
auth_args=()
[[ -n "${LLAMACPP_API_KEY:-}" ]] && auth_args=(-H "Authorization: Bearer $LLAMACPP_API_KEY")
for _ in $(seq 1 60); do
  if curl -fsS "${auth_args[@]}" "$health_url" > /dev/null 2>&1; then
    log "healthy"
    break
  fi
  sleep 5
done
if ! curl -fsS "${auth_args[@]}" "$health_url" > /dev/null 2>&1; then
  log "ERROR: container did not become healthy within 5 minutes -- check 'docker compose logs llamacpp'"
  if [[ "${DEPLOY_IS_RESTORE:-0}" == "1" ]]; then
    # Already inside a restore attempt -- don't recurse into
    # restore-or-shutdown.sh again, just report and stop.
    die "restore deploy of '$profile' itself failed to become healthy"
  fi
  "$SCRIPT_DIR/restore-or-shutdown.sh" "$profile"
  exit 1
fi

# --- 5. Guardrail validation ---------------------------------------------
if [[ "${DEPLOY_IS_RESTORE:-0}" == "1" ]]; then
  log "restore deploy complete (skipping validate-model.sh's own restore path to avoid recursion)"
  exit 0
fi

if "$SCRIPT_DIR/validate-model.sh" "$profile"; then
  echo "$profile" > "$STATE_FILE"
  log "profile '$profile' validated and recorded as current known-good deployment"
else
  log "validate-model.sh failed for '$profile' -- it will attempt to restore the prior known-good profile"
  exit 1
fi
