#!/usr/bin/env bats
# Tests for the pure-logic parts of the deploy pipeline: profile lookup,
# download-model.sh's disk-space/checksum/atomicity/idempotency behavior,
# and uninstall.sh's --purge-data safety checks. No real Docker, GPU, or
# network access required -- curl/df are mocked via a PATH override.

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  TEST_TMP="$(mktemp -d)"
  export MODELS_DIR="$TEST_TMP/models"
  mkdir -p "$MODELS_DIR"
  export MOCK_BIN="$TEST_TMP/mockbin"
  mkdir -p "$MOCK_BIN"
  export PATH="$MOCK_BIN:$PATH"

  # download-model.sh sources config/model-profiles.sh itself -- source it
  # first (once) so the associative array declared there isn't reset after
  # we add the synthetic test-profile entry below.
  source "$REPO_ROOT/scripts/download-model.sh"

  # Synthetic test profile -- small content, real sha256, so tests don't
  # depend on network access or multi-GB fixtures.
  TEST_CONTENT="hello llama"
  TEST_SHA256="$(printf '%s' "$TEST_CONTENT" | sha256sum | cut -d' ' -f1)"
  TEST_SIZE_BYTES="${#TEST_CONTENT}"
  MODEL_PROFILES["test-profile"]="testorg/testrepo|test-file.gguf|$TEST_SHA256|$TEST_SIZE_BYTES|1024|512|0.1|0.1|low"
}

teardown() {
  rm -rf "$TEST_TMP"
}

