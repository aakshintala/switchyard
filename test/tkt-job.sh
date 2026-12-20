#!/usr/bin/env bash
# Tests for bin/tkt-job: fill a brief, run one delegated job, wait and digest it.
# A stub delegate on a temp TKT_BIN records its calls and serves canned records;
# symlinks there reach the real fill-brief and plan-gate. Real git on throwaway
# repos. Never starts a real job.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TKT="$SCRIPT_DIR/../bin/tkt-job"
TKT_STATE="$SCRIPT_DIR/../bin/tkt-state"
REAL_BIN="$SCRIPT_DIR/../bin"
. "$REAL_BIN/lib/gate-script.sh"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

fixture_set() {
  local state="$1" key="$2" value="$3" tmp line
  tmp="$(mktemp "$(dirname "$state")/.fixture-state.XXXXXX")" || return 1
  if [ -f "$state" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in "$key"=*) continue ;; esac
      printf '%s\n' "$line" >>"$tmp"
    done <"$state"
  fi
  printf '%s=%s\n' "$key" "$value" >>"$tmp"
  mv "$tmp" "$state"
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-tkt-job.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home/.agents/bin" "$T/tmp" "$T/bin" "$T/records" "$T/cases" "$T/inbox"
export HOME="$T/home" TMPDIR="$T/tmp" TKT_BIN="$T/bin" TKT_STOP_INBOX="$T/inbox"
export STUB_JOBSDIR="$T/tmp/delegate-jobs"
export JOB_RECORD_SYSTEM_DIR="$T/no-system-jobs"
mkdir -p "$T/home/.agents/bin"
printf '{"providers":[]}\n' >"$T/quota.json"
export QUOTA_FEED="file://$T/quota.json"
unset DELEGATE_JOBS_DIR TKT_FIX_DISPATCH TKT_IDLE_MS CARGO_SLOT_MAX_WAIT

[ -x "$REAL_BIN/fill-brief" ] || fail "real fill-brief missing"
[ -x "$REAL_BIN/plan-gate" ] || fail "real plan-gate missing"
ln -s "$REAL_BIN/fill-brief" "$T/bin/fill-brief" || fail "symlink fill-brief"
ln -s "$REAL_BIN/plan-gate" "$T/bin/plan-gate" || fail "symlink plan-gate"
cat >"$T/bin/tkt-gate" <<EOF
#!/usr/bin/env bash
printf 'tkt-gate|%s\\n' "\$*" >>"$T/gate-recheck-calls.log"
head="\$(cat "$T/gate-recheck-head")"
log="$T/gate-retry.log"
case "\$(cat "$T/gate-recheck-mode")" in
  pass) printf 'gate passed\\n' >"\$log"; printf 'TKT tkt-gate PASS head=%s log=%s\\n' "\$head" "\$log"; exit 0 ;;
  fail) printf 'gate still fails\\n' >"\$log"; printf 'TKT tkt-gate FAIL rc=9 log=%s\\n' "\$log"; exit 1 ;;
  retry) printf 'cargo-slot: no slot within 540 s: all slots are busy (contention, not a failure; nothing ran). Run the same command again in a new shell call: cargo test; do not report BLOCKED for this.\\n' >"\$log"; printf 'TKT tkt-gate RETRY rc=75 log=%s\\n' "\$log"; exit 75 ;;
esac
exit 2
EOF
chmod +x "$T/bin/tkt-gate"

# Stub delegate: run/resume print a fresh job id and log the call; watch copies
# each canned record into the jobs dir. The id counter resets per case.
printf '0' >"$T/counter"
: >"$T/stub.log"
cat >"$T/bin/delegate" <<EOF
#!/usr/bin/env bash
set -uo pipefail
log="$T/stub.log"
recs="$T/records"
cmd="\${1:-}"; shift || true
case "\$cmd" in
  run)
    model=""; cwd=""; gate=""; prompt=""; idle=""; idle_ms=""; wall_ms=""; model_ruling=""
    while [ \$# -gt 0 ]; do
      case "\$1" in
        --model) model="\$2"; shift 2 ;;
        --model-ruling) model_ruling="\$2"; shift 2 ;;
        --cwd) cwd="\$2"; shift 2 ;;
        --gate) gate="\$2"; shift 2 ;;
        --prompt-file) prompt="\$2"; shift 2 ;;
        --tool-idle-ms) idle="\$2"; shift 2 ;;
        --idle-ms) idle_ms="\$2"; shift 2 ;;
        --wall-ms) wall_ms="\$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ "\$model" = "claude-sonnet-5-5" ] && [ -z "\$model_ruling" ]; then
      echo 'delegate: claude-sonnet-5-5 is not in the allowed pool; pass --model-ruling <comment URL>' >&2
      exit 2
    fi
    n="\$((\$(cat "$T/counter") + 1))"
    printf '%s' "\$n" >"$T/counter"
    printf 'run|model=%s|cwd=%s|gate=%s|prompt=%s\n' "\$model" "\$cwd" "\$gate" "\$prompt" >>"\$log"
    printf 'fixdispatch=%s\n' "\${TKT_FIX_DISPATCH:-unset}" >>"\$log"
    printf 'cargoSlotMaxWait=%s\n' "\${CARGO_SLOT_MAX_WAIT-unset}" >>"\$log"
    if [ -n "\$model_ruling" ]; then printf 'runmodelruling=%s\n' "\$model_ruling" >>"\$log"; fi
    if [ -n "\$idle" ]; then printf 'idle=%s\n' "\$idle" >>"\$log"; fi
    if [ -n "\$idle_ms" ]; then printf 'idleMs=%s\n' "\$idle_ms" >>"\$log"; fi
    if [ -n "\$wall_ms" ]; then printf 'wallMs=%s\n' "\$wall_ms" >>"\$log"; fi
    if [ -n "\${STUB_LOCK_ON_DISPATCH:-}" ]; then
      mkdir "\$STUB_LOCK_ON_DISPATCH.lock"
      printf 'testhost 424242\n' >"\$STUB_LOCK_ON_DISPATCH.lock/pid"
    fi
    printf 'stub-%s\n' "\$n"
    ;;
  resume)
    id="\${1:-}"; shift || true
    prompt=""; gate=""; rmodel=""; model_ruling=""
    while [ \$# -gt 0 ]; do
      case "\$1" in
        --prompt-file) prompt="\$2"; shift 2 ;;
        --gate) gate="\$2"; shift 2 ;;
        --model) rmodel="\$2"; shift 2 ;;
        --model-ruling) model_ruling="\$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    if [ "\$rmodel" = "claude-sonnet-5-5" ] && [ -z "\$model_ruling" ]; then
      echo 'delegate: claude-sonnet-5-5 is not in the allowed pool; pass --model-ruling <comment URL>' >&2
      exit 2
    fi
    n="\$((\$(cat "$T/counter") + 1))"
    printf '%s' "\$n" >"$T/counter"
    printf 'resume|id=%s|prompt=%s|new=stub-%s\n' "\$id" "\$prompt" "\$n" >>"\$log"
    printf 'resumeCargoSlotMaxWait=%s\n' "\${CARGO_SLOT_MAX_WAIT-unset}" >>"\$log"
    printf 'fixdispatch=%s\n' "\${TKT_FIX_DISPATCH:-unset}" >>"\$log"
    if [ -n "\$gate" ]; then printf 'resumegate=%s\n' "\$gate" >>"\$log"; fi
    if [ -n "\$rmodel" ]; then printf 'resumemodel=%s\n' "\$rmodel" >>"\$log"; fi
    if [ -n "\$model_ruling" ]; then printf 'resumemodelruling=%s\n' "\$model_ruling" >>"\$log"; fi
    if [ -n "\${STUB_LOCK_ON_DISPATCH:-}" ]; then
      mkdir "\$STUB_LOCK_ON_DISPATCH.lock"
      printf 'testhost 424242\n' >"\$STUB_LOCK_ON_DISPATCH.lock/pid"
    fi
    printf 'stub-%s\n' "\$n"
    ;;
  watch)
    printf 'watch|%s\n' "\$*" >>"\$log"
    if [ -n "\${STUB_WATCH_FAIL:-}" ]; then exit "\$STUB_WATCH_FAIL"; fi
    mkdir -p "\${DELEGATE_JOBS_DIR:-\$TMPDIR/delegate-jobs}"
    for wid in "\$@"; do
      if [ -f "\$recs/\$wid.json" ]; then
        cp "\$recs/\$wid.json" "\${DELEGATE_JOBS_DIR:-\$TMPDIR/delegate-jobs}/\$wid.json"
      fi
    done
    if [ -n "\${STUB_UNWRITABLE_RUN:-}" ]; then
      chmod -N "\$STUB_UNWRITABLE_RUN" 2>/dev/null || true
      chmod a-w "\$STUB_UNWRITABLE_RUN" || exit 1
    fi
    if [ -n "\${STUB_LOCK_STATE:-}" ]; then
      mkdir "\$STUB_LOCK_STATE.lock"
      printf 'testhost 424242\n' >"\$STUB_LOCK_STATE.lock/pid"
    fi
    ;;
  *)
    echo "stub delegate: unknown command \$cmd" >&2
    exit 2
    ;;
esac
EOF
chmod +x "$T/bin/delegate"

# Stub gh for tkt-job's yard-off and issue-label reads. The yard-off marker is
# absent (404/on) unless its file says off or unreadable; issue labels come from
# a case fixture, with a separate failure switch for an unreadable response.
mkdir -p "$T/ghbin"
cat >"$T/ghbin/gh" <<EOF
#!/usr/bin/env bash
printf 'gh|%s\n' "\$*" >>"$T/gh.log"
case "\${1:-} \${2:-}" in
  "api repos/"*"/labels/yard-off")
    case "\$(cat "$T/yard-off-marker" 2>/dev/null || echo on)" in
      off) printf '{"name":"yard-off"}\n'; exit 0 ;;
      unreadable) echo "gh: API error (HTTP 500)" >&2; exit 1 ;;
      *) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
    esac ;;
  "issue view")
    case " \$* " in *" --json labels "*) ;; *) echo "stub gh: unexpected call: \$*" >&2; exit 2 ;; esac
    [ ! -f "$T/labels-read-fail" ] || { echo "gh: labels boom" >&2; exit 1; }
    cat "$T/issue-labels.json"; exit 0 ;;
  *) echo "stub gh: unexpected call: \$*" >&2; exit 2 ;;
esac
EOF
chmod +x "$T/ghbin/gh"
export PATH="$T/ghbin:$PATH"

# Fresh git worktree with one commit; prints its HEAD.
fresh_tree() {
  mkdir -p "$1"
  git init -q "$1"
  git -C "$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  git -C "$1" rev-parse HEAD
}

# New case directory with a worktree, run dir and base state file.
# Sets CDIR, WT, H, S.
setup_case() {
  unset DELEGATE_JOB_ID DELEGATE_JOB_CHAIN
  rm -f "$T/yard-off-marker" "$T/gh.log" "$T/labels-read-fail"
  printf '{"labels":[]}\n' >"$T/issue-labels.json"
  CDIR="$T/cases/$1"
  mkdir -p "$CDIR/run"
  rm -rf "$T/inbox" && mkdir -p "$T/inbox"
  H="$(fresh_tree "$CDIR/wt")"
  WT="$CDIR/wt"
  S="$CDIR/tkt.state"
  {
    printf 'repo=%s\n' switchyard
    printf 'issue=%s\n' 502
    printf 'run=%s\n' "$CDIR/run"
    printf 'worktree=%s\n' "$WT"
    printf 'branch=%s\n' tkt-job
    printf 'head=%s\n' "$H"
    printf 'model.lane=%s\n' test-model
  } >"$S"
}

# Reset the stub between cases: fresh ids, an empty call log, no job records.
reset_stub() {
  printf '0' >"$T/counter"
  : >"$T/stub.log"
  rm -rf "$T/tmp/delegate-jobs" "$T/override"
}

# Canned record: make_record ID STATUS GATE NCOMMITS NTEXT NTAIL [CONCERNS] [SUP] [NUNCOMMITTED]
# GATE is an exit code or "none" (no gateResult). CONCERNS "none" means null.
make_record() {
  local id="$1" status="$2" gate="$3" ncommits="$4" ntext="$5" ntail="$6"
  local concerns="${7:-none}" sup="${8:-}" nuncomm="${9:-0}"
  local i text="" tail="" comms="" dirt="" cwd="$PWD"
  for ((i = 1; i <= ntext; i++)); do text="${text}result line ${i}
"; done
  for ((i = 1; i <= ntail; i++)); do tail="${tail}gate log line ${i}
"; done
  for ((i = 1; i <= ncommits; i++)); do comms="${comms}111111111111111111111111111111111111111${i} "; done
  for ((i = 1; i <= nuncomm; i++)); do dirt="${dirt}dirty${i}.txt "; done
  jq -n \
    --arg status "$status" \
    --arg text "$text" \
    --arg tail "$tail" \
    --arg gate "$gate" \
    --arg comms "$comms" \
    --arg dirt "$dirt" \
    --arg concerns "$concerns" \
    --arg sup "$sup" \
    --arg cwd "$cwd" \
    '($comms | split(" ") | map(select(length > 0))) as $nc
     | ($dirt | split(" ") | map(select(length > 0))) as $uf
     | (if $gate == "none" then null
        else {passed: ($gate == "0"), command: "bash gate.sh",
              exitCode: ($gate | tonumber), outputTail: $tail,
              outputPath: "/tmp/gate-test.log", startedAtMs: 1700000000000,
              durationMs: 0} end) as $g
     | (if $concerns == "none" then null else $concerns end) as $c
     | {status: $status,
        result: {status: $status, text: $text, gateResult: $g,
                 changeSet: {headBefore: "aaaa", headAfter: "bbbb",
                             newCommits: $nc, uncommittedFiles: $uf,
                             filesChanged: [], diffstat: "", dirtyAfter: false},
                 concerns: $c},
        supervisorPid: 1, startedAtMs: 1700000000000, endedAtMs: 1700000001000,
        caller: "test", callerPid: 1, callerCommand: "test", callerCwd: $cwd,
        resume: {model: "test-model", backend: "test", cwd: $cwd,
                 sessionId: null, gate: "", toolIdleMs: 7200000,
                 idleMs: null, wallMs: null, addDirs: []}}
       + (if $sup == "" then {} else {supersededBy: $sup} end)' \
    >"$T/records/$id.json" || fail "make_record $id"
}

# Run tkt-job on the current case state; sets OUT and RC, keeps stderr in file.
run_job() {
  OUT="$(bash "$TKT" "$S" "$@" 2>"$CDIR/stderr.txt")"; RC=$?
}

# Adds a resume.sessionId to the canned record: add_resume ID SESSION
add_resume() {
  local f="$T/records/$1.json"
  jq --arg s "$2" '.resume.sessionId = $s' "$f" >"$f.tmp" && mv "$f.tmp" "$f" || fail "add_resume $1"
}

# Replaces the canned record's result text: set_text ID TEXT
set_text() {
  local f="$T/records/$1.json"
  jq --arg t "$2" '.result.text = $t' "$f" >"$f.tmp" && mv "$f.tmp" "$f" || fail "set_text $1"
}

first_line() {
  head -n 1 <<<"$OUT"
}

expect_verdict() {
  case "$(first_line)" in
    $1) ;;
    *) fail "$2: verdict $(first_line) (rc=$RC): $(cat "$CDIR/stderr.txt")" ;;
  esac
}

# Templates and fixtures.
cat >"$T/tmpl-basic.md" <<'EOF'
Issue __ISSUE__ in __REPO__ at __WORKTREE__ on __BRANCH__.
EOF
cat >"$T/tmpl-full.md" <<'EOF'
Issue __ISSUE__ in __REPO__.
Extra words: __EXTRA__
Fence:
__FENCE__
EOF
printf 'Claim holder __CLAIM_HOLDER__\n' >"$T/tmpl-claim-holder.md"
cat >"$T/tmpl-missing.md" <<'EOF'
This template needs __NOPE__.
EOF
cat >"$T/plan.md" <<'EOF'
# Plan

## Files

- bin/tkt-job
- test/tkt-job.sh

## Gate

`true`
EOF
cat >"$T/plan-fail.md" <<'EOF'
# Plan

## Files

- bin/tkt-job

## Gate

`bash -c 'echo hi; exit 3'`
EOF
printf 'extra words here\n' >"$T/extra.md"
printf 'do the thing\n' >"$T/brief.md"
printf 'resume prompt\n' >"$T/resume-prompt.md"

# --- fix slots require tkt-fix, while its explicit dispatch marker is allowed --
setup_case fix-slot-refused
reset_stub
cp "$S" "$CDIR/before.state"
run_job --slot fix1 --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 2 ] || fail "unmarked fix1 exits 2 (rc=$RC)"
grep -Fq "tkt-fix $S --verify --findings <file>" "$CDIR/stderr.txt" || fail "fix1 refusal names the tkt-fix findings route"
grep -Fq "tkt-fix $S --verify --resume <job id> --prompt <file>" "$CDIR/stderr.txt" || fail "fix1 refusal names the tkt-fix resume route"
grep -Fq 'stop: report this refusal to flywheel; a role repairs it with tkt-state --repair <ruling URL> ...' "$CDIR/stderr.txt" || fail "fix1 refusal names the stop/report route"
grep -Fq "tkt-state --repair <ruling URL> $S set job.fix1 ''" "$CDIR/stderr.txt" || fail "fix1 refusal names the repaired job slot clear"
grep -Fq "tkt-state --repair <ruling URL> $S set job.fix1.prompt ''" "$CDIR/stderr.txt" || fail "fix1 refusal names the repaired prompt slot clear"
! grep -q '^TKT tkt-job ' "$CDIR/stderr.txt" || fail "fix1 refusal uses plain stderr, not a verdict tag"
! grep -q . "$T/stub.log" || fail "unmarked fix1 does not call delegate"
! grep -Fq 'job.fix1=' "$S" || fail "unmarked fix1 leaves job.fix1 unset"
! grep -Fq 'job.fix1.prompt=' "$S" || fail "unmarked fix1 leaves job.fix1.prompt unset"
cmp -s "$S" "$CDIR/before.state" || fail "unmarked fix1 does not change state"

setup_case fix-slot-dispatch
reset_stub
make_record stub-1 DONE none 0 1 0
export TKT_FIX_DISPATCH=1
run_job --slot fix1 --template "$T/tmpl-basic.md" --model test-model
unset TKT_FIX_DISPATCH
[ "$RC" -eq 0 ] || fail "marked fix1 proceeds (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q '^run|' "$T/stub.log" || fail "marked fix1 dispatches through delegate"
grep -qx 'fixdispatch=unset' "$T/stub.log" || fail "marked fix1 does not pass TKT_FIX_DISPATCH to delegate"
[ "$(bash "$TKT_STATE" "$S" get job.fix1)" = stub-1 ] || fail "marked fix1 stores its job id"

setup_case no-marker-lane
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 0 ] || fail "lane without fix marker remains unaffected (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q '^run|' "$T/stub.log" || fail "lane without fix marker dispatches"

setup_case plan-slot-no-fence
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot preflight --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 0 ] || fail "non-writing slot without a fence starts (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q '^run|' "$T/stub.log" || fail "non-writing slot without a fence dispatches"

