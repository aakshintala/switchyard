#!/usr/bin/env bash
# Tests for bin/detach (#2590): a detached command survives SIGTERM to the
# process group of the shell that started it (Fiber's 600 s stop), where a
# plain `nohup <cmd> &` dies; the log ends with the exit line; bad usage exits 2.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DETACH="$SCRIPT_DIR/../bin/detach"

T="$(mktemp -d "${TMPDIR:-/tmp}/test-detach.XXXXXX")"
started=()
cleanup() {
  local p
  for p in "${started[@]+"${started[@]}"}"; do kill -TERM -- "-$p" 2>/dev/null; kill -TERM "$p" 2>/dev/null; done
  rm -rf "$T"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

# wait_file <path>: up to 10 s for a non-empty file.
wait_file() {
  for _ in $(seq 1 100); do [ -s "$1" ] && return 0; sleep 0.1; done
  return 1
}

# gone <pid>: true once the pid has exited (up to 5 s, for the reaper).
gone() {
  for _ in $(seq 1 50); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done
  return 1
}

# group_kill <case> <start-line>: run a parent shell that leads its own process
# group, as Fiber's shell tool does; it runs <start-line>, which writes the
# long command's pid to $T/<case>.pid. Then SIGTERM the parent's whole group.
# Sets gk_pid to the long command's pid.
group_kill() {
  local c="$1" line="$2" ppid
  perl -MPOSIX -e 'setpgid(0,0) or die "setpgid: $!"; exec @ARGV or die' \
    sh -c 'echo $$ > "$1"; '"$line"' > "$2"; exec sleep 60' sh "$T/$c.parent" "$T/$c.pid" &
  wait_file "$T/$c.parent" || fail "$c: parent shell never started"
  ppid=$(cat "$T/$c.parent")
  started+=("$ppid")
  wait_file "$T/$c.pid" || fail "$c: long command pid never written"
  started+=("$(cat "$T/$c.pid")")
  kill -TERM -- "-$ppid" || fail "$c: could not signal the parent's group"
  wait 2>/dev/null
  gone "$ppid" || fail "$c: parent survived its group's SIGTERM"
  gk_pid=$(cat "$T/$c.pid")
}

# --- red: a plain `nohup <cmd> &` stays in the parent's group and dies with it.
group_kill nohup "nohup sleep 30 >'$T/nohup.log' 2>&1 & echo \$!"; pid=$gk_pid
gone "$pid" || fail "nohup stand-in survived the group kill (test cannot see the bug)"
echo "PASS: nohup stand-in dies with its parent's process group"

# --- green: detach moves the command to its own session and group.
group_kill detach "'$DETACH' '$T/detach.log' sleep 30"; pid=$gk_pid
kill -0 "$pid" 2>/dev/null || fail "detached pid $pid died with its parent's process group"
pgid=$(ps -o pgid= -p "$pid" | tr -d ' ')
[ "$pgid" = "$pid" ] || fail "detached pid $pid leads no group (pgid $pgid)"
kill -TERM -- "-$pid"
gone "$pid" || fail "detached pid $pid did not stop on our own kill"
echo "PASS: detached command survives its parent's group kill"

# --- exit line, and the printed pid is what a waiter waits on.
for c in 'true:0' 'false:1' 'exit3:3'; do
  name=${c%%:*}; want=${c##*:}
  case $name in
    exit3) pid=$("$DETACH" "$T/$name.log" sh -c 'echo out; echo err >&2; exit 3') ;;
    *) pid=$("$DETACH" "$T/$name.log" "$name") ;;
  esac
  [[ "$pid" =~ ^[0-9]+$ ]] || fail "$name: stdout is not a pid: $pid"
  started+=("$pid")
  gone "$pid" || fail "$name: pid $pid still running"
  last=$(tail -n 1 "$T/$name.log")
  [ "$last" = "exit=$want" ] || fail "$name: log ends '$last', want 'exit=$want'"
done
{ grep -qx out "$T/exit3.log" && grep -qx err "$T/exit3.log"; } || fail "exit3: log lacks the command's stdout and stderr"
echo "PASS: log ends with exit=<code>"

