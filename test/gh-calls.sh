#!/usr/bin/env bash
# Tests for bin/gh-calls (the call-log reader) and the logging in
# bin/lib/gh-call.sh, with a stand-in gh function (no network).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
GHCALLS="$SCRIPT_DIR/../bin/gh-calls"
LIB="$SCRIPT_DIR/../bin/lib/gh-call.sh"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-gh-calls.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/tmp"
export HOME="$T/home" TMPDIR="$T/tmp"
unset GH_CALL_TEST_LOG GH_CALL_TEST_JITTER

utc_ago() { # utc_ago <seconds>: the UTC time that many seconds ago, log format
  local at=$(($(date +%s) - $1))
  date -u -r "$at" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$at" '+%Y-%m-%dT%H:%M:%SZ'
}

# --- the helper's log line: no flag values, bodies or query strings
(
  # shellcheck disable=SC1090
  . "$LIB"
  # shellcheck disable=SC2329 # gh_call calls it
  gh() { echo "stub $*"; }
  # shellcheck disable=SC2034 # read by gh_call
  GH_CALL_TOOL=tkt-ship
  gh_call_ref "pr=12"
  out=$(gh_call api -X POST "repos/O/N/issues/12/comments?x=SECRETQ" -f body=SECRETF -H "Authorization: token SECRETH" --jq .id)
  [ "$out" = "stub api -X POST repos/O/N/issues/12/comments?x=SECRETQ -f body=SECRETF -H Authorization: token SECRETH --jq .id" ] \
    || fail "gh_call passes args and stdout through: [$out]"
  gh_call pr comment 12 --body SECRETB >/dev/null
  gh_call api graphql -f query=SECRETG >/dev/null
  gh_call_ref ""
  gh_call run view 5 --json status >/dev/null
) || exit 1
LOG="$HOME/.cache/agents/gh-calls.log"
[ "$(wc -l <"$LOG" | tr -d ' ')" = 4 ] || fail "four calls log four lines: [$(cat "$LOG")]"
! grep -q SECRET "$LOG" || fail "no flag value, body or query reaches the log: [$(cat "$LOG")]"
sed -n 1p "$LOG" | grep -qxE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z	tkt-ship	pr=12	api repos/O/N/issues/12/comments' \
  || fail "api line format: [$(sed -n 1p "$LOG")]"
sed -n 2p "$LOG" | grep -qxE '.*	tkt-ship	pr=12	pr comment' || fail "subcommand line: [$(sed -n 2p "$LOG")]"
sed -n 3p "$LOG" | grep -qxE '.*	tkt-ship	pr=12	api graphql' || fail "graphql line: [$(sed -n 3p "$LOG")]"
sed -n 4p "$LOG" | grep -qxE '.*	tkt-ship	-	run view' || fail "no ref logs -: [$(sed -n 4p "$LOG")]"

# a failing gh keeps its exit code and stderr; a call that is no rate limit never sleeps
(
  # shellcheck disable=SC1090
  . "$LIB"
  # shellcheck disable=SC2329 # gh_call calls it
  gh() { echo "gh: Not Found (HTTP 404)" >&2; exit 4; }
  # shellcheck disable=SC2329
  sleep() { echo slept >>"$T/slept"; }
  rc=0; err=$(gh_call api repos/O/N/pulls/1 2>&1 >/dev/null) || rc=$?
  [ "$rc" = 4 ] || fail "gh_call returns gh's exit code (got $rc)"
  [ "$err" = "gh: Not Found (HTTP 404)" ] || fail "gh_call replays stderr: [$err]"
  [ ! -e "$T/slept" ] || fail "a 404 never backs off"
) || exit 1

# an unwritable log never fails the call
(
  # shellcheck disable=SC1090
  . "$LIB"
  # shellcheck disable=SC2329 # gh_call calls it
  gh() { echo ok; }
  out=$(GH_CALL_TEST_LOG=/dev/null/nope/gh-calls.log gh_call api rate_limit 2>/dev/null) || fail "unwritable log fails the call"
  [ "$out" = ok ] || fail "unwritable log keeps stdout: [$out]"
) || exit 1

# --- the reader
export GH_CALL_TEST_LOG="$T/calls.log"
OUT="$(bash "$GHCALLS")"; CODE=$?
[ "$CODE" = 0 ] || fail "no log exits 0 (got $CODE)"
grep -q "no log at $T/calls.log" <<<"$OUT" || fail "no log says so: [$OUT]"

SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
{
  printf '%s\tgh-ci\tpr=1\tapi repos/O/N/pulls/1\n' "$(utc_ago 7200)"
} >"$T/calls.log.1"
{
  printf '%s\tgh-ci\tpr=1\tapi repos/O/N/pulls/1\n' "$(utc_ago 5400)"
  printf '%s\tgh-ci\tpr=2\tapi repos/O/N/pulls/2\n' "$(utc_ago 600)"
  printf '%s\tgh-ci\tpr=2\tapi repos/O/N/commits/%s/check-runs\n' "$(utc_ago 300)" "$SHA"
  printf '%s\ttkt-ship\t-\tpr view\n' "$(utc_ago 60)"
  printf 'not a log line\n'
} >"$T/calls.log"

OUT="$(bash "$GHCALLS")"; CODE=$?
[ "$CODE" = 0 ] || fail "reader exits 0 (got $CODE): [$OUT]"
grep -qx 'gh calls: 5' <<<"$OUT" || fail "reader counts both files and skips bad lines: [$OUT]"
grep -qE '^ *4 gh-ci$' <<<"$OUT" || fail "per-tool count: [$OUT]"
grep -qE '^ *3 api repos/O/N/pulls/N$' <<<"$OUT" || fail "per-endpoint count folds PR numbers: [$OUT]"
grep -qE '^ *1 api repos/O/N/commits/SHA/check-runs$' <<<"$OUT" || fail "per-endpoint count folds SHAs: [$OUT]"

OUT="$(bash "$GHCALLS" --since 1h)"; CODE=$?
[ "$CODE" = 0 ] || fail "--since exits 0 (got $CODE)"
grep -qx 'gh calls in the last 1h: 3' <<<"$OUT" || fail "--since 1h counts the last hour: [$OUT]"
grep -qE '^ *2 gh-ci$' <<<"$OUT" || fail "--since per-tool count: [$OUT]"
grep -qE '^ *1 tkt-ship$' <<<"$OUT" || fail "--since keeps the other tool: [$OUT]"

OUT="$(bash "$GHCALLS" --since 30s)"
grep -qx 'gh calls in the last 30s: 0' <<<"$OUT" || fail "--since 30s finds none: [$OUT]"
! grep -q 'per tool' <<<"$OUT" || fail "no calls prints no tables: [$OUT]"

for bad in "--since" "--since 1y" "--since h" "extra"; do
  # shellcheck disable=SC2086
  bash "$GHCALLS" $bad >/dev/null 2>&1; CODE=$?
  [ "$CODE" = 2 ] || fail "usage error for [$bad] exits 2 (got $CODE)"
done

echo "gh-calls: all cases passed"