# --- TKT_LAUNCH_GUARD gets the issue and phase and preserves refusal stderr --
cat >"$T/launch-guard.sh" <<'HOOK'
#!/usr/bin/env bash
printf '%s %s\n' "$1" "$2" >"$HOOK_ARGS_FILE"
if [ "${GUARD_EXIT:-0}" -ne 0 ]; then printf 'hook says no\n' >&2; fi
exit "${GUARD_EXIT:-0}"
HOOK
chmod +x "$T/launch-guard.sh"

setup_case launch-hook-refuses
reset_stub
HOOK_ARGS_FILE="$T/guard.args" GUARD_EXIT=1 TKT_LAUNCH_GUARD="$T/launch-guard.sh" \
  run_job --slot preflight --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 1 ] || fail "refusing launch hook exits 1 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(cat "$CDIR/stderr.txt")" = 'hook says no' ] || fail "refusing hook stderr is unchanged: $(cat "$CDIR/stderr.txt")"
[ "$(cat "$T/guard.args")" = '502 plan' ] || fail "non-writing hook receives issue and plan phase"
[ -z "$(cat "$T/stub.log")" ] || fail "refusing launch hook prevents dispatch"

setup_case launch-hook-allows
reset_stub
make_record stub-1 DONE none 0 1 0
HOOK_ARGS_FILE="$T/guard.args" GUARD_EXIT=0 TKT_LAUNCH_GUARD="$T/launch-guard.sh" \
  run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "passing launch hook starts the lane (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(cat "$T/guard.args")" = '502 build' ] || fail "writing hook receives issue and build phase"
grep -q '^run|' "$T/stub.log" || fail "passing launch hook allows dispatch"

# --- a failed concerns-file write stops after watch and exposes the error ---
setup_case concerns-write-fail
reset_stub
make_record stub-1 DONE_WITH_CONCERNS 0 1 2 0 "reviewer is uneasy"
concerns_file="$CDIR/run/switchyard-502-concerns-lane.md"
export STUB_UNWRITABLE_RUN="$CDIR/run"
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
unset STUB_UNWRITABLE_RUN
chmod u+w "$CDIR/run" || fail "concerns-write-fail restores run permissions"
[ "$RC" -ne 0 ] || fail "concerns-write-fail exits non-zero"
[ -z "$OUT" ] || fail "concerns-write-fail emits no CONCERNS verdict after the file write fails"
grep -F "$CDIR/run/switchyard-502-concerns-lane.md" "$CDIR/stderr.txt" >/dev/null || fail "concerns-write-fail stderr names the failed concerns file: $(cat "$CDIR/stderr.txt")"
grep -qiE 'permission denied|read-only file system' "$CDIR/stderr.txt" || fail "concerns-write-fail exposes the file error: $(cat "$CDIR/stderr.txt")"
if grep -F "$CDIR/run/switchyard-502-tkt-job-" "$CDIR/stderr.txt" >/dev/null; then fail "concerns-write-fail does not stop after the concerns write error"; fi
if [ -e "$concerns_file" ]; then fail "concerns-write-fail does not create the concerns file"; fi
if bash "$TKT_STATE" "$S" get concerns.lane >/dev/null 2>&1; then fail "concerns-write-fail does not store a path for the missing file"; fi

# --- a failed concerns state write stops after the file is written ---
setup_case concerns-state-fail
reset_stub
make_record stub-1 DONE_WITH_CONCERNS 0 1 2 0 "reviewer is uneasy"
export TKT_STATE_TEST_LOCK_TRIES=1 STUB_LOCK_STATE="$S"
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
unset TKT_STATE_TEST_LOCK_TRIES STUB_LOCK_STATE
rm -rf "$S.lock"
[ "$RC" -ne 0 ] || fail "concerns-state-fail exits non-zero"
# The lock fails a write after dispatch, so the run ends DISPATCH-UNRECORDED (exit 4).
[ "$RC" -eq 4 ] || fail "concerns-state-fail exits 4 after dispatch (rc=$RC)"
[ "$OUT" = "TKT tkt-job DISPATCH-UNRECORDED id=stub-1 slot=lane" ] || fail "concerns-state-fail emits no CONCERNS verdict after the state write fails: $OUT"
grep -q 'state locked by pid 424242' "$CDIR/stderr.txt" || fail "concerns-state-fail exposes the state error: $(cat "$CDIR/stderr.txt")"
if bash "$TKT_STATE" "$S" get concerns.lane >/dev/null 2>&1; then fail "concerns-state-fail does not store a path after the failed state write"; fi

# --- a state write that exits 2 after dispatch reports 4, never 1 or 2 ------
# Exit 2 means "refused before dispatch" to tkt-fix, which then rolls back a
# round grant, and exit 1 means an abnormal end that closes the slot. A held
# lock on `tkt set job.<slot>` after delegate returned an id is neither: the
# job may still run, so tkt-job reports DISPATCH-UNRECORDED with exit 4.
for mode in run resume; do
  setup_case "post-dispatch-lock-$mode"
  reset_stub
  export TKT_STATE_TEST_LOCK_TRIES=1 STUB_LOCK_ON_DISPATCH="$S"
  if [ "$mode" = run ]; then
    run_job --slot lane --template "$T/tmpl-basic.md" --model test-model
  else
    run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
  fi
  unset TKT_STATE_TEST_LOCK_TRIES STUB_LOCK_ON_DISPATCH
  rm -rf "$S.lock"
  grep -q "^$mode|" "$T/stub.log" || fail "post-dispatch-lock-$mode dispatches: $(cat "$CDIR/stderr.txt")"
  grep -q 'state locked by pid 424242' "$CDIR/stderr.txt" || fail "post-dispatch-lock-$mode hits the held lock: $(cat "$CDIR/stderr.txt")"
  [ "$RC" -eq 4 ] || fail "post-dispatch-lock-$mode exits 4 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  [ "$OUT" = "TKT tkt-job DISPATCH-UNRECORDED id=stub-1 slot=lane" ] || fail "post-dispatch-lock-$mode stdout: $OUT"
  grep -qF 'tkt-job: job stub-1 was dispatched but a state write after dispatch failed' "$CDIR/stderr.txt" || fail "post-dispatch-lock-$mode names the dispatched job: $(cat "$CDIR/stderr.txt")"
done

# --- DONE with a passed gate and commits, under --expect-commits ---
setup_case done-pass
reset_stub
make_record stub-1 DONE 0 2 30 15
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$RC" -eq 0 ] || fail "DONE exits 0 (rc=$RC)"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=2 gate=PASS log=*" "DONE"
# The digest keeps the last 25 result lines and the last 10 gate lines.
grep -qx "result line 6" <<<"$OUT" || fail "DONE digest keeps 25 text lines"
grep -qx "result line 5" <<<"$OUT" && fail "DONE digest drops older text lines"
grep -qx "gate log line 6" <<<"$OUT" || fail "DONE digest keeps 10 gate lines"
grep -qx "gate log line 5" <<<"$OUT" && fail "DONE digest drops older gate lines"
[ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" -le 41 ] || fail "DONE stdout is at most 41 lines"
grep -q "|model=test-model|" "$T/stub.log" || fail "DONE passes the state model"
grep -q "prompt=$CDIR/run/switchyard-502-lane-1.md" "$T/stub.log" || fail "DONE writes brief -lane-1.md"
[ "$(bash "$TKT_STATE" "$S" get job.lane)" = "stub-1" ] || fail "DONE stores job.lane"
grep -q "dispatch slot=lane id=stub-1" "$CDIR/tkt.journal" || fail "DONE journals the dispatch"
grep -q "DONE id=stub-1" "$CDIR/tkt.journal" || fail "DONE journals the verdict"
# A second call re-prints the same verdict without a new dispatch.
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$RC" -eq 0 ] || fail "re-print exits 0"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=2 gate=PASS reused=stub-1 stale-head=bbbb now=* log=*" "re-print"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 1 ] || fail "re-print dispatches nothing new"
[ "$(wc -l <"$CDIR/jobs.log" | tr -d ' ')" -eq 1 ] || fail "re-print does not append a duplicate jobs.log entry"

# --- each fresh round appends its own job and includes missing usage explicitly
setup_case jobs-log-rounds
reset_stub
make_record stub-1 DONE none 0 1 0
jq '. + {startedAtMs: 1000, endedAtMs: 1200}
    | .result += {usage: {inputTokens: 123, outputTokens: 45}, costUsd: 0.0123}' \
  "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp" && mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json" || fail "timestamp first round"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "first logged round exits 0"
fixture_set "$S" job.lane "" || fail "clear first round slot"
make_record stub-2 DONE none 0 1 0
jq '. + {startedAtMs: 2000, endedAtMs: 2400}' "$T/records/stub-2.json" >"$T/records/stub-2.json.tmp" && mv "$T/records/stub-2.json.tmp" "$T/records/stub-2.json" || fail "timestamp second round"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "second logged round exits 0"
[ "$(wc -l <"$CDIR/jobs.log" | tr -d ' ')" -eq 2 ] || fail "each fresh round appends one jobs.log entry"
jq -e -s '
  length == 2
  and .[0].phase == "build" and .[0].jobId == "stub-1"
  and .[0].startedAtMs == 1000 and .[0].endedAtMs == 1200
  and .[0].usage.inputTokens == 123 and .[0].costUsd == 0.0123
  and .[1].phase == "build" and .[1].jobId == "stub-2"
  and .[1].startedAtMs == 2000 and .[1].endedAtMs == 2400
  and .[1].usage == "none" and .[1].costUsd == "none"
' "$CDIR/jobs.log" >/dev/null || fail "jobs.log preserves rounds with times and usage or explicit none"

# --- a failed watch still logs the dispatched id when its record is unavailable
setup_case jobs-log-watch-fail
reset_stub
make_record stub-1 DONE none 0 1 0
STUB_WATCH_FAIL=7 run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 3 ] || fail "watch failure without a record reaches the unknown verdict (rc=$RC)"
[ "$(wc -l <"$CDIR/jobs.log" | tr -d ' ')" -eq 1 ] || fail "watch failure still writes one jobs.log entry"
jq -e -s 'length == 1 and .[0].jobId == "stub-1" and .[0].usage == "none" and .[0].costUsd == "none"' "$CDIR/jobs.log" >/dev/null || fail "watch failure writes a fallback entry for the dispatched id"
grep -q 'delegate watch failed (exit 7)' "$CDIR/stderr.txt" || fail "watch failure is reported on stderr"

# --- a stored-id rerun recreates its log line if the original line is missing
setup_case jobs-log-rerun-recovery
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "initial logged dispatch exits 0"
rm "$CDIR/jobs.log"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "stored-id rerun exits 0"
[ "$(wc -l <"$CDIR/jobs.log" | tr -d ' ')" -eq 1 ] || fail "stored-id rerun writes the missing log line once"
jq -e -s 'length == 1 and .[0].jobId == "stub-1"' "$CDIR/jobs.log" >/dev/null || fail "stored-id rerun restores the matching job id"

# --- DONE with no gate and no commits, without --expect-commits ---
setup_case done-plain
reset_stub
make_record stub-1 DONE none 0 3 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "plain DONE exits 0"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=0 gate=none log=*" "plain DONE"
if ! bash "$TKT_STATE" "$S" get concerns.lane >/dev/null 2>&1; then fail "plain DONE stores an empty concerns.lane"; fi
[ -z "$(bash "$TKT_STATE" "$S" get concerns.lane)" ] || fail "plain DONE stores concerns.lane empty"

# --- DONE only clears the lane concerns key ---
setup_case other-slot-done
reset_stub
make_record stub-1 DONE 0 1 2 0
bash "$TKT_STATE" "$S" set concerns.review old-review-concerns.md || fail "seed review concerns"
run_job --slot review --model test-model --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "non-lane DONE exits 0"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=1 gate=PASS log=*" "non-lane DONE"
[ "$(bash "$TKT_STATE" "$S" get concerns.review)" = "old-review-concerns.md" ] || fail "non-lane DONE preserves concerns.review"

# --- DONE_WITH_CONCERNS with a failed gate ---
setup_case gate-fail
reset_stub
make_record stub-1 DONE_WITH_CONCERNS 3 1 3 4 "reviewer is uneasy"
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$RC" -eq 1 ] || fail "GATE-FAIL exits 1"
expect_verdict "TKT tkt-job GATE-FAIL rc=3 gatelog=/tmp/gate-test.log log=*" "GATE-FAIL"
grep -q "reviewer is uneasy" <<<"$OUT" || fail "GATE-FAIL digest carries concerns"
if bash "$TKT_STATE" "$S" get concerns.lane >/dev/null 2>&1; then fail "GATE-FAIL does not save concerns.lane"; fi

prepare_failed_fix_gate_recheck() {
  local case_name="$1" mode="$2" original_log
  setup_case "$case_name"
  reset_stub
  make_record stub-1 DONE_WITH_CONCERNS 3 1 3 4
  original_log="$CDIR/original-gate-failure.log"
  printf 'original failed gate output\n' >"$original_log"
  printf '%s' "$mode" >"$T/gate-recheck-mode"
  printf '%s' "$H" >"$T/gate-recheck-head"
  git init -q --bare "$CDIR/origin.git"
  git -C "$WT" remote add origin "$CDIR/origin.git"
  git -C "$WT" push -q origin HEAD:refs/heads/tkt-job
  git -C "$WT" fetch -q origin refs/heads/tkt-job:refs/remotes/origin/tkt-job
  jq --arg head "$H" --arg cwd "$WT" --arg output "$original_log" \
    '.result.changeSet.headBefore = $head
     | .result.changeSet.headAfter = $head
     | .result.gateResult.outputPath = $output
     | .resume.cwd = $cwd' "$T/records/stub-1.json" \
    >"$T/records/stub-1.json.tmp" \
    && mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json" \
    || fail "$case_name: prepare recorded failed-gate job"
  fixture_set "$S" job.fix1 stub-1 >/dev/null
}

# A tkt-fix collection reruns only its stored failed fix gate at the recorded
# clean head, preserving the original failure log and never redispatching.
prepare_failed_fix_gate_recheck fix-failed-gate-recheck pass
original_log="$CDIR/original-gate-failure.log"
export TKT_FIX_DISPATCH=1
run_job --slot fix1 --expect-commits
unset TKT_FIX_DISPATCH
[ "$RC" = 1 ] || fail "rechecked DONE_WITH_CONCERNS remains a concern (rc=$RC)"
expect_verdict "TKT tkt-job CONCERNS id=stub-1 reused=stub-1 log=*" "fix failed-gate retry"
grep -Fq 'gateRetry=exit=0 log=' <<<"$OUT" || fail "fix failed-gate retry did not report its passing gate"
retry_log="$(sed -n 's/^gateRetry=exit=0 log=//p' <<<"$OUT")"
[ -r "$retry_log" ] && grep -Fq 'gate passed' "$retry_log" || fail "fix failed-gate retry did not run tkt-gate (path=$retry_log output=$OUT)"
cmp -s <(printf 'original failed gate output\n') "$original_log" || fail "fix failed-gate retry overwrote the original failure log"
[ "$(jq -r '.result.gateResult.exitCode' "$T/records/stub-1.json")" = 3 ] || fail "fix failed-gate retry rewrote the immutable job record"
grep -q '^watch|stub-1$' "$T/stub.log" || fail "fix failed-gate retry did not watch the stored job"
! grep -q '^run|' "$T/stub.log" || fail "fix failed-gate retry dispatched another job"
grep -Fq "tkt-gate|$S --expect-head $H" "$T/gate-recheck-calls.log" || fail "fix failed-gate retry did not call tkt-gate at the finished head"

prepare_failed_fix_gate_recheck fix-failed-gate-recheck-fails fail
export TKT_FIX_DISPATCH=1
run_job --slot fix1 --expect-commits
unset TKT_FIX_DISPATCH
[ "$RC" = 1 ] || fail "still-failing fix gate exits 1"
expect_verdict "TKT tkt-job GATE-FAIL rc=1 gatelog=$T/gate-retry.log*reused=stub-1 log=*" "still-failing fix gate retry"
grep -Fq "gateRetry=exit=1 log=$T/gate-retry.log" <<<"$OUT" || fail "still-failing fix gate retry did not report its failure"

# A rerun gate that exits 75 (tkt-gate RETRY) tested nothing: GATE-REFUSED, not
# GATE-FAIL, and gateRetry=retry so tkt-fix counts no round.
prepare_failed_fix_gate_recheck fix-failed-gate-recheck-retry retry
export TKT_FIX_DISPATCH=1
run_job --slot fix1 --expect-commits
unset TKT_FIX_DISPATCH
[ "$RC" = 1 ] || fail "RETRY fix gate rerun exits 1 (rc=$RC)"
expect_verdict "TKT tkt-job GATE-REFUSED rc=75 gatelog=$T/gate-retry.log*reused=stub-1 log=*" "RETRY fix gate rerun"
grep -Fqx "gateRetry=retry log=$T/gate-retry.log" <<<"$OUT" || fail "RETRY fix gate rerun reports gateRetry=retry: [$OUT]"
grep -q 'gateRetry=exit=' <<<"$OUT" && fail "RETRY fix gate rerun reports no gateRetry=exit="

# A refused exit-75 gate is retried for the collected fix job on its recorded,
# pushed head. This record mirrors the full delegate job-record shape.
setup_case fix-gate-refused-recheck
reset_stub
make_record stub-1 DONE 75 1 2 1
original_log="$CDIR/original-gate-refusal.log"
printf 'original gate refusal output\n' >"$original_log"
printf 'pass' >"$T/gate-recheck-mode"
printf '%s' "$H" >"$T/gate-recheck-head"
git init -q --bare "$CDIR/origin.git"
git -C "$WT" remote add origin "$CDIR/origin.git"
git -C "$WT" push -q origin HEAD:refs/heads/tkt-job
git -C "$WT" fetch -q origin refs/heads/tkt-job:refs/remotes/origin/tkt-job
jq --arg head "$H" --arg cwd "$WT" --arg output "$original_log" \
  '.status = "DONE"
   | .startedAtMs = 1700000000000
   | .endedAtMs = 1700000001000
   | .caller = "test"
   | .callerCommand = "test"
   | .callerCwd = $cwd
   | .callerPid = 1
   | .supervisorPid = 1
   | .supersededBy = null
   | .result.status = "DONE"
   | .result.backend = "fiber"
   | .result.costEstimated = true
   | .result.costUsd = 0
   | .result.durationMs = 100
   | .result.jobId = "stub-1"
   | .result.model = "fiber/codex/gpt-6-luna:xhigh"
   | .result.sessionId = "test-session"
   | .result.usage = {inputTokens: 10, outputTokens: 2, cacheReadTokens: 0, cacheWriteTokens: 0}
   | .result.changeSet.headBefore = $head
   | .result.changeSet.headAfter = $head
   | .result.changeSet.newCommits = [$head]
   | .result.changeSet.filesChanged = []
   | .result.changeSet.diffstat = ""
   | .result.changeSet.uncommittedFiles = []
   | .result.changeSet.dirtyAfter = false
   | .result.gateResult.refused = true
   | .result.gateResult.outputPath = $output
   | .resume = {addDirs: [], backend: "fiber", cwd: $cwd, gate: "bash gate.sh", idleMs: null,
               model: "fiber/codex/gpt-6-luna:xhigh", modelRuling: null, sessionId: "test-session",
               toolIdleMs: 7200000, wallMs: null}' \
  "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp" \
  && mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json" \
  || fail "prepare refused fix gate job record"
