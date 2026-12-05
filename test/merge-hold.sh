#!/usr/bin/env bash
# Tests for bin/merge-hold: set, clear and status under a temp XDG_STATE_HOME,
# and a repo argument that is not owner/repo.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOLD="$SCRIPT_DIR/../bin/merge-hold"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-merge-hold.XXXXXX")"
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" XDG_STATE_HOME="$T/state"
DIR="$T/state/agents/merge-hold"

out="$(bash "$HOLD" status 2>&1)" || fail "status with no holds exits 0"
[ "$out" = "merge-hold: no holds" ] || fail "status with no holds: [$out]"

out="$(bash "$HOLD" set acme/widgets until the nightly starts 2>&1)" || fail "set exits 0: [$out]"
[ "$(head -n 1 "$DIR/acme__widgets")" = "until the nightly starts" ] || fail "set writes the reason as the first line"
bash "$HOLD" set acme/other__repo second >/dev/null || fail "set a second repo"

out="$(bash "$HOLD" status acme/widgets)" || fail "status <repo> exits 0"
[ "$out" = "acme/widgets: until the nightly starts" ] || fail "status <repo>: [$out]"
out="$(bash "$HOLD" status)" || fail "status exits 0"
[ "$out" = "$(printf 'acme/other__repo: second\nacme/widgets: until the nightly starts')" ] || fail "status lists every hold: [$out]"

out="$(bash "$HOLD" clear acme/widgets)" || fail "clear exits 0"
[ ! -e "$DIR/acme__widgets" ] || fail "clear removes the file"
out="$(bash "$HOLD" status acme/widgets)" || fail "status after clear exits 0"
[ "$out" = "acme/widgets: no hold" ] || fail "status after clear: [$out]"
bash "$HOLD" clear acme/widgets >/dev/null || fail "clear with no hold exits 0"

for bad in widgets acme/ /widgets acme/w/x '../x/y' 'acme/w x' 'acme/..'; do
  out="$(bash "$HOLD" set "$bad" reason 2>&1)"; rc=$?
  [ "$rc" = 2 ] || fail "set '$bad' exits 2 (got $rc): [$out]"
  grep -q "bad repo" <<<"$out" || fail "set '$bad' names a bad repo: [$out]"
  out="$(bash "$HOLD" status "$bad" 2>&1)"; rc=$?
  [ "$rc" = 2 ] || fail "status '$bad' exits 2 (got $rc)"
done
[ "$(find "$T/state" -type f | wc -l | tr -d ' ')" = 1 ] || fail "bad repos write nothing"

bash "$HOLD" set acme/widgets >/dev/null 2>&1 && fail "set with no reason exits nonzero"
bash "$HOLD" bogus acme/widgets >/dev/null 2>&1 && fail "unknown command exits nonzero"

echo "merge-hold: all cases passed"
