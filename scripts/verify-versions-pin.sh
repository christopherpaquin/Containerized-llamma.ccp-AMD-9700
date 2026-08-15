#!/usr/bin/env bash
# Pre-commit/CI hook: fails if docker-compose.yaml's image reference ever
# drifts from VERSIONS' LLAMACPP_IMAGE_REF -- the whole point of VERSIONS
# being the single source of truth for the pinned digest is that a hand
# edit to one and not the other can't silently pass review. Also asserts
# the compose file uses digest form (@sha256:), not merely a non-floating
# tag -- coding-standards' check-image-pins.sh accepts any non-floating
# tag, this repo holds itself to the stricter immutable-digest bar.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# shellcheck source=/dev/null
source "$REPO_ROOT/VERSIONS"

compose_image="$(grep -E '^\s*image:\s*' "$REPO_ROOT/docker-compose.yaml" | head -n1 | sed -E 's/^\s*image:\s*//')"

if [[ "$compose_image" != *"@sha256:"* ]]; then
  echo "docker-compose.yaml: image '$compose_image' is not pinned by digest (@sha256:...)" >&2
  exit 1
fi

if [[ "$compose_image" != "$LLAMACPP_IMAGE_REF" ]]; then
  echo "docker-compose.yaml image reference has drifted from VERSIONS:" >&2
  echo "  docker-compose.yaml: $compose_image" >&2
  echo "  VERSIONS:            $LLAMACPP_IMAGE_REF" >&2
  echo "Fix: update whichever one is stale so they match exactly." >&2
  exit 1
fi

echo "verify-versions-pin: docker-compose.yaml image matches VERSIONS ($LLAMACPP_IMAGE_REF)"
