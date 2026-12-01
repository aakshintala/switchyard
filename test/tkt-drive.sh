#!/usr/bin/env bash
# Tests for tkt-drive using fake tkt-* and fence-grant commands.
# Usage: bash test/tkt-drive.sh
set -uo pipefail
unset DELEGATE_JOB_ID DELEGATE_JOB_CHAIN FIBER_SESSION_ID DELEGATE_SESSION_ID

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DRIVER="$ROOT/bin/tkt-drive"
STATE_BIN="$ROOT/bin/tkt-state"
T="$(mktemp -d "${TMPDIR:-/tmp}/test-tkt-drive.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/tmp" "$T/bin" "$T/inbox"
export HOME="$T/home" TMPDIR="$T/tmp" TKT_BIN="$T/bin" PATH="$T/bin:$PATH" TKT_STOP_INBOX="$T/inbox"
export TEST_STATE_BIN="$STATE_BIN" TEST_CALLS="$T/calls.log"
export TEST_PLAN_VERDICT="$T/plan-verdict" TEST_POST_VERDICT="$T/post-verdict"
export TEST_BUILD_VERDICT="$T/build-verdict" TEST_SHIP_VERDICT="$T/ship-verdict"
export TEST_FENCE_MODE="$T/fence-mode" TEST_FENCE_CALLS="$T/fence-calls.log" TEST_FENCE_RESULTS="$T/fence-results.log" TEST_FENCE_MISSING_PATH="$T/fence-missing-path"
export TEST_BUILD_EXTRA="$T/build-extra.md" TEST_MERGE_CALLS="$T/merge-calls.log" TEST_STATE_HELPERS="$T/state-helpers.sh"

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
  SET) state_set "$state" plan_verdict triaged ;;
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
extra="$("$TEST_STATE_BIN" "$state" get extra 2>/dev/null || true)"
extra="${extra#@}"
if [ -n "$extra" ]; then cat "$extra" >"$TEST_BUILD_EXTRA"; fi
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

cat >"$T/bin/fence-grant" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
printf 'fence-grant|%s\n' "$*" >>"$TEST_FENCE_CALLS"
case " $* " in
  *' --dry '*) echo 'unexpected --dry'; exit 90 ;;
  *' --ranges '*) echo 'unexpected --ranges'; exit 90 ;;
esac
paths=""; newpaths=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --paths) paths="${2:-}"; shift 2 ;;
    --new) newpaths="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done
missing="$(cat "$TEST_FENCE_MISSING_PATH" 2>/dev/null || true)"
if [ -n "$missing" ]; then
  case ",$paths," in
    *,"$missing",*)
      case ",$newpaths," in
        *,"$missing",*) ;;
        *) printf 'MISSING %s\n' "$missing"; exit 4 ;;
      esac ;;
  esac
fi
mode="$(cat "$TEST_FENCE_MODE")"
if [ "$mode" = mixed ]; then
  calls="$(wc -l <"$TEST_FENCE_CALLS" | tr -d ' ')"
  if [ "$calls" -eq 1 ]; then mode=clean; else mode=overlap; fi
fi
printf '%s\n' "$mode" >>"$TEST_FENCE_RESULTS"
case "$mode" in
  clean) printf 'GRANT src/read.txt\nGRANT src/write.txt\n' ;;
  overlap) printf 'OVERLAP src/read.txt PR #88\nGRANT src/read.txt\nGRANT src/write.txt\n' ;;
  sweep) printf 'HELD src/read.txt by lane #88 sweep-88\n' ;;
  cap) printf 'HELD src/read.txt by file-claim grant cap\n' ;;
  rc3) printf 'ERROR cannot probe claims\n'; exit 3 ;;
  rc4) printf 'MISSING src/ghost.txt\nNOSYMBOL src/read.txt:8 does not hold symbol\n'; exit 4 ;;
  *) echo "unknown fence mode" >&2; exit 90 ;;
esac
EOF
chmod +x "$T/bin/fence-grant"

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
  printf 'clean\n' >"$TEST_FENCE_MODE"
  : >"$TEST_CALLS"; : >"$TEST_FENCE_CALLS"; : >"$TEST_FENCE_RESULTS"; : >"$TEST_MERGE_CALLS"
  rm -f "$TEST_BUILD_EXTRA" "$TEST_FENCE_MISSING_PATH"
  export CASE_DIR STATE PLAN
}

