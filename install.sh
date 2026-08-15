#!/usr/bin/env bash
# One-click install: preflight checks, host state directory setup, deploy
# the default model profile. Idempotent -- safe to re-run.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { echo "[install] $*" >&2; }
die() {
  log "ERROR: $*"
  exit 1
}

require_cmd() {
  command -v "$1" > /dev/null 2>&1 || die "required command not found: $1"
}

log "checking prerequisites..."
require_cmd docker
require_cmd curl
require_cmd python3
require_cmd sha256sum
require_cmd flock
require_cmd df
docker compose version > /dev/null 2>&1 || die "docker compose plugin not found (docker compose version failed)"

if [[ ! -e /dev/kfd ]]; then
  die "/dev/kfd not found -- ROCm/amdgpu kernel driver doesn't appear to be loaded. Install/enable it before running this."
fi
if ! command -v rocm-smi > /dev/null 2>&1; then
  log "WARNING: rocm-smi not found -- VRAM postflight checks in validate-model.sh will be skipped (not fatal, but recommended: install rocm-smi)"
fi

if [[ ! -f "$REPO_ROOT/.env" ]]; then
  log "creating .env from .env-template"
  cp "$REPO_ROOT/.env-template" "$REPO_ROOT/.env"
else
  log ".env already exists, leaving it as-is"
fi

# shellcheck source=/dev/null
set -a
source "$REPO_ROOT/.env"
set +a
: "${MODELS_DIR:?MODELS_DIR must be set in .env}"

TARGET_USER="${SUDO_USER:-$(id -un)}"
TARGET_GROUP="$(id -gn "$TARGET_USER")"
STATE_DIR="$(dirname "$MODELS_DIR")/state"

PARENT_DIR="$(dirname "$MODELS_DIR")"
if [[ ! -d "$MODELS_DIR" || ! -d "$STATE_DIR" ]]; then
  log "creating $MODELS_DIR and $STATE_DIR (owned by $TARGET_USER, world-readable -- model weights are public, non-sensitive data)"
  sudo mkdir -p "$MODELS_DIR" "$STATE_DIR"
  # Fresh tree, so a recursive chown/chmod is cheap (nothing in it yet).
  sudo chown -R "$TARGET_USER":"$TARGET_GROUP" "$PARENT_DIR"
  sudo chmod -R u+rwX,go+rX "$PARENT_DIR"
else
  log "$MODELS_DIR and $STATE_DIR already exist"
fi

# Always normalize ownership/mode on the top-level directories themselves,
# even on a re-run against an existing install -- otherwise a permission
# problem (e.g. this repo cloned fresh but /var/lib/llamacpp was created by
# a prior, differently-configured install) silently survives re-running
# install.sh, contradicting "idempotent, safe to re-run." Deliberately NOT
# recursive here: re-chowning tens of GB of already-downloaded model
# weights on every install.sh run would make re-runs painfully slow for no
# benefit -- new files download owned correctly already (download-model.sh
# runs as this same user), and existing weights are read-only data whose
# ownership doesn't affect anything downstream.
sudo chown "$TARGET_USER":"$TARGET_GROUP" "$PARENT_DIR" "$MODELS_DIR" "$STATE_DIR"
sudo chmod u+rwX,go+rX "$PARENT_DIR" "$MODELS_DIR" "$STATE_DIR"

log "recording pinned image's runtime user for the record (docs/runbook.md)..."
# shellcheck source=/dev/null
source "$REPO_ROOT/VERSIONS"
image_user="$(docker inspect --format '{{.Config.User}}' "$LLAMACPP_IMAGE_REF" 2> /dev/null || echo 'unknown (image not pulled yet)')"
log "pinned image Config.User = '${image_user:-<empty = root>}'"

log "running deploy for the default profile (${LLAMACPP_MODEL_PROFILE:-unset})..."
"$REPO_ROOT/scripts/deploy.sh"

log "install complete."
