#!/usr/bin/env sh
# Lightweight POSIX test suite for plugins/terraform-lsp/bin/terraform-lsp.

set -eu

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
SHIM="$REPO_ROOT/plugins/terraform-lsp/bin/terraform-lsp"

TMP_ROOT=$(mktemp -d)
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1" >&2
}

# Create a mock terraform-ls binary on a dedicated PATH directory.
MOCK_BIN="$TMP_ROOT/bin"
mkdir -p "$MOCK_BIN"
cat >"$MOCK_BIN/terraform-ls" <<'EOF'
#!/usr/bin/env sh
printf 'mock:%s\n' "$*"
EOF
chmod +x "$MOCK_BIN/terraform-ls"

# 1. Env-var validation rejects non-numeric and command-injection strings.
CANARY="$TMP_ROOT/pwned"
assert_rejected() {
  desc=$1
  var=$2
  val=$3
  err_file="$TMP_ROOT/err.txt"
  set +e
  env PATH="$MOCK_BIN:$PATH" "$var=$val" "$SHIM" >/dev/null 2>"$err_file"
  rc=$?
  set -e
  if [ "$rc" -eq 2 ] && [ ! -e "$CANARY" ]; then
    pass "$desc"
  else
    fail "$desc (rc=$rc, canary_exists=$([ -e "$CANARY" ] && echo yes || echo no), stderr=$(cat "$err_file"))"
  fi
}

assert_rejected "rejects arithmetic injection in MAX_RSS_KB" \
  TERRAFORM_LSP_MAX_RSS_KB "a[\$(touch '$CANARY')]"
assert_rejected "rejects arithmetic injection in POLL_SECS" \
  TERRAFORM_LSP_POLL_SECS "a[\$(touch '$CANARY')]"
assert_rejected "rejects arithmetic injection in IDLE_SECS" \
  TERRAFORM_LSP_IDLE_SECS "a[\$(touch '$CANARY')]"
assert_rejected "rejects subshell string in POLL_SECS" \
  TERRAFORM_LSP_POLL_SECS "\$(touch '$CANARY')"
assert_rejected "rejects negative MAX_RSS_KB" \
  TERRAFORM_LSP_MAX_RSS_KB "-1"
assert_rejected "rejects non-numeric IDLE_SECS" \
  TERRAFORM_LSP_IDLE_SECS "100abc"
assert_rejected "rejects spaces in MAX_RSS_KB" \
  TERRAFORM_LSP_MAX_RSS_KB " 100"
assert_rejected "rejects POLL_SECS=0" \
  TERRAFORM_LSP_POLL_SECS "0"
assert_rejected "rejects POLL_SECS=00" \
  TERRAFORM_LSP_POLL_SECS "00"
assert_rejected "rejects overflowing MAX_RSS_KB (10 digits)" \
  TERRAFORM_LSP_MAX_RSS_KB "1000000000"
assert_rejected "rejects overflowing POLL_SECS (64-bit overflow)" \
  TERRAFORM_LSP_POLL_SECS "99999999999999999999"
assert_rejected "rejects overflowing IDLE_SECS (64-bit overflow)" \
  TERRAFORM_LSP_IDLE_SECS "99999999999999999999"

# 2. Leading-zero numeric values (e.g. 08, 000000000008) do not trigger octal or length errors.
out=$(env PATH="$MOCK_BIN:$PATH" \
  TERRAFORM_LSP_MAX_RSS_KB=00 \
  TERRAFORM_LSP_POLL_SECS=000000000008 \
  TERRAFORM_LSP_IDLE_SECS=00 \
  "$SHIM" --flag)
if [ "$out" = "mock:serve --flag" ]; then
  pass "accepts leading-zero values and execs mock server when caps disabled"
else
  fail "expected 'mock:serve --flag', got '$out'"
fi

# 3. Missing binary exits 127 with install instructions.
EMPTY_HOME="$TMP_ROOT/empty_home"
mkdir -p "$EMPTY_HOME"
err_file="$TMP_ROOT/missing_err.txt"
set +e
env HOME="$EMPTY_HOME" PATH="/usr/bin:/bin" "$SHIM" >/dev/null 2>"$err_file"
rc=$?
set -e
if [ "$rc" -eq 127 ] && grep -q 'terraform-ls not found' "$err_file"; then
  pass "exits 127 when terraform-ls is unavailable"
else
  fail "expected exit 127 on missing binary (rc=$rc)"
fi

# 4. VS Code extension fallback picks newest semver and skips directories / non-executables.
VSC_HOME="$TMP_ROOT/vsc_home"
EXT_DIR="$VSC_HOME/.vscode/extensions"
mkdir -p \
  "$EXT_DIR/hashicorp.terraform-2.9.0-darwin-arm64/bin" \
  "$EXT_DIR/hashicorp.terraform-2.10.0-darwin-arm64/bin" \
  "$EXT_DIR/hashicorp.terraform-2.11.0-darwin-arm64/bin/terraform-ls" \
  "$EXT_DIR/hashicorp.terraform-3.0.0-darwin-arm64/bin"

