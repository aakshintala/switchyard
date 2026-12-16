#!/usr/bin/env bash
# Tests bin/wired-check with fake owner-ask and inbox-send commands.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$SCRIPT_DIR/../bin/wired-check"
T="$(mktemp -d "${TMPDIR:-/tmp}/test-wired-check.XXXXXX")"
trap 'rm -rf "$T"' EXIT

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

export HOME="$T/home"
STUBS="$T/stubs"
mkdir -p "$HOME" "$STUBS"
export OWNER_ASK_LOG="$T/owner-ask.log" INBOX_SEND_LOG="$T/inbox-send.log" CURL_LOG="$T/curl.log"

cat >"$STUBS/owner-ask" <<'OWNER'
#!/usr/bin/env bash
printf 'owner-ask %s\n' "$*" >>"$OWNER_ASK_LOG"
OWNER
cat >"$STUBS/inbox-send" <<'INBOX'
#!/usr/bin/env bash
{
  printf 'args=%s\n' "$*"
  printf 'note='
  cat
  printf '\n--\n'
} >>"$INBOX_SEND_LOG"
INBOX
cat >"$STUBS/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_LOG"
exit 22
CURL
chmod +x "$STUBS/owner-ask" "$STUBS/inbox-send" "$STUBS/curl"
export PATH="$STUBS:$PATH"

STATE="$T/wired-check.state"
LOG="$T/wired-check.log"
QUOTA_STATE="$T/quota-feed.state"
QUOTA_JSON="$T/quota-fresh.json"
cat >"$QUOTA_JSON" <<'JSON'
{"generatedAt":"2026-12-16T00:00:00Z","providers":[{"id":"claude","ageSeconds":1800,"status":"healthy"},{"id":"muse","status":"unknown"}]}
JSON
INBOX="$T/inbox/switchyard"
OVER_LIMIT=$((8 * 1024 * 1024 * 1024))
UNDER_LIMIT=$((6 * 1024 * 1024 * 1024))

run_check() {
  WIRED_CHECK_BYTES="$1" \
    WIRED_CHECK_STATE_FILE="$STATE" \
    WIRED_CHECK_LOG="$LOG" \
    WIRED_CHECK_INBOX="$INBOX" \
    WIRED_CHECK_INBOX_SEND="$STUBS/inbox-send" \
    WIRED_CHECK_QUOTA_STATE_FILE="$QUOTA_STATE" \
    WIRED_CHECK_QUOTA_JSON="${2:-$QUOTA_JSON}" \
    WIRED_CHECK_VNODES=1234 \
    WIRED_CHECK_MAXVNODES=5678 \
    bash "$BIN"
}

run_check_without_quota_override() {
  env -u WIRED_CHECK_QUOTA_JSON -u QUOTA_FEED \
    WIRED_CHECK_BYTES="$1" \
    WIRED_CHECK_STATE_FILE="$STATE" \
    WIRED_CHECK_LOG="$LOG" \
    WIRED_CHECK_INBOX="$INBOX" \
    WIRED_CHECK_INBOX_SEND="$STUBS/inbox-send" \
    WIRED_CHECK_QUOTA_STATE_FILE="$QUOTA_STATE" \
    WIRED_CHECK_VNODES=1234 \
    WIRED_CHECK_MAXVNODES=5678 \
    bash "$BIN"
}

# A fresh non-muse provider leaves the quota breaker off and sends no alert.
: >"$OWNER_ASK_LOG"; : >"$INBOX_SEND_LOG"
run_check "$UNDER_LIMIT" >"$T/quota-fresh.out" 2>"$T/quota-fresh.err" || fail "fresh quota run failed: $(cat "$T/quota-fresh.err")"
[ ! -s "$OWNER_ASK_LOG" ] || fail "fresh quota feed emitted a breaker"
[ ! -s "$INBOX_SEND_LOG" ] || fail "fresh quota feed sent an alert"
[ ! -e "$QUOTA_STATE" ] || fail "fresh quota feed created a breaker state"

# A failed curl is stale but does not abort, and uses quota's default URL.
: >"$OWNER_ASK_LOG"; : >"$INBOX_SEND_LOG"; : >"$CURL_LOG"
run_check_without_quota_override "$UNDER_LIMIT" >"$T/quota-curl-failed.out" 2>"$T/quota-curl-failed.err" \
  || fail "failed quota curl aborted the wired check: $(cat "$T/quota-curl-failed.err")"
