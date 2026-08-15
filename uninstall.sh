#!/usr/bin/env bash
# Stops and removes the container. Data-preserving by default -- downloaded
# GGUF weights (15-18GB each) are left in MODELS_DIR so a future re-install
# doesn't have to re-download them. Pass --purge-data to also delete them.
#
# Structured as sourceable functions + a main() guarded by the
# BASH_SOURCE/0 check at the bottom so tests/deploy.bats can exercise
# is_safe_purge_target directly against crafted paths, without needing
# real Docker or a real .env.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { echo "[uninstall] $*" >&2; }

# is_safe_purge_target <path> -> 0 if safe to `rm -rf`, 1 (with a reason
# on stdout) otherwise. Refuses anything that isn't exactly the expected,
# resolved, non-root, non-symlinked llamacpp models path -- --purge-data
# is destructive and this is the one thing standing between a
# misconfigured MODELS_DIR and an accidental `rm -rf` of something
# unintended.
is_safe_purge_target() {
  local target="$1" resolved
  resolved="$(readlink -f -- "$target" 2> /dev/null || true)"
  if [[ -z "$target" || "$target" == "/" || -z "$resolved" || "$resolved" == "/" ]]; then
    echo "MODELS_DIR ('$target') did not resolve to a safe, specific path"
    return 1
  fi
  if [[ -L "$target" ]]; then
    echo "MODELS_DIR ('$target') is a symlink, not a real directory"
    return 1
  fi
  if [[ "$resolved" != */llamacpp/models ]]; then
    echo "'$resolved' doesn't look like an expected llamacpp models directory (expected a path ending in /llamacpp/models)"
    return 1
  fi
  return 0
}

run_uninstall() {
  local purge=0
  for arg in "$@"; do
    case "$arg" in
      --purge-data) purge=1 ;;
      *)
        echo "Usage: $(basename "$0") [--purge-data]" >&2
        return 2
        ;;
    esac
  done

  if [[ -f "$REPO_ROOT/.env" ]]; then
    log "stopping and removing container..."
    docker compose -f "$REPO_ROOT/docker-compose.yaml" --env-file "$REPO_ROOT/.env" down
  else
    log ".env not found -- nothing to tear down via compose"
  fi

  if ((purge)); then
    # shellcheck source=/dev/null
    set -a
    [[ -f "$REPO_ROOT/.env" ]] && source "$REPO_ROOT/.env"
    set +a
    local target="${MODELS_DIR:-/var/lib/llamacpp/models}"

    local reason
    if ! reason="$(is_safe_purge_target "$target")"; then
      echo "[uninstall] ERROR: refusing to purge -- $reason" >&2
      return 1
    fi

    local resolved
    resolved="$(readlink -f -- "$target")"
    log "purging $resolved (--purge-data given)..."
    rm -rf -- "${resolved:?}"
    local state_dir
    state_dir="$(dirname "$resolved")/state"
    [[ -d "$state_dir" ]] && rm -rf -- "${state_dir:?}"
    log "purged model weights and deployment state."
  else
    log "leaving downloaded model weights in place (pass --purge-data to remove them)"
  fi

  log "uninstall complete."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  run_uninstall "$@"
fi