cat >"$EXT_DIR/hashicorp.terraform-2.9.0-darwin-arm64/bin/terraform-ls" <<'EOF'
#!/usr/bin/env sh
printf 'v2.9.0:%s\n' "$*"
EOF
chmod +x "$EXT_DIR/hashicorp.terraform-2.9.0-darwin-arm64/bin/terraform-ls"

cat >"$EXT_DIR/hashicorp.terraform-2.10.0-darwin-arm64/bin/terraform-ls" <<'EOF'
#!/usr/bin/env sh
printf 'v2.10.0:%s\n' "$*"
EOF
chmod +x "$EXT_DIR/hashicorp.terraform-2.10.0-darwin-arm64/bin/terraform-ls"

# 2.11.0 has a directory at bin/terraform-ls (must be skipped).
# 3.0.0 is a non-executable regular file (must be skipped).
cat >"$EXT_DIR/hashicorp.terraform-3.0.0-darwin-arm64/bin/terraform-ls" <<'EOF'
#!/usr/bin/env sh
printf 'v3.0.0:%s\n' "$*"
EOF
chmod -x "$EXT_DIR/hashicorp.terraform-3.0.0-darwin-arm64/bin/terraform-ls"

out=$(env HOME="$VSC_HOME" PATH="/usr/bin:/bin" \
  TERRAFORM_LSP_MAX_RSS_KB=0 \
  TERRAFORM_LSP_IDLE_SECS=0 \
  "$SHIM")
if [ "$out" = "v2.10.0:serve" ]; then
  pass "VS Code fallback picks semver 2.10.0 over 2.9.0 and skips dirs/non-execs"
else
  fail "expected 'v2.10.0:serve', got '$out'"
fi

# 5. Watcher cleans up its sleep child when server exits.
SHORT_BIN="$TMP_ROOT/short_bin"
mkdir -p "$SHORT_BIN"
cat >"$SHORT_BIN/terraform-ls" <<'EOF'
#!/usr/bin/env sh
sleep 1
EOF
chmod +x "$SHORT_BIN/terraform-ls"

SLEEP_MARKER=593
env PATH="$SHORT_BIN:$PATH" \
  TERRAFORM_LSP_MAX_RSS_KB=768000 \
  TERRAFORM_LSP_POLL_SECS="$SLEEP_MARKER" \
  TERRAFORM_LSP_IDLE_SECS=86400 \
  "$SHIM" >/dev/null
# Give OS a brief moment to reap the killed sleep process.
sleep 1
if pgrep -f "^sleep $SLEEP_MARKER$" >/dev/null 2>&1; then
  fail "orphaned watcher sleep $SLEEP_MARKER process remained after shim exit"
else
  pass "watcher kills sleep child on shim exit"
fi

# 6. Watcher enforces RSS cap and kills child cleanly.
SLOW_BIN="$TMP_ROOT/slow_bin"
mkdir -p "$SLOW_BIN"
cat >"$SLOW_BIN/terraform-ls" <<'EOF'
#!/usr/bin/env sh
exec sleep 30
EOF
chmod +x "$SLOW_BIN/terraform-ls"

err_file="$TMP_ROOT/rss_err.txt"
set +e
env PATH="$SLOW_BIN:$PATH" \
  TERRAFORM_LSP_MAX_RSS_KB=1 \
  TERRAFORM_LSP_POLL_SECS=1 \
  TERRAFORM_LSP_IDLE_SECS=0 \
  "$SHIM" >/dev/null 2>"$err_file"
rc=$?
set -e
if [ "$rc" -ne 0 ] && grep -q 'exceeded cap 1KB' "$err_file"; then
  pass "watcher enforces RSS cap and terminates server"
else
  fail "expected RSS cap kill (rc=$rc, stderr=$(cat "$err_file"))"
fi

# 7. Watcher exits cleanly instead of spinning if sleep fails.
REAL_SLEEP=$(command -v sleep)
FAIL_SLEEP_BIN="$TMP_ROOT/fail_sleep_bin"
SLEEP_CALLS="$TMP_ROOT/sleep_calls.log"
mkdir -p "$FAIL_SLEEP_BIN"
cat >"$FAIL_SLEEP_BIN/sleep" <<EOF
#!/usr/bin/env sh
printf 'call\n' >>"$SLEEP_CALLS"
exit 1
EOF
chmod +x "$FAIL_SLEEP_BIN/sleep"
cat >"$FAIL_SLEEP_BIN/terraform-ls" <<EOF
#!/usr/bin/env sh
exec "$REAL_SLEEP" 1
EOF
chmod +x "$FAIL_SLEEP_BIN/terraform-ls"

env PATH="$FAIL_SLEEP_BIN:$PATH" \
  TERRAFORM_LSP_MAX_RSS_KB=768000 \
  TERRAFORM_LSP_POLL_SECS=1 \
  TERRAFORM_LSP_IDLE_SECS=86400 \
  "$SHIM" >/dev/null
sleep_count=$(wc -l <"$SLEEP_CALLS" | tr -d ' ')
if [ "$sleep_count" -eq 1 ]; then
  pass "watcher exits cleanly on sleep failure without spinning"
else
  fail "expected 1 sleep call on sleep failure, got $sleep_count"
fi

printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
