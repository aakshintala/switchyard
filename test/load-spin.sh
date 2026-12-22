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

# Stubs: `nice` reports each spinner on the `spin` FIFO and leaves it open in the spinner,
# so the reader gets end-of-file only once every spinner is dead. `sleep` waits for a line
# on the `tick` FIFO, so the test drives the watchdog. Each case has its own FIFOs: a stub
# left over from one case cannot take another's tick.
W=$(mktemp -d) || fail "mktemp"
spinners=()
ls_pid=
cleanup() {
  [ -n "$ls_pid" ] && kill "$ls_pid" 2>/dev/null
  [ ${#spinners[@]} -gt 0 ] && kill "${spinners[@]}" 2>/dev/null
  rm -rf "$W"
}
trap cleanup EXIT
mkdir "$W/bin"
cat >"$W/bin/nice" <<'S'
#!/usr/bin/env bash
exec 8>"$LOAD_SPIN_TEST/spin"
echo "$$ $1 $2" >&8
exec /usr/bin/nice "$@"
S
cat >"$W/bin/sleep" <<'S'
#!/usr/bin/env bash
read -r _ <"$LOAD_SPIN_TEST/tick"
S
chmod +x "$W/bin/nice" "$W/bin/sleep"

# start <case> <spinners> <load-spin args...>: run load-spin with a command that waits for
# a line on fd 4 and exits 7. Returns once every spinner and the command are running; a
# line on fd 6 is then one watchdog tick.
start() {
  local c=$W/$1 n=$2 pid opt level
  shift 2
  mkdir "$c" && mkfifo "$c/spin" "$c/ready" "$c/go" "$c/tick" || fail "cannot stage the FIFOs"
  exec 4<>"$c/go" 5<>"$c/ready" 6<>"$c/tick"
  # shellcheck disable=SC2016
  LOAD_SPIN_TEST="$c" PATH="$W/bin:$PATH" bash "$LS" --cpus "$n" --no-wait "$@" -- \
    bash -c 'echo up >"$1/ready"; read -r _ <"$1/go"; exit 7' _ "$c" 2>"$c/err" &
  ls_pid=$!
  spinners=()
  exec 7<"$c/spin"
  while [ ${#spinners[@]} -lt "$n" ]; do
    read -r -t 30 pid opt level <&7 || fail "only ${#spinners[@]} of $n spinners started"
    [ "$opt $level" = "-n 19" ] || fail "spinner niceness: [$opt $level]"
    spinners+=("$pid")
  done
  read -r -t 30 _ <&5 || fail "the command never started"
}
# all_dead <case>: wait for end-of-file on `spin`. The 30 s bound only ends a failing run;
# elapsed time tells the two apart because Bash 3.2 returns 1 for both.
all_dead() {
  local from=$SECONDS _line
  read -r -t 30 _line <&7
  [ $((SECONDS - from)) -lt 29 ] || fail "$1: spinners still running"
  exec 7<&-
  spinners=()
}

# The command's status passes through, and its spinners are gone afterwards.
start normal 2
grep -q 'load-spin: 2 spinners at nice 19' "$W/normal/err" || fail "announces the spinners: [$(cat "$W/normal/err")]"
echo >&4
wait "$ls_pid"; rc=$?
[ "$rc" = 7 ] || fail "command status 7 passes through (got $rc)"
all_dead "after the command"
echo >&6 # release a `sleep` stub the stopped watchdog left waiting

# The watchdog stops the spinners at its limit, while the command still waits.
start limit 1 --max-seconds 1
echo >&6
all_dead "at the watchdog limit"
echo >&4
wait "$ls_pid"; rc=$?
[ "$rc" = 7 ] || fail "command outlives the watchdog (got $rc)"

# The watchdog also stops them when load-spin itself is killed and cannot clean up.
start killed 2
kill -KILL "$ls_pid"
wait "$ls_pid" 2>/dev/null
ls_pid=
echo >&4
echo >&6
all_dead "after load-spin was killed"
echo "ok"