mock_curl_success() {
  cat > "$MOCK_BIN/curl" << EOF
#!/usr/bin/env bash
# Finds the -o argument and writes the fixture content there.
for ((i=1; i<=\$#; i++)); do
  if [[ "\${!i}" == "-o" ]]; then
    j=\$((i+1))
    printf '%s' "$TEST_CONTENT" > "\${!j}"
    exit 0
  fi
done
exit 1
EOF
  chmod +x "$MOCK_BIN/curl"
}

mock_curl_wrong_content() {
  cat > "$MOCK_BIN/curl" << 'EOF'
#!/usr/bin/env bash
for ((i=1; i<=$#; i++)); do
  if [[ "${!i}" == "-o" ]]; then
    j=$((i+1))
    printf '%s' "corrupted garbage" > "${!j}"
    exit 0
  fi
done
exit 1
EOF
  chmod +x "$MOCK_BIN/curl"
}

mock_curl_fails() {
  cat > "$MOCK_BIN/curl" << 'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$MOCK_BIN/curl"
}

mock_curl_should_not_be_called() {
  cat > "$MOCK_BIN/curl" << 'EOF'
#!/usr/bin/env bash
echo "curl was called but should not have been" >&2
exit 99
EOF
  chmod +x "$MOCK_BIN/curl"
}

# --- model_profile_fields --------------------------------------------------

@test "model_profile_fields: unknown profile fails with exit 2" {
  run model_profile_fields "does-not-exist"
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown model profile"* ]]
}

@test "model_profile_fields: known profile resolves correct fields" {
  model_profile_fields "test-profile"
  [ "$MP_HF_REPO" = "testorg/testrepo" ]
  [ "$MP_HF_FILE" = "test-file.gguf" ]
  [ "$MP_SHA256" = "$TEST_SHA256" ]
  [ "$MP_SIZE_BYTES" = "$TEST_SIZE_BYTES" ]
}

@test "model_profile_fields: real profiles (qwen38-thinking, qwen36-daily) resolve without error" {
  model_profile_fields "qwen38-thinking"
  [ -n "$MP_SHA256" ]
  model_profile_fields "qwen36-daily"
  [ -n "$MP_SHA256" ]
}

# --- download-model.sh: run_download ---------------------------------------

@test "download: unknown profile returns exit 2" {
  run run_download "nope"
  [ "$status" -eq 2 ]
}

@test "download: successful download verifies checksum, renames atomically, sets mode 644" {
  mock_curl_success
  run run_download "test-profile"
  [ "$status" -eq 0 ]
  final="$MODELS_DIR/test-file.gguf"
  [ -f "$final" ]
  [ ! -f "$final.partial" ]
  [ -f "$final.sha256-verified" ]
  [ "$(cat "$final.sha256-verified")" = "$TEST_SHA256" ]
  perms="$(stat -c '%a' "$final")"
  [ "$perms" = "644" ]
}

@test "download: checksum mismatch removes partial file and fails loudly" {
  mock_curl_wrong_content
  run run_download "test-profile"
  [ "$status" -eq 1 ]
  [[ "$output" == *"checksum mismatch"* ]]
  [ ! -f "$MODELS_DIR/test-file.gguf" ]
  [ ! -f "$MODELS_DIR/test-file.gguf.partial" ]
}

@test "download: curl failure is reported and partial file is preserved for resume" {
  mock_curl_fails
  # curl still gets invoked with -o, but our failing mock exits 1 without
  # writing -- simulate a genuinely interrupted download by pre-seeding a
  # partial file and using a curl mock that fails outright.
  echo -n "partial-bytes" > "$MODELS_DIR/test-file.gguf.partial"
  run run_download "test-profile"
  [ "$status" -eq 1 ]
  [[ "$output" == *"download failed"* ]]
  [ -f "$MODELS_DIR/test-file.gguf.partial" ]
}

@test "download: idempotent when final file + marker already verified -- does not invoke curl again" {
  mock_curl_success
  run_download "test-profile"
  mock_curl_should_not_be_called
  run run_download "test-profile"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already present and verified"* ]]
}

@test "download: existing unmarked file that matches checksum is accepted without re-downloading" {
  printf '%s' "$TEST_CONTENT" > "$MODELS_DIR/test-file.gguf"
  mock_curl_should_not_be_called
  run run_download "test-profile"
  [ "$status" -eq 0 ]
  [ -f "$MODELS_DIR/test-file.gguf.sha256-verified" ]
}

@test "download: existing unmarked file that FAILS checksum is removed and re-downloaded" {
  printf 'wrong content entirely' > "$MODELS_DIR/test-file.gguf"
  mock_curl_success
  run run_download "test-profile"
  [ "$status" -eq 0 ]
  [ "$(sha256sum "$MODELS_DIR/test-file.gguf" | cut -d' ' -f1)" = "$TEST_SHA256" ]
}

@test "download: disk-space preflight refuses when insufficient space is reported" {
  cat > "$MOCK_BIN/df" << 'EOF'
#!/usr/bin/env bash
echo "Avail"
echo "0"
EOF
  chmod +x "$MOCK_BIN/df"
  mock_curl_should_not_be_called
  run run_download "test-profile"
  [ "$status" -eq 1 ]
  [[ "$output" == *"insufficient disk space"* ]]
}

@test "download: check_disk_space helper reflects df output correctly" {
  cat > "$MOCK_BIN/df" << 'EOF'
#!/usr/bin/env bash
echo "Avail"
echo "1000000"
EOF
  chmod +x "$MOCK_BIN/df"
  run check_disk_space "$MODELS_DIR" 500000
  [ "$status" -eq 0 ]
  run check_disk_space "$MODELS_DIR" 2000000
  [ "$status" -eq 1 ]
}

# --- uninstall.sh: real functions, not reimplemented predicates ------------

@test "is_safe_purge_target: refuses on empty path" {
  source "$REPO_ROOT/uninstall.sh"
  run is_safe_purge_target ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not resolve"* ]]
}

@test "is_safe_purge_target: refuses on a symlinked MODELS_DIR" {
  source "$REPO_ROOT/uninstall.sh"
  real_target="$TEST_TMP/real-models"
  mkdir -p "$real_target"
  link_target="$TEST_TMP/link-models"
  ln -s "$real_target" "$link_target"
  run is_safe_purge_target "$link_target"
  [ "$status" -eq 1 ]
  [[ "$output" == *"symlink"* ]]
}

@test "is_safe_purge_target: refuses on a path not ending in /llamacpp/models" {
  source "$REPO_ROOT/uninstall.sh"
  weird="$TEST_TMP/not-the-right-place"
  mkdir -p "$weird"
  run is_safe_purge_target "$weird"
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected"* ]]
}

@test "is_safe_purge_target: allows a properly-shaped, non-symlinked llamacpp/models path" {
  source "$REPO_ROOT/uninstall.sh"
  good="$TEST_TMP/var/lib/llamacpp/models"
  mkdir -p "$good"
  run is_safe_purge_target "$good"
  [ "$status" -eq 0 ]
}

@test "run_uninstall: rejects unknown arguments" {
  source "$REPO_ROOT/uninstall.sh"
  run run_uninstall --bogus-flag
  [ "$status" -eq 2 ]
}

@test "run_uninstall: --purge-data actually removes the real MODELS_DIR and state dir" {
  cat > "$MOCK_BIN/docker" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$MOCK_BIN/docker"

  UNINSTALL_ROOT="$TEST_TMP/uninstall-repo"
  mkdir -p "$UNINSTALL_ROOT"
  cp "$REPO_ROOT/uninstall.sh" "$UNINSTALL_ROOT/"
  cp "$REPO_ROOT/docker-compose.yaml" "$UNINSTALL_ROOT/"

  purge_models="$TEST_TMP/var/lib/llamacpp/models"
  purge_state="$TEST_TMP/var/lib/llamacpp/state"
  mkdir -p "$purge_models" "$purge_state"
  touch "$purge_models/some-weights.gguf" "$purge_state/current-profile"

  {
    echo "MODELS_DIR=$purge_models"
    echo "LLAMACPP_PORT=8080"
  } > "$UNINSTALL_ROOT/.env"

  run bash "$UNINSTALL_ROOT/uninstall.sh" --purge-data
  [ "$status" -eq 0 ]
  [ ! -d "$purge_models" ]
  [ ! -d "$purge_state" ]
}

@test "run_uninstall: without --purge-data leaves MODELS_DIR in place" {
  cat > "$MOCK_BIN/docker" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$MOCK_BIN/docker"

  UNINSTALL_ROOT="$TEST_TMP/uninstall-repo-keep"
  mkdir -p "$UNINSTALL_ROOT"
  cp "$REPO_ROOT/uninstall.sh" "$UNINSTALL_ROOT/"
  cp "$REPO_ROOT/docker-compose.yaml" "$UNINSTALL_ROOT/"

  keep_models="$TEST_TMP/var/lib/llamacpp/models"
  mkdir -p "$keep_models"
  touch "$keep_models/some-weights.gguf"

  {
    echo "MODELS_DIR=$keep_models"
    echo "LLAMACPP_PORT=8080"
  } > "$UNINSTALL_ROOT/.env"

  run bash "$UNINSTALL_ROOT/uninstall.sh"
  [ "$status" -eq 0 ]
  [ -f "$keep_models/some-weights.gguf" ]
}

# --- VERSIONS / docker-compose.yaml digest consistency ----------------------

@test "verify-versions-pin: passes against the real repo files" {
  run "$REPO_ROOT/scripts/verify-versions-pin.sh"
  [ "$status" -eq 0 ]
}

# --- validate-model.sh: static AST check (never executes model code) ------

@test "static_check_add_two: correct implementation passes" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two <<< 'def add_two(a, b):
    return a + b'
  [ "$output" = "OK" ]
}

@test "static_check_add_two: reversed operand order still passes" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two <<< 'def add_two(x, y):
    return y + x'
  [ "$output" = "OK" ]
}

@test "static_check_add_two: wrong logic (subtraction) fails" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two <<< 'def add_two(a, b):
    return a - b'
  [ "$output" = "WRONG_LOGIC" ]
}

@test "static_check_add_two: wrong argument count fails" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two <<< 'def add_two(a, b, c):
    return a + b'
  [[ "$output" == WRONG_ARG_COUNT:* ]]
}

