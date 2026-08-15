#!/usr/bin/env bash
# Fails on floating container image tags in Podman Quadlet (.container) and
# Docker/Podman Compose files - enforces the coding-standards rule that
# every image is pinned to an exact, production-ready version, never a
# moving tag. Written to be dropped into .pre-commit-config.yaml as a local
# hook (pre-commit passes changed filenames as args) and to double as a
# standalone CI/manual check (no args = scan the whole repo).
#
# What counts as floating:
#   - No tag at all (bare `image:foo` - Docker/Podman default to :latest)
#   - An explicit floating tag: latest, main, master, stable, dev, edge,
#     nightly, rolling, or anything ending in -latest (e.g. main-latest)
#
# What's allowed:
#   - An exact version tag (v2.17.1, 2.17.1, 0.35.0, rocm7.14.0_..._0.23.0,
#     etc.) - anything not matching the floating patterns above.
#   - A variable-templated tag (${VAR}, %VAR%, or a shell $VAR/${VAR}
#     reference) - these can't be resolved statically here. If a sibling
#     .env or .env-template in the same directory (or repo root) defines
#     that variable, its value is checked too; if the variable can't be
#     found anywhere, this warns (doesn't fail) since the actual pin lives
#     wherever that env var is really set at deploy time.
#
# Usage:
#   check-image-pins.sh [FILE...]
#     No args: scans the whole repo (via git ls-files, so it respects
#     .gitignore) for *.container and compose*.y*ml / docker-compose*.y*ml
#     files. With args, checks only those files - the shape pre-commit
#     invokes local hooks with.
#
# Exit 1 if any hardcoded floating tag is found; exit 0 otherwise (warnings
# for unresolvable variable tags don't fail the check).
set -euo pipefail

FLOATING_RE='^(latest|main|master|stable|dev|edge|nightly|rolling)$|-latest$'

repo_root="$(git rev-parse --show-toplevel 2> /dev/null || pwd)"

files=("$@")
if [[ "${#files[@]}" -eq 0 ]]; then
  while IFS= read -r f; do
    files+=("$f")
  done < <(cd "$repo_root" && git ls-files -- '*.container' '*compose*.yml' '*compose*.yaml' 2> /dev/null)
fi

find_env_value() {
  # Looks for VAR=... in ./.env, ./.env-template, then repo-root .env /
  # .env-template. Prints the first match's value, or nothing if not found.
  local var="$1" dir="$2" f
  for f in "$dir/.env" "$dir/.env-template" "$repo_root/.env" "$repo_root/.env-template"; do
    [[ -f "$f" ]] || continue
    val="$(grep -E "^${var}=" "$f" 2> /dev/null | head -n1 | cut -d= -f2-)"
    [[ -n "$val" ]] && {
      echo "$val"
      return 0
    }
  done
  return 1
}

check_tag() {
  local tag="$1" ref="$2" file="$3" dir
  dir="$(dirname "$file")"

  if [[ -z "$tag" ]]; then
    echo "$file: floating image tag - '$ref' has no tag (defaults to :latest)"
    return 1
  fi

  # Variable-templated tag - try to resolve via .env/.env-template, else warn.
  if [[ "$tag" =~ ^(\$\{[A-Za-z_][A-Za-z0-9_]*\}|\$[A-Za-z_][A-Za-z0-9_]*|%[A-Za-z_][A-Za-z0-9_]*%)$ ]]; then
    var="$(echo "$tag" | tr -d '${}%$')"
    if resolved="$(find_env_value "$var" "$dir")"; then
      if [[ "$resolved" =~ $FLOATING_RE || -z "$resolved" ]]; then
        echo "$file: floating image tag - '$ref' resolves to '$var=$resolved' via .env"
        return 1
      fi
      return 0
    fi
    echo "$file: WARNING - '$ref' is templated via '$tag' but no .env/.env-template defines it here; can't verify it's pinned" >&2
    return 0
  fi

  if [[ "$tag" =~ $FLOATING_RE ]]; then
    echo "$file: floating image tag - '$ref' uses '$tag'"
    return 1
  fi

  return 0
}

FAIL=0

for file in "${files[@]}"; do
  [[ -f "$file" ]] || continue
  case "$file" in
    *.container)
      pattern='^[[:space:]]*Image[[:space:]]*=[[:space:]]*'
      ;;
    *compose*.yml | *compose*.yaml)
      pattern='^[[:space:]]*image[[:space:]]*:[[:space:]]*'
      ;;
    *)
      continue
      ;;
  esac

  while IFS= read -r line; do
    ref="$(echo "$line" | sed -E "s/${pattern}//" | tr -d '"'"'"' \r')"
    [[ -z "$ref" ]] && continue
    tag="${ref##*:}"
    [[ "$tag" == "$ref" ]] && tag="" # no ':' in ref at all -> no tag
    check_tag "$tag" "$ref" "$file" || FAIL=1
  done < <(grep -E "$pattern" "$file" 2> /dev/null || true)
done

if ((FAIL)); then
  echo "Fix: pin every image to an exact, production-ready version - see the coding-standards skill." >&2
  exit 1
fi
exit 0