grep -F -- '-sf --max-time 25 http://127.0.0.1:8787/quotas' "$CURL_LOG" >/dev/null \
  || fail "quota curl did not use its expected arguments and default URL"
grep -F "note=QuotaBar's feed is down or stale; start QuotaBar." "$INBOX_SEND_LOG" >/dev/null \
  || fail "failed quota curl did not trigger an alert"
rm -f "$QUOTA_STATE"

# A missing feed alerts on every stale run but turns the breaker on only once.
MISSING_QUOTA="$T/quota-missing.json"
: >"$OWNER_ASK_LOG"; : >"$INBOX_SEND_LOG"
run_check "$UNDER_LIMIT" "$MISSING_QUOTA" >"$T/quota-missing-1.out" 2>"$T/quota-missing-1.err" || fail "missing quota run failed: $(cat "$T/quota-missing-1.err")"
run_check "$UNDER_LIMIT" "$MISSING_QUOTA" >"$T/quota-missing-2.out" 2>"$T/quota-missing-2.err" || fail "repeated missing quota run failed: $(cat "$T/quota-missing-2.err")"
[ "$(grep -c -- '--kind breaker-on' "$OWNER_ASK_LOG")" -eq 1 ] || fail "missing quota feed did not emit exactly one breaker-on"
grep -F -- '--from switchyard --kind breaker-on --name quota-feed --title QuotaBar feed down or stale' "$OWNER_ASK_LOG" >/dev/null \
  || fail "quota breaker-on omitted source, name or title"
