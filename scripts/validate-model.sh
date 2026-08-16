#!/usr/bin/env bash
# Post-deploy guardrail validation. Called automatically by deploy.sh, but
# safe to run standalone: validate-model.sh <profile>
#
# Three checks, each able to fail the whole run:
#   1. VRAM postflight -- actual usage under representative load stays
#      under VRAM_CAP_GIB (not just the preflight estimate). Enforced: a
#      failed representative-load request or unparseable rocm-smi output
#      (when rocm-smi IS installed) is a failure, not a warning. Only a
#      genuinely missing rocm-smi binary is treated as "check skipped."
#   2. Known-answer fixture -- asserts REAL expected values (not just
#      "output looks coherent"), so a structurally-corrupted-but-fluent
#      response from the open GGUF-conversion bug
#      (ggml-org/llama.cpp#27019) gets caught rather than silently trusted.
#      The code-completion half is checked via STATIC AST ANALYSIS, never
#      executed -- earlier revisions of this script ran model-generated
#      Python with only a `timeout` wrapper, which is not a sandbox
#      (unrestricted filesystem/process/network access). Static analysis
#      gets the same correctness signal with no execution risk at all.
#   3. Tool-call determinism -- canonicalized comparison across same-server
#      trials, a container restart, and cache-on/cache-off, directly
#      targeting the symptom reported in ggml-org/llama.cpp#26817. Requires
#      an actual, correctly-named, correctly-argued tool call in the
#      baseline response -- N identical *empty* tool_calls lists no longer
#      counts as "deterministic."
#
# Deliberately does NOT use `set -e`: this script's whole job is to run
# several independent checks, collect every failure, and always reach the
# restore/shutdown logic at the bottom -- an early exit from one failing
# curl or `docker compose restart` would skip that logic entirely and
# leave a bad deploy running. Every risky command below is explicitly
# checked instead.
#
# Structured as sourceable functions + a main() guarded by the
# BASH_SOURCE/0 check at the bottom so tests/deploy.bats can source this
# file and exercise canonical_tool_call / static_check_add_two directly
# with crafted fixtures, without needing a real server or full .env.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

log() { echo "[validate-model] $*" >&2; }

# ---------------------------------------------------------------------
# Static AST check for the code-completion fixture. NEVER executes the
# generated code -- ast.parse builds a syntax tree, it doesn't run
# anything. Deliberately strict about the module's SHAPE, not just
# whether *a* valid add_two exists somewhere in it: requires exactly one
# top-level statement (the function itself -- no imports, no other calls,
# no side-effecting code sitting alongside a technically-correct
# function), no decorators, exactly 2 plain positional args (no defaults/
# varargs/kwargs), and a body that's an optional docstring followed by
# exactly one `return a + b` statement. Reads code from stdin, prints one
# of: OK, SYNTAX_ERROR:<msg>, EXTRA_TOP_LEVEL_STATEMENTS, NO_FUNCTION_FOUND,
# UNEXPECTED_DECORATOR, UNEXPECTED_ARG_SHAPE, WRONG_ARG_COUNT:<n>,
# UNEXPECTED_BODY_SHAPE, WRONG_LOGIC.
# ---------------------------------------------------------------------
static_check_add_two() {
  python3 -c "
import ast, sys

src = sys.stdin.read()
try:
    tree = ast.parse(src)
except SyntaxError as e:
    print(f'SYNTAX_ERROR: {e}')
    sys.exit(0)

if len(tree.body) != 1:
    print('EXTRA_TOP_LEVEL_STATEMENTS')
    sys.exit(0)

target = tree.body[0]
if not isinstance(target, ast.FunctionDef) or target.name != 'add_two':
    print('NO_FUNCTION_FOUND')
    sys.exit(0)

if target.decorator_list:
    print('UNEXPECTED_DECORATOR')
    sys.exit(0)

a = target.args
if a.vararg or a.kwarg or a.kwonlyargs or a.posonlyargs or a.defaults or a.kw_defaults:
    print('UNEXPECTED_ARG_SHAPE')
    sys.exit(0)
if len(a.args) != 2:
    print(f'WRONG_ARG_COUNT:{len(a.args)}')
    sys.exit(0)

body = target.body
if body and isinstance(body[0], ast.Expr) and isinstance(getattr(body[0], 'value', None), ast.Constant) and isinstance(body[0].value.value, str):
    body = body[1:]  # allow (and skip) a leading docstring

if len(body) != 1 or not isinstance(body[0], ast.Return):
    print('UNEXPECTED_BODY_SHAPE')
    sys.exit(0)

ret = body[0].value
arg_names = {arg.arg for arg in a.args}
ok = (
    isinstance(ret, ast.BinOp)
    and isinstance(ret.op, ast.Add)
    and isinstance(ret.left, ast.Name)
    and isinstance(ret.right, ast.Name)
    and {ret.left.id, ret.right.id} == arg_names
)

print('OK' if ok else 'WRONG_LOGIC')
"
}