run_drive() {
  OUT="$CASE_DIR/output" ERR="$CASE_DIR/stderr"
  if bash "$DRIVER" "$STATE" >"$OUT" 2>"$ERR"; then RC=0; else RC=$?; fi
}

assert_no_merge() {
  [ ! -s "$TEST_MERGE_CALLS" ] || fail "merge command ran: $(cat "$TEST_MERGE_CALLS")"
}

# An empty job ID is not delegate context; normal driver behavior continues.
reset_case empty-delegate-job-id
export DELEGATE_JOB_ID=""
run_drive
[ "$RC" -eq 1 ] || fail "empty DELEGATE_JOB_ID should not refuse (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
printf 'TKT tkt-build BLOCKED payload=unchanged\nbuild detail stays here\nTKT tkt-drive STOP tool=tkt-build verdict=BLOCKED\n' >"$CASE_DIR/expected.out"
cmp -s "$CASE_DIR/expected.out" "$OUT" || fail "empty DELEGATE_JOB_ID changed normal output: $(cat "$OUT")"
[ -s "$TEST_CALLS" ] || fail 'empty DELEGATE_JOB_ID did not continue normal tool execution'
unset DELEGATE_JOB_ID DELEGATE_JOB_CHAIN DELEGATE_SESSION_ID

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
[ ! -s "$TEST_FENCE_CALLS" ] || fail "delegate refusal called fence-grant: $(cat "$TEST_FENCE_CALLS")"
[ "$(find "$T/inbox" -type f | wc -l | tr -d ' ')" -eq 0 ] || fail 'delegate refusal wrote a stop report'
cmp -s "$CASE_DIR/state.before" "$STATE" || fail 'delegate refusal changed state'
cmp -s "$CASE_DIR/journal.before" "${STATE%.state}.journal" || fail 'delegate refusal changed journal'
unset DELEGATE_JOB_ID DELEGATE_JOB_CHAIN DELEGATE_SESSION_ID

# A missing plan is the normal pre-planning state, not a blocked lane.
reset_case missing-plan
awk -F= '$1 != "plan"' "$STATE" >"$CASE_DIR/state.tmp"
mv "$CASE_DIR/state.tmp" "$STATE"
run_drive
[ "$RC" -eq 5 ] || fail "missing plan should report NEEDS-PLAN with reserved rc 5 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
printf 'TKT tkt-drive NEEDS-PLAN\n' >"$CASE_DIR/expected.out"
cmp -s "$CASE_DIR/expected.out" "$OUT" || fail "missing plan verdict mismatch: $(cat "$OUT")"
printf 'NEEDS-PLAN is not a block: write the plan from the ticket; run the planner and one advisory Verifier round only when the ticket has the `needs-plan` label. Otherwise use `tkt-plan <state> set <plan> --no-verifier`. Then rerun tkt-drive.\n' >"$CASE_DIR/expected.err"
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

assert_fence_args() {
  local expected_paths="${1:-src/read.txt,src/write.txt}" expected_new="${2:-}" expected_reads="${3-src/read.txt}" expected line
  expected="fence-grant|1472 --repo acme/switchyard --paths $expected_paths"
  [ -z "$expected_new" ] || expected="$expected --new $expected_new"
  [ -z "$expected_reads" ] || expected="$expected --reads $expected_reads"
  [ -s "$TEST_FENCE_CALLS" ] || fail 'fence-grant was not called'
  while IFS= read -r line; do
    [ "$line" = "$expected" ] || fail "incorrect fence-grant arguments: $line (expected $expected)"
  done <"$TEST_FENCE_CALLS"
}

# Explicit `(new)` writes stay in --paths, which is the grant scope, and
# also reach fence-grant through --new. Existing entries are not inferred.
reset_case mixed-new-write
cat >"$PLAN" <<'PLANEOF'
## Files
- `src/existing.txt`
- `src/new.snap` (new)
PLANEOF
run_drive
[ "$RC" -eq 1 ] || fail "mixed existing/new plan should grant then stop at fake BLOCKED (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
assert_fence_args 'src/existing.txt,src/new.snap' 'src/new.snap' ''
grep -q '^.* tkt-drive fence-grant GRANT ' "${STATE%.state}.journal" || fail 'mixed existing/new plan did not record GRANT'
[ "$(find "$T/inbox" -type f | wc -l | tr -d ' ')" -eq 0 ] || fail 'ordinary tkt-drive STOP does not send a stop report'
assert_no_merge