[ "$(grep -c "^note=QuotaBar's feed is down or stale; start QuotaBar\." "$INBOX_SEND_LOG")" -eq 2 ] \
  || fail "missing quota feed did not alert on both stale runs"
grep -F "args=$INBOX wired-check" "$INBOX_SEND_LOG" >/dev/null || fail "quota alert did not use the switchyard inbox"
[ "$(cat "$QUOTA_STATE")" = on ] || fail "missing quota feed did not persist the on state"

# An empty override file also means the feed has no answer.
EMPTY_QUOTA="$T/quota-empty.json"
: >"$EMPTY_QUOTA"
: >"$OWNER_ASK_LOG"; : >"$INBOX_SEND_LOG"
run_check "$UNDER_LIMIT" "$EMPTY_QUOTA" >"$T/quota-empty.out" 2>"$T/quota-empty.err" || fail "empty quota run failed: $(cat "$T/quota-empty.err")"
[ "$(grep -c "^note=QuotaBar's feed is down or stale; start QuotaBar\." "$INBOX_SEND_LOG")" -eq 1 ] \
  || fail "empty quota feed did not trigger an alert"
[ ! -s "$OWNER_ASK_LOG" ] || fail "already-on quota breaker was logged again for an empty feed"

# Muse does not count, and every other provider older than 30 minutes is stale.
printf '%s\n' '{"providers":[{"id":"claude","ageSeconds":1801},{"id":"codex","ageSeconds":3600},{"id":"muse","ageSeconds":0}]}' >"$T/quota-old.json"
: >"$OWNER_ASK_LOG"; : >"$INBOX_SEND_LOG"
rm -f "$QUOTA_STATE"
run_check "$UNDER_LIMIT" "$T/quota-old.json" >"$T/quota-old.out" 2>"$T/quota-old.err" || fail "old quota run failed: $(cat "$T/quota-old.err")"
grep -F "note=QuotaBar's feed is down or stale; start QuotaBar." "$INBOX_SEND_LOG" >/dev/null \
  || fail "old non-muse quota providers did not trigger an alert"
grep -F -- '--from switchyard --kind breaker-on --name quota-feed' "$OWNER_ASK_LOG" >/dev/null \
  || fail "old non-muse quota providers did not turn on the breaker"

# Invalid JSON is stale, but jq failure must not abort the wired check.
printf '%s\n' '{not JSON' >"$T/quota-invalid.json"
: >"$OWNER_ASK_LOG"; : >"$INBOX_SEND_LOG"
rm -f "$QUOTA_STATE"
run_check "$UNDER_LIMIT" "$T/quota-invalid.json" >"$T/quota-invalid.out" 2>"$T/quota-invalid.err" || fail "invalid quota JSON aborted the wired check: $(cat "$T/quota-invalid.err")"
grep -F "note=QuotaBar's feed is down or stale; start QuotaBar." "$INBOX_SEND_LOG" >/dev/null \
  || fail "invalid quota JSON did not trigger an alert"

# A fresh feed after staleness turns the breaker off once.
printf '%s\n' '{"providers":[{"id":"claude","ageSeconds":30},{"id":"muse","status":"unknown"}]}' >"$T/quota-recovered.json"
: >"$OWNER_ASK_LOG"; : >"$INBOX_SEND_LOG"
run_check "$UNDER_LIMIT" "$T/quota-recovered.json" >"$T/quota-recovered.out" 2>"$T/quota-recovered.err" || fail "quota recovery run failed: $(cat "$T/quota-recovered.err")"
run_check "$UNDER_LIMIT" "$T/quota-recovered.json" >"$T/quota-recovered-2.out" 2>"$T/quota-recovered-2.err" || fail "repeated quota recovery run failed: $(cat "$T/quota-recovered-2.err")"
[ "$(grep -c -- '--kind breaker-off' "$OWNER_ASK_LOG")" -eq 1 ] || fail "quota recovery did not emit exactly one breaker-off"
grep -F -- '--from switchyard --kind breaker-off --name quota-feed --title QuotaBar feed recovered' "$OWNER_ASK_LOG" >/dev/null \
  || fail "quota breaker-off omitted source, name or title"
[ "$(cat "$QUOTA_STATE")" = off ] || fail "quota recovery did not persist the off state"

# Existing wired-memory cases always use a fresh feed and have independent logs.
: >"$OWNER_ASK_LOG"; : >"$INBOX_SEND_LOG"; : >"$LOG"
rm -f "$STATE"
: >"$OWNER_ASK_LOG"; : >"$INBOX_SEND_LOG"
run_check "$OVER_LIMIT" >"$T/over-1.out" 2>"$T/over-1.err" || fail "first over-limit run failed: $(cat "$T/over-1.err")"
run_check "$OVER_LIMIT" >"$T/over-2.out" 2>"$T/over-2.err" || fail "second over-limit run failed: $(cat "$T/over-2.err")"
[ "$(grep -c -- '--kind breaker-on' "$OWNER_ASK_LOG")" -eq 1 ] || fail "two over-limit runs did not emit exactly one breaker-on"
grep -F -- '--from switchyard --kind breaker-on --name wired-memory' "$OWNER_ASK_LOG" >/dev/null \
  || fail "breaker-on omitted source or wired-memory name"
[ "$(grep -c '^note=wired-check: kernel wired memory is ' "$INBOX_SEND_LOG")" -eq 2 ] \
  || fail "inbox note was not retained on every over-limit run"
grep -F "args=$INBOX wired-check" "$INBOX_SEND_LOG" >/dev/null || fail "inbox note was not sent to switchyard inbox"
grep -F 'vnodes 1234/5678' "$INBOX_SEND_LOG" >/dev/null || fail "inbox note omitted vnode counts"
[ "$(wc -l <"$LOG" | tr -d ' ')" -eq 2 ] || fail "wired log did not record both runs"

# Recovery emits one breaker-off; repeated healthy runs stay quiet.
run_check "$UNDER_LIMIT" >"$T/recover-1.out" 2>"$T/recover-1.err" || fail "recovery run failed: $(cat "$T/recover-1.err")"
run_check "$UNDER_LIMIT" >"$T/recover-2.out" 2>"$T/recover-2.err" || fail "second recovery run failed: $(cat "$T/recover-2.err")"
[ "$(grep -c -- '--kind breaker-off' "$OWNER_ASK_LOG")" -eq 1 ] || fail "recovery did not emit exactly one breaker-off"
grep -F -- '--from switchyard --kind breaker-off --name wired-memory' "$OWNER_ASK_LOG" >/dev/null \
  || fail "breaker-off omitted source or wired-memory name"
[ "$(wc -l <"$INBOX_SEND_LOG" | tr -d ' ')" -gt 0 ] || fail "inbox log unexpectedly disappeared"
[ "$(wc -l <"$LOG" | tr -d ' ')" -eq 4 ] || fail "wired log did not record all four runs"

printf 'wired-check: all cases passed\n'