fixture_set "$S" job.fix1 stub-1 || fail "store refused fix job"
export TKT_FIX_DISPATCH=1
run_job --slot fix1 --expect-commits
unset TKT_FIX_DISPATCH
[ "$RC" = 0 ] || fail "exit-75 fix gate retry succeeds (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job DONE id=stub-1 head=$H commits=1 gate=PASS reused=stub-1 log=*" "exit-75 fix gate retry"
grep -Fq "tkt-gate|$S --expect-head $H" "$T/gate-recheck-calls.log" || fail "exit-75 fix gate was not rerun on the recorded head"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 0 ] || fail "exit-75 retry did not redispatch the fix job"

# --- DONE with a failed gate is a GATE-FAIL too: the script exit rules ---
setup_case done-badgate
reset_stub
make_record stub-1 DONE 1 1 2 0
bash "$TKT_STATE" "$S" set concerns.lane old-concerns.md || fail "seed stale concerns for DONE failed gate"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "DONE with failed gate exits 1"
expect_verdict "TKT tkt-job GATE-FAIL rc=1 gatelog=/tmp/gate-test.log log=*" "DONE failed gate"
if ! bash "$TKT_STATE" "$S" get concerns.lane >/dev/null 2>&1; then fail "DONE failed gate keeps concerns.lane as an empty key"; fi
[ -z "$(bash "$TKT_STATE" "$S" get concerns.lane)" ] || fail "DONE failed gate clears stale concerns before routing"

# --- DONE with a refused gate is distinct from a failing gate ---
setup_case gate-refused
reset_stub
make_record stub-1 DONE 75 1 2 1
jq '.result.gateResult.refused = true' "$T/records/stub-1.json" \
  >"$T/records/stub-1.json.tmp" && mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json" || fail "mark gate refused"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "refused gate is not accepted as a pass"
expect_verdict "TKT tkt-job GATE-REFUSED rc=75 gatelog=/tmp/gate-test.log log=*" "refused gate"
grep -q 'gate=refused (nothing tested)' <<<"$OUT" || fail "refused gate digest says nothing was tested"

# --- DONE_WITH_CONCERNS with a passed gate, commits, and --expect-commits ---
setup_case concerns
reset_stub
make_record stub-1 DONE_WITH_CONCERNS 0 2 3 0 "reviewer is uneasy"
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$RC" -eq 1 ] || fail "CONCERNS exits 1"
expect_verdict "TKT tkt-job CONCERNS id=stub-1 log=*" "CONCERNS"
concerns_path="$CDIR/run/switchyard-502-concerns-lane.md"
[ "$(bash "$TKT_STATE" "$S" get concerns.lane)" = "$concerns_path" ] || fail "CONCERNS stores its concerns path"
printf 'reviewer is uneasy\n' | cmp - "$concerns_path" || fail "CONCERNS file stores text"
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$(bash "$TKT_STATE" "$S" get concerns.lane)" = "$concerns_path" ] || fail "CONCERNS rerun keeps the concerns path"
printf 'reviewer is uneasy\n' | cmp - "$concerns_path" || fail "CONCERNS rerun keeps the concerns file"
make_record stub-2 DONE 0 1 2 0
fixture_set "$S" job.lane '' || fail "CONCERNS then DONE clears the old job id"
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$RC" -eq 0 ] || fail "CONCERNS then DONE exits 0 (rc=$RC)"
expect_verdict "TKT tkt-job DONE id=stub-2 head=bbbb commits=1 gate=PASS log=*" "CONCERNS then DONE"
if ! bash "$TKT_STATE" "$S" get concerns.lane >/dev/null 2>&1; then fail "CONCERNS then DONE keeps concerns.lane as an empty key"; fi
[ -z "$(bash "$TKT_STATE" "$S" get concerns.lane)" ] || fail "CONCERNS then DONE clears the concerns path"

# --- CONCERNS array values are joined by newlines ---
setup_case concerns-array
reset_stub
make_record stub-1 DONE_WITH_CONCERNS 0 2 3 0
jq --argjson concerns '["first concern", "second concern"]' '.result.concerns = $concerns' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$(bash "$TKT_STATE" "$S" get concerns.lane)" = "$CDIR/run/switchyard-502-concerns-lane.md" ] || fail "array CONCERNS stores its concerns path"
printf 'first concern\nsecond concern\n' | cmp - "$CDIR/run/switchyard-502-concerns-lane.md" || fail "array CONCERNS joins items with newlines"

# --- CONCERNS without concerns saves the report text ---
setup_case concerns-null
reset_stub
make_record stub-1 DONE_WITH_CONCERNS 0 2 3 0
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$(bash "$TKT_STATE" "$S" get concerns.lane)" = "$CDIR/run/switchyard-502-concerns-lane.md" ] || fail "null CONCERNS stores its report path"
jq -j -r '.result.text' "$T/records/stub-1.json" | cmp - "$CDIR/run/switchyard-502-concerns-lane.md" || fail "null CONCERNS saves report text"

# --- NEEDS_CONTEXT with --out-file writes the full report ---
setup_case ask
reset_stub
make_record stub-1 NEEDS_CONTEXT none 0 30 0
run_job --slot lane --template "$T/tmpl-basic.md" --out-file "$CDIR/report.md"
[ "$RC" -eq 1 ] || fail "ASK exits 1"
expect_verdict "TKT tkt-job ASK id=stub-1 report=result\\ line\\ 1 log=*" "ASK"
grep -q "result line 2" <<<"$OUT" || fail "ASK digest carries the question"
# A rerun re-watches the finished job; the digest says how to answer it.
run_job --slot lane --template "$T/tmpl-basic.md"
expect_verdict "TKT tkt-job ASK id=stub-1 reused=stub-1 stale-head=bbbb now=* log=*" "ASK rerun"
grep -q -- "--resume stub-1" <<<"$OUT" || fail "reused ASK digest names --resume"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 1 ] || fail "ASK rerun dispatches nothing new"
[ "$(find "$T/inbox" -type f -name 'stop-report-*-tkt-job-*.md' | wc -l | tr -d ' ')" -eq 1 ] || fail "ASK rerun does not send a second report"
cmp "$CDIR/report.md" <(jq -j -r '.result.text' "$T/tmp/delegate-jobs/stub-1.json") || fail "--out-file writes result.text in full"
stop_reports="$(find "$T/inbox" -type f -name 'stop-report-*-tkt-job-*.md' | wc -l | tr -d ' ')"
[ "$stop_reports" -eq 1 ] || fail "ASK sends exactly one stop report (count=$stop_reports)"
stop_report="$(find "$T/inbox" -type f -name 'stop-report-*-tkt-job-*.md' -print -quit)"
grep -Fq 'Ticket: #502' "$stop_report" || fail "ASK stop report names the ticket"
grep -Fq 'Job ID: stub-1' "$stop_report" || fail "ASK stop report names the job"
grep -Fq 'Status: ASK' "$stop_report" || fail "ASK stop report names the status"
grep -Fq 'result line 11' "$stop_report" || fail "ASK stop report keeps the last 20 report lines"
grep -Fq 'result line 30' "$stop_report" || fail "ASK stop report includes the final report line"
grep -Fq 'result line 10' "$stop_report" && fail "ASK stop report omits lines older than the last 20"
stop_report_lines="$(sed -n '/^Last report lines/,$p' "$stop_report" | tail -n +2 | wc -l | tr -d ' ')"
[ "$stop_report_lines" -le 20 ] || fail "ASK stop report has at most 20 report lines (got $stop_report_lines)"
# The filename carries the ticket so bin/pending.sh pairs the report with it (#1834).
case "$(basename "$stop_report")" in stop-report-502-tkt-job-*) ;; *) fail "ASK stop report name carries the ticket [$(basename "$stop_report")]" ;; esac
mkdir -p "$T/pending/inbox/read"
cp "$stop_report" "$T/pending/inbox/read/"
pending_out="$(FW_RUN="$T/pending" bash "$REAL_BIN/pending.sh" "$T/pending/inbox" 2>&1)" || fail "pending.sh runs on the stop report: $pending_out"
grep -Eq '^[ !]502 ' <<<"$pending_out" || fail "pending.sh pairs the stop report with ticket 502: $pending_out"
# box-inbox-pull.sh lands a box stop report on the Mac as box-<name> (#1853).
mkdir -p "$T/pending-box/inbox/read"
cp "$stop_report" "$T/pending-box/inbox/read/box-$(basename "$stop_report")"
pending_out="$(FW_RUN="$T/pending-box" bash "$REAL_BIN/pending.sh" "$T/pending-box/inbox" 2>&1)" || fail "pending.sh runs on the box stop report: $pending_out"
grep -Eq '^[ !]502 ' <<<"$pending_out" || fail "pending.sh pairs the box stop report with ticket 502: $pending_out"
# tkt-build journals the same job's stop words after tkt-job; that sends no second report.
(tkt_state="$TKT_STATE" script_dir="$REAL_BIN"; . "$REAL_BIN/lib/stop-report.sh"; stop_report_notify "$S" 502 tkt-build stub-1 ASK <<<"tkt-build ASK id=stub-1")
stop_reports="$(find "$T/inbox" -type f -name 'stop-report-*.md' | wc -l | tr -d ' ')"
[ "$stop_reports" -eq 1 ] || fail "tkt-build relaying tkt-job's ASK sends no second report (count=$stop_reports)"

# --- a non-stop job status sends no report ---
setup_case report-nonstop
reset_stub
make_record stub-1 DONE none 0 2 0
run_job --slot preflight --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 0 ] || fail "non-stop DONE exits 0 (rc=$RC)"
[ "$(find "$T/inbox" -type f | wc -l | tr -d ' ')" -eq 0 ] || fail "non-stop DONE sends no report"
! grep -q 'stop-report' "${S%.state}.journal" || fail "non-stop DONE journals no stop-report line"

# --- an explicitly unset stop inbox warns without changing the stop ---
setup_case report-unset-inbox
reset_stub
make_record stub-1 BLOCKED none 0 2 0
TKT_STOP_INBOX=
run_job --slot preflight --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 1 ] || fail "unset inbox keeps BLOCKED exit 1 (rc=$RC)"
expect_verdict "TKT tkt-job BLOCKED id=stub-1 log=*" "unset inbox"
[ "$(find "$T/inbox" -type f | wc -l | tr -d ' ')" -eq 0 ] || fail "unset inbox sends no report"
grep -q 'tkt-job BLOCKED id=stub-1' "${S%.state}.journal" || fail "unset inbox keeps the original journal stop"
grep -q 'stop-report WARN inbox unset' "${S%.state}.journal" || fail "unset inbox journals a warning"
TKT_STOP_INBOX="$T/inbox"

# --- an inbox-send failure preserves the verdict and exit code ---
setup_case report-send-fails
reset_stub
make_record stub-1 BLOCKED none 0 2 0
: >"$T/not-a-dir"
TKT_STOP_INBOX="$T/not-a-dir/inbox" run_job --slot preflight --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 1 ] || fail "failed inbox-send keeps BLOCKED exit 1 (rc=$RC)"
expect_verdict "TKT tkt-job BLOCKED id=stub-1 log=*" "failed inbox-send"
grep -q ' tkt-job BLOCKED id=stub-1$' "${S%.state}.journal" || fail "failed inbox-send keeps the original journal line"
grep -Eq 'stop-report WARN inbox-send exit [1-9][0-9]* key=' "${S%.state}.journal" || fail "failed inbox-send journals its exit code"
grep -q 'stop-report sent' "${S%.state}.journal" && fail "failed inbox-send journals no sent line"
# A later write of the same stop retries the failed send, once.
(tkt_state="$TKT_STATE" script_dir="$REAL_BIN"; . "$REAL_BIN/lib/stop-report.sh"; stop_report_notify "$S" 502 tkt-build stub-1 BLOCKED <<<"retry"; stop_report_notify "$S" 502 tkt-build stub-1 BLOCKED <<<"retry")
[ "$(find "$T/inbox" -type f -name 'stop-report-*.md' | wc -l | tr -d ' ')" -eq 1 ] || fail "a failed send is retried by the next write, exactly once"

# --- with no TKT_STOP_INBOX, the report goes to the inbox beside the state ---
setup_case report-default-inbox
reset_stub
make_record stub-1 BLOCKED none 0 2 0
(unset TKT_STOP_INBOX; run_job --slot preflight --template "$T/tmpl-basic.md" --model test-model; exit "$RC")
[ "$?" -eq 1 ] || fail "default inbox keeps BLOCKED exit 1"
[ "$(find "$(dirname "$S")/inbox" -type f -name 'stop-report-*-tkt-job-*.md' 2>/dev/null | wc -l | tr -d ' ')" -eq 1 ] || fail "default inbox is the state dir's inbox"

# --- BLOCKED ---
setup_case blocked
reset_stub
make_record stub-1 BLOCKED none 0 2 0
printf 'Base: %s\n\n## Files\n\n- src/existing.c\n' "$H" >"$CDIR/plan.md"
bash "$TKT_STATE" "$S" set plan "$CDIR/plan.md" || fail "BLOCKED sets known Base"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "BLOCKED exits 1"
expect_verdict "TKT tkt-job BLOCKED id=stub-1 log=*" "BLOCKED"
jq --arg h "$H" '.result.changeSet.headAfter = $h' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
run_job --slot lane
[ "$RC" -eq 1 ] || fail "same-head BLOCKED exits 1"
expect_verdict "TKT tkt-job BLOCKED id=stub-1 reused=stub-1 log=*" "same-head BLOCKED"
# #2155: tkt-job dispatched and collected this job, so the rerun clears the slot itself.
grep -Fq 'job.lane was cleared' <<<"$OUT" || fail "same-head BLOCKED clears the collected slot"
[ -z "$(bash "$TKT_STATE" "$S" get job.lane)" ] || fail "same-head BLOCKED leaves job.lane empty"

# An absent branch name stays explicit in the generated push hint.
hint_without_branch="$(bash -c '. "$1"; plan_push_only_hint ""' _ "$REAL_BIN/lib/plan-tokens.sh")"
[ "$hint_without_branch" = 'the prompt asks for one push-only action: push <branch> to origin and open the PR' ] || fail "push-only hint names an empty branch"

# With commits beyond a known plan Base, the reused-job hint resumes only push.
setup_case same-head-NO-COMMITS-push-only
reset_stub
make_record stub-1 DONE 0 0 2 0
jq --arg h "$H" '.result.changeSet.headAfter = $h' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
printf 'Base: %s\n\n## Files\n\n- src/existing.c\n' "$H" >"$CDIR/plan.md"
bash "$TKT_STATE" "$S" set plan "$CDIR/plan.md" || fail "push-only hint sets plan"
fixture_set "$S" job.lane stub-1 || fail "push-only hint sets job"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m committed-work
run_job --slot lane --expect-commits
[ "$RC" -eq 1 ] || fail "push-only reused NO-COMMITS exits 1"
grep -Fq "tkt-job $S --slot lane --resume stub-1 --prompt <file> --gate-from-plan" <<<"$OUT" || fail "push-only reused hint names resume"
grep -Fq 'prompt asks for one push-only action: push tkt-job to origin and open the PR' <<<"$OUT" || fail "push-only reused hint explains prompt"
! grep -Fq "tkt-state --repair <ruling URL> $S set job.lane ''" <<<"$OUT" || fail "push-only reused hint avoids state edit"

for kind in GATE-FAIL-with-commits BLOCKED-with-commits; do
  setup_case "$kind"
  reset_stub
  if [ "$kind" = GATE-FAIL-with-commits ]; then
    make_record stub-1 DONE 1 1 2 0
  else
    make_record stub-1 BLOCKED none 0 2 0
  fi
  jq --arg h "$H" '.result.changeSet.headAfter = $h' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
  mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
  printf 'Base: %s\n\n## Files\n\n- src/existing.c\n' "$H" >"$CDIR/plan.md"
  bash "$TKT_STATE" "$S" set plan "$CDIR/plan.md" || fail "$kind sets plan"
  fixture_set "$S" job.lane stub-1 || fail "$kind sets job"
  git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m committed-work
  run_job --slot lane --expect-commits
  [ "$RC" -eq 1 ] || fail "$kind exits 1"
  grep -Fq "tkt-state --repair <ruling URL> $S set job.lane ''" <<<"$OUT" || fail "$kind keeps repaired slot-reset hint"
  ! grep -Fq 'prompt asks only for the push step' <<<"$OUT" || fail "$kind does not give push-only hint"
done

# A failed fix with commits ahead of the PR head must keep tkt-fix's chain_owned route.
setup_case fix-unpushed-hint
reset_stub
make_record stub-1 DONE 1 1 2 0
fixture_set "$S" job.fix1 stub-1 || fail "fix-unpushed sets slot"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m unpushed-fix
UNPUSHED_HEAD="$(git -C "$WT" rev-parse HEAD)"
jq --arg h "$UNPUSHED_HEAD" '.result.changeSet.headAfter = $h' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
TKT_FIX_DISPATCH=1 run_job --slot fix1 --expect-commits
[ "$RC" -eq 1 ] || fail "fix-unpushed exits with its failed gate (rc=$RC)"
expect_verdict "TKT tkt-job GATE-FAIL rc=1 gatelog=* reused=stub-1* log=*" "fix-unpushed"
grep -Fq "tkt-fix $S --verify" <<<"$OUT" || fail "fix-unpushed points at tkt-fix recovery"
! grep -Fq "tkt-state --repair <ruling URL> $S set job.fix1 ''" <<<"$OUT" || fail "fix-unpushed does not suggest clearing its slot"

# --- reused non-zero verdicts name stale heads and explain the next step ---
for kind in ASK BLOCKED WALL-CAP JOB-ERROR GATE-FAIL CONCERNS NO-COMMITS; do
  setup_case "reused-$kind"
  reset_stub
  case "$kind" in
    ASK) make_record stub-1 NEEDS_CONTEXT none 0 2 0 ;;
    BLOCKED) make_record stub-1 BLOCKED none 0 2 0 ;;
    WALL-CAP)
      make_record stub-1 CANCELLED none 0 2 0
      set_text stub-1 'Cancelled: wall budget of 10800000 ms exceeded' ;;
    JOB-ERROR) make_record stub-1 ERROR none 0 2 0 ;;
    GATE-FAIL) make_record stub-1 DONE 1 1 2 0 ;;
    CONCERNS) make_record stub-1 DONE_WITH_CONCERNS 0 1 2 0 ;;
    NO-COMMITS) make_record stub-1 DONE 0 0 2 0 ;;
  esac
  jq --arg h "$H" '.result.changeSet.headAfter = $h' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
  mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
  fixture_set "$S" job.lane stub-1 || fail "seed $kind slot"
  git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m advance
  now="$(git -C "$WT" rev-parse --short=12 HEAD)"
  run_job --slot lane --expect-commits
  [ "$RC" -eq 1 ] || fail "reused $kind exits 1"
  expect_verdict "TKT tkt-job $kind* reused=stub-1 stale-head=$H now=$now log=*" "stale $kind"
  if [ "$kind" = ASK ]; then
    grep -q -- '--resume stub-1' <<<"$OUT" || fail "stale ASK keeps resume hint"
    grep -q 'clear the slot' <<<"$OUT" && fail "ASK does not suggest clearing the slot"
  else
    grep -Fq "This verdict is about $H, you are on $now" <<<"$OUT" || fail "$kind hint names both heads"
    grep -Fq "tkt-state --repair <ruling URL> $S set job.lane ''" <<<"$OUT" || fail "$kind hint names repaired slot reset"
    grep -q 'journal the reason.*re-dispatch' <<<"$OUT" || fail "$kind hint explains redispatch"
  fi
  [ "$(bash "$TKT_STATE" "$S" get job.lane)" = stub-1 ] || fail "$kind keeps stored slot"
  grep -q '^run|' "$T/stub.log" && fail "$kind rerun dispatches nothing new"
