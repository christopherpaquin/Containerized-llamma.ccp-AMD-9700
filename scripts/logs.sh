#!/usr/bin/env bash
# Thin wrapper: tails the llamacpp container's logs.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

exec docker compose -f "$REPO_ROOT/docker-compose.yaml" --env-file "$REPO_ROOT/.env" logs -f llamacpp
