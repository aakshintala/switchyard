#!/usr/bin/env bash
# Tests for bin/tkt-state. Exits non-zero on the first failed case.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TKT="$SCRIPT_DIR/../bin/tkt-state"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-tkt-state.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/tmp"
export HOME="$T/home" TMPDIR="$T/tmp"

S="$T/t.state"

# set/get round trip
bash "$TKT" "$S" set greeting hello || fail "set exits 0"
[ "$(bash "$TKT" "$S" get greeting)" = "hello" ] || fail "get returns the set value"

# A ruling.<slot> key is valid state and writes no journal entry.
RS="$T/ruling.state"
RULING_URL='https://github.com/example/repo/issues/1#issuecomment-1'
bash "$TKT" "$RS" set ruling.review "$RULING_URL" || fail "set ruling.<slot> exits 0"
[ "$(bash "$TKT" "$RS" get ruling.review)" = "$RULING_URL" ] || fail "get returns the ruling.<slot> value"
[ ! -e "${RS%.state}.journal" ] || fail "setting ruling.<slot> writes no journal entry"

# set replaces every line for the key with one line
bash "$TKT" "$S" add color red || fail "first add exits 0"
bash "$TKT" "$S" add color blue || fail "second add exits 0"
bash "$TKT" "$S" set color green || fail "set over a list exits 0"
[ "$(bash "$TKT" "$S" get color)" = "green" ] || fail "set replaces the whole list"
[ "$(bash "$TKT" "$S" list color)" = "green" ] || fail "list after set prints one line"

# add builds a list read by list; get reads the first value
rm -f "$S"
bash "$TKT" "$S" add fruit apple || fail "add apple exits 0"
bash "$TKT" "$S" add fruit banana || fail "add banana exits 0"
[ "$(bash "$TKT" "$S" get fruit)" = "apple" ] || fail "get prints the first value"
[ "$(bash "$TKT" "$S" list fruit)" = "$(printf 'apple\nbanana')" ] || fail "list prints every value"

# model reads refuse duplicate keys rather than silently returning the first value.
MS="$T/model-ambiguous.state"
printf 'model.lane=first\nmodel.lane=second\n' >"$MS"
model_out="$(bash "$TKT" "$MS" get model.lane 2>"$T/err-model-ambiguous.txt")"
model_rc=$?
[ "$model_rc" -eq 3 ] || fail "get of duplicate model.lane exits 3, got $model_rc"
[ -z "$model_out" ] || fail "get of duplicate model.lane prints no chosen value"
grep -qFx 'MODEL-AMBIGUOUS key=model.lane values=first,second' "$T/err-model-ambiguous.txt" \
  || fail "duplicate model.lane names all values"
grep -qF "tkt-state $MS set model.lane <id>" "$T/err-model-ambiguous.txt" \
  || fail "duplicate model.lane names the repair command"

# unset head removes every head line, preserves other lines, and journals each old value
US="$T/unset.state"
UHEAD=0123456789abcdef0123456789abcdef01234567
UHEAD2=1123456789abcdef0123456789abcdef01234567
printf 'first=keep\nhead=%s\nmiddle=stay\nhead=%s\nlast=untouched\n' "$UHEAD" "$UHEAD2" >"$US"
bash "$TKT" --repair "$RULING_URL" "$US" unset head || fail "unset head exits 0"
printf 'first=keep\nmiddle=stay\nlast=untouched\n' >"$T/unset.expected"
cmp -s "$T/unset.expected" "$US" || fail "unset head removes every head line and leaves other lines unchanged"
JUS="${US%.state}.journal"
grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z repair head '"$UHEAD"' -> <none> by '"$RULING_URL"'$' "$JUS" \
  || fail "repair unset head journals the first old head and clears it"
grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z repair head '"$UHEAD2"' -> <none> by '"$RULING_URL"'$' "$JUS" \
  || fail "repair unset head journals every removed head value"
[ "$(wc -l <"$JUS" | tr -d ' ')" = "2" ] || fail "unset head journals one line per removed head value"
# unset grants removes only grant.<digits>, journals each value, and preserves the audit list.
GS="$T/unset-grants.state"
printf 'grant=plain\ngrant.2=202 old-url\ngranted_by=owner\ngranted_round=3\ngrant.foo=keep\ngrant.12=303 new-url\ngrant.2x=keep\nbody_has=Recorded ruling: https://example.invalid/old\n' >"$GS"
bash "$TKT" --repair "$RULING_URL" "$GS" unset grants || fail "unset grants exits 0"
printf 'grant=plain\ngranted_by=owner\ngranted_round=3\ngrant.foo=keep\ngrant.2x=keep\nbody_has=Recorded ruling: https://example.invalid/old\n' >"$T/unset-grants.expected"
cmp -s "$T/unset-grants.expected" "$GS" || fail "unset grants clears only grant.<digits> and preserves other state"
JGS="${GS%.state}.journal"
grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z repair grant[.]2 202 old-url -> <none> by '"$RULING_URL"'$' "$JGS" || fail "repair unset grants journals the first removed value with its key"
grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z repair grant[.]12 303 new-url -> <none> by '"$RULING_URL"'$' "$JGS" || fail "repair unset grants journals every removed value"
[ "$(wc -l <"$JGS" | tr -d ' ')" = "2" ] || fail "unset grants journals one line per removed grant"
GS_EMPTY="$T/unset-grants-empty.state"
printf 'grant=plain\nbody_has=Recorded ruling: https://example.invalid/old\n' >"$GS_EMPTY"
cp "$GS_EMPTY" "$T/unset-grants-empty.expected"
bash "$TKT" --repair "$RULING_URL" "$GS_EMPTY" unset grants || fail "unset grants without grant keys is a safe no-op"
cmp -s "$T/unset-grants-empty.expected" "$GS_EMPTY" || fail "unset grants without grant keys preserves state"
[ ! -e "${GS_EMPTY%.state}.journal" ] || fail "unset grants without grant keys writes no journal"

