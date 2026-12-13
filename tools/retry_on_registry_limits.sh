#!/usr/bin/env bash
# Runs a command and, when it fails because a dependency registry refused or
# rate-limited the runner, runs it again: at most two more attempts, after a
# wait. Any other failure (a compile error, a failing test, an out-of-memory)
# is never retried. The exit status is the last attempt's.
#
# Why (#224): Build Android downloads every Gradle dependency again on each run,
# inside the container of `make android`. Maven Central and the Gradle plugin
# portal sometimes answer the GitHub runners with `429 Too Many Requests`, or
# the portal fails to proxy a Kotlin artifact (`Could not find
# org.jetbrains.kotlin:...`). Flutter retries Gradle once at once, which fails
# again; the wait of a minute or two is meant to let it through. Retried in the
# same job, a new attempt is expected to reuse the images of `make android` from
# podman's layer cache, and so to cost the wait and the Gradle build, not the 20
# minutes of images: read from podman and the makefile, not yet seen; to
# confirm on the first run that retries (« Using cache » in attempt 2).
#
# A failed attempt is retried only when its output (stdout and stderr) holds
# one of the signatures below, as fixed strings. Each attempt's output is
# printed as it comes, under a line naming the attempt, and kept in a temporary
# file under $RUNNER_TEMP (or $TMPDIR, or /tmp): never in the working tree,
# which the app image copies.
#
# Usage: tools/retry_on_registry_limits.sh <command> [args...]
#   REGISTRY_RETRY_DELAYS  the two waits in seconds, before the second and the
#                          third attempt (default "60 120"; the tests use "0 0")
#
# CI: the Build step of .github/workflows/build-android.yml. Tests:
# tools/retry_on_registry_limits_test.sh (the `test-plan` job of Analyze and Test).
set -uo pipefail

signatures=(
  'status code 429'
  'Too Many Requests'
  "Could not GET 'https://repo.maven.apache.org"
  "Could not GET 'https://plugins.gradle.org"
  'Could not find org.jetbrains.kotlin:'
)

if [[ $# -eq 0 ]]; then
  echo "Usage: $0 <command> [args...]" >&2
  exit 2
fi

read -r -a delays <<<"${REGISTRY_RETRY_DELAYS:-60 120}"
if [[ ${#delays[@]} -ne 2 ]]; then
  echo "REGISTRY_RETRY_DELAYS must hold two waits in seconds, got '${REGISTRY_RETRY_DELAYS:-}'" >&2
  exit 2
fi
for delay in "${delays[@]}"; do
  if ! [[ "$delay" =~ ^[0-9]+$ ]]; then
    echo "REGISTRY_RETRY_DELAYS must hold whole numbers of seconds, got '$delay'" >&2
    exit 2
  fi
done

warn() {
  if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    echo "::warning::$*"
  else
    echo "warning: $*"
  fi
}

log=$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/registry-retry.XXXXXX") || exit 2
trap 'rm -f "$log"' EXIT

max_attempts=$((${#delays[@]} + 1))
attempt=1
while :; do
  echo "==== retry_on_registry_limits: attempt $attempt of $max_attempts: $* ===="
  "$@" 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}
  if [[ $status -eq 0 ]]; then
    exit 0
  fi

  matched=
  for signature in "${signatures[@]}"; do
    if grep -q -F -e "$signature" "$log"; then
      matched=$signature
      break
    fi
  done

  if [[ -z "$matched" ]]; then
    echo "==== retry_on_registry_limits: attempt $attempt failed (exit $status), not on a registry limit: no retry ===="
    exit "$status"
  fi
  if [[ $attempt -ge $max_attempts ]]; then
    warn "attempt $attempt of $max_attempts failed (exit $status) on a registry limit ('$matched'): no attempt left"
    exit "$status"
  fi

  delay=${delays[$((attempt - 1))]}
  warn "attempt $attempt of $max_attempts failed (exit $status) on a registry limit ('$matched'): retrying in ${delay} s"
  sleep "$delay"
  attempt=$((attempt + 1))
done
