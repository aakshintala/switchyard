#!/usr/bin/env bash
# Tests for tkt-drive using fake tkt-* and file-claim commands.
# Usage: bash test/tkt-drive.sh
set -uo pipefail
unset DELEGATE_JOB_ID DELEGATE_JOB_CHAIN

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DRIVER="$ROOT/bin/tkt-drive"
STATE_BIN="$ROOT/bin/tkt-state"
T="$(mktemp -d "${TMPDIR:-/tmp}/test-tkt-drive.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/tmp" "$T/bin" "$T/inbox"
export HOME="$T/home" TMPDIR="$T/tmp" TKT_BIN="$T/bin" PATH="$T/bin:$PATH" TKT_STOP_INBOX="$T/inbox"
export TEST_CALLS="$T/calls.log"
export TEST_PLAN_VERDICT="$T/plan-verdict" TEST_POST_VERDICT="$T/post-verdict"
export TEST_BUILD_VERDICT="$T/build-verdict" TEST_SHIP_VERDICT="$T/ship-verdict"
export TEST_FILE_CLAIM_ROWS="$T/file-claim-rows" TEST_FILE_CLAIM_ERROR="$T/file-claim-error" TEST_FILE_CLAIM_RC="$T/file-claim-rc" TEST_FILE_CLAIM_CALLS="$T/file-claim-calls.log"
export TEST_MERGE_CALLS="$T/merge-calls.log" TEST_STATE_HELPERS="$T/state-helpers.sh"

cat >"$TEST_STATE_HELPERS" <<'EOF'
state_set() {
  local state="$1" key="$2" value="$3" tmp_state="${1}.tmp.$$"
  awk -F= -v key="$key" '$1 != key' "$state" >"$tmp_state"
  printf '%s=%s\n' "$key" "$value" >>"$tmp_state"
  mv "$tmp_state" "$state"
}
state_journal() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" >>"${1%.state}.journal"
}
EOF
# shellcheck disable=SC1090
. "$TEST_STATE_HELPERS"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

cat >"$T/bin/tkt-plan" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
# shellcheck disable=SC1090
. "$TEST_STATE_HELPERS"
printf 'tkt-plan|%s\n' "$*" >>"$TEST_CALLS"
state="$1"; shift
sub="${1:-verify}"
case "$sub" in
  verify) verdict="$(cat "$TEST_PLAN_VERDICT")" ;;
  post) verdict="$(cat "$TEST_POST_VERDICT")" ;;
  *) echo "unexpected tkt-plan subcommand: $sub" >&2; exit 2 ;;
esac
case "$verdict" in
  SET) state_set "$state" plan_verdict skipped ;;
  PLAN-OK) state_set "$state" plan_verdict ok ;;
  LINES) state_set "$state" plan_verdict lines ;;
  STALE) state_set "$state" plan_verdict stale ;;
  QUESTIONS) state_set "$state" plan_verdict questions ;;
esac
state_journal "$state" "tkt-plan $verdict"
printf 'TKT tkt-plan %s payload=unchanged\nplan detail stays here\n' "$verdict"
case "$verdict" in SET|PLAN-OK|POSTED) exit 0 ;; *) exit 1 ;; esac
EOF
chmod +x "$T/bin/tkt-plan"

cat >"$T/bin/tkt-build" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
# shellcheck disable=SC1090
. "$TEST_STATE_HELPERS"
printf 'tkt-build|%s\n' "$*" >>"$TEST_CALLS"
state="$1"
verdict="$(cat "$TEST_BUILD_VERDICT")"
case "$verdict" in
  WAITING*)
    # A slow dispatch: without --no-wait this stub watches its job for 60 s.
    case " $* " in *" --no-wait "*) ;; *) sleep 60 ;; esac
    state_journal "$state" "tkt-build $verdict"
    printf 'TKT tkt-build %s log=/dev/null\nquota: provider=claude status=ok\n' "$verdict"
    exit 6 ;;
esac
state_journal "$state" "tkt-build $verdict"
printf 'TKT tkt-build %s payload=unchanged\nbuild detail stays here\n' "$verdict"
case "$verdict" in SET|PLAN-OK|POSTED|MERGED) exit 0 ;; *) exit 1 ;; esac
EOF
chmod +x "$T/bin/tkt-build"

