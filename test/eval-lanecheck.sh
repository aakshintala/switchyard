#!/usr/bin/env bash
# Exercise eval-lanecheck over real lanecheck runs with isolated liveness probes.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
bin="$here/../bin"
T="$(mktemp -d "${TMPDIR:-/tmp}/eval-lanecheck.XXXXXX")"
trap 'rm -rf "${T:?}"' EXIT
trap 'exit 130' INT TERM
fail() { echo "FAIL: $1" >&2; exit 1; }

mkdir -p "$T/stub" "$T/home/.local/bin" "$T/home/.agents/bin"
export HOME="$T/home" STUBD="$T" PATH="$T/stub:$PATH"
cat >"$T/stub/claude" <<'EOF'
#!/bin/sh
[ "${1:-}" = agents ] && [ "${2:-}" = --json ] || exit 2
case "${FW_RUN##*/}" in
  run-live) printf '[{"name":"fiber-7-build","state":"working","status":"busy","pid":123}]\n' ;;
  *) printf '[]\n' ;;
esac
EOF
cat >"$T/stub/ssh" <<'EOF'
#!/bin/sh
case " $* " in
  *"claude agents"*) printf '[]\n' ;;
  *"delegate session list"*) printf '{"ok":true,"sessions":[]}\n' ;;
  *"ps -A -o pid="*|*"ps -eo args="*) : ;;
  *) : ;;
esac
EOF
cat >"$T/stub/delegate" <<'EOF'
#!/bin/sh
case " $* " in
  *" version "*) printf 'delegate test\n' ;;
  *" session list --json "*) printf '{"ok":true,"sessions":[]}\n' ;;
  *) exit 2 ;;
esac
EOF
cat >"$T/stub/gh" <<'EOF'
#!/bin/sh
case " $* " in
  *" pr list "*) printf '[]\n' ;;
  *" api "*) printf '[]\n' ;;
  *) printf '[]\n' ;;
esac
EOF
cat >"$T/stub/inbox-watchers" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$T/stub/file-claim" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$T/stub/boxstale" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$T/home/.local/bin/owner-ask" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$T/stub/claude" "$T/stub/ssh" "$T/stub/delegate" "$T/stub/gh" \
  "$T/stub/inbox-watchers" "$T/stub/file-claim" "$T/stub/boxstale" \
  "$T/home/.local/bin/owner-ask"
mkdir -p "$T/jobs"
export BOX_SSH="$T/stub/ssh" FW_DELEGATE="$T/stub/delegate" \
  FW_FILE_CLAIM="$T/stub/file-claim" FW_INBOX_WATCHERS="$T/stub/inbox-watchers" \
  FW_BOXSTALE="$T/stub/boxstale" DELEGATE_JOBS_DIR="$T/jobs" \
  FW_SKIP_SAMPLER_CHECK=1 FW_CLAUDE_AGENTS_TIMEOUT=5

mkdir -p "$T/run-live" "$T/run-missing" "$T/run-empty" "$T/run-unstarted"
for run in "$T/run-live" "$T/run-missing" "$T/run-empty"; do
  : >"$run/roster"
  : >"$run/roster-done"
done
old="$(date -u -v-3H '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d '3 hours ago' '+%Y-%m-%dT%H:%M:%SZ')"
printf '%s\t7\tmac\tfiber-7-build\n' "$old" >"$T/run-live/roster"
printf '%s\t7\tmac\tfiber-7-plan\n' "$old" >"$T/run-missing/roster"
printf '07 scratch/repo %s\n08 scratch/repo %s\n09 scratch/repo %s\n10 scratch/repo %s\n' \
  "$T/run-live" "$T/run-missing" "$T/run-empty" "$T/run-unstarted" >"$T/pairs"

