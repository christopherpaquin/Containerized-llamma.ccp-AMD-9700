#!/usr/bin/env bash
# Ongoing health monitoring (cron/systemd-timer friendly): checks that the
# currently deployed llama.cpp server is actually serving, not just that
# the container process exists. Exit 0 = healthy, 1 = unhealthy.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=/dev/null
set -a
source "$REPO_ROOT/.env"
set +a

BASE_URL="http://localhost:${LLAMACPP_PORT}"
auth_args=()
[[ -n "${LLAMACPP_API_KEY:-}" ]] && auth_args=(-H "Authorization: Bearer $LLAMACPP_API_KEY")

if ! curl -fsS "${auth_args[@]}" "$BASE_URL/health" > /dev/null 2>&1; then
  echo "UNHEALTHY: $BASE_URL/health did not respond" >&2
  exit 1
fi

if ! curl -fsS "${auth_args[@]}" "$BASE_URL/v1/models" > /dev/null 2>&1; then
  echo "UNHEALTHY: $BASE_URL/v1/models did not respond" >&2
  exit 1
fi

echo "OK: llamacpp is healthy at $BASE_URL"