cat >"$T/bin/tkt-fix" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
# shellcheck disable=SC1090
. "$TEST_STATE_HELPERS"
printf 'tkt-fix|%s\n' "$*" >>"$TEST_CALLS"
state="$1"
state_journal "$state" 'tkt-fix FIX-INCOMPLETE'
printf 'TKT tkt-fix FIX-INCOMPLETE payload=unchanged\nfix detail stays here\n'
exit 1
EOF
chmod +x "$T/bin/tkt-fix"

cat >"$T/bin/tkt-ship" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
# shellcheck disable=SC1090
. "$TEST_STATE_HELPERS"
printf 'tkt-ship|%s\n' "$*" >>"$TEST_CALLS"
state="$1"
verdict="$(cat "$TEST_SHIP_VERDICT")"
state_journal "$state" "tkt-ship $verdict"
printf 'TKT tkt-ship %s payload=unchanged\nship detail stays here\n' "$verdict"
case "$verdict" in MERGED) exit 0 ;; *) exit 1 ;; esac
EOF
chmod +x "$T/bin/tkt-ship"

cat >"$T/bin/file-claim" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >>"$TEST_FILE_CLAIM_CALLS"
if [ "$#" -ne 3 ] || [ "${1:-}" != list ] || [ "${2:-}" != --repo ] || [ "${3:-}" != acme/switchyard ]; then
  echo "unexpected file-claim arguments: $*" >&2
  exit 90
fi
cat "$TEST_FILE_CLAIM_ROWS"
cat "$TEST_FILE_CLAIM_ERROR" >&2
exit "$(cat "$TEST_FILE_CLAIM_RC")"
EOF
chmod +x "$T/bin/file-claim"


# Guard the test against an accidental direct merge route.
cat >"$T/bin/ship-pr" <<'EOF'
#!/usr/bin/env bash
printf 'ship-pr|%s\n' "$*" >>"$TEST_MERGE_CALLS"
exit 99
EOF
cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf 'gh|%s\n' "$*" >>"$TEST_MERGE_CALLS"
exit 99
EOF
chmod +x "$T/bin/ship-pr" "$T/bin/gh"

reset_case() {
  local name="$1"
  CASE_DIR="$T/$name"
  mkdir -p "$CASE_DIR/run"
  rm -rf "$T/inbox" && mkdir -p "$T/inbox"
  STATE="$CASE_DIR/ticket.state"
  PLAN="$CASE_DIR/plan.md"
  cat >"$PLAN" <<'PLANEOF'
## Files
- `src/read.txt` (read)
- `src/write.txt`
PLANEOF
  {
    printf 'issue=1472\nrepo=acme/switchyard\nrun=%s\nplan=%s\n' "$CASE_DIR/run" "$PLAN"
  } >"$STATE"
  printf 'PLAN-OK\n' >"$TEST_PLAN_VERDICT"
  printf 'POSTED\n' >"$TEST_POST_VERDICT"
  printf 'BLOCKED\n' >"$TEST_BUILD_VERDICT"
  printf 'MERGED\n' >"$TEST_SHIP_VERDICT"
  printf '0\n' >"$TEST_FILE_CLAIM_RC"
  : >"$TEST_FILE_CLAIM_ROWS"; : >"$TEST_FILE_CLAIM_ERROR"
  : >"$TEST_CALLS"; : >"$TEST_MERGE_CALLS"; : >"$TEST_FILE_CLAIM_CALLS"
  export CASE_DIR STATE PLAN
}

run_drive() {
  OUT="$CASE_DIR/output" ERR="$CASE_DIR/stderr"
  if bash "$DRIVER" "$STATE" >"$OUT" 2>"$ERR"; then RC=0; else RC=$?; fi
}

assert_no_merge() {
  [ ! -s "$TEST_MERGE_CALLS" ] || fail "merge command ran: $(cat "$TEST_MERGE_CALLS")"
}

