#!/usr/bin/env bash
# Tests bin/yard-watch against a stub yard that serves canned `wait` output.
# The stub prints the posts in $T/posts (tab-separated, one per line) whose id
# is above --after, fails while $T/fail exists, and sleeps a little so the loop
# does not spin. Each call appends a line to $T/calls; the tests sync on that:
# a round that has started proves the round before it was fully processed.
# Every watcher stops through ROLE_INBOX_STOP.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
YW="$SCRIPT_DIR/../bin/yard-watch"

T="$(mktemp -d "${TMPDIR:-/tmp}/test-yard-watch.XXXXXX")"
T="$(cd "$T" && pwd -P)"
finish() {
  : >"$T/stop"
  wait
  rm -rf "$T"
}
trap finish EXIT

fail() {
  echo "FAIL: $1" >&2
  echo "--- output:" >&2
  cat "$T/out" >&2 2>/dev/null
  exit 1
}

wait_for() {
  local i
  for i in $(seq 1 75); do
    grep -qF -- "$2" "$1" 2>/dev/null && return 0
    sleep 0.2
  done
  return 1
}

ncalls() { wc -l <"$T/calls" 2>/dev/null | tr -d ' '; }

# rounds <k>: block until the stub has been called k more times.
rounds() {
  local want i
  want=$(($(ncalls) + $1))
  for i in $(seq 1 300); do
    [ "$(ncalls)" -ge "$want" ] && return 0
    sleep 0.1
  done
  return 1
}

count() { grep -cF -- "$2" "$1" 2>/dev/null || true; }

cat >"$T/yard" <<'EOS'
#!/usr/bin/env bash
echo call >>"$YW_DIR/calls"
[ -e "$YW_DIR/fail" ] && { echo "yard: yardd is down" >&2; exit 1; }
after=0
while [ $# -gt 0 ]; do
  case $1 in --after) after=$2; shift ;; esac
  shift
done
echo "yard: config x: role r's table is in the config file: roles.d/r.toml" >&2
while IFS= read -r line; do
  id=${line%%$'\t'*}
  if [ "$id" -gt "$after" ]; then printf '%s\n' "$line"; fi
done <"$YW_DIR/posts"
echo "seen: topic 99"
sleep 0.3
exit 0
EOS
chmod +x "$T/yard"

post() { printf '%s\t1\t%s\t%s\tpost\t-\t-\t%s\n' "$1" "$2" "$3" "$4" >>"$T/posts"; }

export YW_DIR="$T" YARD_BIN="$T/yard" XDG_CACHE_HOME="$T/cache" ROLE_INBOX_STOP="$T/stop" \
  YARD_WATCH_RETRY_S=1 YARD_CONFIG="$T/yard.toml"
: >"$T/posts"
: >"$T/calls"
post 10 coordinator switchyard "old post to switchyard"

start() {
  : >"$T/out"
  bash "$YW" "$@" >"$T/out" 2>>"$T/err" &
  pid=$!
}
stopit() {
  : >"$T/stop"
  wait "$pid" 2>/dev/null
  rm -f "$T/stop"
}

# --- no state, no --after: start at the newest post ---
start switchyard
wait_for "$T/out" "READY yard:switchyard" || fail "READY not printed"
rounds 2 || fail "stub not called twice"
post 11 design switchyard "a post to switchyard"
post 12 design all "an untagged broadcast"
post 13 switchyard all "my own post"
post 14 owner all "an owner broadcast"
post 15 flywheel all "Ask SwitchYard to look"
post 16 design flywheel "a post to someone else"
wait_for "$T/cache/agents/yard-watch/switchyard.last" 16 || fail "post 16 not processed"
wait_for "$T/out" "INBOX yard:switchyard/14" || fail "owner post to all not printed"
wait_for "$T/out" "INBOX yard:switchyard/15" || fail "post naming the role not printed"
grep -qF "INBOX yard:switchyard/11 (" "$T/out" || fail "tagged post not printed"
grep -qF "post 11 from design to switchyard" "$T/out" || fail "block header missing"
grep -qF "a post to switchyard" "$T/out" || fail "tagged body missing"
grep -qF "/10" "$T/out" && fail "old post printed"
grep -qF "/12" "$T/out" && fail "untagged broadcast printed"
grep -qF "/13" "$T/out" && fail "own post printed"
grep -qF "/16" "$T/out" && fail "post to another role printed"
grep -qF "seen:" "$T/out" && fail "seen line leaked"
grep -qF "roles.d" "$T/out" && fail "stderr noise leaked"
wait_for "$T/out" "HEARTBEAT" || fail "no heartbeat"
rounds 2 || fail "no round after the posts"
[ "$(count "$T/out" "INBOX yard:switchyard/11 ")" = 1 ] || fail "post printed more than once"
[ "$(cat "$T/cache/agents/yard-watch/switchyard.last")" = 16 ] || fail "last id not kept"
stopit

# --- a restart does not reprint ---
start switchyard
rounds 2 || fail "stub not called twice after restart"
grep -q "^INBOX" "$T/out" && fail "restart reprinted a post"
post 17 design switchyard "after the restart"
wait_for "$T/out" "INBOX yard:switchyard/17" || fail "post after a restart not printed"
stopit

# --- --after overrides the state ---
start switchyard --after 10
wait_for "$T/out" "INBOX yard:switchyard/11" || fail "--after 10 did not replay post 11"
stopit

# --- a failing yard: one lost line, one restored line ---
: >"$T/fail"
start surveyor --after 0
wait_for "$T/out" "INBOX-WATCH lost yard:surveyor" || fail "lost line not printed"
rounds 3 || fail "no retries"
[ "$(count "$T/out" "INBOX-WATCH lost")" = 1 ] || fail "lost printed more than once"
rm -f "$T/fail"
wait_for "$T/out" "INBOX-WATCH restored yard:surveyor" || fail "restored line not printed"
rounds 2 || fail "no round after restore"
[ "$(count "$T/out" "INBOX-WATCH restored")" = 1 ] || fail "restored printed more than once"
stopit

echo "PASS: yard-watch"
