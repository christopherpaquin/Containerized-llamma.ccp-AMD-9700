#!/usr/bin/env bash
# DRAFT -- Phase 2. Not validated, not part of the current one-click deploy.
# See docs/phase2-scaling-blueprint.md for the reasoning behind this design
# and why it's not live yet.
#
# Refuses to run unless BOTH:
#   1. --i-know-this-is-a-draft is passed (acknowledges this is unvalidated)
#   2. real host resources (RAM, disk) meet conservative minimums
# The flag alone does not bypass the resource check -- it only means "I
# understand the risk profile," not "skip checking whether this can even
# fit."
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

log() { echo "[phase2-draft] $*" >&2; }
die() {
  log "ERROR: $*"
  exit 1
}

if [[ "${1:-}" != "--i-know-this-is-a-draft" ]]; then
  die "this is a Phase-2 draft, not a validated deployment. Re-run with --i-know-this-is-a-draft to acknowledge and continue to the resource preflight. See docs/phase2-scaling-blueprint.md first."
fi

# --- Resource preflight (not bypassed by the ack flag) --------------------
# Qwen3-Coder-Next Q4_K_M weight file, per VERSIONS.
# shellcheck source=/dev/null
source "$REPO_ROOT/VERSIONS"
WEIGHT_BYTES="$QWEN3_CODER_NEXT_Q4_K_M_SIZE_BYTES"
WEIGHT_GIB=$(awk -v b="$WEIGHT_BYTES" 'BEGIN{printf "%.1f", b/1024/1024/1024}')

# shellcheck source=/dev/null
set -a
source "$REPO_ROOT/.env"
set +a
: "${VRAM_CAP_GIB:?VRAM_CAP_GIB must be set in .env}"

# Conservative minimums: the fraction of the ~45GiB weight file that won't
# fit in VRAM must fit in free system RAM, plus headroom for the OS/other
# processes and the model's activation memory. Not a precise calculation --
# a real Phase-2 launch should measure this empirically via rocm-smi +
# free, not trust this estimate blindly.
required_ram_gib=$(awk -v w="$WEIGHT_GIB" -v cap="$VRAM_CAP_GIB" 'BEGIN{r=w-cap; if(r<0)r=0; printf "%.1f", r+8}') # +8GiB headroom
required_disk_gib=$(awk -v w="$WEIGHT_GIB" 'BEGIN{printf "%.1f", w*1.1}')

avail_ram_gib=$(awk '/MemAvailable/{printf "%.1f", $2/1024/1024}' /proc/meminfo)
avail_disk_gib=$(df --output=avail -B1 "${MODELS_DIR:-/var/lib/llamacpp/models}" 2> /dev/null | tail -n1 | awk '{printf "%.1f", $1/1024/1024/1024}')

log "weight file: ${WEIGHT_GIB}GiB, VRAM cap: ${VRAM_CAP_GIB}GiB"
log "required RAM (est.): ${required_ram_gib}GiB, available: ${avail_ram_gib}GiB"
log "required disk (est.): ${required_disk_gib}GiB, available: ${avail_disk_gib}GiB"

fail=0
if awk -v a="$avail_ram_gib" -v r="$required_ram_gib" 'BEGIN{exit !(a<r)}'; then
  log "insufficient available RAM"
  fail=1
fi
if awk -v a="$avail_disk_gib" -v r="$required_disk_gib" 'BEGIN{exit !(a<r)}'; then
  log "insufficient available disk space in MODELS_DIR"
  fail=1
fi
if ((fail)); then
  die "resource preflight failed -- this hardware does not currently meet Phase-2's conservative minimums. This is expected until RAM is added per docs/phase2-scaling-blueprint.md; not a bug."
fi

log "resource preflight passed -- but this script still isn't wired into deploy.sh or validate-model.sh."
log "Remaining before this can be a real deploy: pin the exact GGUF sha256 in VERSIONS,"
log "measure a real -ngl split via rocm-smi (48 total transformer layers per Qwen3-Coder-Next's"
log "config.json -- the placeholder below is a starting estimate, not a measured value),"
log "and write a Phase-2-specific validate-model.sh guardrail pass before trusting output."

# Placeholder -ngl estimate: proportion of 48 layers whose weight share
# fits under VRAM_CAP_GIB. This is arithmetic, not a measurement -- verify
# against actual rocm-smi VRAM usage before relying on it.
suggested_ngl=$(awk -v cap="$VRAM_CAP_GIB" -v w="$WEIGHT_GIB" 'BEGIN{n=int(48*cap/w); if(n>48)n=48; print n}')
log "arithmetic -ngl estimate: ${suggested_ngl} (of 48 layers) -- TUNE THIS EMPIRICALLY, do not trust as-is"

cat >&2 << EOF

--- draft invocation (NOT executed) ---
export HSA_OVERRIDE_GFX_VERSION=12.0.1
export HIP_VISIBLE_DEVICES=0
llama-server \\
  -m /models/Qwen3-Coder-Next-Q4_K_M.gguf \\
  -ngl ${suggested_ngl} \\
  -c 16384 \\
  --ubatch 1024 \\
  --ctx-shift \\
  --host 0.0.0.0 --port 8080 \\
  --metrics
---------------------------------------

This script intentionally stops here. Wire this into deploy.sh + a
Phase-2 validate-model.sh only once the above TODOs are done.
EOF