assert_file_claim_calls() {
  local expected="$1" line
  [ -s "$TEST_FILE_CLAIM_CALLS" ] || fail 'file-claim list was not called'
  while IFS= read -r line; do
    [ "$line" = 'list --repo acme/switchyard' ] || fail "incorrect file-claim arguments: $line"
  done <"$TEST_FILE_CLAIM_CALLS"
  [ "$(wc -l <"$TEST_FILE_CLAIM_CALLS" | tr -d ' ')" -eq "$expected" ] || fail "expected $expected file-claim calls, got $(wc -l <"$TEST_FILE_CLAIM_CALLS" | tr -d ' ')"
}

# An empty job ID is not delegate context; normal driver behavior continues.
reset_case empty-delegate-job-id
export DELEGATE_JOB_ID=""
run_drive
[ "$RC" -eq 1 ] || fail "empty DELEGATE_JOB_ID should not refuse (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
printf 'TKT tkt-build BLOCKED payload=unchanged\nbuild detail stays here\nTKT tkt-drive STOP tool=tkt-build verdict=BLOCKED\n' >"$CASE_DIR/expected.out"
cmp -s "$CASE_DIR/expected.out" "$OUT" || fail "empty DELEGATE_JOB_ID changed normal output: $(cat "$OUT")"
[ -s "$TEST_CALLS" ] || fail 'empty DELEGATE_JOB_ID did not continue normal tool execution'
unset DELEGATE_JOB_ID DELEGATE_JOB_CHAIN

# A delegate job must be refused before state, journal, tools or stop reports.
reset_case delegate-job-refusal
printf 'journal sentinel\n' >"${STATE%.state}.journal"
cp "$STATE" "$CASE_DIR/state.before"
cp "${STATE%.state}.journal" "$CASE_DIR/journal.before"
export DELEGATE_JOB_ID=test-job-1893
run_drive
[ "$RC" -eq 2 ] || fail "delegate job should be refused with rc 2 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
[ ! -s "$OUT" ] || fail "delegate refusal wrote stdout: $(cat "$OUT")"
printf '%s\n' "tkt-drive: refusing to run inside delegate job test-job-1893: a delegate job never runs the orchestrator's tkt-* tools; report to your orchestrator instead; if this is a top-level session, DELEGATE_JOB_ID leaked from its launcher (#1748): report that to switchyard" >"$CASE_DIR/expected.err"
cmp -s "$CASE_DIR/expected.err" "$ERR" || fail "delegate refusal message mismatch: $(cat "$ERR")"
[ ! -s "$TEST_CALLS" ] || fail "delegate refusal called fake tkt-* tools: $(cat "$TEST_CALLS")"
[ "$(find "$T/inbox" -type f | wc -l | tr -d ' ')" -eq 0 ] || fail 'delegate refusal wrote a stop report'
cmp -s "$CASE_DIR/state.before" "$STATE" || fail 'delegate refusal changed state'
cmp -s "$CASE_DIR/journal.before" "${STATE%.state}.journal" || fail 'delegate refusal changed journal'
unset DELEGATE_JOB_ID DELEGATE_JOB_CHAIN

# A missing plan is the normal pre-planning state, not a blocked lane.
reset_case missing-plan
awk -F= '$1 != "plan"' "$STATE" >"$CASE_DIR/state.tmp"
mv "$CASE_DIR/state.tmp" "$STATE"
run_drive
[ "$RC" -eq 5 ] || fail "missing plan should report NEEDS-PLAN with reserved rc 5 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
printf 'TKT tkt-drive NEEDS-PLAN\n' >"$CASE_DIR/expected.out"
cmp -s "$CASE_DIR/expected.out" "$OUT" || fail "missing plan verdict mismatch: $(cat "$OUT")"
printf 'NEEDS-PLAN is not a block: write the plan from the ticket; run the planner and one advisory Verifier round only when the ticket has the `needs-plan` label. Otherwise use `tkt-plan <state> set <plan>`; a diagnostic-first flake ticket or a red-backstop fix lane writes its diagnosis as that plan (cause and evidence, Files, Gate, Base), with no Verifier round. Then rerun tkt-drive.\n' >"$CASE_DIR/expected.err"
cmp -s "$CASE_DIR/expected.err" "$ERR" || fail "missing plan next step mismatch: $(cat "$ERR")"
grep -q ' tkt-drive NEEDS-PLAN trigger=state$' "${STATE%.state}.journal" || fail 'missing plan verdict was not journaled'
assert_no_merge

