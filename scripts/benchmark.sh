#!/usr/bin/env bash
# Thin, upstream-first benchmark orchestration for llama.cpp.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SUPPORT="$SCRIPT_DIR/benchmark-support.py"

log() { echo "[benchmark] $*" >&2; }
die() {
  log "ERROR: $*"
  exit 1
}
need() { command -v "$1" > /dev/null 2>&1 || die "missing dependency: $1"; }

[[ -f "$REPO_ROOT/.env" ]] || die ".env not found"
# shellcheck source=/dev/null
set -a
source "$REPO_ROOT/.env"
source "$REPO_ROOT/VERSIONS"
set +a
# shellcheck source=../config/model-profiles.sh
source "$REPO_ROOT/config/model-profiles.sh"
model_profile_fields "${LLAMACPP_MODEL_PROFILE:?LLAMACPP_MODEL_PROFILE is required}"

safe_model="$(tr '[:upper:]' '[:lower:]' <<< "$MP_HF_FILE" | sed -E 's/\.gguf$//; s#[ /]+#-#g; s/[^a-z0-9._-]+/-/g')"
run_id="${BENCHMARK_RUN_ID:-$(date +%Y-%m-%dT%H%M%S%z)}"
date_part="${run_id:0:10}"
time_part="${run_id:11:6}"
result_dir="$REPO_ROOT/performance/results/$run_id"
report_file="$REPO_ROOT/performance/reports/llamacpp__${safe_model}__${date_part}__${time_part}.md"

create_run() {
  [[ ! -e "$result_dir" ]] || die "run already exists: $result_dir"
  mkdir -p "$result_dir" "$REPO_ROOT/performance/reports" "$REPO_ROOT/performance/comparisons" "$REPO_ROOT/performance/.cache"
  "$SUPPORT" metadata "$result_dir/metadata.json" "$run_id" "$1" "$0 $*"
  curl -fsS "http://localhost:${LLAMACPP_PORT}/metrics" > "$result_dir/metrics.before.txt"
  trap 'record_failure "$?" "$LINENO"' ERR
}

record_failure() {
  local status="$1" line="$2"
  trap - ERR
  stop_telemetry || true
  printf '{"exit_status":%s,"line":%s,"message":"benchmark command failed; inspect console and artifacts"}\n' "$status" "$line" > "$result_dir/failure.json"
  if [[ -n "${CLEANUP_PARALLEL:-}" ]]; then
    restore_parallel "$CLEANUP_PARALLEL" || true
  fi
  if [[ "${CLEANUP_SERVER:-0}" == "1" ]]; then
    restore_server || true
  fi
  "$SUPPORT" normalize "$result_dir" || true
  "$SUPPORT" report "$result_dir" "$report_file" || true
  log "failed run retained at: $result_dir"
  exit "$status"
}

start_telemetry() {
  need jq
  need rocm-smi
  local output="$result_dir/gpu-telemetry.jsonl"
  (
    # Telemetry is best-effort and must never fail the benchmark's ERR trap.
    trap - ERR
    set +Ee
    while true; do
      timestamp="$(date +%Y-%m-%dT%H:%M:%S.%3N%:z)"
      rocm-smi --json --showmeminfo vram --showuse --showmemuse --showpower --showclocks --showtemp 2> /dev/null |
        jq -c --arg timestamp "$timestamp" '. + {timestamp:$timestamp}' >> "$output" || true
      sleep 0.5
    done
  ) &
  TELEMETRY_PID=$!
}

stop_telemetry() {
  if [[ -n "${TELEMETRY_PID:-}" ]]; then
    kill "$TELEMETRY_PID" 2> /dev/null || true
    wait "$TELEMETRY_PID" 2> /dev/null || true
    TELEMETRY_PID=""
  fi
}