@test "static_check_add_two: missing function fails" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two <<< 'def something_else(a, b):
    return a + b'
  [ "$output" = "NO_FUNCTION_FOUND" ]
}

@test "static_check_add_two: syntax error is reported, never executed" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two <<< 'def add_two(a, b'
  [[ "$output" == SYNTAX_ERROR:* ]]
}

@test "static_check_add_two: malicious/side-effecting code is never executed AND is rejected" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  marker="$TEST_TMP/should-not-exist"
  run static_check_add_two << EOF
import os
os.system("touch $marker")
def add_two(a, b):
    return a + b
EOF
  [ ! -f "$marker" ]
  [ "$output" = "EXTRA_TOP_LEVEL_STATEMENTS" ]
}

@test "static_check_add_two: leading docstring is tolerated" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two << 'EOF'
def add_two(a, b):
    """Adds two numbers."""
    return a + b
EOF
  [ "$output" = "OK" ]
}

@test "static_check_add_two: extra statement in the function body fails" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two << 'EOF'
def add_two(a, b):
    print("computing")
    return a + b
EOF
  [ "$output" = "UNEXPECTED_BODY_SHAPE" ]
}

@test "static_check_add_two: decorated function fails" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two << 'EOF'
@staticmethod
def add_two(a, b):
    return a + b