# unset fix-rounds removes the per-round keys, keeps the rest, journals each value.
FR="$T/unset-fr.state"
printf 'head=%s\nreviewed=abc\nfix_round.1.start=aa\nfix_round.12.verify_job=j1\nfix_round.x.keep=1\nverify.head=vh\nverify.model=m\nverify_keep=1\njob.fix2=jf\njob.fix2.prompt=p\njob.fixx=keep\njob.review=keep\nfixslot=3\nfixopen=2\nround=2\nfindings=/f\nruling.review=r\nmodel.fix=m\n' "$UHEAD" >"$FR"
bash "$TKT" "$FR" unset fix-rounds 2>"$T/err-fr.txt" && fail "unset fix-rounds without provenance is refused"
bash "$TKT" --repair "$RULING_URL" "$FR" unset fix-rounds || fail "repair unset fix-rounds exits 0"
printf 'head=%s\nreviewed=abc\nfix_round.x.keep=1\nverify_keep=1\njob.fixx=keep\njob.review=keep\nround=2\nfindings=/f\nruling.review=r\nmodel.fix=m\n' "$UHEAD" >"$T/unset-fr.expected"
cmp -s "$T/unset-fr.expected" "$FR" || fail "unset fix-rounds removes only the per-round keys"
JFR="${FR%.state}.journal"
[ "$(wc -l <"$JFR" | tr -d ' ')" = "8" ] || fail "unset fix-rounds journals one line per removed key"
grep -Eq 'repair fix_round[.]12[.]verify_job j1 -> <none> by '"$RULING_URL"'$' "$JFR" || fail "unset fix-rounds journals the removed value"
grep -Eq 'repair fixopen 2 -> <none> by ' "$JFR" || fail "unset fix-rounds journals fixopen"

NGS="$T/unset-non-head.state"
printf 'gate=required\nother=unchanged\n' >"$NGS"
cp "$NGS" "$T/unset-non-head.expected"
bash "$TKT" "$NGS" unset gate 2>"$T/err-unset-gate.txt" && fail "unset of a non-head key exits non-zero"
[ "$?" = "2" ] || fail "unset of a non-head key exits 2"
grep -Fq 'head' "$T/err-unset-gate.txt" || fail "unset of a non-head key names head as the only accepted key"
cmp -s "$T/unset-non-head.expected" "$NGS" || fail "rejected unset leaves the state file byte-identical"
[ ! -e "${NGS%.state}.journal" ] || fail "rejected unset leaves the journal untouched"
cp "$JUS" "$T/unset.journal.expected"
bash "$TKT" --repair "$RULING_URL" "$US" unset head 2>"$T/err-unset-absent.txt" && fail "unset of an absent head exits non-zero"
[ "$?" = "2" ] || fail "unset of an absent head exits 2"
grep -Fq 'head' "$T/err-unset-absent.txt" || fail "unset of an absent head names head"
cmp -s "$T/unset.expected" "$US" || fail "unset of an absent head leaves the state file unchanged"
cmp -s "$T/unset.journal.expected" "$JUS" || fail "unset of an absent head leaves the journal unchanged"

# values with spaces and = survive
bash "$TKT" "$S" set note "a b=c d" || fail "set of a value with spaces and = exits 0"
[ "$(bash "$TKT" "$S" get note)" = "a b=c d" ] || fail "a value with spaces and = survives"
bash "$TKT" "$S" add note "x=y z" || fail "add of a value with = exits 0"
[ "$(bash "$TKT" "$S" list note)" = "$(printf 'a b=c d\nx=y z')" ] || fail "list keeps spaces and ="

# a key that is a prefix of another key does not match it
bash "$TKT" "$S" set ab deep || fail "set ab exits 0"
bash "$TKT" "$S" get a >/dev/null 2>"$T/err-prefix.txt" && fail "get of a prefix-only key exits non-zero"
[ "$?" = "2" ] || fail "get of a prefix-only key exits 2"
grep -q 'a' "$T/err-prefix.txt" || fail "get of a prefix-only key names the key"

# lines without = hold no value
printf 'bareline\n' >>"$S"
bash "$TKT" "$S" get bareline >/dev/null 2>&1 && fail "a line without = is not a value"
[ "$?" = "2" ] || fail "a line without = exits 2"

# get of a missing key exits 2 and names the key on stderr
out="$(bash "$TKT" "$S" get nope 2>"$T/err-get.txt")" && fail "get of a missing key exits non-zero"
[ "$?" = "2" ] || fail "get of a missing key exits 2"
[ -z "$out" ] || fail "get of a missing key prints nothing on stdout"
grep -q 'nope' "$T/err-get.txt" || fail "get of a missing key names the key"

# get on a state file that does not exist yet is a missing key
bash "$TKT" "$T/fresh.state" get k >/dev/null 2>"$T/err-fresh.txt" && fail "get on a missing file exits non-zero"
[ "$?" = "2" ] || fail "get on a missing file exits 2"
grep -q 'k' "$T/err-fresh.txt" || fail "get on a missing file names the key"

# list of a missing key prints nothing and exits 0
out="$(bash "$TKT" "$S" list never-there 2>"$T/err-list.txt")" || fail "list of a missing key exits 0"
[ -z "$out" ] || fail "list of a missing key prints nothing"
out="$(bash "$TKT" "$T/fresh.state" list k)" || fail "list on a missing file exits 0"
[ -z "$out" ] || fail "list on a missing file prints nothing"

# require: all present exits 0; the first missing key is named with exit 2
bash "$TKT" "$S" require fruit note >/dev/null || fail "require of present keys exits 0"
bash "$TKT" "$S" require fruit absent-key 2>"$T/err-req.txt" && fail "require with a missing key exits non-zero"
[ "$?" = "2" ] || fail "require with a missing key exits 2"
grep -q 'absent-key' "$T/err-req.txt" || fail "require names the missing key"

# a held lock makes set exit 2 and names the pid in the lock
# (TKT_STATE_LOCK_WAIT=1 keeps the wait-bound default of 30 s out of the suite)
S2="$T/l.state"
mkdir "$S2.lock"
echo "424242" >"$S2.lock/pid"
TKT_STATE_LOCK_WAIT=1 bash "$TKT" "$S2" set k v 2>"$T/err-lock.txt" && fail "set under a held lock exits non-zero"
[ "$?" = "2" ] || fail "set under a held lock exits 2"
grep -q '424242' "$T/err-lock.txt" || fail "a held lock names the pid in the lock"
[ ! -e "$S2" ] || fail "a held lock writes nothing"
[ -d "$S2.lock" ] || fail "a held lock is left in place"
rm -rf "$S2.lock"