done
# A reused BLOCKED job with a session names its resume and keeps its slot,
# whether the slot was hand-set or tkt-job dispatched and collected the job.
for kind in hand-set collected; do
  setup_case "reused-BLOCKED-session-$kind"
  reset_stub
  make_record stub-1 BLOCKED none 0 2 0
  jq --arg h "$H" '.result.changeSet.headAfter = $h | .resume.sessionId = "sess-1"' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
  mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
  fixture_set "$S" job.lane stub-1 || fail "seed BLOCKED-session $kind slot"
  if [ "$kind" = collected ]; then
    bash "$TKT_STATE" "$S" journal 'tkt-job dispatch slot=lane id=stub-1' >/dev/null
    bash "$TKT_STATE" "$S" journal 'tkt-job BLOCKED id=stub-1' >/dev/null
  fi
  run_job --slot lane --expect-commits
  [ "$RC" -eq 1 ] || fail "reused BLOCKED with a session ($kind) exits 1"
  grep -Fq "Continue it with: tkt-job $S --slot lane --resume stub-1 --prompt <file>" <<<"$OUT" || fail "BLOCKED with a session ($kind) names its resume"
  grep -q 'clear the slot\|was cleared' <<<"$OUT" && fail "BLOCKED with a session ($kind) keeps the slot in its hint"
  [ "$(bash "$TKT_STATE" "$S" get job.lane)" = stub-1 ] || fail "BLOCKED with a session ($kind) keeps stored slot"
done

# #2155: a reused finished job that tkt-job dispatched and collected is cleared; a hand-set slot is not.
for kind in collected hand-set; do
  setup_case "reused-$kind"
  reset_stub
  make_record stub-1 DONE 1 1 2 0
  jq --arg h "$H" '.result.changeSet.headAfter = $h' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
  mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
  fixture_set "$S" job.lane stub-1 || fail "seed $kind slot"
  [ "$kind" = hand-set ] || bash "$TKT_STATE" "$S" journal 'tkt-job dispatch slot=lane id=stub-1' >/dev/null
  bash "$TKT_STATE" "$S" journal 'tkt-job GATE-FAIL rc=1 id=stub-1' >/dev/null
  run_job --slot lane --expect-commits
  [ "$RC" -eq 1 ] || fail "reused $kind exits 1"
  if [ "$kind" = collected ]; then
    grep -Fq 'job.lane was cleared' <<<"$OUT" || fail "collected hint says the slot was cleared"
    grep -q 'tkt-job slot lane cleared job=stub-1' "$CDIR/tkt.journal" || fail "collected clear is journaled"
    [ -z "$(bash "$TKT_STATE" "$S" get job.lane)" ] || fail "collected slot is empty"
  else
    grep -Fq "tkt-state --repair <ruling URL> $S set job.lane ''" <<<"$OUT" || fail "hand-set keeps the repaired manual hint"
    [ "$(bash "$TKT_STATE" "$S" get job.lane)" = stub-1 ] || fail "hand-set keeps its slot"
  fi
done

# --- DONE with no commits under --expect-commits ---
setup_case no-commits
reset_stub
make_record stub-1 DONE 0 0 2 0
bash "$TKT_STATE" "$S" set concerns.lane old-concerns.md || fail "seed stale concerns for DONE without commits"
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$RC" -eq 1 ] || fail "NO-COMMITS exits 1"
expect_verdict "TKT tkt-job NO-COMMITS id=stub-1 gate=PASS log=*" "NO-COMMITS"
if ! bash "$TKT_STATE" "$S" get concerns.lane >/dev/null 2>&1; then fail "NO-COMMITS keeps concerns.lane as an empty key"; fi
[ -z "$(bash "$TKT_STATE" "$S" get concerns.lane)" ] || fail "NO-COMMITS clears stale concerns before routing"

# --- ERROR and STALLED ---
setup_case job-error
reset_stub
make_record stub-1 ERROR none 0 2 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "JOB-ERROR exits 1"
expect_verdict "TKT tkt-job JOB-ERROR status=ERROR id=stub-1 log=*" "JOB-ERROR"
grep -qx "id=stub-1 record=$T/tmp/delegate-jobs/stub-1.json" <<<"$OUT" || fail "ERROR digest names the record path"
setup_case job-stalled
reset_stub
make_record stub-1 STALLED none 0 2 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "STALLED exits 1"
expect_verdict "TKT tkt-job JOB-ERROR status=STALLED id=stub-1 log=*" "STALLED"
grep -qx "id=stub-1 record=$T/tmp/delegate-jobs/stub-1.json" <<<"$OUT" || fail "STALLED digest names the record path"

# --- ERROR and STALLED with a resumable session name it and hint at --resume ---
for st in ERROR STALLED; do
  setup_case job-$st-resume
  reset_stub
  make_record stub-1 $st none 0 2 0
  add_resume stub-1 sess-$st
  run_job --slot lane --template "$T/tmpl-basic.md"
  [ "$RC" -eq 1 ] || fail "$st with a session exits 1 (rc=$RC)"
  expect_verdict "TKT tkt-job JOB-ERROR status=$st id=stub-1 log=*" "$st with a session"
  grep -qx "id=stub-1 record=$T/tmp/delegate-jobs/stub-1.json" <<<"$OUT" || fail "$st digest names the record path"
  grep -qx "session=sess-$st" <<<"$OUT" || fail "$st digest names the session"
  grep -q "^hint: this job ended $st with a resumable session; its text is below. Continue it with: tkt-job " <<<"$OUT" || fail "$st digest hints at the resume"
  grep -qF -- "--resume stub-1 --prompt <file>" <<<"$OUT" || fail "$st hint names --resume"
  grep -qx "result line 2" <<<"$OUT" || fail "$st digest keeps the text tail"
done

# --- fix-slot ERROR resumes route through tkt-fix, not tkt-job ----------------
setup_case fix-error-resume-hint
reset_stub
make_record stub-1 ERROR none 0 2 0
add_resume stub-1 sess-fix
export TKT_FIX_DISPATCH=1
run_job --slot fix1 --template "$T/tmpl-basic.md" --model test-model
unset TKT_FIX_DISPATCH
[ "$RC" -eq 1 ] || fail "fix-slot ERROR exits 1 (rc=$RC)"
grep -Fq "Continue it with: tkt-fix $S --verify --resume stub-1 --prompt <file>" <<<"$OUT" || fail "fix-slot ERROR hint routes through tkt-fix --verify"
! grep -Fq "Continue it with: tkt-job $S --slot fix1" <<<"$OUT" || fail "fix-slot ERROR hint does not suggest direct tkt-job resume"

# --- fix-slot ASK resumes route through tkt-fix, while clear hint stays valid --
setup_case fix-reused-ask-hint
reset_stub
make_record stub-1 NEEDS_CONTEXT none 0 2 0
jq --arg h "$H" '.result.changeSet.headAfter = $h' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
fixture_set "$S" job.fix1 stub-1 || fail "seed fix-slot ASK"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m advance
now="$(git -C "$WT" rev-parse --short=12 HEAD)"
export TKT_FIX_DISPATCH=1
run_job --slot fix1 --expect-commits
unset TKT_FIX_DISPATCH
[ "$RC" -eq 1 ] || fail "fix-slot ASK exits 1 (rc=$RC)"
expect_verdict "TKT tkt-job ASK id=stub-1 reused=stub-1 stale-head=$H now=$now log=*" "fix-slot ASK"
grep -Fq "Answer with: tkt-fix $S --verify --resume stub-1 --prompt <file>" <<<"$OUT" || fail "fix-slot ASK hint routes through tkt-fix --verify"
! grep -Fq "Answer with: tkt-job $S --slot fix1" <<<"$OUT" || fail "fix-slot ASK hint does not suggest direct tkt-job resume"

setup_case fix-reused-clear-hint
reset_stub
make_record stub-1 BLOCKED none 0 2 0
jq --arg h "$H" '.result.changeSet.headAfter = $h' "$T/records/stub-1.json" >"$T/records/stub-1.json.tmp"
mv "$T/records/stub-1.json.tmp" "$T/records/stub-1.json"
fixture_set "$S" job.fix1 stub-1 || fail "seed fix-slot clear hint"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m advance
export TKT_FIX_DISPATCH=1
run_job --slot fix1 --expect-commits
unset TKT_FIX_DISPATCH
[ "$RC" -eq 1 ] || fail "fix-slot BLOCKED exits 1 (rc=$RC)"
grep -Fq "tkt-state --repair <ruling URL> $S set job.fix1 '';" <<<"$OUT" || fail "fix-slot clear hint still names the repaired slot reset"

# --- ERROR with no resume session prints neither a session nor a hint --------
setup_case job-error-noresume
reset_stub
make_record stub-1 ERROR none 0 2 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "ERROR without a session exits 1 (rc=$RC)"
expect_verdict "TKT tkt-job JOB-ERROR status=ERROR id=stub-1 log=*" "ERROR without a session"
grep -qx "id=stub-1 record=$T/tmp/delegate-jobs/stub-1.json" <<<"$OUT" || fail "ERROR digest names the record path"
grep -q "^session=" <<<"$OUT" && fail "ERROR without a session prints no session line"
grep -q "^hint: " <<<"$OUT" && fail "ERROR without a session prints no hint"

# --- CANCELLED with a resume session gets neither a session nor a hint ---
setup_case job-cancel-resume
reset_stub
make_record stub-1 CANCELLED none 0 2 0
add_resume stub-1 sess-cancel
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "CANCELLED exits 1 (rc=$RC)"
expect_verdict "TKT tkt-job JOB-ERROR status=CANCELLED id=stub-1 log=*" "CANCELLED"
grep -qx "id=stub-1" <<<"$OUT" || fail "CANCELLED digest keeps a bare id line"
grep -q "record=" <<<"$OUT" && fail "CANCELLED prints no record path"
grep -q "^session=" <<<"$OUT" && fail "CANCELLED prints no session line"
grep -q "^hint: " <<<"$OUT" && fail "CANCELLED prints no hint"

# --- DONE with a resume session prints neither a session nor a hint ---
setup_case done-resume
reset_stub
make_record stub-1 DONE 0 2 3 0
add_resume stub-1 sess-done
run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$RC" -eq 0 ] || fail "DONE with a session exits 0 (rc=$RC)"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=2 gate=PASS log=*" "DONE with a session"
grep -qx "id=stub-1" <<<"$OUT" || fail "DONE digest keeps a bare id line"
grep -q "record=" <<<"$OUT" && fail "DONE prints no record path"
grep -q "^session=" <<<"$OUT" && fail "DONE prints no session line"
grep -q "^hint: " <<<"$OUT" && fail "DONE prints no hint"

# --- a record in DELEGATE_JOBS_DIR only reads like a tmp-dir record ---
setup_case override-only
reset_stub
make_record stub-1 DONE 0 2 2 0
DELEGATE_JOBS_DIR="$T/override" run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$RC" -eq 0 ] || fail "override-only exits 0 (rc=$RC)"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=* gate=PASS log=*" "override-only DONE"
[ -f "$T/override/stub-1.json" ] || fail "override-only record lands in the override"
[ -e "$T/tmp/delegate-jobs/stub-1.json" ] && fail "override-only record stays out of the tmp dir"

# --- precedence: a stale tmp-dir copy loses to the override ---
# (lookup order: docs/delegate-jobs.md:7-13; override first, then tmp).
setup_case override-precedence
reset_stub
make_record stub-1 ERROR none 0 2 0
mkdir -p "$T/tmp/delegate-jobs"
cp "$T/records/stub-1.json" "$T/tmp/delegate-jobs/stub-1.json"
make_record stub-1 DONE 0 2 2 0
DELEGATE_JOBS_DIR="$T/override" run_job --slot lane --template "$T/tmpl-basic.md" --expect-commits
[ "$RC" -eq 0 ] || fail "override precedence exits 0 (rc=$RC)"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=* gate=PASS log=*" "override precedence"

# --- chains resolve each link through the lookup, both directions ---
setup_case chain-override
reset_stub
make_record stub-1 DONE 0 1 2 0 none stub-2
make_record stub-2 DONE 0 1 2 0
mkdir -p "$T/tmp/delegate-jobs" "$T/override"
cp "$T/records/stub-1.json" "$T/tmp/delegate-jobs/stub-1.json"
cp "$T/records/stub-2.json" "$T/override/stub-2.json"
rm "$T/records/stub-1.json" "$T/records/stub-2.json"
DELEGATE_JOBS_DIR="$T/override" run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "cross-directory chain exits 0 (rc=$RC)"
expect_verdict "TKT tkt-job DONE id=stub-2 head=bbbb commits=* gate=PASS log=*" "cross-directory chain"

setup_case chain-tmp
reset_stub
make_record stub-1 DONE 0 1 2 0 none stub-2
make_record stub-2 DONE 0 1 2 0
mkdir -p "$T/tmp/delegate-jobs" "$T/override"
cp "$T/records/stub-1.json" "$T/override/stub-1.json"
cp "$T/records/stub-2.json" "$T/tmp/delegate-jobs/stub-2.json"
rm "$T/records/stub-1.json" "$T/records/stub-2.json"
DELEGATE_JOBS_DIR="$T/override" run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "reverse cross-directory chain exits 0 (rc=$RC)"
expect_verdict "TKT tkt-job DONE id=stub-2 head=bbbb commits=* gate=PASS log=*" "reverse cross-directory chain"

# --- an ERROR only in the override names the override path ---
setup_case error-override
reset_stub
make_record stub-1 ERROR none 0 2 0
DELEGATE_JOBS_DIR="$T/override" run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "override ERROR exits 1 (rc=$RC)"
expect_verdict "TKT tkt-job JOB-ERROR status=ERROR id=stub-1 log=*" "override ERROR"
grep -qx "id=stub-1 record=$T/override/stub-1.json" <<<"$OUT" || fail "override ERROR names the override path"

# --- an ERROR at the end of a chain names the newest record's path ---
setup_case error-chain-newest
reset_stub
make_record stub-1 ERROR none 0 2 0 none stub-2
make_record stub-2 ERROR none 0 2 0
mkdir -p "$T/tmp/delegate-jobs"
cp "$T/records/stub-2.json" "$T/tmp/delegate-jobs/stub-2.json"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "chained ERROR exits 1 (rc=$RC)"
expect_verdict "TKT tkt-job JOB-ERROR status=ERROR id=stub-2 log=*" "chained ERROR"
grep -qx "id=stub-2 record=$T/tmp/delegate-jobs/stub-2.json" <<<"$OUT" || fail "chained ERROR names the newest path"

# --- an unknown status, and no record at all ---
setup_case unknown-status
reset_stub
make_record stub-1 WEIRD none 0 2 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 3 ] || fail "unknown status exits 3"
expect_verdict "TKT tkt-job UNKNOWN * log=*" "UNKNOWN status"
setup_case no-record
reset_stub
printf 'job.lane=%s\n' ghost-1 >>"$S"
run_job --slot lane
[ "$RC" -eq 3 ] || fail "no record exits 3"
expect_verdict "TKT tkt-job UNKNOWN id=ghost-1 reused=ghost-1 log=*" "no record"
grep -q "^watch|ghost-1$" "$T/stub.log" || fail "no record still watches"
grep -q "^run|" "$T/stub.log" && fail "no record dispatches nothing"

# --- the resume chain: stub-1 is superseded by stub-2 ---
setup_case chain
reset_stub
make_record stub-1 DONE 0 1 2 0 none stub-2
make_record stub-2 DONE 0 1 2 0
mkdir -p "$T/tmp/delegate-jobs"
cp "$T/records/stub-2.json" "$T/tmp/delegate-jobs/stub-2.json"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "chain exits 0"
expect_verdict "TKT tkt-job DONE id=stub-2 head=bbbb commits=1 gate=PASS log=*" "chain"

# --- a stored id that is this job is refused before prompt checks or watch --
setup_case self-watch-id
reset_stub
fixture_set "$S" job.lane stub-1 || fail "set self-watched job"
fixture_set "$S" job.lane.prompt wrong-hash || fail "set mismatched prompt hash"
DELEGATE_JOB_CHAIN="stub-1 parent"
export DELEGATE_JOB_CHAIN
run_job --slot lane --brief "$T/missing-brief.md"
[ "$RC" -eq 2 ] || fail "self-watch id exits 2 (rc=$RC)"
grep -Fq 'tkt-job: refusing to watch stub-1: it is the job this process runs inside (DELEGATE_JOB_ID/DELEGATE_JOB_CHAIN); report to your orchestrator instead' "$CDIR/stderr.txt" || fail "self-watch id names the orchestrator: $(cat "$CDIR/stderr.txt")"
! grep -q '^watch|' "$T/stub.log" || fail "self-watch id calls no delegate watch"
[ ! -s "$T/stub.log" ] || fail "self-watch id stops before calling delegate"

# --- the chain uses exact whitespace-separated membership --------------------
setup_case self-watch-chain
reset_stub
fixture_set "$S" job.lane A || fail "set chain job"
DELEGATE_JOB_CHAIN="A B"
export DELEGATE_JOB_CHAIN
run_job --slot lane
[ "$RC" -eq 2 ] || fail "self-watch chain exits 2 (rc=$RC)"
grep -Fq 'tkt-job: refusing to watch A:' "$CDIR/stderr.txt" || fail "self-watch chain refuses exact member A"
! grep -q '^watch|' "$T/stub.log" || fail "self-watch chain calls no delegate watch"

# --- a different current job still dispatches and watches normally ------------
setup_case other-job
reset_stub
make_record stub-1 DONE 0 1 2 0
DELEGATE_JOB_CHAIN="root some-parent"
export DELEGATE_JOB_CHAIN
run_job --slot lane --brief "$T/brief.md"
[ "$RC" -eq 0 ] || fail "a different job id dispatches and watches (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q '^run|' "$T/stub.log" || fail "a different job id dispatches"
grep -q '^watch|stub-1$' "$T/stub.log" || fail "a different job id watches the dispatched job"

# --- --resume refuses to resume a job in its own process chain ----------------
setup_case self-resume
reset_stub
DELEGATE_JOB_CHAIN="parent self-resume"
export DELEGATE_JOB_CHAIN
run_job --slot lane --resume self-resume --prompt "$T/resume-prompt.md"
[ "$RC" -eq 2 ] || fail "self-resume exits 2 (rc=$RC)"
grep -Fq 'tkt-job: refusing to resume self-resume: it is the job this process runs inside (DELEGATE_JOB_ID/DELEGATE_JOB_CHAIN); report to your orchestrator instead' "$CDIR/stderr.txt" || fail "self-resume names the orchestrator: $(cat "$CDIR/stderr.txt")"
! grep -Eq '^(resume|watch)\|' "$T/stub.log" || fail "self-resume calls no delegate resume or watch"