EOF
  [ "$output" = "UNEXPECTED_DECORATOR" ]
}

@test "static_check_add_two: default-valued argument fails" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run static_check_add_two << 'EOF'
def add_two(a, b=0):
    return a + b
EOF
  [ "$output" = "UNEXPECTED_ARG_SHAPE" ]
}

# --- validate-model.sh: tool-call semantic validation ----------------------

@test "canonical_tool_call: valid get_weather(location=Portland) call passes" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run canonical_tool_call <<< '{"choices":[{"message":{"tool_calls":[{"function":{"name":"get_weather","arguments":"{\"location\": \"Portland, Oregon\"}"}}]}}]}'
  [[ "$output" == *'"name": "get_weather"'* ]]
}

@test "canonical_tool_call: empty tool_calls is SEMANTIC_FAIL, not a silent pass" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run canonical_tool_call <<< '{"choices":[{"message":{"content":"I think it will be sunny.","tool_calls":[]}}]}'
  [ "$output" = "SEMANTIC_FAIL" ]
}

@test "canonical_tool_call: missing tool_calls field entirely is SEMANTIC_FAIL" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run canonical_tool_call <<< '{"choices":[{"message":{"content":"no tools here"}}]}'
  [ "$output" = "SEMANTIC_FAIL" ]
}

@test "canonical_tool_call: wrong function name is SEMANTIC_FAIL" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run canonical_tool_call <<< '{"choices":[{"message":{"tool_calls":[{"function":{"name":"get_time","arguments":"{\"location\": \"Portland\"}"}}]}}]}'
  [ "$output" = "SEMANTIC_FAIL" ]
}

@test "canonical_tool_call: wrong location argument is SEMANTIC_FAIL" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  run canonical_tool_call <<< '{"choices":[{"message":{"tool_calls":[{"function":{"name":"get_weather","arguments":"{\"location\": \"Seattle\"}"}}]}}]}'
  [ "$output" = "SEMANTIC_FAIL" ]
}

@test "canonical_tool_call: malformed JSON is PARSE_ERROR" {
  source "$REPO_ROOT/scripts/validate-model.sh"
  # Production code only ever captures this function's STDOUT (via "$(...)"
  # command substitution) -- the diagnostic on stderr is deliberately
  # separate. `run` here merges both streams, so assert against stdout
  # alone (matching what production actually sees) rather than $output.
  result="$(canonical_tool_call <<< 'not valid json at all' 2> /dev/null)"
  [ "$result" = "PARSE_ERROR" ]
}

@test "verify-versions-pin: fails when compose image digest drifts from VERSIONS" {
  tmp_repo="$TEST_TMP/repo-copy"
  mkdir -p "$tmp_repo/scripts"
  cp "$REPO_ROOT/VERSIONS" "$tmp_repo/"
  cp "$REPO_ROOT/docker-compose.yaml" "$tmp_repo/"
  cp "$REPO_ROOT/scripts/verify-versions-pin.sh" "$tmp_repo/scripts/"
  sed -i 's/sha256:96320a5e[0-9a-f]*/sha256:0000000000000000000000000000000000000000000000000000000000000000/' "$tmp_repo/docker-compose.yaml"
  run bash "$tmp_repo/scripts/verify-versions-pin.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"drifted"* ]]
}
