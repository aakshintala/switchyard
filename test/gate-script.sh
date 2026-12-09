#!/usr/bin/env bash
# bin/lib/gate-script.sh: a written gate runs without the lane's Fiber session
# identity, so Fiber's own hub tests don't see it as an in-session client.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
. "$here/../bin/lib/gate-script.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/gate-script.XXXXXX")
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

write_gate_script "$T/gate.sh" "$T/gate.log" 'KEEP=1 ' \
  'bash -c '\''test -z "${FIBER_SESSION_ID:-}" && test -z "${FIBER_HUB_SESSION:-}" && test "$KEEP" = 1 && test "$OTHER" = 2'\''' \
  'test'
FIBER_SESSION_ID=s_test FIBER_HUB_SESSION=h_test OTHER=2 bash "$T/gate.sh" >"$T/out" 2>&1 \
  || fail "gate saw the session identity or lost other env: $(cat "$T/out")"
grep -q 'GATE PASS' "$T/out" || fail "no GATE PASS: $(cat "$T/out")"

# A passing gate still prints the log's step lines, which sit above the tail.
{ echo '== selection: crates; crates: a b'; echo '== a: cargo clippy --all-targets'; seq 1 40; } >"$T/steps.txt"
write_gate_script "$T/gate2.sh" "$T/gate2.log" '' "cat $T/steps.txt" 'test'
bash "$T/gate2.sh" >"$T/out2" 2>&1 || fail "steps gate failed: $(cat "$T/out2")"
grep -qx '== selection: crates; crates: a b' "$T/out2" || fail "no selection line: $(cat "$T/out2")"
grep -qx '== a: cargo clippy --all-targets' "$T/out2" || fail "no step line: $(cat "$T/out2")"

echo 'gate-script: all cases passed'