# Missing required state other than plan remains a STOP verdict.
reset_case missing-issue
awk -F= '$1 != "issue"' "$STATE" >"$CASE_DIR/state.tmp"
mv "$CASE_DIR/state.tmp" "$STATE"
run_drive
[ "$RC" -eq 2 ] || fail "missing issue should remain STOP with rc 2 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
printf 'TKT tkt-drive STOP\n' >"$CASE_DIR/expected.out"
cmp -s "$CASE_DIR/expected.out" "$OUT" || fail "missing issue STOP mismatch: $(cat "$OUT")"
printf 'tkt-drive: missing state key: issue\n' >"$CASE_DIR/expected.err"
cmp -s "$CASE_DIR/expected.err" "$ERR" || fail "missing issue detail mismatch: $(cat "$ERR")"
assert_no_merge

assert_prefix() {
  local expected="$1" output="$2" bytes
  printf '%s' "$expected" >"$CASE_DIR/expected"
  bytes="$(wc -c <"$CASE_DIR/expected" | tr -d ' ')"
  head -c "$bytes" "$output" >"$CASE_DIR/prefix"
  cmp -s "$CASE_DIR/expected" "$CASE_DIR/prefix" || fail "output changed before the driver marker: $(cat "$output")"
}

assert_call_count() {
  local pattern="$1" expected="$2" actual
  actual="$(grep -c "$pattern" "$TEST_CALLS" || true)"
  [ "$actual" -eq "$expected" ] || fail "expected $expected calls matching [$pattern], got $actual: $(cat "$TEST_CALLS")"
}

# Plan Files must not be empty.
reset_case empty-files
cat >"$PLAN" <<'PLANEOF'
## Files

## Gate

`true`
PLANEOF
run_drive
[ "$RC" -eq 2 ] || fail "plan without Files paths should stop internally (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
grep -Fq 'plan Files section has no paths' "$ERR" || fail "empty Files stop reason missing: $(cat "$ERR")"
[ "$(grep -c '^tkt-build|' "$TEST_CALLS" || true)" -eq 0 ] || fail 'empty Files plan continued to build'
assert_no_merge

# A Files entry cannot be both a read and a new write.
reset_case read-new-conflict
cat >"$PLAN" <<'PLANEOF'
## Files
- `src/conflict.txt` (read) (new)
PLANEOF
run_drive
[ "$RC" -eq 2 ] || fail "read/new conflict should be refused internally (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
grep -Fq 'src/conflict.txt' "$ERR" || fail "read/new conflict did not name its path: $(cat "$ERR")"
grep -Fq 'both read and new' "$ERR" || fail "read/new conflict reason missing: $(cat "$ERR")"
assert_no_merge

# SET chains to the next plan step; POSTED validates Files and continues into the build.
reset_case set-chain
printf 'SET\n' >"$TEST_PLAN_VERDICT"
run_drive
[ "$RC" -eq 1 ] || fail "SET chain should stop at fake BLOCKED (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"); calls=$(cat "$TEST_CALLS"))"
assert_call_count '^tkt-plan|.*verify$' 1
assert_call_count '^tkt-plan|.*post$' 1
assert_call_count '^tkt-build|' 1
assert_prefix $'TKT tkt-build BLOCKED payload=unchanged\nbuild detail stays here\n' "$OUT"
[ "$(find "$T/inbox" -type f | wc -l | tr -d ' ')" -eq 0 ] || fail 'ordinary tkt-drive STOP does not send a stop report'
assert_no_merge

# A running sweep lane holds overlapping Files paths exclusively.
reset_case sweep-hold
printf 'src/read.txt\tsweep-88\tlane\t12\thost:/tmp/sweep-88\t88\n' >"$TEST_FILE_CLAIM_ROWS"
run_drive
[ "$RC" -eq 1 ] || fail "sweep claim should stop with rc 1 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
grep -Fxq 'HELD src/read.txt by lane sweep-88' "$OUT" || fail "sweep hold line missing: $(cat "$OUT")"
grep -Fxq 'TKT tkt-drive STOP tool=file-claim verdict=STOP' "$OUT" || fail "sweep claim STOP marker missing: $(cat "$OUT")"
[ "$(grep -c '^tkt-plan|.* post$' "$TEST_CALLS" || true)" -eq 0 ] || fail 'sweep hold continued to plan post'
[ "$(grep -c '^tkt-build|' "$TEST_CALLS" || true)" -eq 0 ] || fail 'sweep hold continued to build'
assert_file_claim_calls 1
assert_no_merge