# ---------------------------------------------------------------------
# Extracts function name + sorted-key-serialized arguments from an
# OpenAI-compatible chat-completion JSON response (read from stdin),
# dropping incidental fields like tool_call id -- a byte-diff of raw
# payloads would false-positive on those. Emits SEMANTIC_FAIL (distinct
# from PARSE_ERROR) when there's no valid get_weather(location=<non-empty
# string mentioning Portland>) call, so N identical *empty* responses
# can't be mistaken for "deterministic."
# ---------------------------------------------------------------------
canonical_tool_call() {
  python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    calls = d['choices'][0]['message'].get('tool_calls') or []
    out = []
    for c in calls:
        fn = c['function']
        args = json.loads(fn['arguments']) if isinstance(fn['arguments'], str) else fn['arguments']
        out.append({'name': fn['name'], 'arguments': args})

    valid = (
        len(out) == 1
        and out[0]['name'] == 'get_weather'
        and isinstance(out[0]['arguments'].get('location'), str)
        and 'portland' in out[0]['arguments']['location'].lower()
    )
    if not valid:
        print('SEMANTIC_FAIL')
    else:
        print(json.dumps(out, sort_keys=True))
except Exception as e:
    print(f'PARSE_ERROR: {e}', file=sys.stderr)
    print('PARSE_ERROR')
"
}

TOOL_REQUEST_BODY() {
  local cache_prompt="$1"
  python3 - "$cache_prompt" << 'PY'
import json
import sys

cache_prompt = sys.argv[1].lower()
if cache_prompt not in {"true", "false"}:
    raise SystemExit(f"invalid cache_prompt boolean: {sys.argv[1]}")

print(json.dumps({
    'model': 'local',
    'temperature': 0,
    'seed': 42,
    'cache_prompt': cache_prompt == "true",
    'messages': [{'role': 'user', 'content': "What's the weather in Portland, Oregon?"}],
    'tools': [{
        'type': 'function',
        'function': {
            'name': 'get_weather',
            'description': 'Get current weather for a location',
            'parameters': {
                'type': 'object',
                'properties': {'location': {'type': 'string'}},
                'required': ['location'],
            },
        },
    }],
}))
PY
}

