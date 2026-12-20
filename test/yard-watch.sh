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

has() { grep -qF -- "$2" "$1" 2>/dev/null; }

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
shown=0
while IFS= read -r line; do
  id=${line%%$'\t'*}
  if [ "$id" = file ]; then
    [ "$shown" = 1 ] && printf '%s\n' "$line"
  elif [ "$id" -gt "$after" ]; then shown=1; printf '%s\n' "$line"
  else shown=0; fi
done <"$YW_DIR/posts"
echo "seen: topic 99"
sleep 0.3
exit 0
EOS
chmod +x "$T/yard"

post() { printf '%s\t1\t%s\t%s\tpost\t-\t-\t%s\n' "$1" "$2" "$3" "$4" >>"$T/posts"; }
fileline() { printf 'file\t%s\tdoc\t%s\t%s\n' "$1" "$2" "$3" >>"$T/posts"; }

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
rounds 2 || fail "stub not called twice"
has "$T/out" "READY yard:switchyard" || fail "READY not printed"
post 11 design switchyard "a post to switchyard"
post 12 design all "an untagged broadcast"
post 13 switchyard all "my own post"
post 14 owner all "an owner broadcast"
post 15 flywheel all "Ask SwitchYard to look"
post 16 design flywheel "a post to someone else"
rounds 2 || fail "no round after the posts"
has "$T/cache/agents/yard-watch/switchyard.last" 16 || fail "post 16 not processed"
has "$T/out" "INBOX yard:switchyard/14" || fail "owner post to all not printed"
has "$T/out" "INBOX yard:switchyard/15" || fail "post naming the role not printed"
grep -qF "INBOX yard:switchyard/11 (" "$T/out" || fail "tagged post not printed"
grep -qF "post 11 from design to switchyard" "$T/out" || fail "block header missing"
grep -qF "a post to switchyard" "$T/out" || fail "tagged body missing"
grep -qF "/10" "$T/out" && fail "old post printed"
grep -qF "/12" "$T/out" && fail "untagged broadcast printed"
grep -qF "/13" "$T/out" && fail "own post printed"
grep -qF "/16" "$T/out" && fail "post to another role printed"
grep -qF "seen:" "$T/out" && fail "seen line leaked"
grep -qF "roles.d" "$T/out" && fail "stderr noise leaked"
has "$T/out" "HEARTBEAT" || fail "no heartbeat"
rounds 2 || fail "no further round"
[ "$(count "$T/out" "INBOX yard:switchyard/11 ")" = 1 ] || fail "post printed more than once"
[ "$(cat "$T/cache/agents/yard-watch/switchyard.last")" = 16 ] || fail "last id not kept"
stopit

# --- a restart does not reprint ---
start switchyard
rounds 2 || fail "stub not called twice after restart"
grep -q "^INBOX" "$T/out" && fail "restart reprinted a post"
post 17 design switchyard "after the restart"
rounds 2 || fail "no round after post 17"
has "$T/out" "INBOX yard:switchyard/17" || fail "post after a restart not printed"
stopit

# --- --after overrides the state ---
start switchyard --after 10
rounds 2 || fail "no round with --after"
has "$T/out" "INBOX yard:switchyard/11" || fail "--after 10 did not replay post 11"
stopit

# --- file lines ride with a delivered post ---
start switchyard
rounds 2 || fail "no round before file posts"
post 18 design switchyard "post with files"
fileline 5 120 a.txt
fileline 6 30 b.md
post 19 design flywheel "post to someone else with files"
fileline 7 40 hidden.txt
post 20 design switchyard "post without files"
rounds 3 || fail "no round after file posts"
has "$T/out" "file 5 a.txt (120 bytes): yard file get 5 --out <path>" || fail "first file line missing"
has "$T/out" "file 6 b.md (30 bytes): yard file get 6 --out <path>" || fail "second file line missing"
has "$T/out" "hidden.txt" && fail "undelivered post file line printed"
has "$T/out" "INBOX yard:switchyard/20" || fail "post without files not printed"
[ "$(count "$T/out" "file ")" = 2 ] || fail "unexpected file lines"
stopit

# --- a failing yard: one lost line, one restored line ---
: >"$T/fail"
start surveyor --after 0
rounds 3 || fail "no retries"
has "$T/out" "INBOX-WATCH lost yard:surveyor" || fail "lost line not printed"
[ "$(count "$T/out" "INBOX-WATCH lost")" = 1 ] || fail "lost printed more than once"
rm -f "$T/fail"
rounds 2 || fail "no round after restore"
has "$T/out" "INBOX-WATCH restored yard:surveyor" || fail "restored line not printed"
[ "$(count "$T/out" "INBOX-WATCH restored")" = 1 ] || fail "restored printed more than once"
stopit

echo "PASS: yard-watch"
