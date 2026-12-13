#!/usr/bin/env bash
# Tests of tools/retry_on_registry_limits.sh, with bash only: a fake command
# plays one scripted attempt per call (its output, on stdout or stderr, and its
# exit status), and a fake `sleep` first on PATH records the waits instead of
# waiting. Each case runs from an empty folder of its own, standing for the
# working tree that the app image copies: the fake command records what that
# folder holds while it runs, and it must stay empty (the script's log belongs
# in $RUNNER_TEMP).
#
# Usage: tools/retry_on_registry_limits_test.sh   (CI: the `test-plan` job of Analyze and Test)
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/retry_on_registry_limits.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
passed=0
failed=0

mkdir -p "$work/bin"
cat >"$work/bin/sleep" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CASE_DIR/sleeps"
FAKE
cat >"$work/bin/fake-build" <<'FAKE'
#!/usr/bin/env bash
# Attempt n plays $CASE_DIR/attempt-<n>: first line the exit status, then the
# output lines; a line starting with "err:" goes to stderr.
n=$(($(cat "$CASE_DIR/calls" 2>/dev/null || echo 0) + 1))
ls -A . >>"$CASE_DIR/cwd-seen"
echo "$n" >"$CASE_DIR/calls"
printf '%s\n' "$*" >>"$CASE_DIR/args"
plan="$CASE_DIR/attempt-$n"
[[ -f "$plan" ]] || { echo "fake-build: no plan for attempt $n" >&2; exit 99; }
status=$(head -n 1 "$plan")
tail -n +2 "$plan" | while IFS= read -r line; do
  if [[ "$line" == err:* ]]; then echo "${line#err:}" >&2; else echo "$line"; fi
done
exit "$status"
FAKE
chmod +x "$work/bin/sleep" "$work/bin/fake-build"

# new_case <name> <attempt plan>...: each plan is "<status>|<line>|<line>...".
new_case() {
  case_dir="$work/$1"
  shift
  mkdir -p "$case_dir/tmp" "$case_dir/cwd"
  local n=1 plan
  for plan in "$@"; do
    tr '|' '\n' <<<"$plan" >"$case_dir/attempt-$n"
    n=$((n + 1))
  done
}

# run_case [VAR=value...]: runs the script on the fake command, in the current
# case and from its empty folder, with the given environment; sets $status,
# $out (stdout and stderr).
run_case() {
  set +e
  out=$(cd "$case_dir/cwd" && env PATH="$work/bin:$PATH" CASE_DIR="$case_dir" RUNNER_TEMP="$case_dir/tmp" \
    GITHUB_ACTIONS= "$@" bash "$script" fake-build --mode debug 2>&1)
  status=$?
  set -e
}