run_validation() {
  local profile="$1"

  # shellcheck source=/dev/null
  set -a
  source "$REPO_ROOT/.env"
  set +a
  # shellcheck source=../config/model-profiles.sh
  source "$REPO_ROOT/config/model-profiles.sh"
  model_profile_fields "$profile" || return 2

  local BASE_URL="http://localhost:${LLAMACPP_PORT}"
  local COMPOSE=(docker compose -f "$REPO_ROOT/docker-compose.yaml" --env-file "$REPO_ROOT/.env")

  # Every request to the server needs this when LLAMACPP_API_KEY is set --
  # without it, every check below would simply fail with 401s the moment
  # auth is turned on.
  local AUTH_ARGS=()
  if [[ -n "${LLAMACPP_API_KEY:-}" ]]; then
    AUTH_ARGS=(-H "Authorization: Bearer $LLAMACPP_API_KEY")
  fi

  local FAILURES=()

  # --- 1. VRAM postflight -------------------------------------------
  check_vram() {
    log "checking actual VRAM usage under representative load..."
    local filler body
    filler="$(python3 -c "print('The quick brown fox jumps over the lazy dog. ' * 800)")"
    body="$(python3 -c "
import json
print(json.dumps({
    'model': 'local',
    'temperature': 0,
    'max_tokens': 16,
    'messages': [{'role': 'user', 'content': '''$filler''' + ' Summarize in one word.'}],
}))
")"
    if ! curl -fsS "${AUTH_ARGS[@]}" -X POST "$BASE_URL/v1/chat/completions" \
      -H 'Content-Type: application/json' -d "$body" > /dev/null; then
      FAILURES+=("VRAM postflight: representative-load request failed -- server may be unhealthy")
      return
    fi

    if ! command -v rocm-smi > /dev/null 2>&1; then
      log "WARNING: rocm-smi not found on host -- cannot verify actual VRAM usage, skipping this check (not fatal, but recommended: install rocm-smi)"
      return 0
    fi

    # Select the specific GPU HIP_VISIBLE_DEVICES points at (rocm-smi
    # keys its JSON output by cardN in PCI enumeration order) rather
    # than blindly taking the first dict entry, which could silently
    # read the wrong GPU on a multi-GPU host. Only handles the single
    # plain-integer form this repo's .env-template actually sets
    # (HIP_VISIBLE_DEVICES=0) -- a comma-separated list or UUID form
    # doesn't have a reliable cardN mapping, so skip (loudly) rather than
    # construct a nonsensical key like "card0,1".
    local hip_dev="${HIP_VISIBLE_DEVICES:-0}"
    if [[ ! "$hip_dev" =~ ^[0-9]+$ ]]; then
      log "WARNING: HIP_VISIBLE_DEVICES='$hip_dev' isn't a single plain integer -- can't reliably map to an rocm-smi cardN key, skipping the VRAM postflight check"
      return 0
    fi
    local card_key="card${hip_dev}"
    local used_bytes
    used_bytes="$(rocm-smi --showmeminfo vram --json 2> /dev/null | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    gpu = d.get('$card_key')
    if gpu and 'VRAM Total Used Memory (B)' in gpu:
        print(gpu['VRAM Total Used Memory (B)'])
except Exception:
    pass
")"

    if [[ -z "$used_bytes" ]]; then
      FAILURES+=("VRAM postflight: could not read/parse rocm-smi output for $card_key -- treating as a failure rather than skipping, since rocm-smi IS installed (check 'rocm-smi --showmeminfo vram --json' manually)")
      return
    fi

    local used_gib
    used_gib="$(awk -v b="$used_bytes" 'BEGIN{printf "%.2f", b/1024/1024/1024}')"
    log "actual VRAM used ($card_key): ${used_gib}GiB (cap ${VRAM_CAP_GIB}GiB)"
    if awk -v u="$used_gib" -v cap="$VRAM_CAP_GIB" 'BEGIN{exit !(u>cap)}'; then
      FAILURES+=("VRAM postflight: actual usage ${used_gib}GiB exceeds cap ${VRAM_CAP_GIB}GiB")
    fi
  }

  # --- 2. Known-answer fixture ---------------------------------------
  check_known_answers() {
    log "checking known-answer fixtures..."

    local arith_resp arith_text
    arith_resp="$(curl -fsS "${AUTH_ARGS[@]}" -X POST "$BASE_URL/v1/chat/completions" \
      -H 'Content-Type: application/json' \
      -d '{"model":"local","temperature":0,"seed":42,"max_tokens":16,
           "chat_template_kwargs":{"enable_thinking":false},
           "messages":[{"role":"user","content":"What is 47 * 89? Reply with only the numeric answer, no words, no punctuation."}]}')"
    if [[ -z "$arith_resp" ]]; then
      FAILURES+=("known-answer arithmetic: request failed")
    else
      arith_text="$(python3 -c "import json,sys; print(json.load(sys.stdin)['choices'][0]['message']['content'])" <<< "$arith_resp" 2> /dev/null || true)"
      local expected=4183
      local extracted
      extracted="$(grep -oE '[0-9]+' <<< "$arith_text" | head -n1 || true)"
      if [[ "$extracted" != "$expected" ]]; then
        FAILURES+=("known-answer arithmetic: expected '$expected', got '$arith_text' (extracted '$extracted')")
      else
        log "arithmetic fixture ok (got $extracted)"
      fi
    fi

    local code_resp code_text
    code_resp="$(curl -fsS "${AUTH_ARGS[@]}" -X POST "$BASE_URL/v1/chat/completions" \
      -H 'Content-Type: application/json' \
      -d '{"model":"local","temperature":0,"seed":42,"max_tokens":128,
           "chat_template_kwargs":{"enable_thinking":false},
           "messages":[{"role":"user","content":"Write a Python function named add_two that takes two integers and returns their sum. Reply with ONLY the code, no explanation, no markdown code fences."}]}')"
    if [[ -z "$code_resp" ]]; then
      FAILURES+=("known-answer code-completion: request failed")
      return
    fi
    code_text="$(python3 -c "import json,sys; print(json.load(sys.stdin)['choices'][0]['message']['content'])" <<< "$code_resp" 2> /dev/null || true)"
    code_text="$(sed -e 's/^```[a-zA-Z]*$//' -e 's/^```$//' <<< "$code_text")"

    local static_result
    static_result="$(static_check_add_two <<< "$code_text")"

    if [[ "$static_result" != "OK" ]]; then
      FAILURES+=("known-answer code-completion: static AST check failed ($static_result) -- generated code: $code_text")
    else
      log "code-completion fixture ok (statically verified, never executed)"
    fi
  }

  # --- 3. Tool-call determinism ---------------------------------------
  one_tool_trial() {
    local cache_prompt="$1" resp
    resp="$(curl -fsS "${AUTH_ARGS[@]}" -X POST "$BASE_URL/v1/chat/completions" \
      -H 'Content-Type: application/json' \
      -d "$(TOOL_REQUEST_BODY "$cache_prompt")")"
    if [[ -z "$resp" ]]; then
      echo "REQUEST_FAILED"
      return
    fi
    canonical_tool_call <<< "$resp"
  }

  check_tool_call_determinism() {
    log "checking tool-call determinism (targets ggml-org/llama.cpp#26817)..."
    local results=()
    local labels=()

    for i in 1 2 3; do
      results+=("$(one_tool_trial true)")
      labels+=("same-server trial $i (cache_prompt=true)")
    done

    results+=("$(one_tool_trial false)")
    labels+=("same-server trial (cache_prompt=false)")

    log "restarting container to test post-restart determinism..."
    if ! "${COMPOSE[@]}" restart llamacpp; then
      FAILURES+=("tool-call determinism: 'docker compose restart' failed")
      return
    fi
    local health_url="$BASE_URL/health"
    local ok=0
    for _ in $(seq 1 60); do
      if curl -fsS "${AUTH_ARGS[@]}" "$health_url" > /dev/null 2>&1; then
        ok=1
        break
      fi
      sleep 5
    done
    if [[ "$ok" != "1" ]]; then
      FAILURES+=("tool-call determinism: container did not come back healthy after restart")
      return
    fi
    results+=("$(one_tool_trial true)")
    labels+=("post-restart trial (cache_prompt=true)")

    local baseline="${results[0]}"
    local mismatch=0

    if [[ "$baseline" == "PARSE_ERROR" || "$baseline" == "SEMANTIC_FAIL" || "$baseline" == "REQUEST_FAILED" ]]; then
      FAILURES+=("tool-call determinism: baseline trial did not produce a valid get_weather(location) call ($baseline) -- N identical failures don't count as 'deterministic'")
      mismatch=1
    fi

    for i in "${!results[@]}"; do
      case "${results[$i]}" in
        PARSE_ERROR | SEMANTIC_FAIL | REQUEST_FAILED)
          FAILURES+=("tool-call determinism: ${labels[$i]} returned ${results[$i]} instead of a valid tool call")
          mismatch=1
          continue
          ;;
      esac
      if [[ "${results[$i]}" != "$baseline" ]]; then
        mismatch=1
      fi
    done

    if ((mismatch)); then
      log "trial results (canonicalized):"
      for i in "${!results[@]}"; do
        log "  [${labels[$i]}] ${results[$i]}"
      done
      FAILURES+=("tool-call determinism: responses diverged (or were invalid) across trials -- matches the symptom reported in ggml-org/llama.cpp#26817. See docs/known-issues.md.")
    else
      log "tool-call determinism ok across ${#results[@]} trials (including a restart and cache on/off), all producing a valid get_weather(location=Portland...) call"
    fi
  }

  check_vram
  check_known_answers
  check_tool_call_determinism

  if ((${#FAILURES[@]} == 0)); then
    log "all guardrail checks passed for profile '$profile'"
    return 0
  fi

  log "VALIDATION FAILED for profile '$profile':"
  for f in "${FAILURES[@]}"; do
    log "  - $f"
  done

  "$SCRIPT_DIR/restore-or-shutdown.sh" "$profile"
  return 1
}

main() {
  [[ $# -eq 1 ]] || {
    echo "Usage: $(basename "$0") <profile>" >&2
    exit 2
  }
  run_validation "$1"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