reset_case all-new-writes
cat >"$PLAN" <<'PLANEOF'
## Files
- `src/new-a.snap` (new)
- `fixtures/control-7/events.jsonl` (new-confirmed)
PLANEOF
run_drive
[ "$RC" -eq 1 ] || fail "all-new marked plan should grant then stop at fake BLOCKED (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
assert_fence_args 'src/new-a.snap,fixtures/control-7/events.jsonl' 'src/new-a.snap,fixtures/control-7/events.jsonl' ''
grep -q '^.* tkt-drive fence-grant GRANT ' "${STATE%.state}.journal" || fail 'all-new marked plan did not record GRANT'
assert_no_merge

# Each supported directory-token suffix is normalized to fence-grant's base.
for suffix in slash star doublestar; do
  reset_case "new-dir-$suffix"
  case "$suffix" in
    slash) token='src/new-dir/' ;;
    star) token='src/new-dir/*' ;;
    doublestar) token='src/new-dir/**' ;;
  esac
  printf '## Files\n- `%s` (new)\n' "$token" >"$PLAN"
  run_drive
  [ "$RC" -eq 1 ] || fail "new dir token $token should grant then stop at fake BLOCKED (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
  assert_fence_args "$token" 'src/new-dir' ''
  assert_no_merge
done

# Reads sub-headings still feed --reads while every Files entry stays in --paths.
reset_case reads-subheading
cat >"$PLAN" <<'PLANEOF'
## Files
### Reads
- `src/read.txt`
### Writes
- `src/write.txt`
PLANEOF
run_drive
[ "$RC" -eq 1 ] || fail "Reads sub-heading should grant then stop at fake BLOCKED (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
assert_fence_args 'src/read.txt,src/write.txt' '' 'src/read.txt'
assert_no_merge

# A missing unmarked file remains in scope but is not exempted by --new.
reset_case unmarked-missing
cat >"$PLAN" <<'PLANEOF'
## Files
- `src/read.txt` (read)
- `src/ghost.txt`
PLANEOF
printf 'src/ghost.txt\n' >"$TEST_FENCE_MISSING_PATH"
run_drive
[ "$RC" -eq 4 ] || fail "unmarked missing path should stop with fence-grant rc 4 (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
grep -q '^MISSING src/ghost.txt$' "$OUT" || fail "unmarked missing path did not report MISSING: $(cat "$OUT")"
grep -q '^TKT tkt-drive STOP tool=fence-grant verdict=STOP$' "$OUT" || fail 'unmarked missing path did not report the fence-grant STOP'
assert_fence_args 'src/read.txt,src/ghost.txt' '' 'src/read.txt'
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
[ ! -s "$TEST_FENCE_CALLS" ] || fail 'read/new conflict reached fence-grant'
assert_no_merge

# SET chains to the next plan step; POSTED grants and continues into the build.
reset_case set-chain
printf 'SET\n' >"$TEST_PLAN_VERDICT"
run_drive
[ "$RC" -eq 1 ] || fail "SET chain should stop at fake BLOCKED (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"); calls=$(cat "$TEST_CALLS"))"
assert_call_count '^tkt-plan|.*verify$' 1
assert_call_count '^tkt-plan|.*post$' 1
assert_call_count '^tkt-build|' 1
[ "$(wc -l <"$TEST_FENCE_CALLS" | tr -d ' ')" -eq 1 ] || fail 'SET -> POSTED should grant once'
assert_fence_args
assert_prefix $'TKT tkt-build BLOCKED payload=unchanged\nbuild detail stays here\n' "$OUT"
assert_no_merge