check() {
  local name=$1 expected_status=$2 expected_calls=$3 expected_sleeps=$4
  local calls sleeps problems=()
  calls=$(cat "$case_dir/calls" 2>/dev/null || echo 0)
  sleeps=$(paste -sd' ' "$case_dir/sleeps" 2>/dev/null || true)
  [[ "$status" == "$expected_status" ]] || problems+=("exit $status, expected $expected_status")
  [[ "$calls" == "$expected_calls" ]] || problems+=("$calls attempts, expected $expected_calls")
  [[ "$sleeps" == "$expected_sleeps" ]] || problems+=("waits '$sleeps', expected '$expected_sleeps'")
  if [[ -n "$(ls -A "$case_dir/tmp")" ]]; then problems+=("log left in RUNNER_TEMP"); fi
  if [[ -s "$case_dir/cwd-seen" ]]; then
    problems+=("the working folder held '$(sort -u "$case_dir/cwd-seen" | paste -sd' ')' during an attempt")
  fi
  if [[ -n "$(ls -A "$case_dir/cwd")" ]]; then problems+=("files left in the working folder"); fi
  if ((${#problems[@]} == 0)); then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name: ${problems[*]}"
    echo "$out" | sed 's/^/    | /'
  fi
}

expect_output() {
  local name=$1 text=$2
  if grep -q -F -e "$text" <<<"$out"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name: output lacks '$text'"
  fi
}

maven_429="> Could not GET 'https://repo.maven.apache.org/maven2/org/jetbrains/kotlin/kotlin-stdlib/2.0.21/kotlin-stdlib-2.0.21.pom'. Received status code 429 from server: Too Many Requests"

# Success at the first attempt: run once, no wait.
new_case success-first "0|BUILD SUCCESSFUL|✅ Output extracted: ./BULL-debug.apk"
run_case
check "success at the first attempt" 0 1 ""
expect_output "the command's own output is printed" "BULL-debug.apk"
expect_output "the attempt is named" "attempt 1 of 3: fake-build --mode debug"
if [[ "$(cat "$case_dir/args")" == "--mode debug" ]]; then passed=$((passed + 1)); else
  failed=$((failed + 1)); echo "FAIL: arguments not passed as given: $(cat "$case_dir/args")"; fi

# A registry limit, then success: one retry after the first wait (the defaults).
new_case limit-then-success "1|FAILURE: Build failed with an exception.|$maven_429|BUILD FAILED in 19s" "0|BUILD SUCCESSFUL"
run_case
check "a registry limit then success" 0 2 "60"
expect_output "the first attempt's log stays readable" "BUILD FAILED in 19s"
expect_output "the second attempt's log stays readable" "BUILD SUCCESSFUL"
expect_output "the second attempt is named" "attempt 2 of 3"
expect_output "the retry says why and when" "on a registry limit ('status code 429'): retrying in 60 s"

# A registry limit three times: three attempts, two waits, the last status.
new_case limit-three-times "1|$maven_429" "1|$maven_429" "3|$maven_429|make: *** [makefile:285: android] Error 3"
run_case
check "a registry limit three times" 3 3 "60 120"
expect_output "the end says no attempt is left" "attempt 3 of 3 failed (exit 3) on a registry limit ('status code 429'): no attempt left"

# A failure with no signature: no retry, its own status.
new_case compile-error "1|lib/main.dart:3:1: Error: Undefined name 'foo'.|Target kernel_snapshot_program failed: Exception|BUILD FAILED in 2m 3s"
run_case
check "an error not recognized" 1 1 ""
expect_output "the end says why there is no retry" "not on a registry limit: no retry"

# The other failures seen on Build Android are not retried either.
new_case heap "1|java.lang.OutOfMemoryError: Java heap space|BUILD FAILED in 27m"
run_case
check "Java heap space" 1 1 ""
new_case git-403 "101|fatal: unable to access 'https://github.com/SatoshiPortal/bbqr-rust.git/': The requested URL returned error: 403"
run_case
check "a 403 of a git clone" 101 1 ""

# Each signature alone is recognized, on stdout or on stderr.
signature_lines=(
  "Received status code 429 from server"
  "err:Too Many Requests"
  "err:> Could not GET 'https://repo.maven.apache.org/maven2/a.pom'. Received status code 503 from server: Service Unavailable"
  "> Could not GET 'https://plugins.gradle.org/m2/a.pom'. Read timed out"
  "err:> Could not find org.jetbrains.kotlin:kotlin-stdlib:2.0.21."
)
i=0
for line in "${signature_lines[@]}"; do
  i=$((i + 1))
  new_case "signature-$i" "1|$line" "0|ok"
  run_case
  check "signature '${line#err:}'" 0 2 "60"
done

# A recognized failure then an unrecognized one: no third attempt.
new_case limit-then-compile "1|$maven_429" "1|Error: Undefined name 'foo'."
run_case
check "a registry limit then a compile error" 1 2 "60"

# A success whose output holds a signature (Flutter's own retry got through).
new_case success-with-signature "0|$maven_429|BUILD SUCCESSFUL"
run_case
check "a success whose output holds a signature" 0 1 ""

# The waits can be set; malformed waits fail before running anything.
new_case custom-delays "1|Too Many Requests" "1|Too Many Requests" "1|Too Many Requests"
run_case REGISTRY_RETRY_DELAYS="0 5"
check "waits set by REGISTRY_RETRY_DELAYS" 1 3 "0 5"
for bad in "60" "60 120 180" "60 x" "-1 5"; do
  new_case "bad-delays" "0|ok"
  rm -f "$case_dir/calls" "$case_dir/sleeps" "$case_dir/cwd-seen"
  run_case REGISTRY_RETRY_DELAYS="$bad"
  check "malformed waits '$bad'" 2 0 ""
done

# No command: usage, status 2.
set +e
out=$(bash "$script" 2>&1)
status=$?
set -e
if [[ $status -eq 2 && "$out" == Usage:* ]]; then passed=$((passed + 1)); else
  failed=$((failed + 1)); echo "FAIL: no command: exit $status, output '$out'"; fi

# In GitHub Actions, the retry is a warning annotation.
new_case annotation "1|Too Many Requests" "0|ok"
set +e
out=$(cd "$case_dir/cwd" && env PATH="$work/bin:$PATH" CASE_DIR="$case_dir" RUNNER_TEMP="$case_dir/tmp" \
  GITHUB_ACTIONS=true bash "$script" fake-build 2>&1)
status=$?
set -e
check "in GitHub Actions" 0 2 "60"
expect_output "the retry is a warning annotation" "::warning::attempt 1 of 3 failed (exit 1) on a registry limit"

echo "retry_on_registry_limits.sh: $passed passed, $failed failed"
((failed == 0))