# --- --resume dispatches a resume and stores the new id ---
setup_case resume
reset_stub
make_record old-9 BLOCKED none 0 2 0 none stub-1
make_record stub-1 DONE 0 1 2 0
printf 'job.lane=%s\njob.lane.prompt=old-prompt-hash\n' old-8 >>"$S"
bash "$TKT_STATE" "$S" set env 'FOO=dispatch' || fail "set dispatch env"
original_env64="$(printf 'FOO=dispatch' | jq -Rrs '@base64')"
original_cmd64="$(printf 'echo inherited' | jq -Rrs '@base64')"
bash "$TKT_STATE" "$S" journal "tkt-job gate slot=lane job=old-9 cmd64=$original_cmd64 env64=$original_env64" || fail "journal inherited gate"
bash "$TKT_STATE" "$S" set env 'FOO=changed' || fail "change env before resume"
DELEGATE_JOB_CHAIN="root some-parent"
export DELEGATE_JOB_CHAIN
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 0 ] || fail "resume exits 0"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=1 gate=PASS log=*" "resume"
grep -q "^resume|id=old-9|prompt=$T/resume-prompt.md|new=stub-1$" "$T/stub.log" || fail "resume calls delegate resume"
[ "$(bash "$TKT_STATE" "$S" get job.lane)" = "stub-1" ] || fail "resume stores the new id"
[ "$(bash "$TKT_STATE" "$S" get job.lane.prompt)" = "old-prompt-hash" ] || fail "resume keeps the slot prompt hash"
! grep -q '^resumemodel=' "$T/stub.log" || fail "resume without --model passes no --model"
grep -q " tkt-job gate slot=lane job=stub-1 cmd64=$original_cmd64 env64=$original_env64" "$CDIR/tkt.journal" || fail "resume journals original gate command and env for new id"

# --- --resume with --model passes the model to delegate resume ---------------
setup_case resume-model
reset_stub
make_record old-9 BLOCKED none 0 2 0 none stub-1
make_record stub-1 DONE 0 1 2 0
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md" --model fiber/codex/gpt-6-luna:xhigh
[ "$RC" -eq 0 ] || fail "resume with --model exits 0"
grep -q "^resume|id=old-9|prompt=$T/resume-prompt.md|new=stub-1$" "$T/stub.log" || fail "resume with --model calls delegate resume"
grep -qx 'resumemodel=fiber/codex/gpt-6-luna:xhigh' "$T/stub.log" || fail "resume passes --model to delegate resume"
! grep -q ' tkt-job gate slot=lane job=stub-1 ' "$CDIR/tkt.journal" || fail "resume without an original gate line journals no inherited gate"
expected_resume_hash="$(shasum -a 256 <"$T/resume-prompt.md" | awk '{print $1}')"
[ "$(bash "$TKT_STATE" "$S" get job.lane.prompt)" = "$expected_resume_hash" ] || fail "resume of a legacy slot stores the resume prompt hash"

# --- a resumed slot still matches the brief it was first dispatched from ------
setup_case resume-then-brief
reset_stub
make_record stub-1 BLOCKED none 0 1 0 none stub-2
make_record stub-2 DONE 0 1 2 0
run_job --slot lane --brief "$T/brief.md"
grep -q "^run|.*|prompt=$T/brief.md$" "$T/stub.log" || fail "resume-then-brief dispatches from the brief: $(cat "$CDIR/stderr.txt")"
run_job --slot lane --resume stub-1 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 0 ] || fail "resume-then-brief resume exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
run_job --slot lane --brief "$T/brief.md"
[ "$RC" -eq 0 ] || fail "original brief after a resume exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
! grep -q 'different prompt' "$CDIR/stderr.txt" || fail "original brief after a resume reports no different prompt"
expect_verdict "TKT tkt-job DONE id=stub-2 head=bbbb commits=1 gate=PASS reused=stub-2 *" "original brief after a resume"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 1 ] || fail "original brief after a resume dispatches no new job"
[ "$(grep -c '^resume|' "$T/stub.log")" -eq 1 ] || fail "original brief after a resume resumes nothing"
[ "$(grep -c '^watch|stub-2' "$T/stub.log")" -eq 2 ] || fail "original brief after a resume watches the stored job"

# --- a finished stored job is replaced when its prompt changes ----------------
setup_case prompt-changed-finished
reset_stub
make_record stub-1 DONE 0 0 1 0
make_record stub-2 DONE 0 1 2 0
run_job --slot lane --brief "$T/brief.md"
[ "$RC" -eq 0 ] || fail "initial prompt dispatch exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
old_prompt_hash="$(shasum -a 256 <"$T/brief.md" | awk '{print $1}')"
printf 'a different prompt\n' >"$T/brief-changed.md"
run_job --slot lane --brief "$T/brief-changed.md"
[ "$RC" -eq 0 ] || fail "finished job with different prompt exits per new job verdict (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job DONE id=stub-2 head=bbbb commits=1 gate=PASS log=*" "changed prompt dispatches a fresh job"
expected_replacement="tkt-job slot lane replaced job=stub-1 prompt=$old_prompt_hash: finished job, prompt changed"
awk -v expected="$expected_replacement" 'substr($0, 22) == expected { found++ } END { exit found != 1 }' "$CDIR/tkt.journal" || fail "finished prompt replacement journals the exact line"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 2 ] || fail "finished prompt replacement dispatches exactly one new job"
[ "$(grep -c '^watch|stub-1$' "$T/stub.log")" -eq 1 ] || fail "finished prompt replacement does not watch the old job again"
[ "$(grep -c '^watch|stub-2$' "$T/stub.log")" -eq 1 ] || fail "finished prompt replacement watches the new job"
[ "$(bash "$TKT_STATE" "$S" get job.lane)" = stub-2 ] || fail "finished prompt replacement stores the new id"
new_prompt_hash="$(shasum -a 256 <"$T/brief-changed.md" | awk '{print $1}')"
[ "$(bash "$TKT_STATE" "$S" get job.lane.prompt)" = "$new_prompt_hash" ] || fail "finished prompt replacement stores the new prompt hash"

# --- a running stored job with a different prompt is adopted and watched ----
# A killed tkt-drive's rerun finds its own lane still running while the brief
# moved (a re-set plan Base, a re-pushed extra file): it watches that job to its
# end instead of refusing (#2580), and the slot keeps the dispatched prompt.
setup_case prompt-changed-running
reset_stub
make_record stub-1 DONE 0 1 2 0
run_job --slot lane --brief "$T/brief.md"
[ "$RC" -eq 0 ] || fail "initial prompt dispatch exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
old_prompt_hash="$(shasum -a 256 <"$T/brief.md" | awk '{print $1}')"
jq '.status = "RUNNING"' "$T/tmp/delegate-jobs/stub-1.json" >"$T/tmp/delegate-jobs/stub-1.json.tmp" \
  && mv "$T/tmp/delegate-jobs/stub-1.json.tmp" "$T/tmp/delegate-jobs/stub-1.json" \
  || fail "mark stored job running"
printf 'a different prompt\n' >"$T/brief-changed.md"
new_prompt_hash="$(shasum -a 256 <"$T/brief-changed.md" | awk '{print $1}')"
run_job --slot lane --brief "$T/brief-changed.md"
[ "$RC" -eq 0 ] || fail "running job with different prompt is adopted and exits per its verdict (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=1 gate=PASS reused=stub-1 *" "adopted running job"
! grep -q '^ERROR slot lane holds running job' "$CDIR/stderr.txt" || fail "adopted running job reports no refusal"
grep -Fq "tkt-job: slot lane job stub-1 is still running from an earlier prompt; watching it to its end" "$CDIR/stderr.txt" || fail "adopted running job says it watches: $(cat "$CDIR/stderr.txt")"
expected_adopt="tkt-job slot lane adopted running job=stub-1 prompt=$old_prompt_hash: rerun prompt=$new_prompt_hash differs, watching it"
awk -v expected="$expected_adopt" 'substr($0, 22) == expected { found++ } END { exit found != 1 }' "$CDIR/tkt.journal" || fail "adopted running job journals the exact line: $(cat "$CDIR/tkt.journal")"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 1 ] || fail "adopted running job dispatches no new job"
[ "$(grep -c '^watch|stub-1$' "$T/stub.log")" -eq 2 ] || fail "adopted running job is watched again"
[ "$(bash "$TKT_STATE" "$S" get job.lane)" = stub-1 ] || fail "adopted running job keeps the slot id"
[ "$(bash "$TKT_STATE" "$S" get job.lane.prompt)" = "$old_prompt_hash" ] || fail "adopted running job keeps the dispatched prompt hash"

# --- a stopped stored job (BLOCKED, NEEDS_CONTEXT, STALLED) is replaced too ---
# Answering such a job goes through --resume, which skips the prompt check.
for stopped in BLOCKED NEEDS_CONTEXT STALLED; do
  setup_case "prompt-changed-$stopped"
  reset_stub
  make_record stub-1 DONE 0 0 1 0
  make_record stub-2 DONE 0 1 2 0
  run_job --slot lane --brief "$T/brief.md"
  [ "$RC" -eq 0 ] || fail "$stopped: initial prompt dispatch exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  jq --arg s "$stopped" '.status = $s' "$T/tmp/delegate-jobs/stub-1.json" >"$T/tmp/delegate-jobs/stub-1.json.tmp" \
    && mv "$T/tmp/delegate-jobs/stub-1.json.tmp" "$T/tmp/delegate-jobs/stub-1.json" \
    || fail "mark stored job $stopped"
  old_prompt_hash="$(shasum -a 256 <"$T/brief.md" | awk '{print $1}')"
  printf 'a different prompt\n' >"$T/brief-changed.md"
  run_job --slot lane --brief "$T/brief-changed.md"
  [ "$RC" -eq 0 ] || fail "$stopped job with different prompt is replaced (rc=$RC): $(cat "$CDIR/stderr.txt")"
  grep -Fq " tkt-job slot lane replaced job=stub-1 prompt=$old_prompt_hash: finished job, prompt changed" "$CDIR/tkt.journal" || fail "$stopped replacement journals the replaced line"
  [ "$(grep -c '^run|' "$T/stub.log")" -eq 2 ] || fail "$stopped replacement dispatches exactly one new job"
  [ "$(bash "$TKT_STATE" "$S" get job.lane)" = stub-2 ] || fail "$stopped replacement stores the new id"
done

# --- a missing stored-job record keeps the different-prompt refusal ----------
setup_case prompt-changed-missing
reset_stub
make_record stub-1 DONE 0 0 1 0
run_job --slot lane --brief "$T/brief.md"
[ "$RC" -eq 0 ] || fail "initial prompt dispatch exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
rm "$T/tmp/delegate-jobs/stub-1.json"
printf 'a different prompt\n' >"$T/brief-changed.md"
run_job --slot lane --brief "$T/brief-changed.md"
[ "$RC" -eq 2 ] || fail "missing-record job with different prompt exits 2 (rc=$RC)"
grep -Fqx "ERROR slot lane holds running job stub-1 with a different prompt: let it finish or run \`delegate cancel stub-1\`, then rerun; a finished job is replaced automatically" "$CDIR/stderr.txt" || fail "missing-record job keeps the exact different-prompt refusal: $(cat "$CDIR/stderr.txt")"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 1 ] || fail "missing-record job with different prompt dispatches no new job"
[ "$(grep -c '^watch|stub-1$' "$T/stub.log")" -eq 1 ] || fail "missing-record job with different prompt does not watch the old job again"

# --- a slot holding only whitespace is empty: no refusal, a fresh dispatch ----
setup_case slot-blank
reset_stub
make_record stub-1 DONE 0 0 1 0
fixture_set "$S" job.lane ' '
fixture_set "$S" job.lane.prompt old-prompt-hash
run_job --slot lane --brief "$T/brief.md"
[ "$RC" -eq 0 ] || fail "whitespace slot exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
! grep -q 'different prompt' "$CDIR/stderr.txt" || fail "whitespace slot reports no different prompt"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 1 ] || fail "whitespace slot dispatches a fresh job"
[ "$(bash "$TKT_STATE" "$S" get job.lane)" = stub-1 ] || fail "whitespace slot stores the fresh job id"
[ "$(bash "$TKT_STATE" "$S" get job.lane.prompt)" != old-prompt-hash ] || fail "whitespace slot replaces the stale prompt hash"

# --- crash-rerun: same prompt watches the stored id and does not redispatch ---
setup_case prompt-same
reset_stub
make_record stub-1 DONE 0 0 1 0
run_job --slot lane --brief "$T/brief.md"
[ "$RC" -eq 0 ] || fail "initial same-prompt dispatch exits 0 (rc=$RC)"
expected_prompt_hash="$(shasum -a 256 <"$T/brief.md" | awk '{print $1}')"
[ "$(bash "$TKT_STATE" "$S" get job.lane.prompt)" = "$expected_prompt_hash" ] || fail "fresh dispatch stores the prompt hash"
run_job --slot lane --brief "$T/brief.md"
[ "$RC" -eq 0 ] || fail "same-prompt rerun exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job DONE id=stub-1* reused=stub-1*" "same-prompt rerun"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 1 ] || fail "same-prompt rerun dispatches no new job"
[ "$(grep -c '^watch|stub-1$' "$T/stub.log")" -eq 2 ] || fail "same-prompt rerun watches the stored id"

# --- a legacy stored id without a hash keeps the old watch-only behavior ------
setup_case rerun
reset_stub
make_record seeded-9 DONE 0 1 2 0
printf 'job.lane=%s\n' seeded-9 >>"$S"
run_job --slot lane --brief "$T/brief-changed.md"
[ "$RC" -eq 0 ] || fail "legacy rerun exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job DONE id=seeded-9 head=bbbb commits=1 gate=PASS reused=seeded-9 stale-head=bbbb now=* log=*" "legacy rerun"
grep -q "^watch|seeded-9$" "$T/stub.log" || fail "legacy rerun watches the stored id"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 0 ] || fail "legacy rerun starts no second run"

# --- a supersededBy self-loop is unrecognised, never a hang ---
setup_case cycle
reset_stub
make_record loop-1 DONE 0 1 2 0 none loop-1
printf 'job.lane=%s\n' loop-1 >>"$S"
run_job --slot lane
[ "$RC" -eq 3 ] || fail "a supersededBy cycle exits 3"
expect_verdict "TKT tkt-job UNKNOWN id=loop-1 reused=loop-1 log=*" "cycle"

# --- a template key from neither flags nor state exits 2 naming it ---
setup_case missing-key
reset_stub
run_job --slot lane --template "$T/tmpl-missing.md"
[ "$RC" -eq 2 ] || fail "missing key exits 2"
grep -q "NOPE" "$CDIR/stderr.txt" || fail "missing key names NOPE"
grep -q "^run|" "$T/stub.log" && fail "missing key dispatches nothing"

# --- two missing template keys exit 2 naming both on one line ---
setup_case missing-keys
reset_stub
printf 'Base __BASE__ pack __PACK__\n' >"$T/tmpl-two-missing.md"
run_job --slot lane --template "$T/tmpl-two-missing.md"
[ "$RC" -eq 2 ] || fail "two missing keys exit 2"
grep -q "template needs BASE, PACK:" "$CDIR/stderr.txt" || fail "two missing keys names both keys: $(cat "$CDIR/stderr.txt")"
grep -q "^run|" "$T/stub.log" && fail "two missing keys dispatch nothing"

# --- a brief-lint refusal is a named tkt-job verdict before dispatch --------
setup_case brief-lint-refusal
reset_stub
printf 'outside keep-blocking case has no `--verify` beside `--no-verify`\n__FINDINGS__\n' >"$T/tmpl-brief-lint.md"
printf 'quoted finding has --no-verify\n' >"$CDIR/findings.md"
run_job --slot planner --model test-model --template "$T/tmpl-brief-lint.md" "FINDINGS=@$CDIR/findings.md"
[ "$RC" -eq 1 ] || fail "brief-lint refusal exits 1 (rc=$RC)"
first_line | grep -Fq 'TKT tkt-job BRIEF-LINT brief-lint: ' || fail "brief-lint refusal is a named tkt-job verdict: $(first_line)"
grep -Fq 'refused token --no-verify' <<<"$OUT" || fail "brief-lint verdict identifies the matched token: $OUT"
grep -Fq "$CDIR/run/" <<<"$OUT" || fail "brief-lint verdict identifies the filled brief path: $OUT"
grep -Fq 'brief-lint: ' "$CDIR/stderr.txt" || fail "brief-lint refusal remains visible on stderr"
[ ! -s "$T/stub.log" ] || fail "brief-lint refusal dispatches no delegate job"

# --- flags fill first, and only keys the template has are passed ------------
setup_case flag-wins
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md" ISSUE=999 FOO=bar
[ "$RC" -eq 0 ] || fail "extra flags exit 0"
brief="$(grep '^run|' "$T/stub.log" | sed 's/.*|prompt=//')"
grep -q "Issue 999" "$brief" || fail "a flag beats the state value"
grep -q "Issue 502" "$brief" && fail "the state value loses to the flag"

# --- EXTRA comes from the state file, FENCE from the plan's Files ---
setup_case fills
reset_stub
make_record stub-1 DONE none 0 1 0
printf 'extra=%s\n' "$T/extra.md" >>"$S"
printf 'plan=%s\n' "$T/plan.md" >>"$S"
run_job --slot lane --template "$T/tmpl-full.md"
[ "$RC" -eq 0 ] || fail "fills exit 0"
brief="$(grep '^run|' "$T/stub.log" | sed 's/.*|prompt=//')"
grep -q "extra words here" "$brief" || fail "EXTRA reads the state file"
grep -q "bin/tkt-job" "$brief" || fail "FENCE reads the plan Files"
grep -q "test/tkt-job.sh" "$brief" || fail "FENCE reads every plan file"
setup_case fills-flag
reset_stub
make_record stub-1 DONE none 0 1 0
printf 'extra=%s\n' "$T/extra.md" >>"$S"
printf 'plan=%s\n' "$T/plan.md" >>"$S"
run_job --slot lane --template "$T/tmpl-full.md" FENCE=custom
[ "$RC" -eq 0 ] || fail "FENCE flag exits 0"
brief="$(grep '^run|' "$T/stub.log" | sed 's/.*|prompt=//')"
grep -q "custom" "$brief" || fail "a FENCE flag beats the plan"

# --- the lane brief's claim holder is derived from its ticket ---------------
setup_case claim-holder
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-claim-holder.md"
[ "$RC" -eq 0 ] || fail "claim holder fills from the ticket (rc=$RC): $(cat "$CDIR/stderr.txt")"
brief="$(grep '^run|' "$T/stub.log" | sed 's/.*|prompt=//')"
grep -q '^Claim holder fiber-502$' "$brief" || fail "claim holder is the canonical fiber-<ticket> name: $(cat "$brief")"

# --- EXTRA with no flag and no state value fills with the empty string ---
setup_case extra-default
reset_stub
make_record stub-1 DONE none 0 1 0
printf 'Extra: [__EXTRA__]\n' >"$T/tmpl-extra.md"
run_job --slot lane --template "$T/tmpl-extra.md"
[ "$RC" -eq 0 ] || fail "EXTRA defaults to empty and exits 0"
brief="$(grep '^run|' "$T/stub.log" | sed 's/.*|prompt=//')"
grep -q "^Extra: \[\]$" "$brief" || fail "EXTRA fills with the empty string"

# --- a second dispatch for one slot takes a fresh brief number ---
setup_case fresh-k
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "first dispatch exits 0"
fixture_set "$S" job.lane "" || fail "clear job.lane"
make_record stub-2 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "second dispatch exits 0"
grep -q "prompt=$CDIR/run/switchyard-502-lane-2.md" "$T/stub.log" || fail "second dispatch writes brief -lane-2.md"