out="$T/eval.out"
rc=0
FW_SKIP_SAMPLER_CHECK=0 bash "$bin/eval-lanecheck" "$T/pairs" >"$out" 2>&1 || rc=$?
[ "$rc" -eq 1 ] || fail "MISSING lane sets combined exit to 1 (rc=$rc): $(cat "$out")"
grep -q '^07-LIVE 7 mac fiber-7-build ' "$out" || fail "live mirror is pair-prefixed: $(cat "$out")"
grep -q '^08-MISSING 7 mac fiber-7-plan ' "$out" || fail "missing mirror is pair-prefixed: $(cat "$out")"
! grep -q '^09-' "$out" || fail "empty mirror prints no list rows: $(cat "$out")"
! grep -q '^10-' "$out" || fail "mirror with no roster prints nothing: $(cat "$out")"
grep -q '^07-SAMPLER ABSENT' "$out" || fail "a mirror with lanes keeps its sampler line: $(cat "$out")"
[ "$(grep -c '^-- ' "$out")" -eq 1 ] || fail "one combined summary follows the list: $(cat "$out")"
grep -q '^-- 2 roster entries, 0 tickets and 0 sessions retired, 1 missing$' "$out" \
  || fail "combined summary adds mirror counts: $(cat "$out")"

combined="$T/combined"
combined_real="$(cd "$T" && pwd -P)/combined"
bash "$bin/eval-lanecheck" --link-inbox "$T/pairs" "$combined" \
  >"$T/link.out" 2>&1 || fail "link-inbox succeeds: $(cat "$T/link.out")"
for run in "$T/run-live" "$T/run-missing" "$T/run-empty"; do
  [ -L "$run/inbox" ] || fail "inbox is symlink for $run"
  [ "$(readlink "$run/inbox")" = "$combined_real" ] || fail "inbox points at combined directory for $run"
done
rm "$T/run-empty/inbox"
mkdir "$T/run-empty/inbox"
printf 'existing report\n' >"$T/run-empty/inbox/report.md"
rc=0
bash "$bin/eval-lanecheck" --link-inbox "$T/pairs" "$combined" \
  >"$T/refuse.out" 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "non-empty inbox is refused (rc=$rc): $(cat "$T/refuse.out")"
grep -q 'refusing non-empty inbox' "$T/refuse.out" || fail "refusal names the inbox: $(cat "$T/refuse.out")"
[ -L "$T/run-live/inbox" ] && [ -L "$T/run-missing/inbox" ] \
  || fail "refusal leaves the already-linked mirrors unchanged"
[ -d "$T/run-empty/inbox" ] && [ -f "$T/run-empty/inbox/report.md" ] \
  || fail "refusal preserves the non-empty inbox"


printf '07 scratch/repo %s\n' "$T/no-such-run" >"$T/pairs-absent"
rc=0
bash "$bin/eval-lanecheck" --link-inbox "$T/pairs-absent" "$T/combined2" >"$T/absent.out" 2>&1 || rc=$?
[ "$rc" -eq 2 ] || fail "absent run directory is refused (rc=$rc): $(cat "$T/absent.out")"
[ ! -e "$T/no-such-run" ] || fail "absent run directory is not created"
mkdir -p "$T/run-empty2"
: >"$T/run-empty2/roster"; : >"$T/run-empty2/roster-done"
printf '09 scratch/repo %s\n11 scratch/repo %s\n' "$T/run-empty" "$T/run-empty2" >"$T/pairs-empty"
cat >"$T/stub/delegate-stale" <<'EOF2'
#!/usr/bin/env bash
[ "${1:-}" = version ] && { echo 'warn  delegate binary is stale: rebuild'; exit 0; }
exec "$(dirname "$0")/delegate" "$@"
EOF2
chmod +x "$T/stub/delegate-stale"
FW_DELEGATE="$T/stub/delegate-stale" bash "$bin/eval-lanecheck" "$T/pairs-empty" >"$T/empty.out" 2>&1 \
  || fail "empty mirrors exit 0: $(cat "$T/empty.out")"
[ "$(grep -c '^warn  delegate binary is stale:' "$T/empty.out")" -eq 1 ] \
  || fail "stale delegate warning prints once when every mirror is empty: $(cat "$T/empty.out")"
! grep -qE '^(09|11)-' "$T/empty.out" || fail "empty mirrors print no rows: $(cat "$T/empty.out")"
echo 'ok eval-lanecheck-aggregates-mirrors-and-links-inboxes'