# a lock without a pid file still blocks with exit 2
# (TKT_STATE_LOCK_WAIT=1 keeps the wait-bound default of 30 s out of the suite)
S4="$T/nl.state"
mkdir "$S4.lock"
TKT_STATE_LOCK_WAIT=1 bash "$TKT" "$S4" set k v 2>"$T/err-nl-lock.txt" && fail "set under a pid-less lock exits non-zero"
[ "$?" = "2" ] || fail "set under a pid-less lock exits 2"
grep -q 'tkt-state: state locked$' "$T/err-nl-lock.txt" || fail "a pid-less lock uses the generic message"
[ -d "$S4.lock" ] || fail "a pid-less lock is left in place"
rm -rf "$S4.lock"

# a write into a missing directory exits 2 instead of hanging or writing elsewhere
bash "$TKT" "$T/nodir/s.state" set k v 2>/dev/null && fail "set into a missing directory exits non-zero"
[ "$?" = "2" ] || fail "set into a missing directory exits 2"

# a successful write leaves no lock behind
bash "$TKT" "$S" set greeting hi || fail "set exits 0"
[ ! -e "$S.lock" ] || fail "a successful write removes its lock"

# a value with a newline exits 2 and is not stored
bash "$TKT" "$S" set bad "$(printf 'x\ny')" 2>"$T/err-nl.txt" && fail "a value with a newline exits non-zero"
[ "$?" = "2" ] || fail "a value with a newline exits 2"
bash "$TKT" "$S" get bad >/dev/null 2>&1 && fail "a rejected value is not stored"
[ "$?" = "2" ] || fail "a rejected value stays missing"

# set head only stores a full 40-hex commit SHA; a short SHA would compare
# unequal to the worktree HEAD and report bogus drift on the next command
HS="$T/head.state"
bash "$TKT" "$HS" set head abc1234 2>"$T/err-short-head.txt" && fail "set head with a short SHA exits non-zero"
[ "$?" = "2" ] || fail "set head with a short SHA exits 2"
grep -q 'head' "$T/err-short-head.txt" || fail "a short head names the key"
[ ! -e "$HS" ] || fail "a rejected short head writes nothing"
FULL=0123456789abcdef0123456789abcdef01234567
bash "$TKT" --repair "$RULING_URL" "$HS" set head "$FULL" || fail "set head with a full SHA exits 0"
[ "$(bash "$TKT" "$HS" get head)" = "$FULL" ] || fail "get returns the stored full head"
JH="${HS%.state}.journal"
grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z head <none> -> '"$FULL"'$' "$JH" \
  || fail "setting an unset head journals the move from <none>"
HEAD_MOVES="$(wc -l <"$JH" | tr -d ' ')"
bash "$TKT" --repair "$RULING_URL" "$HS" set head "$FULL" || fail "setting the same head exits 0"
[ "$(wc -l <"$JH" | tr -d ' ')" = "$((HEAD_MOVES + 1))" ] || fail "repairing the same head still journals the repair"
grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z repair head '"$FULL"' -> '"$FULL"' by '"$RULING_URL"'$' "$JH" \
  || fail "repairing an unchanged head records the repair URL"
HEAD_MOVES="$(wc -l <"$JH" | tr -d ' ')"
NEXT=1123456789abcdef0123456789abcdef01234567
bash "$TKT" --repair "$RULING_URL" "$HS" set head "$NEXT" || fail "changing head exits 0"
grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z head '"$FULL"' -> '"$NEXT"'$' "$JH" \
  || fail "changing head journals the previous and new values"
HEAD_MOVES="$(wc -l <"$JH" | tr -d ' ')"
bash "$TKT" "$HS" set note unchanged || fail "setting another key exits 0"
[ "$(wc -l <"$JH" | tr -d ' ')" = "$HEAD_MOVES" ] || fail "setting another key writes no head journal line"
bash "$TKT" "$HS" set head "${FULL%?}z" 2>/dev/null && fail "set head with non-hex exits non-zero"
[ "$?" = "2" ] || fail "set head with non-hex exits 2"
[ "$(bash "$TKT" "$HS" get head)" = "$NEXT" ] || fail "a rejected non-hex head keeps the old value"
bash "$TKT" "$HS" add head abc1234 2>/dev/null && fail "add head with a short SHA exits non-zero"
[ "$?" = "2" ] || fail "add head with a short SHA exits 2"

# every other commit-valued key rejects a non-SHA on both write paths, while
# an empty reset still succeeds where callers clear the key
for basekey in plan_verdict_base verified_base review_head reviewed base; do
  BKS="$T/base-$basekey.state"
  bash "$TKT" "$BKS" set "$basekey" abc1234 2>"$T/err-short-$basekey.txt" && fail "set $basekey with a short SHA exits non-zero"
  [ "$?" = "2" ] || fail "set $basekey with a short SHA exits 2"
  grep -q "$basekey" "$T/err-short-$basekey.txt" || fail "a short $basekey names the key"
  [ ! -e "$BKS" ] || fail "a rejected short $basekey writes nothing"
  bash "$TKT" "$BKS" add "$basekey" garbage 2>/dev/null && fail "add $basekey with garbage exits non-zero"
  [ "$?" = "2" ] || fail "add $basekey with garbage exits 2"
  [ ! -e "$BKS" ] || fail "a rejected $basekey add writes nothing"
  bash "$TKT" "$BKS" set "$basekey" "$FULL" || fail "set $basekey with a full SHA exits 0"
  [ "$(bash "$TKT" "$BKS" get "$basekey")" = "$FULL" ] || fail "get returns the stored full $basekey"
done
# callers clear these keys by writing empty, so an empty write still resets them
for basekey in plan_verdict_base verified_base reviewed; do
  bash "$TKT" "$T/base-$basekey.state" set "$basekey" "" || fail "set $basekey to empty exits 0"
done

# journal appends a timestamped line to the sibling .journal file
S3="$T/j.state"
bash "$TKT" "$S3" journal "hello world" || fail "journal exits 0"
[ -f "$T/j.journal" ] || fail "journal writes the sibling .journal file"
grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z hello world$' "$T/j.journal" || fail "journal line format"
bash "$TKT" "$S3" journal "second line" || fail "second journal exits 0"
[ "$(wc -l <"$T/j.journal" | tr -d ' ')" = "2" ] || fail "journal appends"