# --- --brief passes a file through untouched ---
setup_case brief
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --brief "$T/brief.md"
[ "$RC" -eq 0 ] || fail "--brief exits 0"
grep -q "prompt=$T/brief.md" "$T/stub.log" || fail "--brief reaches delegate"

# --- with TKT_BIN unset, delegate comes from PATH ---
setup_case path-delegate
reset_stub
mkdir -p "$T/pathbin"
ln -s "$T/bin/delegate" "$T/pathbin/delegate" || fail "symlink delegate onto PATH"
make_record stub-1 DONE none 0 1 0
OUT="$(env -u TKT_BIN PATH="$T/pathbin:$PATH" bash "$TKT" "$S" --slot lane --brief "$T/brief.md" --model test-model 2>"$CDIR/stderr.txt")"; RC=$?
[ "$RC" -eq 0 ] || fail "PATH delegate exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=0 gate=none log=*" "PATH delegate"
grep -q "^run|model=test-model|" "$T/stub.log" || fail "PATH delegate dispatches through the PATH stub"

# --- --gate-from-plan writes the gate script; its exit rules, not its echo ---
setup_case gate-script
reset_stub
make_record stub-1 DONE none 0 1 0
printf 'plan=%s\n' "$T/plan-fail.md" >>"$S"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "gate dispatch exits 0"
set -- "$CDIR"/run/switchyard-502-*-gate-*.sh
[ "$#" -eq 1 ] || fail "the gate script is written (found $#)"
gate_sh="$1"
[ -f "$gate_sh" ] || fail "the gate script is written"
grep -q "gate=bash $gate_sh" "$T/stub.log" || fail "delegate gets --gate 'bash <script>'"
gout="$(DELEGATE_JOB_ID=stub-1 bash "$gate_sh" 2>&1)"; grc=$?
[ "$grc" -eq 3 ] || fail "a failing gate script exits 3 (rc=$grc)"
grep -q "GATE FAIL rc=3" <<<"$gout" || fail "a failing gate script prints GATE FAIL rc=3"
setup_case gate-pass
reset_stub
make_record stub-1 DONE none 0 1 0
printf 'plan=%s\n' "$T/plan.md" >>"$S"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "passing gate dispatch exits 0"
set -- "$CDIR"/run/switchyard-502-*-gate-*.sh
[ "$#" -eq 1 ] || fail "the passing gate script is written (found $#)"
gout="$(DELEGATE_JOB_ID=stub-1 bash "$1" 2>&1)"; grc=$?
[ "$grc" -eq 0 ] || fail "a passing gate script exits 0"
grep -q "GATE PASS" <<<"$gout" || fail "a passing gate script prints GATE PASS"

grep -Fq "tkt-stray-run.sh" "$1" || fail "a plan gate absorbs stray run files"
plan_journal_cmd="$(grep 'tkt-job gate slot=lane job=stub-1 ' "$CDIR/tkt.journal" | sed -E 's/.*cmd64=([^ ]+).*/\1/' | base64 -D)"
[ "$plan_journal_cmd" = true ] || fail "--gate-from-plan journals the bare plan Gate, not the stray-run step: $plan_journal_cmd"

# --- a bad state env word refuses before any gate script or job ---
setup_case env-bad-word
reset_stub
make_record stub-1 DONE none 0 1 0
printf 'plan=%s\n' "$T/plan.md" >>"$S"
# Bypass tkt-state's own env validation: the word reached the state from an
# older writer or a hand edit, and tkt-job must refuse it at the gate.
printf 'env=%s\n' 'FOO=1 9LIVES=2' >>"$S"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 2 ] || fail "bad env word exits 2 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job PRECONDITION env=9LIVES=2" "bad env word"
[ -z "$(find "$CDIR/run" -name '*-gate-*.sh' 2>/dev/null)" ] || fail "bad env word writes no gate script"
! grep -q . "$T/stub.log" || fail "bad env word starts no job"

# A bare workflow gate maps to the local subset, while the NOTICE stays on stderr.
setup_case gate-script-mapped
reset_stub
make_record stub-1 DONE none 0 1 0
cat >"$CDIR/plan.md" <<'PLAN'
# Plan

## Gate

scripts/check
PLAN
bash "$TKT_STATE" "$S" set plan "$CDIR/plan.md" || fail "mapped gate: store plan"
bash "$TKT_STATE" "$S" set gate.script scripts/check || fail "mapped gate: store gate.script"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "mapped gate dispatch exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(grep -Fc "plan-gate: NOTICE mapped full gate 'scripts/check' to 'scripts/check --rules-by-path' (#2204)" "$CDIR/stderr.txt")" -eq 1 ] \
  || fail "mapped gate NOTICE reaches stderr exactly once: $(cat "$CDIR/stderr.txt")"
set -- "$CDIR"/run/switchyard-502-lane-gate-*.sh
[ "$#" -eq 1 ] || fail "mapped gate script is written (found $#)"
grep -Fq 'scripts/check --rules-by-path' "$1" || fail "mapped gate script runs the local subset"
! grep -Fq 'plan-gate: NOTICE' "$1" || fail "mapping NOTICE is not captured as a gate command"
mapped_journal_cmd="$(grep 'tkt-job gate slot=lane job=stub-1 ' "$CDIR/tkt.journal" | sed -E 's/.*cmd64=([^ ]+).*/\1/' | base64 -D)"
[ "$mapped_journal_cmd" = 'scripts/check --rules-by-path' ] \
  || fail "mapped gate journal keeps only the command: [$mapped_journal_cmd]"

# gate-credit and tkt-gate --from-job read the row through job_gate_journal_match
# and compare it with the plan Gate, so the row they read must equal it.
(
  script_dir="$REAL_BIN"
  . "$REAL_BIN/lib/job-walk.sh"
  job_gate_journal_match "$CDIR/tkt.journal" stub-1
  [ "$job_gate_journal_cmd" = 'scripts/check --rules-by-path' ] || { echo "fresh row reads back as: $job_gate_journal_cmd"; exit 1; }
  legacy_cmd="bash $REAL_BIN/lib/tkt-stray-run.sh $CDIR/tkt.state $CDIR/run && true"
  printf '%s tkt-job gate slot=fix1 job=legacy-1 cmd64=%s env64=%s\n' "2026-11-15T22:23:55Z" \
    "$(printf '%s' "$legacy_cmd" | jq -Rrs '@base64')" "$(printf '' | jq -Rrs '@base64')" >"$T/legacy.journal"
  job_gate_journal_match "$T/legacy.journal" legacy-1
  [ "$job_gate_journal_cmd" = true ] || { echo "903c98a row reads back as: $job_gate_journal_cmd"; exit 1; }
  other_cmd="bash /tmp/other.sh a b && true"
  printf '%s tkt-job gate slot=fix1 job=other-1 cmd64=%s env64=%s\n' "2026-11-15T22:23:55Z" \
    "$(printf '%s' "$other_cmd" | jq -Rrs '@base64')" "$(printf '' | jq -Rrs '@base64')" >"$T/other.journal"
  job_gate_journal_match "$T/other.journal" other-1
  [ "$job_gate_journal_cmd" = "$other_cmd" ] || { echo "another prefix was stripped: $job_gate_journal_cmd"; exit 1; }
) || fail "journal reader returns the plan Gate for fresh and 903c98a rows and keeps other prefixes"

setup_case gate-journal-explicit
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md" --gate "printf ' env64='"
[ "$RC" -eq 0 ] || fail "an explicit gate dispatch exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
explicit_cmd64="$(printf '%s' "printf ' env64='" | jq -Rrs '@base64')"
grep -Fq " tkt-job gate slot=lane job=stub-1 cmd64=$explicit_cmd64 env64=" "$CDIR/tkt.journal" || fail "--gate journals encoded command despite env64 marker text"

# --- a failing nextest gate prints its failing block and the log path ---
. "$REAL_BIN/lib/gate-script.sh"
{
  for i in $(seq 1 30); do echo "        PASS [   0.010s] x::t$i"; done
  echo "        FAIL [   0.120s] x y::tests::broken"
  echo "stdout ─── y::tests::broken"
  echo "out line"
  echo "stderr ─── y::tests::broken"
  echo "thread 'y::tests::broken' panicked at crates/x/tests/y.rs:335:9:"
  echo "boom"
  for i in $(seq 1 25); do echo "        PASS [   0.010s] x::u$i"; done
  echo "────────────"
  echo "     Summary [   0.200s] 56 tests run: 55 passed, 1 failed"
  echo "        FAIL [   0.120s] x y::tests::broken"
} >"$T/nextest.log"
write_gate_script "$T/nested-gate.sh" "$T/nested-gate.log" "" "cat '$T/nextest.log'; exit 100" "test"
gout="$(bash "$T/nested-gate.sh" 2>&1)"; grc=$?
[ "$grc" -eq 100 ] || fail "a nextest gate script keeps its exit code (rc=$grc)"
grep -qx "gate log: $T/nested-gate.log" <<<"$gout" || fail "a failing gate prints its log path"
grep -q "panicked at crates/x/tests/y.rs:335:9:" <<<"$gout" || fail "a failing gate prints the panic line"
grep -qx "stderr ─── y::tests::broken" <<<"$gout" || fail "a failing gate prints the block's stderr line"
grep -qx "boom" <<<"$gout" || fail "a failing gate prints the panic message line"
grep -q "GATE FAIL rc=100" <<<"$gout" || fail "a failing gate still ends GATE FAIL rc=100"

# --- a retried nextest failure (TRY n FAIL) prints its block too ---
{
  echo "  TRY 2 FAIL [   0.007s] (1/1) gate-review broken"
  echo "  stderr ───"
  echo "  thread 'broken' panicked at src/lib.rs:2:37:"
  echo "  review panic"
  for i in $(seq 1 30); do echo "        PASS [   0.010s] x::t$i"; done
} >"$T/retry.log"
write_gate_script "$T/retry-gate.sh" "$T/retry-gate.log" "" "cat '$T/retry.log'; exit 100" "test"
gout="$(bash "$T/retry-gate.sh" 2>&1)"
grep -q "panicked at src/lib.rs:2:37:" <<<"$gout" || fail "a retried failure prints the panic location"
grep -qx "  review panic" <<<"$gout" || fail "a retried failure prints the panic message line"

# --- a passing gate prints no gate log line ---
write_gate_script "$T/pass-gate.sh" "$T/pass-gate.log" "" "echo ok" "test"
gout="$(bash "$T/pass-gate.sh" 2>&1)"; grc=$?
[ "$grc" -eq 0 ] || fail "a passing gate script exits 0 (rc=$grc)"
grep -q "gate log:" <<<"$gout" && fail "a passing gate prints no gate log line"

# --- a failing gate without nextest status lines prints the path line only ---
write_gate_script "$T/plain-gate.sh" "$T/plain-gate.log" "" "echo 'plain failure'; exit 3" "test"
gout="$(bash "$T/plain-gate.sh" 2>&1)"; grc=$?
[ "$grc" -eq 3 ] || fail "a plain failing gate script exits 3 (rc=$grc)"
[ "$(head -n 1 <<<"$gout")" = "gate log: $T/plain-gate.log" ] || fail "a plain failing gate prints the path line first"
[ "$(grep -c 'gate log:' <<<"$gout")" -eq 1 ] || fail "a plain failing gate prints one path line"

# --- two lanes of one ticket each get their own gate script ---
setup_case two-gate-scripts
reset_stub
make_record stub-1 DONE none 0 1 0
make_record stub-2 DONE none 0 1 0
printf 'plan=%s\n' "$T/plan-fail.md" >>"$S"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "first gate dispatch exits 0 (rc=$RC)"
bash "$TKT_STATE" "$S" set plan "$T/plan.md" || fail "set plan for the second lane"
run_job --slot reviewer --model test-model --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "second gate dispatch exits 0 (rc=$RC)"
set -- "$CDIR"/run/switchyard-502-*-gate-*.sh
[ "$#" -eq 2 ] || fail "two lanes write two gate scripts (found $#)"
passes=0
fails=0
for f in "$@"; do
  if DELEGATE_JOB_ID=stub-1 bash "$f" >/dev/null 2>&1; then passes=$((passes + 1)); else fails=$((fails + 1)); fi
done
[ "$passes" -eq 1 ] && [ "$fails" -eq 1 ] || fail "each gate script runs its own gate command (pass=$passes fail=$fails)"

# --- usage and preconditions exit 2 ---
setup_case both-gates
reset_stub
run_job --slot lane --template "$T/tmpl-basic.md" --gate true --gate-from-plan
[ "$RC" -eq 2 ] || fail "--gate with --gate-from-plan exits 2"
setup_case resume-no-prompt
reset_stub
run_job --slot lane --resume old-9
[ "$RC" -eq 2 ] || fail "--resume without --prompt exits 2"
setup_case resume-template
reset_stub
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md" --template "$T/tmpl-basic.md"
[ "$RC" -eq 2 ] || fail "--resume with --template exits 2"
setup_case no-model
reset_stub
grep -v '^model\.lane=' "$S" >"$CDIR/nomodel.state"
S="$CDIR/nomodel.state"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 2 ] || fail "a missing model exits 2"
grep -q "model.lane" "$CDIR/stderr.txt" || fail "a missing model names model.lane"
setup_case ambiguous-model
reset_stub
bash "$TKT_STATE" "$S" add model.lane second-model || fail "add duplicate lane model"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 2 ] || fail "an ambiguous model exits 2 (rc=$RC)"
expect_verdict "TKT tkt-job MODEL-AMBIGUOUS key=model.lane log=*" "ambiguous model"
case "$OUT" in *'values=test-model,second-model'*) ;; *) fail "ambiguous model prints all values: $OUT" ;; esac
case "$OUT" in *"tkt-state $S set model.lane <id>"*) ;; *) fail "ambiguous model prints repair command: $OUT" ;; esac
model_log="$(first_line)"; model_log="${model_log##* log=}"
[ -f "$model_log" ] || fail "ambiguous model writes its verdict log"
[ ! -s "$T/stub.log" ] || fail "ambiguous model does not call delegate"
# A re-plan of a state that already stores a plan but no planner refuses before dispatch, with no default planner (#1818).
setup_case replan-no-planner
reset_stub
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
run_job --slot planner --template "$T/tmpl-basic.md"
[ "$RC" -eq 2 ] || fail "a re-plan with no planner exits 2 (rc=$RC)"
grep -Fq "missing key: model.planner" "$CDIR/stderr.txt" || fail "a re-plan with no planner names model.planner: $(cat "$CDIR/stderr.txt")"
grep -q "^run|" "$T/stub.log" && fail "a re-plan with no planner dispatches nothing"
setup_case flag-model
reset_stub
grep -v '^model\.lane=' "$S" >"$CDIR/nomodel.state"
S="$CDIR/nomodel.state"
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md" --model flag-model
[ "$RC" -eq 0 ] || fail "--model exits 0"
grep -q "|model=flag-model|" "$T/stub.log" || fail "--model beats the state"

# --- a missing state file is not reported as a held lock ---
setup_case missing-state
reset_stub
missing_state="missing/state"
OUT="$(cd "$CDIR" && bash "$TKT" "$missing_state" --slot lane --template "$T/tmpl-basic.md" 2>"$CDIR/stderr.txt")"; RC=$?
[ "$RC" -eq 2 ] || fail "missing state exits 2 (rc=$RC)"
grep -Fq "no state file at $missing_state" "$CDIR/stderr.txt" || fail "missing state names its path: $(cat "$CDIR/stderr.txt")"
grep -q "state locked" "$CDIR/stderr.txt" && fail "missing state is not reported locked"
grep -q "^run|" "$T/stub.log" && fail "missing state dispatches nothing"

# --- a held lock exits 2 naming the pid, and dispatches nothing ---
setup_case locked
reset_stub
mkdir "$S.lock"
printf '424242\n' >"$S.lock/pid"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 2 ] || fail "a held lock exits 2"
grep -q "424242" "$CDIR/stderr.txt" || fail "a held lock names the pid"
grep -q "^run|" "$T/stub.log" && fail "a held lock dispatches nothing"
rm -rf "$S.lock"

# --- a BLOCKED lane's descendant commits do not prevent resuming ---
setup_case blocked-commits-resume
reset_stub
make_record stub-1 BLOCKED none 2 2 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "lane stops BLOCKED"
expect_verdict "TKT tkt-job BLOCKED id=stub-1 log=*" "lane before resume"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m partial || fail "commit partial work"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m blocked || fail "commit blocked work"
make_record stub-2 DONE 0 1 2 0
run_job --slot lane --resume stub-1 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 0 ] || fail "resume accepts descendant commits (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job DONE id=stub-2 head=bbbb commits=1 gate=PASS log=*" "resumed lane"
grep -q "^resume|id=stub-1|prompt=$T/resume-prompt.md|new=stub-2$" "$T/stub.log" || fail "descendant commits reach delegate resume"

# --- resume of a finished parent adopts its running superseded child ---------
setup_case resume-adopts-running-child
reset_stub
make_record old-9 DONE none 0 0 0 none stub-2
make_record stub-2 RUNNING none 0 1 0
make_record stub-1 DONE 0 1 2 0
mkdir -p "$T/tmp/delegate-jobs" || fail "create delegate job records"
cp "$T/records/old-9.json" "$T/tmp/delegate-jobs/old-9.json" || fail "seed finished resume parent"
cp "$T/records/stub-2.json" "$T/tmp/delegate-jobs/stub-2.json" || fail "seed running resume child"
fixture_set "$S" job.lane old-9 || fail "store resume parent in slot"
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 3 ] || fail "running child is watched (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job UNKNOWN id=stub-2 status=RUNNING reused=stub-2 *log=*" "resume adopts its running child"
grep -Fq "tkt-job slot lane resume of old-9 adopted running job=stub-2" "$CDIR/tkt.journal" || fail "running child adoption is journaled"
grep -Fq "resume of old-9 found running job=stub-2; watching that job instead of starting a second one" "$CDIR/stderr.txt" || fail "running child adoption is explained"
[ "$(grep -c '^resume|' "$T/stub.log")" -eq 0 ] || fail "running child adoption calls no delegate resume"
[ "$(grep -c '^watch|stub-2$' "$T/stub.log")" -eq 1 ] || fail "running child adoption watches the child"
[ "$(bash "$TKT_STATE" "$S" get job.lane)" = stub-2 ] || fail "running child adoption stores the child id"
! grep -Fq 'tkt-job dispatch slot=lane' "$CDIR/tkt.journal" || fail "running child adoption does not journal a dispatch"

# --- resume adopts a different running job already stored in the slot --------
setup_case resume-adopts-running-slot
reset_stub
make_record old-9 DONE none 0 1 0
make_record slot-live RUNNING none 0 1 0
make_record stub-1 DONE 0 1 2 0
mkdir -p "$T/tmp/delegate-jobs" || fail "create delegate job records"
cp "$T/records/old-9.json" "$T/tmp/delegate-jobs/old-9.json" || fail "seed finished resume record"
cp "$T/records/slot-live.json" "$T/tmp/delegate-jobs/slot-live.json" || fail "seed running slot record"
fixture_set "$S" job.lane slot-live || fail "store running slot id"
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 3 ] || fail "running slot job is watched (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job UNKNOWN id=slot-live status=RUNNING reused=slot-live *log=*" "resume adopts the running slot job"
grep -Fq "tkt-job slot lane resume of old-9 adopted running job=slot-live" "$CDIR/tkt.journal" || fail "running slot adoption is journaled"
grep -Fq "resume of old-9 found running job=slot-live; watching that job instead of starting a second one" "$CDIR/stderr.txt" || fail "running slot adoption is explained"
[ "$(grep -c '^resume|' "$T/stub.log")" -eq 0 ] || fail "running slot adoption calls no delegate resume"
[ "$(grep -c '^watch|slot-live$' "$T/stub.log")" -eq 1 ] || fail "running slot adoption watches the stored job"
[ "$(bash "$TKT_STATE" "$S" get job.lane)" = slot-live ] || fail "running slot adoption keeps the slot id"

