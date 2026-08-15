#!/usr/bin/env bash
# Resumable, checksum-verified GGUF download for a model profile.
#
# Usage: download-model.sh <profile>
#
# Downloads to MODELS_DIR/<hf_file>.partial, verifies sha256, then does an
# atomic rename to the final filename only on success -- a crashed or
# interrupted download can never be mistaken for a complete, trustworthy
# file. A flock-based lock prevents two concurrent invocations (e.g. two
# `deploy.sh` runs) from racing the same download. Idempotent: if the final
# file already exists with a matching verified-checksum marker, does
# nothing.
#
# Structured as sourceable functions + a main() guarded by the
# BASH_SOURCE/0 check below so tests/deploy.bats can source this file and
# exercise the logic (log/sha256_of/already_verified/run_download) without
# triggering a real network download.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=../config/model-profiles.sh
source "$REPO_ROOT/config/model-profiles.sh"

usage() {
  echo "Usage: $(basename "$0") <profile>" >&2
  echo "Known profiles: ${!MODEL_PROFILES[*]}" >&2
}

log() { echo "[download-model] $*" >&2; }

sha256_of() {
  sha256sum "$1" | cut -d' ' -f1
}

# already_verified <final_path> <marker_path> <expected_sha256> <expected_size_bytes>
#
# Trusts the marker for the (expensive, multi-GB) sha256 check, but always
# re-checks file size against MP_SIZE_BYTES -- a cheap `stat` call. This
# catches truncation/corruption/replacement-with-a-different-file cases
# without paying a full re-hash on every single deploy. It's not a byte-
# for-byte guarantee against same-size corruption, but that's an
# intentional, documented cost/coverage trade-off -- a full re-hash of an
# 18GB file on every model switch would make deploy.sh painfully slow.
already_verified() {
  local final="$1" marker="$2" expected="$3" expected_size="$4"
  [[ -f "$final" && -f "$marker" ]] || return 1
  [[ "$(cat "$marker")" == "$expected" ]] || return 1
  local actual_size
  actual_size="$(stat -c%s "$final" 2> /dev/null || echo -1)"
  [[ "$actual_size" == "$expected_size" ]]
}

# check_disk_space <target_dir> <required_bytes> -> 0 ok, 1 insufficient
check_disk_space() {
  local dir="$1" required="$2" avail
  avail="$(df --output=avail -B1 "$dir" | tail -n1 | tr -d ' ')"
  ((avail >= required))
}

run_download() {
  local profile="$1"
  model_profile_fields "$profile" || {
    usage
    return 2
  }

  : "${MODELS_DIR:?MODELS_DIR must be set (see .env)}"
  mkdir -p "$MODELS_DIR"

  local final_path="$MODELS_DIR/$MP_HF_FILE"
  local partial_path="$final_path.partial"
  local marker_path="$final_path.sha256-verified"
  local lock_path="$MODELS_DIR/.download.lock"

  if already_verified "$final_path" "$marker_path" "$MP_SHA256" "$MP_SIZE_BYTES"; then
    log "already present and verified: $final_path"
    return 0
  fi

  exec 9> "$lock_path"
  if ! flock -n 9; then
    log "another download is already in progress for this MODELS_DIR, waiting..."
    flock 9
  fi

  # Re-check after acquiring the lock -- the previous holder may have just
  # finished this exact download.
  if already_verified "$final_path" "$marker_path" "$MP_SHA256" "$MP_SIZE_BYTES"; then
    log "already present and verified (finished by a concurrent run): $final_path"
    return 0
  fi

  if [[ -f "$final_path" && ! -f "$marker_path" ]]; then
    log "final file exists but isn't marked verified -- re-verifying checksum"
    if [[ "$(sha256_of "$final_path")" == "$MP_SHA256" ]]; then
      echo "$MP_SHA256" > "$marker_path"
      log "existing file verified ok: $final_path"
      return 0
    fi
    log "existing file failed checksum verification -- removing and re-downloading"
    rm -f "$final_path"
  fi

  local required_bytes=$((MP_SIZE_BYTES + MP_SIZE_BYTES / 20)) # +5% buffer
  if ! check_disk_space "$MODELS_DIR" "$required_bytes"; then
    log "ERROR: insufficient disk space in $MODELS_DIR (need ~$((required_bytes / 1024 / 1024 / 1024))GiB)"
    return 1
  fi

  local url="https://huggingface.co/$MP_HF_REPO/resolve/main/$MP_HF_FILE"
  log "downloading $url -> $partial_path"
  if ! curl -fL --retry 5 --retry-delay 5 -C - -o "$partial_path" "$url"; then
    log "ERROR: download failed (partial file kept at $partial_path for resume)"
    return 1
  fi

  log "verifying sha256..."
  local actual_sha256
  actual_sha256="$(sha256_of "$partial_path")"
  if [[ "$actual_sha256" != "$MP_SHA256" ]]; then
    log "ERROR: checksum mismatch for $MP_HF_FILE"
    log "  expected: $MP_SHA256"
    log "  actual:   $actual_sha256"
    log "removing corrupt partial download"
    rm -f "$partial_path"
    return 1
  fi

  mv -f "$partial_path" "$final_path"
  chmod 0644 "$final_path"
  echo "$MP_SHA256" > "$marker_path"
  log "download verified and complete: $final_path"
  return 0
}

main() {
  if [[ $# -ne 1 ]]; then
    usage
    exit 2
  fi
  run_download "$1"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