# a journal line with a newline exits 2 and appends nothing
bash "$TKT" "$S3" journal "$(printf 'x\ny')" 2>/dev/null && fail "a journal line with a newline exits non-zero"
[ "$?" = "2" ] || fail "a journal line with a newline exits 2"
[ "$(wc -l <"$T/j.journal" | tr -d ' ')" = "2" ] || fail "a rejected journal line appends nothing"

# usage errors exit 2 with usage on stderr
bash "$TKT" >/dev/null 2>"$T/err-u1.txt"; [ "$?" = "2" ] || fail "no args exits 2"
grep -q 'usage' "$T/err-u1.txt" || fail "no args prints usage"
for sub in get list set unset add journal require; do
  grep -q "^  $sub " "$T/err-u1.txt" || fail "no args usage lists the $sub subcommand"
done
grep -q '^  unset head$' "$T/err-u1.txt" || fail "usage documents unset head"
grep -q '^  unset grants$' "$T/err-u1.txt" || fail "usage documents unset grants"
grep -q '^  unset fix-rounds$' "$T/err-u1.txt" || fail "usage documents unset fix-rounds"
# a flag in the state-file position is usage, and creates no lock file there
( cd "$T" && bash "$TKT" --help set k v >/dev/null 2>"$T/err-u5.txt" ); [ "$?" = "2" ] || fail "--help as the state file exits 2"
grep -q 'usage' "$T/err-u5.txt" || fail "--help as the state file prints usage"
[ ! -e "$T/--help.flock" ] && [ ! -e "$T/--help.lock" ] || fail "--help as the state file creates no lock file"
bash "$TKT" "$S" >/dev/null 2>"$T/err-u4.txt"; [ "$?" = "2" ] || fail "a state file without a command exits 2"
for sub in get list set unset add journal require; do
  grep -q "^  $sub " "$T/err-u4.txt" || fail "a state file without a command lists the $sub subcommand"
done
for sub in get list set unset add journal require; do
  grep -q "^#   $sub " "$TKT" || fail "header usage block names the $sub subcommand"
done
grep -q '^#   unset head:' "$TKT" || fail "header help names head as the unset key"
grep -q '^#   unset grants:' "$TKT" || fail "header help names grants as the second unset form"
# the header help text says set replaces every line and names add the append form
grep -q 'replace every line' "$TKT" || fail "help says set replaces every line"
grep -q 'the append form of set' "$TKT" || fail "help names add as the append form of set"
bash "$TKT" "$S" bogus >/dev/null 2>"$T/err-u2.txt"; [ "$?" = "2" ] || fail "an unknown command exits 2"
grep -q 'usage' "$T/err-u2.txt" || fail "an unknown command prints usage"
for sub in get list set unset add journal require; do
  grep -q "^  $sub " "$T/err-u2.txt" || fail "an unknown command usage lists the $sub subcommand"
done
bash "$TKT" "$S" get >/dev/null 2>&1; [ "$?" = "2" ] || fail "get without a key exits 2"
bash "$TKT" "$S" set onlykey >/dev/null 2>&1; [ "$?" = "2" ] || fail "set without a value exits 2"
bash "$TKT" "$S" unset >/dev/null 2>&1; [ "$?" = "2" ] || fail "unset without a key exits 2"
bash "$TKT" "$S" require >/dev/null 2>&1; [ "$?" = "2" ] || fail "require without a key exits 2"
bash "$TKT" "$S" set 'a=b' v >/dev/null 2>"$T/err-u3.txt"; [ "$?" = "2" ] || fail "a key with = exits 2"
grep -q 'usage' "$T/err-u3.txt" || fail "a key with = prints usage"
bash "$TKT" "$S" get '' >/dev/null 2>&1; [ "$?" = "2" ] || fail "an empty key exits 2"

# A write retries while a live owner's lock is held, then succeeds after release.
S5="$T/retry.state"
mkdir "$S5.lock"
printf '%s %s\n' "$(hostname)" "$$" >"$S5.lock/pid"
: >"$T/retry-hit"
TKT_STATE_TEST_LOCK_SIGNAL="$T/retry-hit" bash "$TKT" "$S5" set k v 2>"$T/err-retry.txt" &
retry_pid=$!
retry_signal_count=0
retry_wait_count=0
while [ "$retry_signal_count" -lt 2 ] && kill -0 "$retry_pid" 2>/dev/null && [ "$retry_wait_count" -lt 500 ]; do
  retry_signal_count="$(wc -l <"$T/retry-hit" | tr -d ' ')"
  sleep 0.01
  retry_wait_count=$((retry_wait_count + 1))
done
retry_signal_count="$(wc -l <"$T/retry-hit" | tr -d ' ')"
if [ "$retry_signal_count" -lt 2 ]; then
  rm -rf "$S5.lock"
  retry_wait_count=0
  while kill -0 "$retry_pid" 2>/dev/null && [ "$retry_wait_count" -lt 500 ]; do
    sleep 0.01
    retry_wait_count=$((retry_wait_count + 1))
  done
  if kill -0 "$retry_pid" 2>/dev/null; then
    kill "$retry_pid" 2>/dev/null || true
    wait "$retry_pid" 2>/dev/null || true
  else
    wait "$retry_pid" 2>/dev/null || true
  fi
  fail "two failed attempts are signaled before releasing the lock"
fi
rm -rf "$S5.lock"
retry_wait_count=0
while kill -0 "$retry_pid" 2>/dev/null && [ "$retry_wait_count" -lt 500 ]; do
  sleep 0.01
  retry_wait_count=$((retry_wait_count + 1))
done
if kill -0 "$retry_pid" 2>/dev/null; then
  kill "$retry_pid" 2>/dev/null || true
  wait "$retry_pid" 2>/dev/null || true
  fail "retry writer finishes before its deadline"
fi
wait "$retry_pid" || fail "set retries until the lock is released"
[ "$(bash "$TKT" "$S5" get k)" = "v" ] || fail "retry writes the requested value"
[ ! -e "$S5.lock" ] || fail "retry leaves no lock behind"