# --- finished parent with no running child still dispatches a resume ----------
setup_case resume-finished-parent-no-live-child
reset_stub
make_record old-9 DONE none 0 0 0
make_record slot-done DONE none 0 1 0
make_record stub-1 DONE 0 1 2 0
mkdir -p "$T/tmp/delegate-jobs" || fail "create delegate job records"
cp "$T/records/old-9.json" "$T/tmp/delegate-jobs/old-9.json" || fail "seed finished resume record"
cp "$T/records/slot-done.json" "$T/tmp/delegate-jobs/slot-done.json" || fail "seed finished slot record"
fixture_set "$S" job.lane slot-done || fail "store finished slot id"
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 0 ] || fail "finished parent resume dispatches (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job DONE id=stub-1 head=bbbb commits=1 gate=PASS log=*" "finished parent without a live child"
grep -q "^resume|id=old-9|prompt=$T/resume-prompt.md|new=stub-1$" "$T/stub.log" || fail "finished parent reaches delegate resume"
[ "$(grep -c '^resume|' "$T/stub.log")" -eq 1 ] || fail "finished parent dispatches exactly one resume"
[ "$(grep -c '^watch|stub-1$' "$T/stub.log")" -eq 1 ] || fail "finished parent watches the resumed job"
! grep -Fq 'adopted running job=' "$CDIR/tkt.journal" || fail "finished slot and parent are not adopted"

# --- a RUNNING resume itself remains delegated to delegate resume -------------
setup_case resume-self-running
reset_stub
make_record old-9 RUNNING none 0 1 0
make_record stub-1 DONE 0 1 2 0
mkdir -p "$T/tmp/delegate-jobs" || fail "create delegate job records"
cp "$T/records/old-9.json" "$T/tmp/delegate-jobs/old-9.json" || fail "seed running resume record"
fixture_set "$S" job.lane old-9 || fail "store running resume id"
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 0 ] || fail "RUNNING resume is delegated (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q "^resume|id=old-9|prompt=$T/resume-prompt.md|new=stub-1$" "$T/stub.log" || fail "RUNNING resume calls delegate resume"
[ "$(grep -c '^resume|' "$T/stub.log")" -eq 1 ] || fail "RUNNING resume dispatches exactly one resume"
! grep -Fq 'adopted running job=' "$CDIR/tkt.journal" || fail "RUNNING resume itself is not adopted"

# --- a divergent worktree HEAD still refuses before dispatch ---
setup_case divergent-head
reset_stub
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m stored || fail "commit stored work"
fixture_set "$S" head "$(git -C "$WT" rev-parse HEAD)" || fail "store head"
git -C "$WT" checkout -q --detach "$H" || fail "checkout common ancestor"
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m divergent || fail "commit divergent work"
run_job --slot lane --resume stub-1 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 3 ] || fail "divergent head exits 3"
grep -q 'head drift' "$CDIR/stderr.txt" || fail "divergence reports head drift"
[ ! -s "$T/stub.log" ] || fail "divergence never calls delegate"

# --- head drift exits 3 naming the stored head and the worktree HEAD ---
setup_case drift
reset_stub
fixture_set "$S" head 0000000000000000000000000000000000000000 || fail "set fake head"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 3 ] || fail "drift exits 3"
grep -q "0000000000000000000000000000000000000000" "$CDIR/stderr.txt" || fail "drift names the stored head"
grep -q "$H" "$CDIR/stderr.txt" || fail "drift names the worktree HEAD"
grep -q "$WT" "$CDIR/stderr.txt" || fail "drift names the worktree"
grep -q "^run|" "$T/stub.log" && fail "drift dispatches nothing"

# --- remaining usage and precondition arms, each exits 2 without dispatch ---
setup_case usage-misc
reset_stub
run_job --template "$T/tmpl-basic.md"
[ "$RC" -eq 2 ] || fail "a missing --slot exits 2"
run_job --slot lane --template "$T/tmpl-basic.md" --bogus
[ "$RC" -eq 2 ] || fail "an unknown flag exits 2"
run_job --slot lane --template "$T/tmpl-basic.md" --brief "$T/brief.md"
[ "$RC" -eq 2 ] || fail "--template with --brief exits 2"
run_job --slot lane
[ "$RC" -eq 2 ] || fail "no brief source exits 2"
run_job --slot lane --brief "$T/brief.md" --prompt "$T/resume-prompt.md"
[ "$RC" -eq 2 ] || fail "--prompt without --resume exits 2"
run_job --slot lane --template "$T/tmpl-basic.md" --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 2 ] || fail "--resume tested above with --template exits 2"
run_job --slot lane --template "$T/no-such-template.md"
[ "$RC" -eq 2 ] || fail "an unreadable template exits 2"
run_job --slot lane --brief "$T/no-such-brief.md"
[ "$RC" -eq 2 ] || fail "an unreadable brief exits 2"
grep -q "^run|" "$T/stub.log" && fail "usage errors dispatch nothing"
[ "$(grep -c "^watch|" "$T/stub.log")" -eq 0 ] || fail "usage errors watch nothing"

# --- --gate-from-plan without a plan names the key and the setter on one line ---
setup_case gate-no-plan-msg
reset_stub
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 2 ] || fail "missing plan gate exits 2"
[ "$(wc -l <"$CDIR/stderr.txt" | tr -d ' ')" -eq 1 ] || fail "missing plan gate is one line: $(cat "$CDIR/stderr.txt")"
grep -q "missing key: plan" "$CDIR/stderr.txt" || fail "missing plan gate names the plan key"
grep -q "tkt-plan $S set" "$CDIR/stderr.txt" || fail "missing plan gate names the setter"
[ -z "$(grep '^run|' "$T/stub.log" || true)" ] || fail "missing plan gate dispatches nothing"

# --- --gate-from-plan with a gateless plan names the gate and the setter ---
setup_case gate-no-gate-section
reset_stub
printf '# Plan\n\n## Files\n\n- bin/x\n' >"$CDIR/plan.md"
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 2 ] || fail "gateless plan exits 2"
[ "$(wc -l <"$CDIR/stderr.txt" | tr -d ' ')" -eq 1 ] || fail "gateless plan error is one line: $(cat "$CDIR/stderr.txt")"
grep -q "tkt-plan $S set" "$CDIR/stderr.txt" || fail "gateless plan error names the setter"
grep -q "[Gg]ate" "$CDIR/stderr.txt" || fail "gateless plan error names the gate"
[ -z "$(grep '^run|' "$T/stub.log" || true)" ] || fail "gateless plan dispatches nothing"

# --- --gate-from-plan with a gateless plan prints plan-gate's reason ---
setup_case gate-reason
reset_stub
printf '# Plan\n\n## Notes\n\nnothing here\n' >"$CDIR/plan.md"
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 2 ] || fail "gateless reason exits 2"
grep -q "no '## Gate' heading" "$CDIR/stderr.txt" || fail "gateless reason prints plan-gate's reason: $(cat "$CDIR/stderr.txt")"
[ -z "$(grep '^run|' "$T/stub.log" || true)" ] || fail "gateless reason dispatches nothing"

# --- --gate-from-plan without a plan key exits 2 naming it ---
setup_case gate-no-plan
reset_stub
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 2 ] || fail "--gate-from-plan without plan exits 2"
grep -q "plan" "$CDIR/stderr.txt" || fail "--gate-from-plan without plan names plan"

# --- a pid-less lock still blocks with exit 2 ---
setup_case lock-no-pid
reset_stub
mkdir "$S.lock"
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 2 ] || fail "a pid-less lock exits 2"
grep -q "^run|" "$T/stub.log" && fail "a pid-less lock dispatches nothing"
rm -rf "$S.lock"

# --- DONE_WITH_CONCERNS with no gate is still CONCERNS ---
setup_case concerns-nogate
reset_stub
make_record stub-1 DONE_WITH_CONCERNS none 1 2 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "gateless CONCERNS exits 1"
expect_verdict "TKT tkt-job CONCERNS id=stub-1 log=*" "gateless CONCERNS"

# --- empty result text writes an empty report and no report key ---
setup_case empty-text
reset_stub
make_record stub-1 DONE none 0 0 0
run_job --slot lane --template "$T/tmpl-basic.md" --out-file "$CDIR/report.md"
[ "$RC" -eq 0 ] || fail "empty text exits 0"
[ ! -s "$CDIR/report.md" ] || fail "empty text writes an empty report"
case "$(first_line)" in *report=*) fail "empty text adds no report key";; esac

# --- no stored head and an unreadable worktree HEAD still logs ---
setup_case no-head-key
reset_stub
grep -v '^head=' "$S" | sed 's|^worktree=.*|worktree=/tmp/does-not-exist|' >"$CDIR/nohead.state"
S="$CDIR/nohead.state"
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "missing git HEAD exits 0"
case "$(first_line)" in *nohead*) ;; *) fail "missing git HEAD logs under nohead";; esac

# --- repo as owner/name still lands brief, gate script and log directly in run ---
setup_case repo-slash
reset_stub
make_record stub-1 DONE none 0 1 0
bash "$TKT_STATE" "$S" set repo owner/name || fail "set repo owner/name"
printf 'plan=%s\n' "$T/plan.md" >>"$S"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "owner/name repo exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ -f "$CDIR/run/name-502-lane-1.md" ] || fail "owner/name repo writes brief directly in run"
set -- "$CDIR"/run/name-502-*-gate-*.sh
[ "$#" -eq 1 ] && [ -f "$1" ] || fail "owner/name repo writes gate script directly in run"
ls "$CDIR"/run/name-502-tkt-job-*.log >/dev/null 2>&1 || fail "owner/name repo writes log directly in run"
[ -z "$(find "$CDIR/run" -mindepth 1 -type d)" ] || fail "owner/name repo creates no subdirectory"

# --- a muse model gets the 2-hour tool-idle limit, gated and ungated ---
setup_case muse-idle-nogate
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md" --model muse/muse-spark-1.3-contributor
[ "$RC" -eq 0 ] || fail "muse without gate exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q "^run|model=muse/muse-spark-1.3-contributor|" "$T/stub.log" || fail "muse without gate dispatches the muse model"
grep -qx "idle=7200000" "$T/stub.log" || fail "muse without gate passes --tool-idle-ms 7200000"
grep -qx "idleMs=1800000" "$T/stub.log" || fail "muse without gate passes --idle-ms 1800000"

setup_case muse-idle-gate
reset_stub
make_record stub-1 DONE none 0 1 0
printf 'plan=%s\n' "$T/plan-fail.md" >>"$S"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan --model muse/muse-spark-1.3-contributor
[ "$RC" -eq 0 ] || fail "muse with gate exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q "^run|model=muse/muse-spark-1.3-contributor|.*|gate=bash " "$T/stub.log" || fail "muse with gate dispatches the gate"
grep -qx "idle=7200000" "$T/stub.log" || fail "muse with gate passes --tool-idle-ms 7200000"
grep -qx "idleMs=1800000" "$T/stub.log" || fail "muse with gate passes --idle-ms 1800000"

# --- a non-muse model gets the 2-hour tool-idle limit and the 30-minute idle limit, gated and ungated ---
# The tool-idle window also bounds the job-end local-check command; it can run past 30 min on a loaded box.
setup_case plain-idle-nogate
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "non-muse without gate exits 0"
grep -q "^run|" "$T/stub.log" || fail "non-muse without gate dispatches"
grep -qx "idle=7200000" "$T/stub.log" || fail "non-muse without gate passes --tool-idle-ms 7200000"
grep -qx "idleMs=1800000" "$T/stub.log" || fail "non-muse without gate passes --idle-ms 1800000"

setup_case plain-idle-gate
reset_stub
make_record stub-1 DONE none 0 1 0
printf 'plan=%s\n' "$T/plan-fail.md" >>"$S"
run_job --slot lane --template "$T/tmpl-basic.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "non-muse with gate exits 0"
grep -q "gate=bash " "$T/stub.log" || fail "non-muse with gate dispatches the gate"
grep -qx "idle=7200000" "$T/stub.log" || fail "non-muse with gate passes --tool-idle-ms 7200000"
grep -qx "idleMs=1800000" "$T/stub.log" || fail "non-muse with gate passes --idle-ms 1800000"

# --- a named non-muse model gets the same idle limits ---
setup_case codex-idle
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md" --model codex/gpt-6-luna:xhigh
[ "$RC" -eq 0 ] || fail "codex model exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q "^run|model=codex/gpt-6-luna:xhigh|" "$T/stub.log" || fail "codex model dispatches"
grep -qx "idle=7200000" "$T/stub.log" || fail "codex model passes --tool-idle-ms 7200000"
grep -qx "idleMs=1800000" "$T/stub.log" || fail "codex model passes --idle-ms 1800000"

# --- TKT_IDLE_MS overrides --idle-ms for any model; tool-idle and the Verifier wall cap stay ---
for m in codex/gpt-6-luna:xhigh muse/muse-spark-1.3-contributor; do
  setup_case "idle-override-${m%%/*}"
  reset_stub
  make_record stub-1 DONE none 0 1 0
  OUT="$(TKT_IDLE_MS=600000 bash "$TKT" "$S" --slot verifier-r1 --template "$T/tmpl-basic.md" --model "$m" 2>"$CDIR/stderr.txt")"; RC=$?
  [ "$RC" -eq 0 ] || fail "$m with TKT_IDLE_MS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  grep -qx "idleMs=600000" "$T/stub.log" || fail "$m with TKT_IDLE_MS=600000 passes --idle-ms 600000"
  grep -qx "idle=7200000" "$T/stub.log" || fail "$m with TKT_IDLE_MS keeps --tool-idle-ms 7200000"
  grep -qx "wallMs=10800000" "$T/stub.log" || fail "$m with TKT_IDLE_MS keeps --wall-ms 10800000"
done

# --- an empty, non-numeric or zero TKT_IDLE_MS is refused before any dispatch ---
for v in "" abc 12x -5 0 00; do
  setup_case idle-bad
  reset_stub
  OUT="$(TKT_IDLE_MS="$v" bash "$TKT" "$S" --slot lane --template "$T/tmpl-basic.md" 2>"$CDIR/stderr.txt")"; RC=$?
  [ "$RC" -eq 2 ] || fail "TKT_IDLE_MS='$v' exits 2 (rc=$RC)"
  grep -q "TKT_IDLE_MS must be a positive integer" "$CDIR/stderr.txt" || fail "TKT_IDLE_MS='$v' names the bad value: $(cat "$CDIR/stderr.txt")"
  grep -q . "$T/stub.log" && fail "TKT_IDLE_MS='$v' does not call delegate"
done

# --- delegate run gets CARGO_SLOT_MAX_WAIT: 540 by default, and a caller's value wins, even empty ---
for case in "unset:540" "90:90" "empty:"; do
  name="${case%%:*}"
  want="${case#*:}"
  setup_case "max-wait-$name"
  reset_stub
  make_record stub-1 DONE none 0 1 0
  if [ "$name" = unset ]; then
    OUT="$(bash "$TKT" "$S" --slot verifier-r1 --template "$T/tmpl-basic.md" --model codex/gpt-6-luna:xhigh 2>"$CDIR/stderr.txt")"; RC=$?
  else
    OUT="$(CARGO_SLOT_MAX_WAIT="$want" bash "$TKT" "$S" --slot verifier-r1 --template "$T/tmpl-basic.md" --model codex/gpt-6-luna:xhigh 2>"$CDIR/stderr.txt")"; RC=$?
  fi
  [ "$RC" -eq 0 ] || fail "CARGO_SLOT_MAX_WAIT case $name exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  grep -qx "cargoSlotMaxWait=$want" "$T/stub.log" || fail "CARGO_SLOT_MAX_WAIT case $name: delegate run saw [$(grep cargoSlotMaxWait "$T/stub.log")], want [$want]"
done

# --- delegate resume gets the same CARGO_SLOT_MAX_WAIT default as run ---
for case in "unset:540" "90:90" "empty:"; do
  name="${case%%:*}"
  want="${case#*:}"
  setup_case "resume-max-wait-$name"
  reset_stub
  make_record old-9 BLOCKED none 0 2 0 none stub-1
  make_record stub-1 DONE 0 1 2 0
  if [ "$name" = unset ]; then
    OUT="$(bash "$TKT" "$S" --slot lane --resume old-9 --prompt "$T/resume-prompt.md" 2>"$CDIR/stderr.txt")"; RC=$?
  else
    OUT="$(CARGO_SLOT_MAX_WAIT="$want" bash "$TKT" "$S" --slot lane --resume old-9 --prompt "$T/resume-prompt.md" 2>"$CDIR/stderr.txt")"; RC=$?
  fi
  [ "$RC" -eq 0 ] || fail "resume CARGO_SLOT_MAX_WAIT case $name exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  grep -qx "resumeCargoSlotMaxWait=$want" "$T/stub.log" || fail "resume CARGO_SLOT_MAX_WAIT case $name: delegate resume saw [$(grep resumeCargoSlotMaxWait "$T/stub.log")], want [$want]"
done

# --- the docs say every dispatch passes --idle-ms, and the Tools header names TKT_IDLE_MS (#1999) ---
SKILL_DOC="$SCRIPT_DIR/../skills/delegate/SKILL.md"
grep -q 'muse/\*` runs get 1800000' "$SKILL_DOC" && fail "delegate SKILL.md still says only muse/* runs get --idle-ms 1800000 from tkt-job"
grep -q 'TKT_IDLE_MS' "$SKILL_DOC" || fail "delegate SKILL.md names TKT_IDLE_MS"
grep -q 'overrides a host-profile `idleMs`' "$SKILL_DOC" || fail "delegate SKILL.md says tkt-job's --idle-ms overrides a host-profile idleMs"
sed -n '/^# Tools:/,/^set -euo/p' "$TKT" | grep -q 'TKT_IDLE_MS' || fail "tkt-job Tools header names TKT_IDLE_MS"

# --- verifier-r* slots pass --wall-ms 10800000, gated and ungated ---
setup_case wall-verifier-ungated
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot verifier-r1 --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 0 ] || fail "verifier-r1 exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -qx "wallMs=10800000" "$T/stub.log" || fail "verifier-r1 passes --wall-ms 10800000"

setup_case wall-verifier-gated
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot verifier-r2 --template "$T/tmpl-basic.md" --model test-model --gate 'true'
[ "$RC" -eq 0 ] || fail "verifier-r2 exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -qx "wallMs=10800000" "$T/stub.log" || fail "verifier-r2 passes --wall-ms 10800000 with a gate"
grep -q "|gate=true|" "$T/stub.log" || fail "verifier-r2 dispatches the gate"