# A plan glob matching a concrete sweep hold stops before build.
reset_case sweep-hold-plan-glob
cat >"$PLAN" <<'PLANEOF'
## Files
- `src/*.rs`
PLANEOF
printf 'src/read.rs\tsweep-88\tlane\t12\thost:/tmp/sweep-88\t88\n' >"$TEST_FILE_CLAIM_ROWS"
run_drive
[ "$RC" -eq 1 ] || fail "sweep claim matching a plan glob should stop with rc 1 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
grep -Fxq 'HELD src/*.rs by lane sweep-88' "$OUT" || fail "sweep plan-glob hold line missing: $(cat "$OUT")"
[ "$(grep -c '^tkt-build|' "$TEST_CALLS" || true)" -eq 0 ] || fail 'sweep plan-glob hold continued to build'
assert_file_claim_calls 1
assert_no_merge

# A sweep hold glob also matches a literal plan path.
reset_case sweep-hold-claim-glob
cat >"$PLAN" <<'PLANEOF'
## Files
- `src/read.rs`
PLANEOF
printf 'src/*.rs\tsweep-88\tlane\t12\thost:/tmp/sweep-88\t88\n' >"$TEST_FILE_CLAIM_ROWS"
run_drive
[ "$RC" -eq 1 ] || fail "sweep claim glob matching a literal plan path should stop with rc 1 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
grep -Fxq 'HELD src/read.rs by lane sweep-88' "$OUT" || fail "sweep claim-glob hold line missing: $(cat "$OUT")"
[ "$(grep -c '^tkt-build|' "$TEST_CALLS" || true)" -eq 0 ] || fail 'sweep claim-glob hold continued to build'
assert_file_claim_calls 1
assert_no_merge

# A fiber lane overlap is advisory, so the plan still reaches the build.
reset_case fiber-overlap
printf 'src/read.txt\tfiber-88\tlane\t12\thost:/tmp/fiber-88\t88\n' >"$TEST_FILE_CLAIM_ROWS"
run_drive
[ "$RC" -eq 1 ] || fail "fiber overlap should continue to fake BLOCKED (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
! grep -q '^HELD ' "$OUT" || fail "fiber claim stopped the plan: $(cat "$OUT")"
assert_call_count '^tkt-plan|.*post$' 1
assert_call_count '^tkt-build|' 1
assert_file_claim_calls 2
assert_no_merge

# A failed claim listing stops closed and preserves its diagnostic.
reset_case claim-list-fails
printf 'file-claim: cannot list claims\n' >"$TEST_FILE_CLAIM_ERROR"
printf '2\n' >"$TEST_FILE_CLAIM_RC"
run_drive
[ "$RC" -eq 2 ] || fail "failed file-claim list should stop with rc 2 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
grep -Fxq 'TKT tkt-drive STOP tool=file-claim verdict=STOP' "$OUT" || fail "failed file-claim list STOP marker missing: $(cat "$OUT")"
grep -Fxq 'file-claim: cannot list claims' "$ERR" || fail "failed file-claim list diagnostic missing: $(cat "$ERR")"
[ "$(grep -c '^tkt-build|' "$TEST_CALLS" || true)" -eq 0 ] || fail 'failed file-claim list continued to build'
assert_file_claim_calls 1
assert_no_merge

