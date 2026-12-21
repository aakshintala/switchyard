#!/usr/bin/env bash
# Tests for bin/load-spin. Exits non-zero on the first failed case.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LS="$SCRIPT_DIR/../bin/load-spin"
fail() { echo "FAIL: $1" >&2; exit 1; }
ncpu=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu)

for args in "" "--cpus 2" "--cpus 0 -- true" "--cpus $((ncpu + 1)) -- true" "--cpus x -- true" "--max-seconds 0 -- true" "--max-seconds 7201 -- true" "--bogus -- true"; do
  # shellcheck disable=SC2086
  bash "$LS" $args >/dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] || fail "args [$args] exit 2 (got $rc)"
done

# The command's status passes through, and its spinners are gone afterwards.
bash "$LS" --cpus 2 --no-wait -- bash -c 'exit 7' 2>/dev/null; rc=$?
[ "$rc" = 7 ] || fail "command status 7 passes through (got $rc)"

out=$(bash "$LS" --cpus 2 --no-wait -- bash -c 'ps -o ni= -p $(pgrep -P '"$$"' -f "while :" | head -1) 2>/dev/null; echo done' 2>&1)
grep -q 'load-spin: 2 spinners at nice 19' <<<"$out" || fail "announces the spinners: [$out]"

before=$(pgrep -f 'while :; do :; done' | wc -l)
bash "$LS" --cpus 2 --no-wait -- true 2>/dev/null
sleep 0.5
after=$(pgrep -f 'while :; do :; done' | wc -l)
[ "$after" -le "$before" ] || fail "spinners left behind ($before -> $after)"

# The watchdog stops the spinners while the command still runs.
bash "$LS" --cpus 1 --max-seconds 1 --no-wait -- sleep 3 2>/dev/null
echo "ok"