# --- every other slot passes no wall cap ---
for slot in lane preflight confirm fix1 reviewer; do
  setup_case wall-no-$slot
  reset_stub
  make_record stub-1 DONE none 0 1 0
  if [ "$slot" = fix1 ]; then export TKT_FIX_DISPATCH=1; else unset TKT_FIX_DISPATCH; fi
  run_job --slot $slot --template "$T/tmpl-basic.md" --model test-model
  unset TKT_FIX_DISPATCH
  [ "$RC" -eq 0 ] || fail "$slot exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  grep -q "^wallMs=" "$T/stub.log" && fail "$slot passes no wall cap"
done

# --- a wall-budget CANCELLED reports WALL-CAP with the text in the digest ---
setup_case wall-cap
reset_stub
make_record stub-1 CANCELLED none 0 2 0
set_text stub-1 'Cancelled: wall budget of 10800000 ms exceeded after 10801s. Last phase: running_tool. Last tool: shell.'
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "WALL-CAP exits 1 (rc=$RC)"
expect_verdict "TKT tkt-job WALL-CAP id=stub-1 log=*" "WALL-CAP"
grep -q "wall budget of 10800000 ms exceeded" <<<"$OUT" || fail "WALL-CAP digest keeps the text"

# --- a user-cancelled CANCELLED stays JOB-ERROR ---
setup_case wall-plain-cancel
reset_stub
make_record stub-1 CANCELLED none 0 2 0
set_text stub-1 'Cancelled after 5s.'
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "plain CANCELLED exits 1 (rc=$RC)"
expect_verdict "TKT tkt-job JOB-ERROR status=CANCELLED id=stub-1 log=*" "plain CANCELLED"

# --- a later wall-budget mention does not trigger WALL-CAP: the match is a prefix ---
setup_case wall-late-mention
reset_stub
make_record stub-1 CANCELLED none 0 2 0
set_text stub-1 'Cancelled after 5s.
note: the agent mentioned wall budget on its own'
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 1 ] || fail "late wall mention exits 1 (rc=$RC)"
expect_verdict "TKT tkt-job JOB-ERROR status=CANCELLED id=stub-1 log=*" "late wall mention"

# --- --resume passes no wall cap: the stored record carries it ---
setup_case wall-resume
reset_stub
make_record old-9 BLOCKED none 0 2 0 none stub-1
make_record stub-1 DONE 0 1 2 0
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 0 ] || fail "resume exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q "^wallMs=" "$T/stub.log" && fail "resume passes no wall cap"

# --- --resume forwards a gate from the plan ---
setup_case resume-gate-plan
reset_stub
make_record old-9 BLOCKED none 0 2 0 none stub-1
make_record stub-1 DONE none 0 1 0
printf 'plan=%s\n' "$T/plan.md" >>"$S"
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "resume with gate-from-plan exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q "^resume|id=old-9|prompt=$T/resume-prompt.md|new=stub-1$" "$T/stub.log" || fail "resume with gate calls delegate resume"
grep -q "^resumegate=bash " "$T/stub.log" || fail "resume with gate-from-plan forwards a gate"
gate_script="$(grep '^resumegate=' "$T/stub.log" | sed 's/^resumegate=bash //')"
[ -f "$gate_script" ] || fail "resume gate script exists [$gate_script]"
grep -q "true" "$gate_script" || fail "resume gate script holds the plan gate command"
grep -Fq "tkt-stray-run.sh" "$gate_script" || fail "resume plan gate absorbs stray run files"
resume_journal_cmd="$(grep 'tkt-job gate slot=lane job=stub-1 ' "$CDIR/tkt.journal" | sed -E 's/.*cmd64=([^ ]+).*/\1/' | base64 -D)"
[ "$resume_journal_cmd" = true ] || fail "resume journals the bare plan Gate, not the stray-run step: $resume_journal_cmd"

# --- --resume forwards an explicit gate ---
setup_case resume-gate-explicit
reset_stub
make_record old-9 BLOCKED none 0 2 0 none stub-1
make_record stub-1 DONE none 0 1 0
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md" --gate 'true'
[ "$RC" -eq 0 ] || fail "resume with explicit gate exits 0"
grep -qx "resumegate=true" "$T/stub.log" || fail "resume with --gate forwards it"

# --- --resume without a gate flag forwards no gate ---
setup_case resume-gate-none
reset_stub
make_record old-9 BLOCKED none 0 2 0 none stub-1
make_record stub-1 DONE none 0 1 0
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 0 ] || fail "resume without gate exits 0"
grep -q "^resumegate=" "$T/stub.log" && fail "resume without gate forwards no gate"

# --- --resume with an empty gate inherits the stored gate ---
setup_case resume-gate-empty
reset_stub
make_record old-9 BLOCKED none 0 2 0 none stub-1
make_record stub-1 DONE none 0 1 0
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md" --gate ''
[ "$RC" -eq 0 ] || fail "resume with empty gate exits 0"
grep -q "^resumegate=" "$T/stub.log" && fail "resume with empty gate forwards no gate"

# --- a fresh run with an empty gate sends no gate ---
setup_case fresh-gate-empty
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md" --gate ''
[ "$RC" -eq 0 ] || fail "fresh with empty gate exits 0"
grep -q "|gate=|" "$T/stub.log" || fail "fresh with empty gate logs an empty gate"

# --- --resume with --gate-from-plan and no plan names the key ---
setup_case resume-gate-no-plan
reset_stub
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md" --gate-from-plan
[ "$RC" -eq 2 ] || fail "resume gate without plan exits 2"
grep -q "missing key: plan" "$CDIR/stderr.txt" || fail "resume gate without plan names plan"
grep -q "^resume|" "$T/stub.log" && fail "resume gate without plan dispatches nothing"

# --- --gate with --gate-from-plan and --resume is still a usage error ---
setup_case resume-both-gates
reset_stub
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md" --gate true --gate-from-plan
[ "$RC" -eq 2 ] || fail "resume with both gates exits 2"
grep -q "^resume|" "$T/stub.log" && fail "both gates dispatch nothing"

# --- per-slot model ruling reaches delegate run/resume, without journaling it ---
RULING_URL='https://github.com/example/repo/issues/1#issuecomment-1'
setup_case ruling-run
bash "$TKT_STATE" "$S" set model.lane claude-sonnet-5-5 || fail "set Sonnet lane model"
bash "$TKT_STATE" "$S" set ruling.lane "$RULING_URL" || fail "set ruling.lane"
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "ruling run exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -qx "runmodelruling=$RULING_URL" "$T/stub.log" || fail "ruling.lane reaches delegate run"
! grep -Fq "$RULING_URL" "${S%.state}.journal" || fail "ruling.lane writes no journal line"

# --- without ruling.<slot>, Sonnet's delegate refusal reaches the caller ---
setup_case ruling-run-refusal
bash "$TKT_STATE" "$S" set model.lane claude-sonnet-5-5 || fail "set unruled Sonnet lane model"
bash "$TKT_STATE" "$S" set ruling.review "$RULING_URL" || fail "set wrong-slot ruling.review"
reset_stub
run_job --slot lane --template "$T/tmpl-basic.md"
[ "$RC" -eq 2 ] || fail "unruled Sonnet run surfaces refusal (rc=$RC)"
grep -Fq -- '--model-ruling <comment URL>' "$CDIR/stderr.txt" || fail "unruled Sonnet run names the remedy"
! grep -q '^watch|' "$T/stub.log" || fail "refused Sonnet run never watches a job"
[ ! -e "${S%.state}.journal" ] || ! grep -Fq "$RULING_URL" "${S%.state}.journal" || fail "a wrong-slot ruling is not journalled"

# --- a resume forwards the ruling for its slot to delegate resume ---
setup_case ruling-resume
bash "$TKT_STATE" "$S" set ruling.lane "$RULING_URL" || fail "set resume ruling.lane"
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md" --model claude-sonnet-5-5
[ "$RC" -eq 0 ] || fail "ruled Sonnet resume exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -qx "resumemodelruling=$RULING_URL" "$T/stub.log" || fail "ruling.lane reaches delegate resume"

# --- a numbered Verifier slot falls back to ruling.verifier ---
setup_case ruling-verifier-round
bash "$TKT_STATE" "$S" set model.verifier-r2-drift claude-sonnet-5-5 || fail "set Sonnet verifier round model"
bash "$TKT_STATE" "$S" set ruling.verifier "$RULING_URL" || fail "set ruling.verifier"
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot verifier-r2-drift --template "$T/tmpl-basic.md"
[ "$RC" -eq 0 ] || fail "ruling.verifier covers verifier-r2-drift (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -qx "runmodelruling=$RULING_URL" "$T/stub.log" || fail "ruling.verifier reaches delegate run for verifier-r2-drift"

# --- EXTRA quoting the plan Gate warns without refusing the dispatch ---
setup_case extra-quotes-plan-gate
reset_stub
make_record stub-1 DONE none 0 1 0
cat >"$T/plan-extra-gate.md" <<'PLAN'
# Plan

## Files

- `bin/tkt-job`

## Gate

`bash test/run --since synthetic`
PLAN
quote_gate='bash test/run --since synthetic'
printf 'Intentional quote: %s\n' "$quote_gate" >"$T/extra-quotes-gate.md"
printf 'Extra: __EXTRA__\n' >"$T/tmpl-extra-gate.md"
bash "$TKT_STATE" "$S" set plan "$T/plan-extra-gate.md" || fail "set EXTRA warning plan"
bash "$TKT_STATE" "$S" set extra "$T/extra-quotes-gate.md" || fail "set EXTRA quote file"
run_job --slot lane --template "$T/tmpl-extra-gate.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "EXTRA gate quote leaves dispatch status unchanged (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -Fq "tkt-job: warning: EXTRA contains plan Gate command: $quote_gate" "$CDIR/stderr.txt" || fail "EXTRA gate quote warning names the command"
grep -Fq "Intentional quote: $quote_gate" "$CDIR/run/switchyard-502-lane-1.md" || fail "EXTRA gate quote remains in the filled brief"

setup_case extra-does-not-quote-plan-gate
reset_stub
make_record stub-1 DONE none 0 1 0
bash "$TKT_STATE" "$S" set plan "$T/plan-extra-gate.md" || fail "set no-warning plan"
printf 'No quoted command here.\n' >"$T/extra-no-gate.md"
bash "$TKT_STATE" "$S" set extra "$T/extra-no-gate.md" || fail "set non-matching EXTRA file"
run_job --slot lane --template "$T/tmpl-extra-gate.md" --gate-from-plan
[ "$RC" -eq 0 ] || fail "EXTRA without gate quote exits 0"
if grep -Fq 'tkt-job: warning: EXTRA contains plan Gate command:' "$CDIR/stderr.txt"; then
  fail "EXTRA without the plan Gate command does not warn"
fi

# --- build slots refuse gpt-6-luna below :xhigh before any dispatch ---
setup_case lane-luna-medium-refused
reset_stub
cp "$S" "$CDIR/before.state"
run_job --slot lane --template "$T/tmpl-basic.md" --model fiber/codex/gpt-6-luna:medium
[ "$RC" -eq 2 ] || fail "lane luna :medium exits 2 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job PRECONDITION model=fiber/codex/gpt-6-luna:medium build needs fiber/codex/gpt-6-luna:xhigh" "lane luna :medium"
! grep -q . "$T/stub.log" || fail "lane luna :medium starts no job"
cmp -s "$S" "$CDIR/before.state" || fail "lane luna :medium does not change state"

# --- fix slots refuse a bare gpt-6-luna id the same way ---
setup_case fix-luna-bare-refused
reset_stub
cp "$S" "$CDIR/before.state"
export TKT_FIX_DISPATCH=1
run_job --slot fix1 --template "$T/tmpl-basic.md" --model openai/gpt-6-luna
unset TKT_FIX_DISPATCH
[ "$RC" -eq 2 ] || fail "fix1 bare luna exits 2 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job PRECONDITION model=openai/gpt-6-luna build needs openai/gpt-6-luna:xhigh" "fix1 bare luna"
! grep -q . "$T/stub.log" || fail "fix1 bare luna starts no job"
cmp -s "$S" "$CDIR/before.state" || fail "fix1 bare luna does not change state"

# --- build slots dispatch gpt-6-luna at :xhigh ---
setup_case lane-luna-xhigh
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md" --model fiber/codex/gpt-6-luna:xhigh
[ "$RC" -eq 0 ] || fail "lane luna :xhigh dispatches (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q '^run|' "$T/stub.log" || fail "lane luna :xhigh dispatches through delegate"
grep -Fq 'model=fiber/codex/gpt-6-luna:xhigh' "$T/stub.log" || fail "lane luna :xhigh keeps its model"

# --- non-build slots keep :medium on gpt-6-luna ---
setup_case preflight-luna-medium
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot preflight --template "$T/tmpl-basic.md" --model fiber/codex/gpt-6-luna:medium
[ "$RC" -eq 0 ] || fail "preflight luna :medium dispatches (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q '^run|' "$T/stub.log" || fail "preflight luna :medium dispatches through delegate"
grep -Fq 'model=fiber/codex/gpt-6-luna:medium' "$T/stub.log" || fail "preflight luna :medium keeps its model"

# --- a yard-labelled issue refuses before fresh dispatch or resume -----------
setup_case yard-issue-dispatch
reset_stub
printf '{"labels":[{"name":"yard"}]}\n' >"$T/issue-labels.json"
run_job --slot lane --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 2 ] || fail "yard-labelled dispatch exits 2 (rc=$RC)"
[ "$(first_line)" = "TKT tkt-job REFUSED reason=yard issue=502" ] || fail "yard-labelled dispatch verdict: $(first_line)"
! grep -q '^run|' "$T/stub.log" || fail "yard-labelled dispatch starts no delegate job"
[ "$(grep -c '^gh|issue view 502 --repo switchyard --json labels$' "$T/gh.log")" -eq 1 ] || fail "yard-labelled dispatch reads issue labels once"

setup_case yard-issue-resume
reset_stub
printf '{"labels":[{"name":"yard"}]}\n' >"$T/issue-labels.json"
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 2 ] || fail "yard-labelled resume exits 2 (rc=$RC)"
[ "$(first_line)" = "TKT tkt-job REFUSED reason=yard issue=502" ] || fail "yard-labelled resume verdict: $(first_line)"
! grep -q '^resume|' "$T/stub.log" || fail "yard-labelled resume starts no delegate job"
[ -z "$(bash "$TKT_STATE" "$S" get job.lane 2>/dev/null)" ] || fail "yard-labelled resume stores no job id"

# --- label read and parse failures fail closed before any delegate call -------
setup_case yard-labels-unreadable
reset_stub
touch "$T/labels-read-fail"
run_job --slot lane --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 2 ] || fail "unreadable issue labels exits 2 (rc=$RC)"
[ "$(first_line)" = "TKT tkt-job REFUSED reason=yard-labels-unreadable issue=502" ] || fail "unreadable labels verdict: $(first_line)"
! grep -q '^run|' "$T/stub.log" || fail "unreadable labels starts no delegate job"

setup_case yard-labels-malformed
reset_stub
printf '{not-json\n' >"$T/issue-labels.json"
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 2 ] || fail "malformed issue labels exits 2 (rc=$RC)"
[ "$(first_line)" = "TKT tkt-job REFUSED reason=yard-labels-unreadable issue=502" ] || fail "malformed labels verdict: $(first_line)"
! grep -q '^resume|' "$T/stub.log" || fail "malformed labels starts no delegate resume"

# --- the yard-off marker refuses fresh dispatch before any delegate run -------
setup_case yard-off-dispatch
reset_stub
printf 'off\n' >"$T/yard-off-marker"
run_job --slot lane --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 2 ] || fail "yard-off dispatch exits 2 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(first_line)" = "TKT tkt-job REFUSED reason=yard-off repo=switchyard" ] || fail "yard-off dispatch verdict: $(first_line)"
! grep -q '^run|' "$T/stub.log" || fail "yard-off dispatch starts no delegate job"
! grep -q 'tkt-job dispatch' "$CDIR/tkt.journal" 2>/dev/null || fail "yard-off dispatch journals no dispatch"
[ "$(grep -c '^gh|api repos/switchyard/labels/yard-off$' "$T/gh.log")" -eq 1 ] || fail "yard-off dispatch reads the marker once: $(cat "$T/gh.log" 2>/dev/null)"

# --- the yard-off marker refuses resume before any delegate resume -----------
setup_case yard-off-resume
reset_stub
printf 'off\n' >"$T/yard-off-marker"
run_job --slot lane --resume old-9 --prompt "$T/resume-prompt.md"
[ "$RC" -eq 2 ] || fail "yard-off resume exits 2 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(first_line)" = "TKT tkt-job REFUSED reason=yard-off repo=switchyard" ] || fail "yard-off resume verdict: $(first_line)"
! grep -q '^resume|' "$T/stub.log" || fail "yard-off resume starts no delegate resume"
[ -z "$(bash "$TKT_STATE" "$S" get job.lane 2>/dev/null)" ] || fail "yard-off resume stores no job id"

# --- an unreadable marker refuses fresh dispatch the same way ----------------
setup_case yard-off-unreadable
reset_stub
printf 'unreadable\n' >"$T/yard-off-marker"
run_job --slot lane --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 2 ] || fail "yard-off unreadable exits 2 (rc=$RC)"
[ "$(first_line)" = "TKT tkt-job REFUSED reason=yard-off-unreadable repo=switchyard" ] || fail "yard-off unreadable verdict: $(first_line)"
grep -Fq 'gh: API error (HTTP 500)' "$CDIR/stderr.txt" || fail "yard-off unreadable names the gh error: $(cat "$CDIR/stderr.txt")"
! grep -q '^run|' "$T/stub.log" || fail "yard-off unreadable starts no delegate job"

# --- a repo without the marker (HTTP 404, on) dispatches as before -----------
# Every dispatch case above also runs on this default; this one pins it.
setup_case yard-off-on
reset_stub
make_record stub-1 DONE none 0 1 0
run_job --slot lane --template "$T/tmpl-basic.md" --model test-model
[ "$RC" -eq 0 ] || fail "yard-off on dispatches (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q '^run|' "$T/stub.log" || fail "yard-off on dispatches through delegate"
[ "$(grep -c '^gh|api repos/switchyard/labels/yard-off$' "$T/gh.log")" -eq 1 ] || fail "yard-off on reads the marker once"

# --- --no-wait (#2636): a running job returns WAITING; a rerun watches it ---
setup_case no-wait
reset_stub
run_job --slot lane --template "$T/tmpl-basic.md" --model test-model --no-wait
[ "$RC" -eq 6 ] || fail "no-wait exits 6 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$OUT" = "TKT tkt-job WAITING job=stub-1 slot=lane" ] || fail "no-wait verdict: $OUT"
! grep -q '^watch|' "$T/stub.log" || fail "no-wait does not watch the job"
[ "$(bash "$TKT_STATE" "$S" get job.lane)" = stub-1 ] || fail "no-wait stores the job id"
make_record stub-1 DONE none 0 1 0
mkdir -p "$STUB_JOBSDIR" && cp "$T/records/stub-1.json" "$STUB_JOBSDIR/stub-1.json"
run_job --slot lane --template "$T/tmpl-basic.md" --model test-model --no-wait
[ "$RC" -eq 0 ] || fail "no-wait rerun digests the job (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-job DONE id=stub-1 *" "no-wait rerun"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 1 ] || fail "no-wait rerun dispatches no second job"

echo "tkt-job: all cases passed"