# A plan Verifier's LINES report is advisory: post the plan and continue to the lane.
reset_case plan-LINES
printf 'LINES\n' >"$TEST_PLAN_VERDICT"
run_drive
[ "$RC" -eq 1 ] || fail "advisory LINES should continue to fake BLOCKED (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
assert_prefix $'TKT tkt-build BLOCKED payload=unchanged\nbuild detail stays here\n' "$OUT"
assert_call_count '^tkt-plan|.*verify$' 1
assert_call_count '^tkt-plan|.*post$' 1
assert_call_count '^tkt-build|' 1
assert_no_merge
for verdict in QUESTIONS; do
  reset_case "plan-$verdict"
  printf '%s\n' "$verdict" >"$TEST_PLAN_VERDICT"
  run_drive
  assert_prefix "$(printf 'TKT tkt-plan %s payload=unchanged\nplan detail stays here\n' "$verdict")" "$OUT"
  [ "$(grep -c '^tkt-plan|.* post$' "$TEST_CALLS" || true)" -eq 0 ] || fail "$verdict: plan post should not run"
  [ "$(grep -c '^tkt-build|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$verdict: build should not run"
  assert_no_merge
done
for verdict in STALE BLOCKED; do
  reset_case "build-$verdict"
  state_set "$STATE" plan_verdict ok
  state_journal "$STATE" 'tkt-plan POSTED'
  printf '%s\n' "$verdict" >"$TEST_BUILD_VERDICT"
  run_drive
  assert_prefix "$(printf 'TKT tkt-build %s payload=unchanged\nbuild detail stays here\n' "$verdict")" "$OUT"
  [ "$(grep -c '^tkt-ship|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$verdict: ship should not run"
  assert_no_merge
done

# Explicit owner-held and surveyor-sequence markers guard tkt-ship. Set them
# through the public tkt-state interface used by their documented writers.
for marker in owner_held surveyor_sequence; do
  reset_case "guard-$marker"
  state_set "$STATE" review_status "done"
  state_set "$STATE" reviewed 0000000000000000000000000000000000000001
  state_journal "$STATE" 'tkt-build APPROVE'
  if [ "$marker" = owner_held ]; then
    bash "$STATE_BIN" "$STATE" set owner_held yes || fail 'could not set owner_held marker'
  else
    bash "$STATE_BIN" "$STATE" set surveyor_sequence post-merge-review || fail 'could not set surveyor_sequence marker'
  fi
  run_drive
  [ "$RC" -ne 0 ] || fail "$marker did not stop tkt-ship"
  grep -Fq "state $marker marker prevents tkt-ship" "$ERR" || fail "$marker stop reason missing: $(cat "$ERR")"
  [ "$(head -n 1 "$OUT")" = 'TKT tkt-drive STOP' ] || fail "$marker did not report a bare STOP: $(cat "$OUT")"
  [ "$(grep -c '^tkt-ship|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$marker called tkt-ship"
  assert_no_merge
done

# A plan_only marker stops after the plan is posted, in the same run or a
# later one, and never starts tkt-build.
for posted in now earlier; do
  reset_case "plan-only-$posted"
  bash "$STATE_BIN" "$STATE" set plan_only plan-only-brief || fail 'could not set plan_only marker'
  if [ "$posted" = earlier ]; then
    state_set "$STATE" plan_verdict ok
    state_journal "$STATE" 'tkt-plan POSTED'
  else
    printf 'SET\n' >"$TEST_PLAN_VERDICT"
  fi
  run_drive
  [ "$RC" -eq 1 ] || fail "plan_only ($posted) should stop with rc 1 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
  grep -Fq 'state plan_only marker stops after tkt-plan post' "$ERR" || fail "plan_only ($posted) stop reason missing: $(cat "$ERR")"
  [ "$(head -n 1 "$OUT")" = 'TKT tkt-drive STOP' ] || fail "plan_only ($posted) did not report a bare STOP: $(cat "$OUT")"
  [ "$posted" = earlier ] || assert_call_count '^tkt-plan|.*post$' 1
  assert_call_count '^tkt-build|' 0
  assert_no_merge
done

# A STOP whose tool verdict carries LANE-ERROR sends one report to the stop inbox.
reset_case lane-error-report
printf 'LANE-ERROR id=drive-job-1472\n' >"$TEST_BUILD_VERDICT"
run_drive
[ "$RC" -eq 1 ] || fail "LANE-ERROR tool stop preserves exit 1 (rc=$RC; out=$(cat "$OUT"))"
grep -q 'tkt-drive STOP tool=tkt-build verdict=LANE-ERROR trigger=' "${STATE%.state}.journal" || fail 'LANE-ERROR keeps the original tkt-drive STOP journal line'
drive_reports="$(find "$T/inbox" -type f -name 'stop-report-*-tkt-drive-*.md' | wc -l | tr -d ' ')"
[ "$drive_reports" -eq 1 ] || fail "LANE-ERROR sends one tkt-drive report (count=$drive_reports)"
drive_report="$(find "$T/inbox" -type f -name 'stop-report-*-tkt-drive-*.md' -print -quit)"
grep -Fq 'Ticket: #1472' "$drive_report" || fail 'LANE-ERROR report names the ticket'
grep -Fq 'Job ID: drive-job-1472' "$drive_report" || fail 'LANE-ERROR report names the job'
grep -Fq 'Status: STOP' "$drive_report" || fail 'LANE-ERROR report names the STOP status'
grep -Fq 'LANE-ERROR id=drive-job-1472' "$drive_report" || fail 'LANE-ERROR report carries the stopped tool digest'

# tkt-drive never invokes tkt-ship, even when a previous APPROVE or verify
# verdict and review_status would otherwise select it.
for status in ready done; do
  for prior in 'tkt-build APPROVE' 'tkt-fix FIX-OK' 'tkt-fix FIX-INCOMPLETE' 'tkt-fix VERIFY-FAIL' 'tkt-fix PUSHED'; do
    reset_case "no-ship-$status-${prior#* }"
    state_set "$STATE" review_status "$status"
    state_set "$STATE" reviewed 0000000000000000000000000000000000000001
    state_journal "$STATE" "$prior"
    run_drive
    [ "$(head -n 1 "$OUT")" = 'TKT tkt-drive STOP next=tkt-ship' ] || fail "$status after $prior did not report next=tkt-ship on stdout: $(cat "$OUT")"
    grep -Fq 'tkt-ship is a separate role step' "$ERR" || fail "$status after $prior lacked the separate-ship instruction: $(cat "$ERR")"
    [ "$(grep -c '^tkt-ship|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$status after $prior called tkt-ship"
    assert_no_merge
  done
done

# Only P1 and P2 rows route to tkt-fix; P3-only findings reach the tkt-ship
# stop, where ship-pr files their issues (#1932).
for findings_case in p3-only p1 p2 p2-p3 p3-tab; do
  reset_case "findings-$findings_case"
  state_set "$STATE" review_status "done"
  state_set "$STATE" reviewed 0000000000000000000000000000000000000001
  state_journal "$STATE" 'tkt-fix FIX-OK'
  findings_file="$CASE_DIR/findings.md"
  case "$findings_case" in
    p3-only) printf 'P3 src/a.sh:1 — nit one\nP3 src/b.sh:2 — nit two\n' ;;
    p1) printf 'P1 src/a.sh:1 — broken\n' ;;
    p2) printf 'P3 src/a.sh:1 — nit\nP2 src/b.sh:2 — wrong\n' ;;
    p2-p3) printf 'P2 src/a.sh:1 — wrong\nP3 src/b.sh:2 — nit\n' ;;
    p3-tab) printf 'P3 src/a.sh:1 — nit\nP2\tsrc/b.sh:2 — tab is not a row\n' ;;
  esac >"$findings_file"
  state_set "$STATE" findings "$findings_file"
  run_drive
  case "$findings_case" in
    p3-only|p3-tab)
      [ "$(head -n 1 "$OUT")" = 'TKT tkt-drive STOP next=tkt-ship' ] || fail "$findings_case findings did not reach the tkt-ship stop: $(cat "$OUT") $(cat "$ERR")"
      [ "$(grep -c '^tkt-fix|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$findings_case findings called tkt-fix"
      ;;
    *)
      grep -Fq "tkt-fix|$STATE --verify --findings $findings_file" "$TEST_CALLS" || fail "$findings_case findings did not route to tkt-fix --verify: $(cat "$TEST_CALLS")"
      ;;
  esac
  [ "$(grep -c '^tkt-ship|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$findings_case findings called tkt-ship"
  assert_no_merge
done

# Every documented or fallback review_status takes a non-shipping route.
for status in missing pending gate-failed gate-retry ready done skipped other; do
  reset_case "status-$status"
  if [ "$status" != missing ]; then state_set "$STATE" review_status "$status"; fi
  state_set "$STATE" reviewed 0000000000000000000000000000000000000001
  state_journal "$STATE" 'tkt-build APPROVE'
  run_drive
  [ "$(grep -c '^tkt-ship|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$status review_status called tkt-ship"
  case "$status" in
    gate-failed|gate-retry)
      grep -q '^tkt-build|.* --from gate$' "$TEST_CALLS" || fail "$status review_status did not rerun tkt-build --from gate: $(cat "$TEST_CALLS")"
      [ "$(grep -c '^tkt-fix|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$status review_status started a fix round" ;;
  esac
  assert_no_merge
done

# A dispatched lane job returns WAITING at once (#2636): one line naming the
# ids and the follow-up, exit 6, and no wait on the job.
reset_case waiting-lane
state_set "$STATE" plan_verdict ok
state_journal "$STATE" 'tkt-plan POSTED'
printf 'WAITING job=job-6284 step=lane\n' >"$TEST_BUILD_VERDICT"
started=$SECONDS
run_drive
[ $((SECONDS - started)) -lt 30 ] || fail "WAITING blocked on the stubbed slow dispatch ($((SECONDS - started)) s)"
[ "$RC" -eq 6 ] || fail "WAITING should exit 6 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
printf 'WAITING job=job-6284: delegate watch job-6284, then tkt-drive %s (a rerun carries on from the recorded state)\n' "$STATE" >"$CASE_DIR/expected.out"
cmp -s "$CASE_DIR/expected.out" "$OUT" || fail "WAITING line mismatch: $(cat "$OUT")"
grep -Fq "tkt-build|$STATE --no-wait" "$TEST_CALLS" || fail "tkt-drive did not pass --no-wait to tkt-build: $(cat "$TEST_CALLS")"
grep -q 'tkt-drive WAITING job=job-6284 trigger=' "${STATE%.state}.journal" || fail 'WAITING is not journaled'
[ "$(find "$T/inbox" -type f | wc -l | tr -d ' ')" -eq 0 ] || fail 'WAITING sent a stop report'
assert_no_merge

# A review WAITING names every running id; delegate watch takes them all.
reset_case waiting-review
state_set "$STATE" review_status ready
printf 'WAITING job=rv-1,rv-2 step=review\n' >"$TEST_BUILD_VERDICT"
run_drive
[ "$RC" -eq 6 ] || fail "review WAITING should exit 6 (rc=$RC; out=$(cat "$OUT"))"
[ "$(cat "$OUT")" = "WAITING job=rv-1,rv-2: delegate watch rv-1 rv-2, then tkt-drive $STATE (a rerun carries on from the recorded state)" ] || fail "review WAITING line mismatch: $(cat "$OUT")"
grep -Fq "tkt-build|$STATE --no-wait --from review" "$TEST_CALLS" || fail "review step lost its --from review: $(cat "$TEST_CALLS")"

# The rerun after a WAITING lane finishes DONE, with pr/head not yet saved,
# goes on at the gate: tkt-build would refuse to replay that lane.
cat >"$T/bin/job-record" <<'EOF'
#!/usr/bin/env bash
[ -f "$CASE_DIR/$1.json" ] || exit 1
printf '%s\n' "$CASE_DIR/$1.json"
EOF
chmod +x "$T/bin/job-record"
for lane_status in DONE RUNNING BLOCKED; do
  reset_case "waiting-rerun-$lane_status"
  state_set "$STATE" plan_verdict ok
  state_set "$STATE" review_status pending
  state_set "$STATE" job.lane job-6284
  state_journal "$STATE" 'tkt-build WAITING job=job-6284 step=lane'
  printf '{"status":"%s"}\n' "$lane_status" >"$CASE_DIR/job-6284.json"
  run_drive
  case "$lane_status" in
    DONE) grep -Fxq "tkt-build|$STATE --no-wait --from gate" "$TEST_CALLS" || fail "DONE lane rerun did not continue at the gate: $(cat "$TEST_CALLS")" ;;
    *) grep -Fxq "tkt-build|$STATE --no-wait" "$TEST_CALLS" || fail "$lane_status lane rerun did not rerun the lane step: $(cat "$TEST_CALLS")" ;;
  esac
done
rm -f "$T/bin/job-record"

echo 'tkt-drive: all tests passed'