# The command's output need not end in a newline: the exit line still
# starts its own line, and output that does end in one gets no blank line.
pid=$("$DETACH" "$T/nonl.log" printf x)
started+=("$pid")
gone "$pid" || fail "nonl: printf still running"
[ "$(cat "$T/nonl.log")" = "x
exit=0" ] || fail "nonl: log is '$(cat "$T/nonl.log")', want x then exit=0 on its own line"
pid=$("$DETACH" "$T/nl.log" printf 'x\n')
started+=("$pid")
gone "$pid" || fail "nl: printf still running"
[ "$(cat "$T/nl.log")" = "x
exit=0" ] || fail "nl: log is '$(cat "$T/nl.log")', want no blank line before exit=0"
# A trailing NUL is not a newline either (command substitution would drop it).
pid=$("$DETACH" "$T/nul.log" printf 'x\0')
started+=("$pid")
gone "$pid" || fail "nul: printf still running"
tail8=$(tail -c 8 "$T/nul.log" | od -An -tx1 | tr -d ' \n')
[ "$tail8" = 0a657869743d300a ] || fail "nul: log ends in bytes $tail8, want 0a then exit=0 on its own line"
echo "PASS: exit line starts its own line"

# The printed pid lives as long as the command: a waiter on it sees the end.
# The command blocks opening a FIFO until the test opens it for writing, so it
# is still running for the checks whatever the machine's speed.
mkfifo "$T/gate"
pid=$("$DETACH" "$T/live.log" cat "$T/gate")
started+=("$pid")
kill -0 "$pid" 2>/dev/null || fail "pid $pid gone before the command ended"
! grep -q '^exit=' "$T/live.log" || fail "exit line written before the command ended"
: >"$T/gate"
gone "$pid" || fail "pid $pid outlived its command"
[ "$(tail -n 1 "$T/live.log")" = exit=0 ] || fail "live: exit line missing once the pid ended"
echo "PASS: printed pid lives until the exit line"

# Handshake: by the time detach prints the pid, that pid already leads its own
# session and group, so a group kill right after detach returns cannot reach it.
for n in $(seq 1 20); do
  pid=$("$DETACH" "$T/hs.log" sleep 30)
  started+=("$pid")
  pgid=$(ps -o pgid= -p "$pid" | tr -d ' ')
  [ "$pgid" = "$pid" ] || fail "handshake run $n: pid $pid in group $pgid when detach returned"
  kill -TERM -- "-$pid"
  gone "$pid" || fail "handshake run $n: pid $pid did not stop"
done
echo "PASS: pid leads its own group when detach returns"

# stdin is /dev/null, not the caller's.
pid=$(echo leaked | "$DETACH" "$T/stdin.log" cat)
started+=("$pid")
gone "$pid" || fail "stdin: cat still running"
[ "$(cat "$T/stdin.log")" = exit=0 ] || fail "stdin: command read the caller's stdin: $(cat "$T/stdin.log")"
echo "PASS: stdin is /dev/null"

# --- usage errors exit 2 with one line on stderr.
for args in '' "$T/only-log"; do
  # shellcheck disable=SC2086
  "$DETACH" $args >"$T/u.out" 2>"$T/u.err"; rc=$?
  [ "$rc" = 2 ] || fail "usage '$args': exit $rc, want 2"
  [ "$(wc -l <"$T/u.err" | tr -d ' ')" = 1 ] || fail "usage '$args': stderr not one line"
  [ ! -s "$T/u.out" ] || fail "usage '$args': wrote stdout"
done
"$DETACH" "" true 2>"$T/u.err"; rc=$?
[ "$rc" = 2 ] || fail "empty log: exit $rc, want 2"
"$DETACH" "$T/no/such/dir/log" true >"$T/u.out" 2>"$T/u.err"; rc=$?
[ "$rc" = 2 ] || fail "unwritable log: exit $rc, want 2"
[ ! -s "$T/u.out" ] || fail "unwritable log: printed a pid"
echo "PASS: usage errors exit 2"

echo "ALL PASS: detach"