wait_for_test_file() {
  local test_file="$1" test_count=0
  while [ ! -e "$test_file" ] && [ "$test_count" -lt 500 ]; do
    sleep 0.01
    test_count=$((test_count + 1))
  done
  [ -e "$test_file" ]
}

wait_bounded() {
  local wait_pid="$1" wait_count=0
  while kill -0 "$wait_pid" 2>/dev/null && [ "$wait_count" -lt 500 ]; do
    sleep 0.01
    wait_count=$((wait_count + 1))
  done
  if kill -0 "$wait_pid" 2>/dev/null; then
    kill "$wait_pid" 2>/dev/null || true
    wait "$wait_pid" 2>/dev/null || true
    return 1
  fi
  wait "$wait_pid"
}

# A dead lock owner on this host is reaped before writing.
S6="$T/dead-owner.state"
true &
dead_pid=$!
wait "$dead_pid"
mkdir "$S6.lock"
printf '%s %s\n' "$(hostname)" "$dead_pid" >"$S6.lock/pid"
bash "$TKT" "$S6" set k v 2>"$T/err-dead-owner.txt" || fail "set reaps a dead same-host owner"
[ "$(bash "$TKT" "$S6" get k)" = "v" ] || fail "dead-owner reaping writes the value"
[ ! -e "$S6.lock" ] || fail "dead-owner reaping leaves no lock behind"

# A killed writer releases its lock so the next writer can reap and proceed.
S9="$T/killed-holder.state"
true &
killed_dead_pid=$!
wait_bounded "$killed_dead_pid" || fail "killed-holder dead-owner setup finishes before its deadline"
mkdir "$S9.lock"
printf '%s %s\n' "$(hostname)" "$killed_dead_pid" >"$S9.lock/pid"
TKT_STATE_TEST_LOCK_PAUSE="$T/killed-holder" bash "$TKT" "$S9" set a one >"$T/killed-holder.log" 2>&1 &
killed_holder_pid=$!
if ! wait_for_test_file "$T/killed-holder.ready"; then
  kill -9 "$killed_holder_pid" 2>/dev/null || true
  wait "$killed_holder_pid" 2>/dev/null || true
  fail "killed-holder writer pauses before checking the owner"
fi
kill -9 "$killed_holder_pid" 2>/dev/null || fail "killed-holder writer is stopped"
wait_bounded "$killed_holder_pid" >/dev/null 2>&1 || true
bash "$TKT" "$S9" set k v 2>"$T/err-killed-holder.txt" || fail "writer proceeds after the lock holder is killed"
[ "$(bash "$TKT" "$S9" get k)" = "v" ] || fail "writer after killed holder stores the value"
[ ! -e "$S9.lock" ] || fail "writer after killed holder removes the dead-owner lock"

# An empty-owner directory remains held and is never reaped.
S12="$T/empty-owner.state"
mkdir "$S12.lock"
if TKT_STATE_TEST_LOCK_TRIES=3 TKT_STATE_TEST_LOCK_SLEEP=0.01 bash "$TKT" "$S12" set k v 2>"$T/err-empty-owner.txt"; then
  empty_owner_rc=0
else
  empty_owner_rc=$?
fi
[ "$empty_owner_rc" = "2" ] || fail "empty-owner lock exits 2"
grep -q 'tkt-state: state locked' "$T/err-empty-owner.txt" || fail "empty-owner lock reports state locked"
grep -Fq "$S12.lock" "$T/err-empty-owner.txt" || fail "empty-owner message names the lock directory"
[ -d "$S12.lock" ] || fail "empty-owner lock is left in place"

# A lock attributed to another host is never reaped.
S7="$T/other-host.state"
mkdir "$S7.lock"
printf 'otherhost-not-this-host 4242\n' >"$S7.lock/pid"
if TKT_STATE_TEST_LOCK_TRIES=3 TKT_STATE_TEST_LOCK_SLEEP=0.01 bash "$TKT" "$S7" set k v 2>"$T/err-other-host.txt"; then
  other_host_rc=0
else
  other_host_rc=$?
fi
[ "$other_host_rc" = "2" ] || fail "other-host lock exits 2"
grep -q '4242' "$T/err-other-host.txt" || fail "other-host lock names its pid"
[ -d "$S7.lock" ] || fail "other-host lock is left in place"

# A live same-host owner remains locked after the retry budget.
S8="$T/live-owner.state"
mkdir "$S8.lock"
printf '%s %s\n' "$(hostname)" "$$" >"$S8.lock/pid"
if TKT_STATE_TEST_LOCK_TRIES=3 TKT_STATE_TEST_LOCK_SLEEP=0.01 bash "$TKT" "$S8" set k v 2>"$T/err-live-owner.txt"; then
  live_owner_rc=0
else
  live_owner_rc=$?
fi
[ "$live_owner_rc" = "2" ] || fail "live-owner lock exits 2 after the budget"
grep -q "state locked by pid $$" "$T/err-live-owner.txt" || fail "live-owner lock names the holder"
[ -d "$S8.lock" ] || fail "live-owner lock is left in place"

# A live holder that outlives TKT_STATE_LOCK_WAIT exits 2 naming its pid,
# and the live lock is left in place. The holder blocks reading a fifo the
# test never feeds, so it stays alive for the whole bound by construction
# instead of racing a sleep.
SWB="$T/wait-bound.state"
mkdir "$SWB.lock"
mkfifo "$SWB.fifo"
( read -r _ <>"$SWB.fifo" ) &
bound_holder=$!
kill -0 "$bound_holder" 2>/dev/null || fail "wait-bound holder starts before its deadline"
printf '%s %s\n' "$(hostname)" "$bound_holder" >"$SWB.lock/pid"
if TKT_STATE_LOCK_WAIT=1 bash "$TKT" "$SWB" set k v 2>"$T/err-wait-bound.txt"; then
  bound_rc=0
else
  bound_rc=$?
fi
kill "$bound_holder" 2>/dev/null || true
wait "$bound_holder" 2>/dev/null || true
[ "$bound_rc" = "2" ] || fail "live-held lock exits 2 after the wait bound"
grep -q "$bound_holder" "$T/err-wait-bound.txt" || fail "wait-bound timeout names the holder pid"
[ -d "$SWB.lock" ] || fail "wait-bound timeout leaves the live lock in place"
rm -rf "$SWB.lock" "$SWB.fifo"

