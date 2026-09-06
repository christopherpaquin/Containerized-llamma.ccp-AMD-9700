#!/usr/bin/env bash
# Model profile definitions. Sourced (not executed) by scripts/deploy.sh,
# scripts/download-model.sh, and scripts/validate-model.sh.
#
# Only one profile runs at a time -- the R9700's practical 30GiB VRAM
# ceiling can't hold both Q4_K_M (~15.9GiB) and Q5_K_M (~18.2GiB) weights
# simultaneously. Switching profiles is `./scripts/deploy.sh <profile>`.
#
# Both models are EXPERIMENTAL: they use the qwen3_5 hybrid linear-attention
# architecture, which has an open, unmerged llama.cpp GGUF-conversion bug
# (ggml-org/llama.cpp#27019) as of the pinned image build. See
# docs/known-issues.md before trusting output from either profile.
#
# Fields per profile (bash associative array, pipe-delimited):
#   hf_repo       - HuggingFace repo hosting the GGUF
#   hf_file       - exact filename within that repo
#   sha256        - expected checksum (mirrors VERSIONS -- see that file's
#                   header for why VERSIONS is the canonical record)
#   size_bytes    - expected download size, for disk-space preflight
#   ctx_size      - -c / LLAMA_ARG_CTX_SIZE
#   ubatch_size   - --ubatch / LLAMA_ARG_UBATCH
#   est_ctx_gib   - conservative estimated VRAM cost of the KV-cache-bearing
#                   layers at ctx_size (see docs/runbook.md "VRAM budget"
#                   for how this was derived -- only 1 in 4 layers in this
#                   architecture use full attention KV-cache, the rest are
#                   fixed-size SSM/DeltaNet state, so this is well under
#                   what a pure-attention model of the same size would need)
#   weight_gib    - weight file size in GiB, for the VRAM preflight sum
#   reasoning     - default reasoning_effort to note in validate-model.sh's
#                   sample request (informational, not enforced)
declare -gA MODEL_PROFILES=(
  ["qwen38-thinking"]="unsloth/Qwen3.8-27B-GGUF|Qwen3.8-27B-Q4_K_M.gguf|7e78da5d7e3ae28d178121f58646953305f3e5bd3cb46f4a75584e8b6c6fe169|17106775008|65536|1024|4.8|15.9|xhigh"
  ["qwen36-daily"]="unsloth/Qwen3.6-27B-GGUF|Qwen3.6-27B-Q5_K_M.gguf|cfecab168156269f25d5ffe9e13cf2a401ca2f43a9693fa00bcd1625316ccbde|19509790944|32768|1024|2.4|18.2|medium"
  ["qwen38-q5-128k"]="unsloth/Qwen3.8-27B-GGUF|Qwen3.8-27B-Q5_K_M.gguf|07deb7fa91bf751d3000774fe5bb8afae5ffb41255fd19980147468052e07177|19834055648|131072|1024|9.6|18.5|xhigh"
  # UD-Q6_K: Unsloth Dynamic (imatrix-calibrated), higher-fidelity than
  # plain K-quants at the same nominal bit width -- see WORKLOG.md
  # 2026-09-05 for why this was added (user prioritizing accuracy over raw
  # speed, same 128K context as qwen38-q5-128k for an apples-to-apples
  # quant comparison). est_ctx_gib reused from qwen38-q5-128k: context cost
  # depends on ctx_size and the hybrid architecture's attention-layer ratio,
  # not on weight quantization.
  ["qwen38-ud-q6k-128k"]="unsloth/Qwen3.8-27B-GGUF|Qwen3.8-27B-UD-Q6_K.gguf|c9c206812fbe4ac7b76a729e25928b63f2ae89d37f69da7a71c20aec763cd436|21983677344|131072|1024|9.6|20.5|xhigh"
)

# Splits a profile's pipe-delimited value into the named fields below.
# Usage: model_profile_fields "<profile>" && echo "$MP_HF_REPO"
# shellcheck disable=SC2034 # MP_* are intentionally left set for the caller
model_profile_fields() {
  local profile="$1"
  local raw="${MODEL_PROFILES[$profile]:-}"
  if [[ -z "$raw" ]]; then
    echo "unknown model profile: '$profile' (known: ${!MODEL_PROFILES[*]})" >&2
    return 2
  fi
  IFS='|' read -r MP_HF_REPO MP_HF_FILE MP_SHA256 MP_SIZE_BYTES MP_CTX_SIZE \
    MP_UBATCH_SIZE MP_EST_CTX_GIB MP_WEIGHT_GIB MP_REASONING <<< "$raw"
  return 0
}