# PLAN-OK grants a clean fence, then POSTED grants despite an advisory overlap.
# Both continue; the overlap reaches the lane brief's existing EXTRA input.
reset_case plan-ok-overlap
printf 'mixed\n' >"$TEST_FENCE_MODE"
printf 'Existing planning context.\n' >"$CASE_DIR/original-extra.md"
state_set "$STATE" extra "$CASE_DIR/original-extra.md"
run_drive
[ "$RC" -eq 1 ] || fail "grant chain should stop at fake BLOCKED (rc=$RC)"
assert_call_count '^tkt-plan|.*verify$' 1
assert_call_count '^tkt-plan|.*post$' 1
assert_call_count '^tkt-build|' 1
[ "$(wc -l <"$TEST_FENCE_CALLS" | tr -d ' ')" -eq 2 ] || fail 'PLAN-OK and POSTED should each grant once'
[ "$(cat "$TEST_FENCE_RESULTS")" = "$(printf 'clean\noverlap')" ] || fail "clean then overlap grants were not observed: $(cat "$TEST_FENCE_RESULTS")"
assert_fence_args
[ -s "$TEST_BUILD_EXTRA" ] || fail 'tkt-build did not receive the EXTRA brief input'
grep -Fxq 'Existing planning context.' "$TEST_BUILD_EXTRA" || fail 'overlap replaced existing brief context'
grep -Fxq '## Fence overlaps' "$TEST_BUILD_EXTRA" || fail 'overlap heading missing from brief input'
grep -Fxq 'OVERLAP src/read.txt PR #88' "$TEST_BUILD_EXTRA" || fail 'overlap line missing from brief input'
[ "$(grep -Fc 'OVERLAP src/read.txt PR #88' "$TEST_BUILD_EXTRA")" -eq 1 ] || fail 'overlap line duplicated in brief input'
assert_no_merge

# Fence-grant stop conditions preserve its output and prevent later steps.
for mode in sweep cap rc3 rc4; do
  reset_case "grant-$mode"
  printf '%s\n' "$mode" >"$TEST_FENCE_MODE"
  run_drive
  case "$mode" in
    sweep) expected=$'HELD src/read.txt by lane #88 sweep-88\n' ;;
    cap) expected=$'HELD src/read.txt by file-claim grant cap\n' ;;
    rc3) expected=$'ERROR cannot probe claims\n' ;;
    rc4) expected=$'MISSING src/ghost.txt\nNOSYMBOL src/read.txt:8 does not hold symbol\n' ;;
  esac
  assert_prefix "$expected" "$OUT"
  [ "$(grep -c '^tkt-plan|.* post$' "$TEST_CALLS" || true)" -eq 0 ] || fail "$mode: plan posting continued after fence stop"
  [ "$(grep -c '^tkt-build|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$mode: build continued after fence stop"
  case "$mode" in rc3) [ "$RC" -eq 3 ] || fail "exit 3 propagated as $RC";; rc4) [ "$RC" -eq 4 ] || fail "exit 4 propagated as $RC";; *) [ "$RC" -ne 0 ] || fail "$mode hold did not stop";; esac
  assert_no_merge
done

# A plan Verifier's LINES report is advisory: post the plan and continue to the lane.
reset_case plan-LINES
printf 'LINES\n' >"$TEST_PLAN_VERDICT"
run_drive
[ "$RC" -eq 1 ] || fail "advisory LINES should continue to fake BLOCKED (rc=$RC; out=$(cat "$OUT"); err=$(cat "$ERR"))"
assert_prefix $'TKT tkt-build BLOCKED payload=unchanged\nbuild detail stays here\n' "$OUT"
assert_call_count '^tkt-plan|.*verify$' 1
assert_call_count '^tkt-plan|.*post$' 1
assert_call_count '^tkt-build|' 1
assert_fence_args
assert_no_merge

# Other non-routine plan verdicts remain stops.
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
for status in missing pending gate-failed ready done skipped other; do
  reset_case "status-$status"
  if [ "$status" != missing ]; then state_set "$STATE" review_status "$status"; fi
  state_set "$STATE" reviewed 0000000000000000000000000000000000000001
  state_journal "$STATE" 'tkt-build APPROVE'
  run_drive
  [ "$(grep -c '^tkt-ship|' "$TEST_CALLS" || true)" -eq 0 ] || fail "$status review_status called tkt-ship"
  assert_no_merge
done

echo 'tkt-drive: all tests passed'