# A holder that releases within the bound lets the write succeed, even past
# the old fixed retry budget of about two seconds. The holder blocks reading
# a fifo and is released only after the writer signals it hit the held lock,
# so the write provably waited on contention rather than on a timer.
SWR="$T/wait-release.state"
mkdir "$SWR.lock"
mkfifo "$SWR.fifo"
( read -r _ <>"$SWR.fifo" ) &
release_holder=$!
kill -0 "$release_holder" 2>/dev/null || fail "wait-release holder starts before its deadline"
printf '%s %s\n' "$(hostname)" "$release_holder" >"$SWR.lock/pid"
: >"$T/wait-release.sig"
TKT_STATE_TEST_LOCK_SIGNAL="$T/wait-release.sig" bash "$TKT" "$SWR" set k v 2>"$T/err-wait-release.txt" &
release_writer=$!
release_wait=0
while [ ! -s "$T/wait-release.sig" ] && kill -0 "$release_writer" 2>/dev/null && [ "$release_wait" -lt 500 ]; do
  sleep 0.01
  release_wait=$((release_wait + 1))
done
if [ ! -s "$T/wait-release.sig" ]; then
  kill "$release_writer" 2>/dev/null || true
  wait "$release_writer" 2>/dev/null || true
  kill "$release_holder" 2>/dev/null || true
  wait "$release_holder" 2>/dev/null || true
  fail "wait-release writer signals its held-lock attempt before its deadline"
fi
kill -0 "$release_holder" 2>/dev/null || fail "wait-release holder stays alive until the writer signals"
printf '\n' >"$SWR.fifo"
wait "$release_holder" 2>/dev/null || true
if wait_bounded "$release_writer"; then
  release_writer_rc=0
else
  release_writer_rc=$?
fi
[ "$release_writer_rc" = "0" ] || fail "set succeeds once the holder releases within the bound"
[ "$(bash "$TKT" "$SWR" get k)" = "v" ] || fail "wait-then-write stores the value"
[ ! -e "$SWR.lock" ] || fail "wait-then-write removes the reaped lock"
rm -f "$SWR.fifo"

# Reads ignore a held write lock.
S10="$T/read-under-lock.state"
printf 'k=first\nk=second\n' >"$S10"
mkdir "$S10.lock"
printf '%s %s\n' "$(hostname)" "$$" >"$S10.lock/pid"
[ "$(bash "$TKT" "$S10" get k)" = "first" ] || fail "get succeeds under a held lock"
[ "$(bash "$TKT" "$S10" list k)" = "$(printf 'first\nsecond')" ] || fail "list succeeds under a held lock"
[ -d "$S10.lock" ] || fail "reads leave the held lock in place"
rm -rf "$S10.lock"

# Concurrent writers arbitrate dead-lock reaping and both retain their values.
for race_round in {1..20}; do
  race_state="$T/reaper-race-$race_round.state"
  sleep 0 &
  race_dead_pid=$!
  wait_bounded "$race_dead_pid" || fail "race dead-owner setup finishes before its deadline"
  mkdir "$race_state.lock"
  printf '%s %s\n' "$(hostname)" "$race_dead_pid" >"$race_state.lock/pid"
  bash "$TKT" "$race_state" add a "a-$race_round" >"$T/race-a-$race_round.log" 2>&1 &
  race_a_pid=$!
  bash "$TKT" "$race_state" add b "b-$race_round" >"$T/race-b-$race_round.log" 2>&1 &
  race_b_pid=$!
  if wait_bounded "$race_a_pid"; then
    race_a_rc=0
  else
    race_a_rc=$?
  fi
  if wait_bounded "$race_b_pid"; then
    race_b_rc=0
  else
    race_b_rc=$?
  fi
  [ "$race_a_rc" = "0" ] || fail "race writer a succeeds in round $race_round"
  [ "$race_b_rc" = "0" ] || fail "race writer b succeeds in round $race_round"
  [ "$(bash "$TKT" "$race_state" list a)" = "a-$race_round" ] || fail "race value a survives in round $race_round"
  [ "$(bash "$TKT" "$race_state" list b)" = "b-$race_round" ] || fail "race value b survives in round $race_round"
  [ ! -e "$race_state.lock" ] || fail "race leaves no lock in round $race_round"
done

# A paused writer holds the flock while the dead-owner directory remains untouched.
S11="$T/paused-writer.state"
true &
paused_dead_pid=$!
wait_bounded "$paused_dead_pid" || fail "paused-writer dead-owner setup finishes before its deadline"
mkdir "$S11.lock"
printf '%s %s\n' "$(hostname)" "$paused_dead_pid" >"$S11.lock/pid"
cp "$S11.lock/pid" "$T/lp-seeded.pid"
: >"$T/lp-b.sig"
(
  if TKT_STATE_TEST_LOCK_PAUSE="$T/lp-a" bash "$TKT" "$S11" set a one >"$T/lp-a.log" 2>&1; then
    lp_a_rc=0
  else
    lp_a_rc=$?
  fi
  printf '%s\n' "$lp_a_rc" >"$T/lp-a.result"
) &
lp_a_pid=$!
abort_lp() {
  touch "$T/lp-a.release"
  wait_bounded "$lp_a_pid" || true
  fail "$1"
}
if ! wait_for_test_file "$T/lp-a.ready"; then
  abort_lp "first writer pauses while holding the flock"
fi
if TKT_STATE_TEST_LOCK_TRIES=3 TKT_STATE_TEST_LOCK_SLEEP=0.01 TKT_STATE_TEST_LOCK_SIGNAL="$T/lp-b.sig" bash "$TKT" "$S11" set b two >"$T/lp-b.log" 2>&1; then
  lp_b_rc=0
else
  lp_b_rc=$?
fi
if [ "$lp_b_rc" != "2" ]; then
  abort_lp "second writer exits 2 while the first holds the flock"
fi
if [ ! -s "$T/lp-b.sig" ]; then
  abort_lp "second writer signals its failed flock attempts"
fi
if ! cmp -s "$T/lp-seeded.pid" "$S11.lock/pid"; then
  abort_lp "second writer does not reap the seeded owner outside the flock"
fi
if bash "$TKT" "$S11" get b >/dev/null 2>&1; then
  abort_lp "second writer does not write while the first holds the flock"