restore_parallel() {
  export LLAMA_PARALLEL="$1" MODEL_FILE="$MP_HF_FILE" CTX_SIZE="$MP_CTX_SIZE" UBATCH_SIZE="$LLAMA_UBATCH_SIZE"
  VIDEO_GID="$(getent group video | cut -d: -f3)"
  RENDER_GID="$(getent group render | cut -d: -f3)"
  export VIDEO_GID RENDER_GID
  (cd "$REPO_ROOT" && docker compose --env-file .env up -d --force-recreate > /dev/null)
  for _ in $(seq 1 90); do
    curl -fsS "http://localhost:${LLAMACPP_PORT}/health" > /dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

finish_run() {
  trap - ERR
  curl -fsS "http://localhost:${LLAMACPP_PORT}/metrics" > "$result_dir/metrics.after.txt" || true
  "$SUPPORT" normalize "$result_dir"
  "$SUPPORT" report "$result_dir" "$report_file"
  log "results: $result_dir"
  log "report: $report_file"
}

restore_server() {
  log "restoring llama-server after exclusive raw benchmark"
  (cd "$REPO_ROOT" && docker compose start llamacpp > /dev/null)
  for _ in $(seq 1 90); do
    curl -fsS "http://localhost:${LLAMACPP_PORT}/health" > /dev/null 2>&1 && return 0
    sleep 2
  done
  log "WARNING: llama-server did not become healthy after raw benchmark"
  return 1
}

run_raw() {
  need docker
  log "stopping production server for exclusive upstream llama-bench access"
  (cd "$REPO_ROOT" && docker compose stop llamacpp > /dev/null)
  CLEANUP_SERVER=1
  start_telemetry
  local video_gid render_gid
  video_gid="$(getent group video | cut -d: -f3)"
  render_gid="$(getent group render | cut -d: -f3)"
  docker run --rm \
    --device /dev/kfd --device /dev/dri \
    --group-add "$video_gid" --group-add "$render_gid" \
    -e "HSA_OVERRIDE_GFX_VERSION=$HSA_OVERRIDE_GFX_VERSION" \
    -e "HIP_VISIBLE_DEVICES=$HIP_VISIBLE_DEVICES" \
    -v "$MODELS_DIR:/models:ro" \
    --entrypoint /app/llama "$LLAMACPP_IMAGE_REF" bench \
    -m "/models/$MP_HF_FILE" \
    -p "${BENCH_RAW_PROMPT:-4096}" -n "${BENCH_RAW_GENERATE:-256}" \
    -b "${BENCH_RAW_BATCHES:-2048,4096}" \
    -ub "${BENCH_RAW_UBATCHES:-512,1024,2048}" \
    -ctk "$LLAMA_CACHE_TYPE_K" -ctv "$LLAMA_CACHE_TYPE_V" \
    -ngl 99 -fa "${LLAMA_FLASH_ATTN:-auto}" \
    -r "${BENCH_REPETITIONS:-5}" -o json \
    > "$result_dir/llama-bench.raw.json"
  stop_telemetry
  restore_server
  CLEANUP_SERVER=0
}

ensure_speed_bench() {
  need git
  need python3
  local source_dir="$REPO_ROOT/performance/.cache/llama.cpp-$LLAMACPP_UPSTREAM_COMMIT"
  local venv="$REPO_ROOT/performance/.cache/speed-bench-venv-$LLAMACPP_UPSTREAM_COMMIT"
  if [[ ! -f "$source_dir/tools/server/bench/speed-bench/speed_bench.py" ]]; then
    mkdir -p "$source_dir"
    git -C "$source_dir" init -q
    git -C "$source_dir" remote add origin https://github.com/ggml-org/llama.cpp.git
    git -C "$source_dir" fetch -q --depth 1 origin "$LLAMACPP_UPSTREAM_COMMIT"
    git -C "$source_dir" checkout -q --detach FETCH_HEAD
  fi
  if [[ ! -x "$venv/bin/python" ]]; then
    python3 -m venv "$venv"
    "$venv/bin/pip" install -q -r "$source_dir/tools/server/bench/speed-bench/requirements.txt"
  fi
  SPEED_SOURCE="$source_dir/tools/server/bench/speed-bench"
  SPEED_PYTHON="$venv/bin/python"
}

run_server() {
  ensure_speed_bench
  start_telemetry
  HF_HOME="$REPO_ROOT/performance/.cache/huggingface" \
    "$SPEED_PYTHON" "$SPEED_SOURCE/speed_bench.py" \
    --url "http://localhost:${LLAMACPP_PORT}" \
    --model local \
    --bench "${SPEED_BENCH:-qualitative}" \
    --category "${SPEED_CATEGORY:-coding}" \
    --osl "${SPEED_OSL:-256}" \
    --concurrency "${SPEED_CONCURRENCY:-$LLAMA_PARALLEL}" \
    --limit "${SPEED_LIMIT:-3}" \
    --extra-inputs "{\"temperature\":$LLAMA_TEMPERATURE,\"top_k\":$LLAMA_TOP_K,\"top_p\":$LLAMA_TOP_P,\"min_p\":$LLAMA_MIN_P,\"repeat_penalty\":$LLAMA_REPEAT_PENALTY}" \
    --output "$result_dir/speed-bench.raw.json"
  stop_telemetry
}

run_cache() {
  local original_parallel="$LLAMA_PARALLEL"
  local changed=0
  if [[ -n "${CACHE_PARALLEL:-}" && "$CACHE_PARALLEL" != "$original_parallel" ]]; then
    export MODEL_FILE="$MP_HF_FILE" CTX_SIZE="$MP_CTX_SIZE" UBATCH_SIZE="$LLAMA_UBATCH_SIZE"
    VIDEO_GID="$(getent group video | cut -d: -f3)"
    RENDER_GID="$(getent group render | cut -d: -f3)"
    export VIDEO_GID RENDER_GID
    export LLAMA_PARALLEL="$CACHE_PARALLEL"
    (cd "$REPO_ROOT" && docker compose --env-file .env up -d --force-recreate > /dev/null)
    for _ in $(seq 1 90); do
      curl -fsS "http://localhost:${LLAMACPP_PORT}/health" > /dev/null 2>&1 && break
      sleep 2
    done
    changed=1
    CLEANUP_PARALLEL="$original_parallel"
    "$SUPPORT" metadata "$result_dir/metadata.json" "$run_id" cache "$0 cache (CACHE_PARALLEL=$CACHE_PARALLEL)"
  fi
  start_telemetry
  "$SUPPORT" cache "$result_dir/cache.json" "${CACHE_SIZES:-4096,8192,16384,32768}"
  stop_telemetry
  if ((changed)); then
    restore_parallel "$original_parallel"
    CLEANUP_PARALLEL=""
  fi
}

metric_value() {
  local file="$1" metric="$2"
  awk -v name="llamacpp:$metric" '$1 == name {print $2}' "$file"
}

run_opencode() {
  need opencode
  need jq
  local model="${OPENCODE_BENCH_MODEL:-local-llamacpp//models/Qwen3.8-27B-Q4_K_M.gguf}"
  local first="$result_dir/opencode-first.jsonl" second="$result_dir/opencode-second.jsonl"
  curl -fsS "http://localhost:${LLAMACPP_PORT}/metrics" > "$result_dir/opencode-metrics-before.txt"
  start_telemetry
  opencode run --pure --format json --model "$model" \
    "Inspect this repository and reply with exactly one sentence naming its container engine." > "$first"
  local session_id
  session_id="$(jq -r 'select(.sessionID != null) | .sessionID' "$first" | head -1)"
  [[ -n "$session_id" && "$session_id" != "null" ]] || die "could not extract OpenCode session ID"
  curl -fsS "http://localhost:${LLAMACPP_PORT}/metrics" > "$result_dir/opencode-metrics-middle.txt"
  opencode run --pure --format json --model "$model" --session "$session_id" \
    "Now reply with exactly one sentence naming the inference engine." > "$second"
  curl -fsS "http://localhost:${LLAMACPP_PORT}/metrics" > "$result_dir/opencode-metrics-after.txt"
  stop_telemetry
  local before_cached middle_cached after_cached before_processed middle_processed after_processed
  before_cached="$(metric_value "$result_dir/opencode-metrics-before.txt" prompt_tokens_cached_total)"
  middle_cached="$(metric_value "$result_dir/opencode-metrics-middle.txt" prompt_tokens_cached_total)"
  after_cached="$(metric_value "$result_dir/opencode-metrics-after.txt" prompt_tokens_cached_total)"
  before_processed="$(metric_value "$result_dir/opencode-metrics-before.txt" prompt_tokens_total)"
  middle_processed="$(metric_value "$result_dir/opencode-metrics-middle.txt" prompt_tokens_total)"
  after_processed="$(metric_value "$result_dir/opencode-metrics-after.txt" prompt_tokens_total)"
  local steps
  steps="$(
    jq -s '[.[] | select(.type == "step_finish") | {
      cache_read_tokens:(.part.tokens.cache.read // 0),
      processed_input_tokens:(.part.tokens.input // 0),
      output_tokens:(.part.tokens.output // 0),
      finish_reason:.part.reason,
      cache_reuse_percentage:(100 * (.part.tokens.cache.read // 0) / (((.part.tokens.cache.read // 0) + (.part.tokens.input // 0)) | if . == 0 then 1 else . end))
    } | . + {opencode_turn:1}]' "$first"
    jq -s '[.[] | select(.type == "step_finish") | {
      cache_read_tokens:(.part.tokens.cache.read // 0),
      processed_input_tokens:(.part.tokens.input // 0),
      output_tokens:(.part.tokens.output // 0),
      finish_reason:.part.reason,
      cache_reuse_percentage:(100 * (.part.tokens.cache.read // 0) / (((.part.tokens.cache.read // 0) + (.part.tokens.input // 0)) | if . == 0 then 1 else . end))
    } | . + {opencode_turn:2}]' "$second"
  )"
  steps="$(jq -s 'add' <<< "$steps")"
  jq -n \
    --arg model "$model" --arg session_hash "$(printf '%s' "$session_id" | sha256sum | cut -d' ' -f1)" \
    --arg first_hash "$(sha256sum "$first" | cut -d' ' -f1)" --arg second_hash "$(sha256sum "$second" | cut -d' ' -f1)" \
    --argjson first_cached "$(awk -v a="$middle_cached" -v b="$before_cached" 'BEGIN{print a-b}')" \
    --argjson second_cached "$(awk -v a="$after_cached" -v b="$middle_cached" 'BEGIN{print a-b}')" \
    --argjson first_processed "$(awk -v a="$middle_processed" -v b="$before_processed" 'BEGIN{print a-b}')" \
    --argjson second_processed "$(awk -v a="$after_processed" -v b="$middle_processed" 'BEGIN{print a-b}')" \
    --argjson steps "$steps" \
    '{model:$model,session_hash:$session_hash,complete_bodies_captured:false,authorization_captured:false,
      response_artifact_hashes:[$first_hash,$second_hash],requests:[
        {turn:1,cached_tokens:$first_cached,processed_tokens:$first_processed},
        {turn:2,cached_tokens:$second_cached,processed_tokens:$second_processed}],steps:$steps,
      limitation:"OpenCode 1.18.18 does not expose outbound request bodies at DEBUG; per-step tokenized reuse is taken from OpenCode usage.cache.read and cross-checked against native server counters."}' \
    > "$result_dir/opencode.json"
  mv "$first" "$result_dir/opencode-debug.jsonl"
  printf '\n' >> "$result_dir/opencode-debug.jsonl"
  sed -n '1,240p' "$second" >> "$result_dir/opencode-debug.jsonl"
}

resolve_run() {
  local value="$1"
  if [[ -d "$value" ]]; then printf '%s\n' "$value"; else printf '%s\n' "$REPO_ROOT/performance/results/$value"; fi
}

usage() {
  echo "usage: $0 {raw|server|cache|opencode|all|history|compare <run1> <run2>}" >&2
  exit 2
}

mode="${1:-}"
case "$mode" in
  raw | server | cache | opencode | all)
    create_run "$mode"
    case "$mode" in
      raw) run_raw ;;
      server) run_server ;;
      cache) run_cache ;;
      opencode) run_opencode ;;
      all)
        run_raw
        run_server
        run_cache
        run_opencode
        ;;
    esac
    finish_run
    ;;
  history)
    "$SUPPORT" history
    ;;
  compare)
    [[ $# -eq 3 ]] || usage
    left="$(resolve_run "$2")"
    right="$(resolve_run "$3")"
    [[ -f "$left/normalized.json" && -f "$right/normalized.json" ]] || die "both runs must contain normalized.json"
    comparison="$REPO_ROOT/performance/comparisons/${left##*/}__vs__${right##*/}.json"
    "$SUPPORT" compare "$left" "$right" --output "$comparison"
    log "comparison: $comparison"
    ;;
  *) usage ;;
esac