else
  lp_b_missing_rc=$?
fi
[ "$lp_b_missing_rc" = "2" ] || abort_lp "second writer's missing value exits 2"
touch "$T/lp-a.release"
wait_bounded "$lp_a_pid" || fail "first writer finishes after release"
[ "$(cat "$T/lp-a.result")" = "0" ] || fail "first writer succeeds after release"
[ "$(bash "$TKT" "$S11" get a)" = "one" ] || fail "first writer value is retained"
[ ! -e "$S11.lock" ] || fail "first writer leaves no state lock"
bash "$TKT" "$S11" set b two || fail "a fresh writer succeeds after the first releases the flock"
[ "$(bash "$TKT" "$S11" get b)" = "two" ] || fail "fresh writer stores its value"
[ -f "$S11.flock" ] || fail "a successful write leaves the persistent flock file"

# A partly written owner record is treated like an empty pid file.
S14="$T/partial-owner.state"
mkdir "$S14.lock"
printf '%s ' "$(hostname)" >"$S14.lock/pid"
if TKT_STATE_TEST_LOCK_TRIES=3 TKT_STATE_TEST_LOCK_SLEEP=0.01 bash "$TKT" "$S14" set k v 2>"$T/err-partial-owner.txt"; then
  partial_owner_rc=0
else
  partial_owner_rc=$?
fi
[ "$partial_owner_rc" = "2" ] || fail "partial-owner lock exits 2"
grep -q 'tkt-state: state locked$' "$T/err-partial-owner.txt" || fail "partial-owner lock uses the empty-owner message"
grep -Fq "$S14.lock" "$T/err-partial-owner.txt" || fail "partial-owner message names the lock directory"
[ -d "$S14.lock" ] || fail "partial-owner lock is left in place"

# Only flock's contention status is retried; neighboring statuses fail closed.
mkdir "$T/python-bin"
cat >"$T/python-bin/python3" <<'EOF'
#!/bin/sh
exit "$TKT_STATE_TEST_PYTHON_EXIT"
EOF
chmod 755 "$T/python-bin/python3"
for python_exit in 2 3 4 127; do
  python_state="$T/python-exit-$python_exit.state"
  python_signal="$T/python-exit-$python_exit.signal"
  python_error="$T/python-exit-$python_exit.err"
  : >"$python_signal"
  if PATH="$T/python-bin:$PATH" TKT_STATE_TEST_PYTHON_EXIT="$python_exit" TKT_STATE_TEST_LOCK_TRIES=3 TKT_STATE_TEST_LOCK_SLEEP=0.01 TKT_STATE_TEST_LOCK_SIGNAL="$python_signal" bash "$TKT" "$python_state" set k v 2>"$python_error"; then
    python_probe_rc=0
  else
    python_probe_rc=$?
  fi
  [ "$python_probe_rc" = "2" ] || fail "python probe status $python_exit exits 2"
  grep -Fq "tkt-state: cannot lock $python_state" "$python_error" || fail "python probe status $python_exit reports cannot lock"
  if [ "$python_exit" = "3" ]; then
    [ "$(wc -l <"$python_signal" | tr -d ' ')" = "3" ] || fail "flock status 3 uses the full retry budget"
  else
    [ ! -s "$python_signal" ] || fail "python probe status $python_exit is not retried"
  fi
  [ ! -e "$python_state.lock" ] || fail "python probe status $python_exit does not create a state lock"
done

# A stale lock that cannot be removed reports the lock path instead of retrying forever.
if [ "$(id -u)" = "0" ]; then
  echo "SKIP: stale-lock removal case cannot run as root"
else
  S13="$T/stale-lock.state"
  : >"$S13.flock"
  mkdir "$S13.lock"
  true &
  stale_dead_pid=$!
  wait_bounded "$stale_dead_pid" || fail "stale-lock dead-owner setup finishes before its deadline"
  printf '%s %s\n' "$(hostname)" "$stale_dead_pid" >"$S13.lock/pid"
  : >"$T/err-stale-lock.txt"
  stale_parent_readonly=0
  restore_test_tmp() {
    if [ "$stale_parent_readonly" = "1" ]; then
      chmod u+w "$T"
    fi
    rm -rf "$T"
  }
  trap restore_test_tmp EXIT
  stale_parent_readonly=1
  chmod a-w "$T"
  if TKT_STATE_TEST_LOCK_TRIES=3 TKT_STATE_TEST_LOCK_SLEEP=0.01 bash "$TKT" "$S13" set k v 2>"$T/err-stale-lock.txt"; then
    stale_lock_rc=0
  else
    stale_lock_rc=$?
  fi
  chmod u+w "$T"
  stale_parent_readonly=0
  [ "$stale_lock_rc" = "2" ] || fail "unremovable stale lock exits 2"
  grep -q 'stale lock not removed' "$T/err-stale-lock.txt" || fail "unremovable stale lock reports the stale-lock error"
  grep -Fq "$S13.lock" "$T/err-stale-lock.txt" || fail "unremovable stale-lock message names the lock directory"
fi

# A round grant lives in state and the journal, not in a PR-body requirement.
source "$SCRIPT_DIR/../bin/lib/ruling-comment.sh"
GRANT_STATE="$T/round-grant.state"
grant_state_call() {
  if [ "${1:-}" = set ]; then
    case "${2:-}" in
      grant.*) printf '%s=%s\n' "$2" "$3" >>"$GRANT_STATE"; return ;;
    esac
  fi
  bash "$TKT" "$GRANT_STATE" "$@"
}
record_round_grant 717 'https://example.invalid/ruling' 3 grant_state_call || fail "record round grant"
[ "$(bash "$TKT" "$GRANT_STATE" get grant.3)" = '717 https://example.invalid/ruling' ] \
  || fail "round grant is recorded in state"
[ "$(bash "$TKT" "$GRANT_STATE" list body_has 2>/dev/null || true)" = "" ] \
  || fail "round grant creates no PR-body requirement"
grep -q 'ruling https://example.invalid/ruling grants round 3' "${GRANT_STATE%.state}.journal" \
  || fail "round grant is recorded in the journal"

# set refuses an env value with a bad word, naming it; other keys are
# unaffected and a good value passes. add is not checked: tkt-job refuses a
# bad word when it builds the gate.
ES="$T/env.state"
bash "$TKT" "$ES" set env 'A=1 B_2=x' || fail "set of a valid env exits 0"
[ "$(bash "$TKT" "$ES" get env)" = 'A=1 B_2=x' ] || fail "get returns the valid env"
bash "$TKT" "$ES" set env '' || fail "set of an empty env exits 0"
bash "$TKT" "$ES" set note 'NEX汲TEST=2' || fail "a non-env key keeps a value that is a bad env word"
BAD_ES="$T/env-bad.state"
bash "$TKT" "$BAD_ES" set env 'GOOD=1' || fail "seed env exits 0"
cp "$BAD_ES" "$T/env-bad.expected"
for bad in 'NEX汲TEST=2' 'NOEQUALS' '9LIVES=3'; do
  bash "$TKT" "$BAD_ES" set env "GOOD=1 $bad" 2>"$T/err-env-set.txt" && fail "set env with [$bad] exits non-zero"
  [ "$?" = "2" ] || fail "set env with [$bad] exits 2"
  grep -Fq "$bad" "$T/err-env-set.txt" || fail "set env with [$bad] names the word"
done
cmp -s "$T/env-bad.expected" "$BAD_ES" || fail "rejected env writes leave the state file unchanged"
[ ! -e "${BAD_ES%.state}.journal" ] || fail "rejected env writes leave the journal untouched"

# check_env_words leaves the caller's globbing mode as it found it, and a glob
# character in a word never expands.
(
  . "$SCRIPT_DIR/../bin/lib/env-words.sh"
  set -f
  check_env_words 'A=1 B=*' >/dev/null || fail "check_env_words accepts a glob character in a value"
  case "$-" in *f*) ;; *) fail "check_env_words re-enabled globbing in a shell that had it off" ;; esac
  set +f
  check_env_words 'A=1 B=*' >/dev/null || fail "check_env_words accepts a glob character with globbing on"
  case "$-" in *f*) fail "check_env_words disabled globbing in a shell that had it on" ;; esac
  bad="$(check_env_words '* A=1')" && fail "a bare glob word is refused"
  [ "$bad" = '*' ] || fail "a bare glob word is named as written, not expanded: $bad"
) || exit 1
# set model.<role> refuses an id no row in the model table knows, naming the
# nearest valid id when one differs only by a provider prefix. A refused
# write leaves the state file unchanged.
MSK="$T/model-known.state"
bash "$TKT" "$MSK" set model.review claude-haiku-5-5 || fail "set of a known model id exits 0"
bash "$TKT" "$MSK" set model.verify claude-sonnet-5-5:high || fail "set of a claude effort id exits 0"
bash "$TKT" "$MSK" set model.lane fiber/codex/gpt-6-luna:xhigh || fail "set of a known fiber effort id exits 0"
bash "$TKT" "$MSK" set model.review '' || fail "set of an empty model value clears the key"
cp "$MSK" "$T/model-known.expected"
bash "$TKT" "$MSK" set model.review anthropic/claude-haiku-5-5 2>"$T/err-model-known.txt" && fail "set model.review with anthropic/ prefix exits non-zero"
[ "$?" = "2" ] || fail "set model.review with anthropic/ prefix exits 2"
grep -Fxq 'tkt-state: model.review anthropic/claude-haiku-5-5: unknown model id; did you mean claude-haiku-5-5?' "$T/err-model-known.txt" \
  || fail "refused anthropic/ id names the id and the nearest valid id"
cmp -s "$T/model-known.expected" "$MSK" || fail "refused anthropic/ write leaves the state file unchanged"
bash "$TKT" "$MSK" set model.review fiber/anthropic/claude-haiku-5-5 2>"$T/err-model-known-fiber.txt" && fail "set model.review with fiber/anthropic/ prefix exits non-zero"
[ "$?" = "2" ] || fail "set model.review with fiber/anthropic/ prefix exits 2"
grep -Fxq 'tkt-state: model.review fiber/anthropic/claude-haiku-5-5: unknown model id; did you mean claude-haiku-5-5?' "$T/err-model-known-fiber.txt" \
  || fail "refused fiber/anthropic/ id names the nearest valid id"
cmp -s "$T/model-known.expected" "$MSK" || fail "refused fiber/anthropic/ write leaves the state file unchanged"
bash "$TKT" "$MSK" set model.lane nosuch/model 2>"$T/err-model-known-none.txt" && fail "set model.lane with an unknown id exits non-zero"
[ "$?" = "2" ] || fail "set model.lane with an unknown id exits 2"
grep -Fxq 'tkt-state: model.lane nosuch/model: unknown model id' "$T/err-model-known-none.txt" \
  || fail "refused unknown id with no known stripped form names the id without a suggestion"
cmp -s "$T/model-known.expected" "$MSK" || fail "refused unknown id leaves the state file unchanged"
bash "$TKT" "$MSK" set model.lane openai/gpt-6-luna:high 2>"$T/err-model-known-effort.txt" && fail "set model.lane with an unknown effort exits non-zero"
[ "$?" = "2" ] || fail "set model.lane with an unknown effort exits 2"
grep -Fxq 'tkt-state: model.lane openai/gpt-6-luna:high: unknown model id; did you mean openai/gpt-6-luna:medium or openai/gpt-6-luna:xhigh?' "$T/err-model-known-effort.txt" \
  || fail "refused unknown effort names the valid efforts for the base"
cmp -s "$T/model-known.expected" "$MSK" || fail "refused unknown effort leaves the state file unchanged"
bash "$TKT" "$MSK" set model.lane fiber/openai/gpt-6-luna:high 2>"$T/err-model-known-effort-fiber.txt" && fail "set model.lane with a prefixed unknown effort exits non-zero"
[ "$?" = "2" ] || fail "set model.lane with a prefixed unknown effort exits 2"
grep -Fxq 'tkt-state: model.lane fiber/openai/gpt-6-luna:high: unknown model id; did you mean openai/gpt-6-luna:medium or openai/gpt-6-luna:xhigh?' "$T/err-model-known-effort-fiber.txt" \
  || fail "refused prefixed unknown effort names the valid efforts for the stripped base"
cmp -s "$T/model-known.expected" "$MSK" || fail "refused prefixed unknown effort leaves the state file unchanged"

echo "tkt-state: all cases passed"
