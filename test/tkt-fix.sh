#!/usr/bin/env bash
# Tests for bin/tkt-fix: one review-loop fix round.
# Stubs tkt-job, gh-ci and review-pr on a temp TKT_BIN; symlinks there reach
# the real tkt-state and lib/. tkt-gate is a wrapper stub: with gatemode set
# to 2, the next --checks-only call fakes an UNKNOWN exit 2; every other call
# execs the real tkt-gate. The stub tkt-job makes the fix
# commit itself in the worktree (like a real job), so the drift check at
# tkt-fix start sees a clean entry. A stub gh serves the worktree HEAD for
# the gate's PR-head check. Real git on throwaway repos with a bare origin,
# so the push step runs for real. HOME and TMPDIR point at temp dirs;
# nothing reads the real $HOME/.agents and no test touches the network.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TKT="$SCRIPT_DIR/../bin/tkt-fix"
TKT_VERIFY="$SCRIPT_DIR/../bin/tkt-verify"
REAL_BIN="$SCRIPT_DIR/../bin"
TKT_STATE="$REAL_BIN/tkt-state"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-tkt-fix.XXXXXX")"
T="$(cd "$T" && pwd)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/tmp" "$T/bin" "$T/cases"
export HOME="$T/home" TMPDIR="$T/tmp" XDG_CACHE_HOME="$T/cache" TKT_BIN="$T/bin"
export PATH="$T/bin:$PATH" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset TKT_FIX_DISPATCH
# The model-id check reads TKT_MODELS_FILE; the fixture is the real table
# plus the fake ids the cases below store. tkt-fix reads the real table
# itself, so unknown-model stays refused by its delegate model-check.
jq '.models["fix-model"] = {"label": "Fix model", "backend": "test"}
  | .models["verify-model"] = {"label": "Verify model", "backend": "test"}
  | .models["unknown-model"] = {"label": "Unknown model", "backend": "test"}
  | .models["claude/claude-sonnet-5-5"] = {"label": "Claude Sonnet 5.5 (claude)", "backend": "test"}' \
  "$SCRIPT_DIR/../delegate/config/models.json" >"$T/models.json" \
  || fail "fixture models table build failed"
export TKT_MODELS_FILE="$T/models.json"

REAL_GIT="$(command -v git)"
cat >"$T/bin/git" <<EOF
#!/usr/bin/env bash
if [ -e "$T/log-git-pushes" ]; then
  for arg in "\$@"; do
    if [ "\$arg" = push ]; then
      printf '%s\\n' "\$*" >>"$T/git-pushes.log"
      printf 'git-push\\n' >>"$T/handoff-order.log"
      break
    fi
  done
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$T/bin/git"

ln -s "$REAL_BIN/plan-gate" "$T/bin/plan-gate" || fail "symlink plan-gate"
printf '0' >"$T/gatemode"
cat >"$T/bin/tkt-gate" <<EOF
#!/usr/bin/env bash
printf 'tkt-gate|%s\\n' "\$*" >>"$T/calls.log"
if [[ " \$* " == *" --expect-head "* && " \$* " != *" --checks-only "* ]] && [ -r "$T/collect-gate-mode" ]; then
  case "\$(cat "$T/collect-gate-mode")" in
    pass) printf 'TKT tkt-gate PASS head=%s log=%s\\n' "\$(cat "$T/collect-gate-head")" "$T/collect-gate.log"; exit 0 ;;
    fail) printf 'TKT tkt-gate FAIL rc=9 log=%s\\n' "$T/collect-gate.log"; exit 1 ;;
    retry) printf 'TKT tkt-gate RETRY rc=75 log=%s\\n' "$T/collect-gate.log"; exit 75 ;;
  esac
fi
if [[ " \$* " == *" --checks-only "* ]] && [ "\$(cat "$T/gatemode")" = "2" ]; then
  printf '0' >"$T/gatemode"
  printf 'TKT tkt-gate UNKNOWN check fixture\\n'
  exit 2
fi
exec "$REAL_BIN/tkt-gate" "\$@"
EOF
chmod +x "$T/bin/tkt-gate"
ln -s "$REAL_BIN/fill-brief" "$T/bin/fill-brief" || fail "symlink fill-brief"
ln -s "$REAL_BIN/tkt-state" "$T/bin/tkt-state" || fail "symlink tkt-state"
# Direct fixture writes for provenance keys edit the state file, not tkt-state.
cat >"$T/bin/tkt-state-fixture" <<'EOF'
#!/usr/bin/env bash
if [ "${2:-}" = set ]; then
  case "${3:-}" in
    head|round|grant.*|fix_round.*|verify.*|job.*)
      state="$1"; key="$3"; value="${4-}"
      tmp="$(mktemp "$(dirname "$state")/.fixture-state.XXXXXX")" || exit 2
      if [ -f "$state" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
          case "$line" in "$key"=*) continue ;; esac
          printf '%s\n' "$line" >>"$tmp"
        done <"$state"
      fi
      printf '%s=%s\n' "$key" "$value" >>"$tmp"
      mv "$tmp" "$state"
      exit 0
      ;;
  esac
fi
exec "$REAL_TKT_STATE" "$@"
EOF
chmod +x "$T/bin/tkt-state-fixture"
export REAL_TKT_STATE="$REAL_BIN/tkt-state"
TKT_STATE="$T/bin/tkt-state-fixture"
ln -s "$REAL_BIN/tkt-fix" "$T/bin/tkt-fix" || fail "symlink tkt-fix"
ln -s "$REAL_BIN/lib" "$T/bin/lib" || fail "symlink lib"

# Stub tkt-job: $T/jobmode holds done (commit fix.txt with "fixed-<n>", a
# per-call counter, exit 0), pushed (exit 0, no commit: the job pushed
# itself), no-commits (exit 1), evil (commit evil.txt, exit 0), ask (exit 1),
# partial (commit fix.txt with "partial", exit 1), brief-lint (named refusal),
# or unknown (exit 3). Records job.<slot>=j1 in state at dispatch, like the real tkt-job.
# Logs its full argument list for slot assertions.
printf 'done' >"$T/jobmode"
printf '0' >"$T/jobcount"
cat >"$T/bin/tkt-job" <<EOF
#!/usr/bin/env bash
printf 'job|%s|fix-dispatch=%s\n' "\$*" "\${TKT_FIX_DISPATCH:-unset}" >>"$T/calls.log"
state="\$1"
prompt_file=""; previous=""; template_file=""; extra_file=""
for a in "\$@"; do
  case "\$a" in FINDINGS=@*) cp "\${a#FINDINGS=@}" "$T/job-findings.md" || exit 2;; esac
  [ "\$previous" != "--prompt" ] || prompt_file="\$a"
  [ "\$previous" != "--template" ] || template_file="\$a"
  case "\$a" in EXTRA=@*) extra_file="\${a#EXTRA=@}";; esac
  previous="\$a"
done
[ -z "\$prompt_file" ] || cp "\$prompt_file" "$T/job-prompt.md" || exit 2
if [ "\$(cat "$T/jobmode")" = handoff ] || [ "\$(cat "$T/jobmode")" = body-write-fail ] || [ "\$(cat "$T/jobmode")" = write-body-anyway ]; then
  if [ -z "\$extra_file" ]; then
    state_extra="\$("$TKT_STATE" "\$state" get extra 2>/dev/null || true)"
    case "\$state_extra" in
      @*) extra_file="\${state_extra#@}";;
      *) printf '%s' "\$state_extra" >"$T/job-state-extra"; extra_file="$T/job-state-extra";;
    esac
  fi
  [ -r "\$template_file" ] && [ -r "\$extra_file" ] || { echo 'missing fixture template or EXTRA file' >&2; exit 2; }
  "$T/bin/fill-brief" --out "$T/job-prompt.md" "\$template_file" "EXTRA=@\$extra_file" >/dev/null || exit 2
  body_file="\$(sed -n 's/^Write the full new PR body to: \`\\(.*\\)\`$/\\1/p' "$T/job-prompt.md" | head -n 1)"
  if [ -n "\$body_file" ]; then
    mkdir -p "\$(dirname "\$body_file")"
    top=Users
    raw_home_path="/\$top/somebody/x"
    printf 'Full replacement body\\nHost path: %s\\n' "\$raw_home_path" >"\$body_file"
    printf '%s' "\$raw_home_path" >"$T/raw-home-path"
  fi
fi
state="\$1"
slot=""; jobid="j1"; prev=""; gate_arg=""; gate_from_plan=0
for a in "\$@"; do
  if [ "\$prev" = "--slot" ]; then slot="\$a"; fi
  if [ "\$prev" = "--resume" ]; then jobid="\$a"; fi
  if [ "\$prev" = "--gate" ]; then gate_arg="\$a"; fi
  if [ "\$a" = "--gate-from-plan" ]; then gate_from_plan=1; fi
  prev="\$a"
done
watch_only=1
for a in "\$@"; do
  case "\$a" in --template|--brief|--model|--resume|--prompt|--gate|--gate-from-plan) watch_only=0;; esac
done
if [ "\$watch_only" -eq 1 ] && [[ " \$* " == *" --expect-commits "* ]]; then
  jobid="\$($TKT_STATE "\$state" get "job.\$slot")"
  record="\$(bash "$REAL_BIN/job-record" "\$jobid" 2>/dev/null || true)"
  [ -n "\$record" ] && [ -r "\$record" ] || { echo "missing fixture record for \$jobid" >&2; exit 2; }
  job_status="\$(jq -r '.result.status // .status // ""' "\$record")"
  commits="\$(jq -r '.result.changeSet.newCommits // [] | length' "\$record")"
  head_after="\$(jq -r '.result.changeSet.headAfter // ""' "\$record")"
  gate_exit="\$(jq -r '.result.gateResult | if . == null then "none" elif .exitCode != null then (.exitCode | tostring) elif .passed == true then "0" else "1" end' "\$record")"
  gate_word=none; [ "\$gate_exit" = none ] || gate_word=PASS
  if [ "\$(cat "$T/jobmode")" = gate-retry ]; then
    # Like the real tkt-job when its fix-gate rerun gets tkt-gate RETRY.
    echo "TKT tkt-job GATE-REFUSED rc=75 gatelog=x log=x"
    echo "gateRetry=retry log=x"
    exit 1
  fi
  if [ "\$(cat "$T/jobmode")" = remote-refused ]; then
    wt="\$("$TKT_STATE" "\$state" get worktree)"
    origin_dir="\$(cd "\$wt/../origin.git" 2>/dev/null && pwd)"
    [ -n "\$origin_dir" ] || { echo 'cannot resolve fixture origin' >&2; exit 2; }
    printf 'ORIGIN:%s:refs/heads/tkt-529' "\$origin_dir" >"$T/prhead"
    echo "TKT tkt-job GATE-REFUSED rc=75 gatelog=x log=x"
    exit 1
  fi
  if [ "\$job_status" = DONE_WITH_CONCERNS ] && [ "\$gate_exit" != none ] && [ "\$gate_exit" != 0 ] \\
    && [ -r "$T/collect-gate-mode" ]; then
    remote_head="\$(git -C "\$wt" rev-parse --verify "origin/\$("$TKT_STATE" "\$state" get branch)" 2>/dev/null || true)"
    if [ "\$remote_head" != "\$head_after" ]; then
      echo "TKT tkt-job GATE-RETRY-PENDING id=\$jobid"; exit 1
    fi
    gate_rc=0
    "\${TKT_BIN:-$T/bin}/tkt-gate" "\$state" --expect-head "\$head_after" >/dev/null || gate_rc=\$?
    if [ "\$gate_rc" = 0 ]; then echo "TKT tkt-job CONCERNS id=\$jobid gate=PASS log=x"; else echo "TKT tkt-job GATE-FAIL rc=\$gate_rc gatelog=x log=x"; fi
    echo "gateRetry=exit=\$gate_rc log=x"
    exit 1
  fi
  if [ "\$job_status" = DONE ] && [ "\$commits" = 0 ]; then
    echo "TKT tkt-job NO-COMMITS id=\$jobid gate=\$gate_word log=x"
    exit 1
  fi
  if [ "\$job_status" = DONE ]; then
    echo "TKT tkt-job DONE id=\$jobid head=\$head_after commits=\$commits gate=\$gate_word log=x"
    exit 0
  fi
  echo "TKT tkt-job UNKNOWN id=\$jobid status=\$job_status log=x"
  exit 3
fi
if [ -r "$T/job-credit-mode" ] && { [ "\$(cat "$T/job-credit-mode")" = earlier-chain ] || [ "\$(cat "$T/job-credit-mode")" = chain-own-row ]; }; then
  stored_jobid=j1
  jobid=j2
else
  stored_jobid="\$jobid"
fi
# Like the real tkt-job, a precondition refusal exits 2 before it records a job.
if [ "\$(cat "$T/jobmode")" = precondition ]; then
  echo "TKT tkt-job PRECONDITION model=fix-model build needs fix-model:xhigh"
  exit 2
fi
# Like the real tkt-job, a state write failing after dispatch exits 4 with the
# job started but its id not recorded.
if [ "\$(cat "$T/jobmode")" = dispatch-unrecorded ]; then
  echo "TKT tkt-job DISPATCH-UNRECORDED id=\$jobid slot=\$slot"
  exit 4
fi
[ -n "\$slot" ] && "$TKT_STATE" "\$state" set "job.\$slot" "\$stored_jobid" >/dev/null
wt="\$("$TKT_STATE" "\$state" get worktree)"
commit_as_job() {
  printf '%s' "\$2" >"\$wt/\$1"
  git -C "\$wt" add "\$1"
  git -C "\$wt" -c user.email=t@t -c user.name=t commit -qm "fix: \$1"
}
if [ "\$(cat "$T/jobmode")" = wrapper-death ]; then
  before="\$("$TKT_STATE" "\$state" get head)"
  "$TKT_STATE" "\$state" journal "tkt-job dispatch slot=\$slot id=\$jobid" >/dev/null
  kill -KILL "\$PPID"
  IFS= read -r -t 30 wrapper_release < "$T/wrapper-release" || exit 2
  commit_as_job fix.txt "finished-after-wrapper-death"
  after="\$(git -C "\$wt" rev-parse HEAD)"
  mkdir -p "\$TMPDIR/delegate-jobs"
  jq -n --arg before "\$before" --arg after "\$after" --arg cwd "\$wt" \\
    '{status:"DONE",result:{status:"DONE",text:"Final report: gate PASS",changeSet:{headBefore:\$before,headAfter:\$after,newCommits:[\$after],uncommittedFiles:[],filesChanged:["fix.txt"],diffstat:"1 file changed",dirtyAfter:false},concerns:null},supervisorPid:1,startedAtMs:1700000000000,endedAtMs:1700000001000,caller:"test",callerPid:1,callerCommand:"test",callerCwd:\$cwd,resume:{model:"fix-model",backend:"test",cwd:\$cwd,sessionId:"test-session",gate:"true",toolIdleMs:7200000,idleMs:null,wallMs:null,addDirs:[]}}' \\
    >"\$TMPDIR/delegate-jobs/\$jobid.json"
  printf 'finished\n' >"$T/wrapper-finished"
  exit 0
fi
case "\$(cat "$T/jobmode")" in
  brief-lint)
    echo "TKT tkt-job BRIEF-LINT brief-lint: $T/fix-brief.md:4: refused token --no-verify: quoted finding --no-verify"
    echo "brief-lint: $T/fix-brief.md:4: refused token --no-verify: quoted finding --no-verify" >&2
    exit 1;;
  handoff|body-write-fail)
    commit_as_job fix.txt "fix committed without pushing"
    echo "TKT tkt-job DONE id=j1 head=h commits=1 gate=PASS log=x";;
  write-body-anyway)
    body_file="\$(cat "$T/write-body-file")"
    [ -n "\$body_file" ] || exit 2
    printf 'Unauthorized replacement body\n' >"\$body_file"
    commit_as_job fix.txt "fix committed without pushing"
    echo "TKT tkt-job DONE id=j1 head=h commits=1 gate=PASS log=x";;
  done|stray-run)
    n="\$((\$(cat "$T/jobcount") + 1))"
    printf '%s' "\$n" >"$T/jobcount"
    if [ "\$(cat "$T/jobmode")" = stray-run ]; then
      run_dir="\$("$TKT_STATE" "\$state" get run)"
      mkdir -p "\$wt/run"
      printf 'fix scratch log\n' >"\$wt/run/fix.log"
      (cd "\$wt" && DELEGATE_JOB_ID=fix-job-77 bash "$REAL_BIN/lib/tkt-stray-run.sh" "\$state" "\$run_dir") || exit 2
    fi
    commit_as_job fix.txt "fixed-\$n"
    echo "TKT tkt-job DONE id=j1 head=h commits=1 gate=PASS log=x";;
  gate-fail)
    n="\$((\$(cat "$T/jobcount") + 1))"
    printf '%s' "\$n" >"$T/jobcount"
    commit_as_job fix.txt "gate-failed-\$n"
    "$TKT_STATE" "\$state" journal "tkt-job dispatch slot=\$slot id=j1" >/dev/null
    "$TKT_STATE" "\$state" journal "tkt-job GATE-FAIL rc=1 gatelog=x" >/dev/null
    echo "TKT tkt-job GATE-FAIL rc=1 gatelog=x"
    exit 1;;
  stalled)
    commit_as_job fix.txt "stalled"
    echo "TKT tkt-job NEEDS_CONTEXT id=j1 log=x"
    exit 1;;
  pushed) echo "TKT tkt-job DONE id=j1 head=h commits=1 gate=PASS log=x";;
  no-commits)
    echo "TKT tkt-job NO-COMMITS id=j1 gate=PASS log=x"
    exit 1;;
  evil) commit_as_job evil.txt "outside"; echo "TKT tkt-job DONE id=j1 head=h commits=1 gate=PASS log=x";;
  stop-list)
    mkdir -p "\$wt/docs"
    printf 'outside' >"\$wt/docs/outside.md"
    git -C "\$wt" add docs/outside.md
    git -C "\$wt" -c user.email=t@t -c user.name=t commit -qm "fix: docs/outside.md"
    echo "TKT tkt-job DONE id=j1 head=h commits=1 gate=PASS log=x";;
  ask)
    echo "TKT tkt-job ASK id=j1 log=x"
    echo "which design rules the retry?"
    exit 1;;
  partial)
    commit_as_job fix.txt "partial"
    # Like the real tkt-job: the concerns file is saved and keyed by slot.
    cf="\$("$TKT_STATE" "\$state" get run)/switchyard-529-concerns-\$slot.md"
    printf 'fix job is unsure about X\n' >"\$cf"
    "$TKT_STATE" "\$state" set "concerns.\$slot" "\$cf" >/dev/null
    echo "TKT tkt-job CONCERNS id=j1 log=x"
    exit 1;;
  unknown)
    echo "TKT tkt-job UNKNOWN id=j1 log=x"
    exit 3;;
  stale-resume)
    echo "delegate resume j1: unknown job j1 (record missing)" >&2
    exit 2;;
  backend-refusal)
    echo 'cannot resume j9: model requested-model uses backend "anthropic", but stored-model ran on backend "openai"' >&2
    exit 2;;
  stderr-only)
    echo 'tkt-job refused: missing required context' >&2
    exit 3;;
  no-output) exit 3;;
esac
if [ -r "$T/job-credit-mode" ]; then
  credit_mode="\$(cat "$T/job-credit-mode")"
  head_after="\$(git -C "\$wt" rev-parse HEAD)"
  exit_code=0; passed=true; refused=false; dirty=false; error=""
  case "\$credit_mode" in
    killed) passed=false; error='gate killed after timeout at 600s' ;;
    exit) exit_code=1 ;;
    head) head_after="\$(git -C "\$wt" rev-parse HEAD^)" ;;
    dirty) dirty=true ;;
    refused) refused=true ;;
  esac
  if [ "\$credit_mode" != no-journal ]; then
    recorded_cmd="\$gate_arg"
    if [ "\$gate_from_plan" = 1 ]; then
      plan_path="\$("$TKT_STATE" "\$state" get plan)"
      recorded_cmd="\$("$T/bin/plan-gate" "\$plan_path")"
    fi
    env_value="\$("$TKT_STATE" "\$state" get env 2>/dev/null || true)"
    cmd64="\$(printf '%s' "\$recorded_cmd" | jq -Rrs '@base64')"
    env64="\$(printf '%s' "\$env_value" | jq -Rrs '@base64')"
    journal_jobid="\$jobid"
    if [ "\$credit_mode" = earlier-chain ]; then journal_jobid=j1; fi
    if [ "\$credit_mode" = chain-own-row ]; then
      "$TKT_STATE" "\$state" journal "tkt-job gate slot=\$slot job=j1 cmd64=\$cmd64 env64=\$env64" >/dev/null
    fi
    "$TKT_STATE" "\$state" journal "tkt-job gate slot=\$slot job=\$journal_jobid cmd64=\$cmd64 env64=\$env64" >/dev/null
  fi
  mkdir -p "$TMPDIR/delegate-jobs"
  jq -n --arg head "\$head_after" --arg error "\$error" --argjson exit "\$exit_code" \\
    --argjson passed "\$passed" --argjson refused "\$refused" --argjson dirty "\$dirty" \\
    '{status:"DONE",result:{status:"DONE",gateResult:({command:"bash gate.sh",exitCode:\$exit,passed:\$passed,outputTail:"ok"} + (if \$refused then {refused:true} else {} end) + (if \$error == "" then {} else {error:\$error} end)),changeSet:{headAfter:\$head,dirtyAfter:\$dirty}}}' \\
    >"$TMPDIR/delegate-jobs/\$jobid.json"
  if [ "\$credit_mode" = earlier-chain ]; then
    # A resume outside tkt-job changed the gate and journaled no row for j2.
    jq '. + {resume:{gate:"cargo test -p x"}}' "$TMPDIR/delegate-jobs/\$jobid.json" >"$TMPDIR/delegate-jobs/\$jobid.json.tmp" \
      && mv "$TMPDIR/delegate-jobs/\$jobid.json.tmp" "$TMPDIR/delegate-jobs/\$jobid.json"
  fi
  if [ "\$credit_mode" = earlier-chain ] || [ "\$credit_mode" = chain-own-row ]; then
    jq -n --arg next "\$jobid" '{supersededBy:\$next}' >"$TMPDIR/delegate-jobs/j1.json"
  fi
fi
exit 0
EOF
chmod +x "$T/bin/tkt-job"
cp "$T/bin/tkt-job" "$T/tkt-job-stub"

# Stub gh-ci: $T/cimode holds the wait exit (0, 1 or 2); $T/ciout holds stdout.
printf '0' >"$T/cimode"
: >"$T/ciout"
cat >"$T/bin/gh-ci" <<EOF
#!/usr/bin/env bash
printf 'gh-ci|%s\n' "\$*" >>"$T/calls.log"
if [ "\${1:-}" = "wait" ]; then cat "$T/ciout"; exit "\$(cat "$T/cimode")"; fi
exit 0
EOF
chmod +x "$T/bin/gh-ci"

# Stub review-pr: $T/vermode holds ok (FIX-OK), incomplete or history outputs.
printf 'ok' >"$T/vermode"
printf 'ok' >"$T/collectmode"
printf '0' >"$T/verify-count"
cat >"$T/bin/review-pr" <<EOF
#!/usr/bin/env bash
printf 'review-pr|%s\n' "\$*" >>"$T/calls.log"
verify_file=""; previous=""; context_files=(); model=""; model_ruling=""; since=""; head=""
for arg in "\$@"; do
  if [ "\$previous" = "--verify" ]; then verify_file="\$arg"; fi
  if [ "\$previous" = "--context" ]; then context_files+=("\$arg"); fi
  if [ "\$previous" = "--model" ]; then model="\$arg"; fi
  if [ "\$previous" = "--model-ruling" ]; then model_ruling="\$arg"; fi
  if [ "\$previous" = "--since" ]; then since="\$arg"; fi
  if [ "\$previous" = "--head" ]; then head="\$arg"; fi
  previous="\$arg"
done
# want-since (set by a case): review-pr refuses any run whose --since is not
# the named base, as it does after a later FIX-OK verify exists.
if [ "\${1:-}" = run ] && [ -s "$T/want-since" ] && [ "\$since" != "\$(cat "$T/want-since")" ]; then
  echo "review-pr: a later FIX-OK verify already exists; pass --since \$(cat "$T/want-since")" >&2
  exit 2
fi
# An empty repair diff (--since at the head) is refused, as review-pr does, when a case sets empty-diff-refuse.
if [ "\${1:-}" = run ] && [ -s "$T/empty-diff-refuse" ] && [ -n "\$since" ] && [ "\$since" = "\$head" ]; then
  echo 'review-pr: verify has an empty repair diff and an unrefuted finding' >&2
  exit 1
fi
if [ "\$model" = "claude-sonnet-5-5" ] && [ -z "\$model_ruling" ]; then
  echo 'delegate: claude-sonnet-5-5 is not in the allowed pool; pass --model-ruling <comment URL>' >&2
  exit 2
fi
if [ "\${1:-}" = run ] && [ "\$(cat "$T/vermode")" = nostart ]; then
  echo 'review-pr: unknown model fixture; no verify job started' >&2
  exit 2
fi
if [ "\${1:-}" = "collect" ]; then
  case "\$(cat "$T/collectmode")" in
    ok) printf 'FIX-OK. Every finding in the verify file is fixed at HEAD.\\n';;
    incomplete) printf 'FIX-INCOMPLETE. One finding remains.\\nP1 open finding\\n';;
    *) printf 'BAD-VERDICT verify FIX-OKAY\\n'; exit 1;;
  esac
  exit 0
fi
if [ -n "\$verify_file" ]; then
  n="\$((\$(cat "$T/verify-count") + 1))"
  printf '%s' "\$n" >"$T/verify-count"
  cp "\$verify_file" "$T/verify-input-\$n.md"
  for context_file in "\${context_files[@]}"; do
    cp "\$context_file" "$T/verify-context-\$n-\$(basename "\$context_file")"
  done
  job_id="verify-job-\$n"
  mkdir -p "\${TMPDIR:-/tmp}/review-pr"
  printf 'role=verify\\n' >"\${TMPDIR:-/tmp}/review-pr/\$job_id"
  printf 'verify %s\\n' "\$job_id"
fi
case "\$(cat "$T/vermode")" in
  ok|history-two) printf 'FIX-OK\n';;
  punct) printf 'FIX-OK. Every finding in the verify file is fixed at HEAD.\n';;
  bad) printf 'BAD-VERDICT verify FIX-OKAY\n'; exit 1;;
  ruling)
    printf 'FIX-INCOMPLETE round=1\nP1 fix.txt:1 — a\n';;
  p3-incomplete) printf 'FIX-INCOMPLETE round=1\nP3 fix.txt:3 — non-blocking finding\n';;
  p2-incomplete) printf 'FIX-INCOMPLETE round=1\nP3 fix.txt:3 — non-blocking finding\nP2 fix.txt:2 — blocking finding\n';;
  p2-fixed-p3-incomplete) printf 'FIX-INCOMPLETE round=1\n## Fixed\nP2 fix.txt:2: fixed.\n## Open\nP2 fix.txt:4: fixed.\nP3 fix.txt:3 — non-blocking finding\n';;
  p2-fixed-trailing-p3-incomplete) printf 'FIX-INCOMPLETE round=1\nP2 x.sh:1 — thing: fixed.   \nP3 fix.txt:3 — non-blocking finding\n';;
  p2-open-trailing-incomplete) printf 'FIX-INCOMPLETE round=1\nP2 x.sh:1 — thing   \n';;
  p1-not-judged-incomplete) printf 'FIX-INCOMPLETE round=1\n## Fixed\nP2 fix.txt:2: fixed.\n## Not judged\nP1 fix.txt:1 — not judged\nP3 fix.txt:3 — non-blocking finding\n';;
  p0-p3-incomplete) printf 'FIX-INCOMPLETE round=1\nP0 fix.txt:0 — critical finding\nP3 fix.txt:3 — non-blocking finding\n';;
  p0-only-incomplete) printf 'FIX-INCOMPLETE round=1\nP0 fix.txt:0 — critical finding\n';;
  bullet-incomplete) printf 'FIX-INCOMPLETE round=1\n- **P3 fix.txt:3 — non-blocking finding.**\n';;
  incomplete)
    printf 'FIX-INCOMPLETE round=2\nP1 open finding in fix.txt\nP2 second finding\n';;
  p2-only-incomplete)
    printf 'FIX-INCOMPLETE round=2\nP2 fix.txt:2 — one open finding\n';;
  history-one)
    printf 'FIX-INCOMPLETE round=1\nP1 finding raised in round 1\n';;
esac
exit 0
EOF
chmod +x "$T/bin/review-pr"

# Stub delegate: model-check refuses the id unknown-model the way delegate
# does (exit 2) and accepts every other id; calls go to model-check.log.
cat >"$T/delegate-stub" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/model-check.log"
case "\${1:-}" in
  model-check)
    if [ "\${2:-}" = unknown-model ]; then
      echo 'unknown model unknown-model; valid models: verify-model' >&2
      exit 2
    fi
    exit 0 ;;
esac
echo "stub delegate: unexpected \$*" >&2
exit 2
EOF
chmod +x "$T/delegate-stub"
cp "$T/delegate-stub" "$T/bin/delegate"

# Stub gh: $T/prhead holds WT:<dir> (serve that worktree's HEAD) or
# ORIGIN:<gitdir>:<ref> (serve that ref, tracking pushes) for the PR-head
# drift checks in tkt-fix and the gate.
cat >"$T/bin/gh" <<EOF
#!/usr/bin/env bash
printf 'gh|%s\n' "\$*" >>"$T/calls.log"
if [ "\${1:-}" = issue ] && [ "\${2:-}" = view ] && [[ " \$* " == *" --json labels "* ]]; then
  printf '{"labels":[]}\n'
  exit 0
fi
case " \$* " in *" api repos/"*"/labels/yard-off "*) echo "gh: Not Found (HTTP 404)" >&2; exit 1;; *" pr list "*)
  cat "$T/prlist"
  exit "\$(cat "$T/prlistrc")";;
  *" pr edit "*)
  body_file=""; previous=""
  for arg in "\$@"; do
    [ "\$previous" != "--body-file" ] || body_file="\$arg"
    previous="\$arg"
  done
  [ -n "\$body_file" ] || { echo 'missing --body-file' >&2; exit 2; }
  printf 'gh-pr-edit\\n' >>"$T/handoff-order.log"
  if [ -e "$T/gh-edit-fail" ]; then echo 'fake gh: edit failed' >&2; exit 1; fi
  cp "\$body_file" "$T/published-pr-body" || exit 2
  exit 0;;
  *" api repos/"*"/issues/comments/"*)
  comment_id="\${2##*/}"
  [ -r "$T/comment-\$comment_id.json" ] || exit 1
  cat "$T/comment-\$comment_id.json"
  exit 0;;
  *" repos/"*"/issues/"*"/comments"*)
  if [ -r "$T/pr-comments.json" ]; then cat "$T/pr-comments.json"; fi
  exit 0;;
  *" headRefOid "*)
  content="\$(cat "$T/prhead")"
  case "\$content" in
    WT:*) head_value="\$(git -C "\${content#WT:}" rev-parse HEAD)";;
    ORIGIN:*) rest="\${content#ORIGIN:}"; head_value="\$(git --git-dir="\${rest%:*}" rev-parse --verify "\${rest##*:}")";;
    *) head_value="\$content";;
  esac
  if [[ " \$* " == *" --jq .headRefOid "* ]]; then printf '%s\n' "\$head_value";
  else printf '{"headRefOid":"%s"}\n' "\$head_value"; fi;;
esac
exit 0
EOF
chmod +x "$T/bin/gh"
cp "$T/bin/gh" "$T/gh-original"
cat >"$T/bin/file-claim" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FILE_CLAIM_CALLS"
case " $* " in
  *' --diff '*)
    printf 'OVERLAP fix.txt lane:fiber-999\n'
    exit 0;;
  *) exit 0;;
esac
EOF
chmod +x "$T/bin/file-claim"
export FW_FILE_CLAIM="$T/bin/file-claim" FILE_CLAIM_CALLS="$T/file-claim.log"

reset_stubs() {
  printf 'done' >"$T/jobmode"
  rm -f "$T/job-credit-mode"
  printf '0' >"$T/jobcount"
  printf '0' >"$T/cimode"
  printf '0' >"$T/gatemode"
  : >"$T/ciout"
  printf 'ok' >"$T/vermode"
  printf 'ok' >"$T/collectmode"
  printf '0' >"$T/verify-count"
  rm -rf "$TMPDIR/review-pr"
  printf '[]' >"$T/prlist"
  printf '0' >"$T/prlistrc"
  : >"$T/calls.log"
  : >"$T/file-claim.log"
}

# Build the identical local git fixture once. Each case gets a private copy,
# including its own bare origin, so the real fetch/push paths remain exercised.
TEMPLATE="$T/case-template"
mkdir -p "$TEMPLATE"
git init -q --bare "$TEMPLATE/origin.git"
git --git-dir="$TEMPLATE/origin.git" symbolic-ref HEAD refs/heads/main
git init -q "$TEMPLATE/seed"
git -C "$TEMPLATE/seed" symbolic-ref HEAD refs/heads/main
git -C "$TEMPLATE/seed" config user.email t@t
git -C "$TEMPLATE/seed" config user.name t
printf 'base\n' >"$TEMPLATE/seed/base.txt"
git -C "$TEMPLATE/seed" add base.txt
git -C "$TEMPLATE/seed" commit -qm init
git -C "$TEMPLATE/seed" remote add origin "$TEMPLATE/origin.git"
git -C "$TEMPLATE/seed" push -q origin main
git clone -q "$TEMPLATE/origin.git" "$TEMPLATE/wt"
git -C "$TEMPLATE/wt" config user.email t@t
git -C "$TEMPLATE/wt" config user.name t
git -C "$TEMPLATE/wt" checkout -qb tkt-529
git -C "$TEMPLATE/wt" push -q origin tkt-529
git -C "$TEMPLATE/wt" remote set-url origin ../origin.git
rm -rf "$TEMPLATE/seed"

# New case: a private copy of the bare origin and worktree. Sets CDIR, WT, S.
# $1 is the case name.
setup_case() {
  cp "$T/tkt-job-stub" "$T/bin/tkt-job"
  cp "$T/delegate-stub" "$T/bin/delegate"
  unset JOB_RECORD_SYSTEM_DIR DELEGATE_JOBS_DIR
  CDIR="$T/cases/$1"
  mkdir -p "$CDIR"
  cp -R "$TEMPLATE/." "$CDIR/"
  mkdir -p "$CDIR/run"
  WT="$CDIR/wt"
  cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`true`
EOF
  printf 'P1 heading from review\n' >"$CDIR/findings.md"
  OLD="$(git -C "$WT" rev-parse HEAD)"
  S="$CDIR/tkt.state"
  {
    printf 'repo=%s\n' switchyard
    printf 'issue=%s\n' 529
    printf 'pr=%s\n' 7
    printf 'branch=%s\n' tkt-529
    printf 'worktree=%s\n' "$WT"
    printf 'run=%s\n' "$CDIR/run"
    printf 'plan=%s\n' "$CDIR/plan.md"
    printf 'findings=%s\n' "$CDIR/findings.md"
    printf 'reviewed=%s\n' "$OLD"
    printf 'head=%s\n' "$OLD"
    printf 'round=%s\n' 0
    printf 'verdict_at=%s\n' '2026-11-13T00:00:00Z'
    printf 'model.fix=%s\n' fix-model
    printf 'model.verify=%s\n' verify-model
  } >"$S"
  printf 'WT:%s' "$WT" >"$T/prhead"
  reset_stubs
}

expect_slot() {
  grep -q "job|.*--slot $1" "$T/calls.log" || fail "expected tkt-job slot $1 (log: $(cat "$T/calls.log"))"
}

run_wrapper_death() {
  local output_name="$1" wrapper_rc=0 wrapper_finished=""
  shift
  rm -f "$T/wrapper-release" "$T/wrapper-finished"
  mkfifo "$T/wrapper-release" "$T/wrapper-finished" || fail "create wrapper-death FIFOs"
  exec 8<>"$T/wrapper-finished"
  exec 9<>"$T/wrapper-release"
  printf 'wrapper-death' >"$T/jobmode"
  bash "$TKT" "$S" --verify "$@" >"$T/$output_name.out" 2>"$T/$output_name.err" &
  wrapper_pid=$!
  wait "$wrapper_pid" || wrapper_rc=$?
  [ "$wrapper_rc" -ne 0 ] || fail "$output_name tkt-fix did not die"
  printf 'continue\n' >&9
  IFS= read -r -t 10 wrapper_finished <&8 || fail "$output_name fix job did not finish after its wrapper died"
  [ "$wrapper_finished" = finished ] || fail "$output_name fix job sent an unexpected completion marker: $wrapper_finished"
  exec 9>&-
  exec 8>&-
}

drop_state_key() {
  grep -v "^$1=" "$S" >"$S.tmp" && mv "$S.tmp" "$S"
}

record_test_round() {
  local n="$1" head="$2" part suffix="" source path start=""
  part="$(bash "$TKT_STATE" "$S" get part 2>/dev/null || true)"
  case "$part" in ''|*[!0-9]*) ;; *) [ "$part" -ge 2 ] && suffix="-part$part";; esac
  source="$(bash "$TKT_STATE" "$S" get findings)"
  path="$CDIR/run/switchyard-529$suffix-fix-round-$n-findings.md"
  cp "$source" "$path" || fail "record test round findings"
  if [ "$n" -gt 1 ]; then start="$(bash "$TKT_STATE" "$S" get "fix_round.$((n - 1)).head" 2>/dev/null || true)"; fi
  [ -n "$start" ] || start="$OLD"
  bash "$TKT_STATE" "$S" set "fix_round.$n.start" "$start" >/dev/null
  bash "$TKT_STATE" "$S" set "fix_round.$n.findings" "$path" >/dev/null
  bash "$TKT_STATE" "$S" set "fix_round.$n.head" "$head" >/dev/null
}

fixture_commit() {
  local file="$1" contents="$2" message="$3"
  printf '%s\n' "$contents" >"$WT/$file"
  git -C "$WT" add "$file"
  git -C "$WT" -c user.email=t@t -c user.name=t commit -qm "$message"
}

set_closed_round() {
  local n="$1"
  bash "$TKT_STATE" "$S" set round "$n" >/dev/null
  bash "$TKT_STATE" "$S" set fixslot 2 >/dev/null
  bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
}

write_job_record() {
  local id="$1" before="$2" after="$3" resumed_from="${4:-}" status="${5:-NEEDS_CONTEXT}" record cwd="$WT"
  mkdir -p "$TMPDIR/delegate-jobs"
  record="$TMPDIR/delegate-jobs/$id.json"
  jq -n --arg hb "$before" --arg ha "$after" --arg cwd "$cwd" --arg status "$status" \
    '{status:$status,result:{status:$status,text:"recorded fix",changeSet:{headBefore:$hb,headAfter:$ha,newCommits:[$ha],uncommittedFiles:[],filesChanged:[],diffstat:"",dirtyAfter:false}},supervisorPid:1,startedAtMs:1700000000000,endedAtMs:1700000001000,caller:"test",callerPid:1,callerCommand:"test",callerCwd:$cwd,resume:{model:"test-model",backend:"test",cwd:$cwd,sessionId:"test-session",gate:"",toolIdleMs:7200000,idleMs:null,wallMs:null,addDirs:[]}}' \
    >"$record" || fail "write $id record"
  if [ -n "$resumed_from" ]; then
    jq --arg id "$resumed_from" '. + {resumedFrom:$id}' "$record" >"$record.tmp" \
      && mv "$record.tmp" "$record" || fail "write $id resumedFrom"
  fi
}

write_refused_gate_job_record() {
  local id="$1" before="$2" after="$3" exit_code="$4" refused="$5" record cwd="$WT"
  mkdir -p "$TMPDIR/delegate-jobs"
  record="$TMPDIR/delegate-jobs/$id.json"
  jq -n --arg id "$id" --arg before "$before" --arg after "$after" --arg cwd "$cwd" \
    --argjson exit "$exit_code" --argjson refused "$refused" \
    '{status:"DONE",startedAtMs:1700000000000,endedAtMs:1700000001000,
      caller:"test",callerCommand:"test",callerCwd:$cwd,callerPid:1,supersededBy:null,supervisorPid:1,
      result:{backend:"fiber",costEstimated:true,costUsd:0,durationMs:100,
        gateResult:{command:"bash gate.sh",exitCode:$exit,passed:false,refused:$refused,
          outputPath:"gate.log",outputTail:"gate not tested",startedAtMs:1700000000000,durationMs:1},
        jobId:$id,model:"fiber/codex/gpt-6-luna:xhigh",sessionId:"test-session",status:"DONE",
        text:"fix job completed",usage:{inputTokens:10,outputTokens:2,cacheReadTokens:0,cacheWriteTokens:0},
        changeSet:{headBefore:$before,headAfter:$after,newCommits:[$after],filesChanged:["fix.txt"],
          diffstat:"1 file changed",uncommittedFiles:[],dirtyAfter:false}},
      resume:{addDirs:[],backend:"fiber",cwd:$cwd,gate:"bash gate.sh",idleMs:null,
        model:"fiber/codex/gpt-6-luna:xhigh",modelRuling:null,sessionId:"test-session",toolIdleMs:7200000,wallMs:null}}' \
    >"$record" || fail "write full-shape $id refused-gate record"
}

prepare_round_two_resume() {
  local status="$1"
  set_closed_round 2
  bash "$TKT_STATE" "$S" set job.fix2 j9 >/dev/null
  write_job_record j9 "$OLD" "$OLD" "" "$status"
}

run_collect_fix_needs_context() {
  setup_case collect-fix-needs-context
  printf ask >"$T/jobmode"
  run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 1 ] || fail "NEEDS_CONTEXT fix job exited $run_rc, want 1: $out $(cat "$T/stderr")"
  grep -q '^TKT tkt-fix ASK id=j1' <<<"$out" || fail "NEEDS_CONTEXT fix job did not return ASK: $out"
  [ "$(bash "$TKT_STATE" "$S" get job.fix1)" = j1 ] || fail "NEEDS_CONTEXT job was not recorded in fix1"
  [ "$(bash "$TKT_STATE" "$S" get fixslot)" = 1 ] || fail "NEEDS_CONTEXT did not close fix1"
  [ "$(bash "$TKT_STATE" "$S" get round)" = 0 ] || fail "NEEDS_CONTEXT spent a round"
  write_job_record j1 "$OLD" "$OLD"
  cp "$S" "$T/state-before-needs-context-collect"
  cp "${S%.state}.journal" "$T/journal-before-needs-context-collect"
  : >"$T/calls.log"
  run_rc=0; bash "$TKT" "$S" --verify --collect-fix j1 >"$T/needs-context.out" 2>"$T/stderr" || run_rc=$?
  [ "$run_rc" = 2 ] || fail "NEEDS_CONTEXT collect exited $run_rc, want 2: $(cat "$T/needs-context.out") $(cat "$T/stderr")"
  grep -Fq "tkt-fix: --collect-fix j1 is not the job of open slot fix2 (job.fix2=)" "$T/stderr" || fail "NEEDS_CONTEXT collect changed its refusal: $(cat "$T/stderr")"
  grep -Fq "tkt-fix: job j1 belongs to closed slot fix1 (NEEDS_CONTEXT); resume it with: tkt-fix $S --resume j1 --prompt <answer file>" "$T/stderr" || fail "NEEDS_CONTEXT collect omitted resume hint: $(cat "$T/stderr")"
  cmp -s "$T/state-before-needs-context-collect" "$S" || fail "NEEDS_CONTEXT collect changed state"
  cmp -s "$T/journal-before-needs-context-collect" "${S%.state}.journal" || fail "NEEDS_CONTEXT collect changed journal"
  ! grep -q '^job|' "$T/calls.log" || fail "NEEDS_CONTEXT collect dispatched tkt-job"
}

prepare_legacy_collect_case() {
  local case_name="$1" job_id="$2" role="$3" review_head="$4" started_at_ms="$5" head_before="${6:-}"
  local head record review_state
  setup_case "$case_name"
  fixture_commit fix.txt "legacy fix" "fix: legacy collect fixture"
  head="$(git -C "$WT" rev-parse HEAD)"
  [ "$review_head" != slot ] || review_head="$head"
  [ "$head_before" != slot ] || head_before="$head"
  bash "$TKT_STATE" "$S" set head "$head" >/dev/null
  bash "$TKT_STATE" "$S" set round 2 >/dev/null
  bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
  bash "$TKT_STATE" "$S" set fix_round.3.start "$OLD" >/dev/null
  bash "$TKT_STATE" "$S" set fix_round.3.findings "$CDIR/findings.md" >/dev/null
  bash "$TKT_STATE" "$S" set fix_round.3.head "$head" >/dev/null
  # A stable journal timestamp lets the fixture pin both sides of the ordering check.
  printf '2020-01-01T00:00:00Z fix round head write fix3 %s\n' "$head" >"${S%.state}.journal"
  mkdir -p "$TMPDIR/review-pr" "$TMPDIR/delegate-jobs"
  review_state="$TMPDIR/review-pr/$job_id"
  printf 'role=%s\n' "$role" >"$review_state"
  [ -z "$review_head" ] || printf 'sha=%s\n' "$review_head" >>"$review_state"
  record="$TMPDIR/delegate-jobs/$job_id.json"
  jq -n --arg cwd "$WT/wt-verify" --argjson started "$started_at_ms" --arg head_before "$head_before" \
    '{status:"DONE",startedAtMs:$started,resume:{cwd:$cwd},result:{changeSet:{headBefore:(if $head_before == "" then null else $head_before end)}}}' \
    >"$record" || fail "write legacy $job_id record"
}

# Selector for the new cases below: empty or unset runs all of them.
want() { [ -z "${CASE:-}" ] || [ "$CASE" = "$1" ]; }

write_blocked_tree_record() {
  local id="$1" status="$2" gate_passed="$3" files_json="$4" uncommitted_json="$5" record
  mkdir -p "$TMPDIR/delegate-jobs"
  record="$TMPDIR/delegate-jobs/$id.json"
  jq -n --arg before "$OLD" --arg status "$status" \
    --argjson gate_passed "$gate_passed" --argjson files "$files_json" --argjson uncommitted "$uncommitted_json" \
    '{status:$status,supervisorPid:1,caller:"synthetic",startedAtMs:1700000000000,endedAtMs:1700000001000,
      result:{status:$status,text:"synthetic blocked text",jobId:"j1",
        gateResult:{exitCode:(if $gate_passed then 0 else 1 end),passed:$gate_passed,startedAtMs:1700000000000,durationMs:1,outputTail:"ok",outputPath:"gate.log"},
        changeSet:{headBefore:$before,headAfter:$before,newCommits:[],uncommittedFiles:$uncommitted,filesChanged:$files,diffstat:"1 file changed",dirtyAfter:true}}}' \
    >"$record" || fail "write $id blocked tree record"
}

prepare_blocked_tree_case() {
  local name="$1" status="${2:-BLOCKED}" gate_passed="${3:-true}" files_json="${4:-[\"fix.txt\"]}" publish="${5:-yes}" record jobid=j1
  setup_case "$name"
  if [ "$name" = blocked-adopt-non-descendant ]; then
    git -C "$WT" checkout -q --orphan divergent || fail "create non-descendant branch"
    git -C "$WT" rm -rf -q . || fail "clear non-descendant tree"
    printf 'divergent\n' >"$WT/fix.txt"
    git -C "$WT" add fix.txt
    git -C "$WT" -c user.email=t@t -c user.name=t commit -qm "fix: divergent tree"
  else
    if [ "$name" = blocked-adopt-head-mismatch ]; then
      fixture_commit base.txt "stored head advanced" "base: stored head mismatch"
      bash "$TKT_STATE" "$S" set head "$OLD" >/dev/null
      OLD="$(git -C "$WT" rev-parse HEAD)"
    fi
    fixture_commit fix.txt "hand committed complete tree" "fix: hand committed tree"
  fi
  ADOPT_HEAD="$(git -C "$WT" rev-parse HEAD)"
  if [ "$publish" = yes ]; then git -C "$WT" push -q -f origin HEAD:tkt-529 || fail "push blocked tree fixture"; fi
  printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
  if [ "$name" = blocked-adopt-superseded ]; then jobid=j0; fi
  bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
  bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
  bash "$TKT_STATE" "$S" set job.fix1 "$jobid" >/dev/null
  record_test_round 1 "$OLD"
  write_blocked_tree_record j1 "$status" "$gate_passed" "$files_json" '["fix.txt"]'
  BLOCKED_JOB_ID="$jobid"
  if [ "$jobid" = j0 ]; then printf '{"supersededBy":"j1"}\n' >"$TMPDIR/delegate-jobs/j0.json"; fi
  if [ "$name" = blocked-adopt-gate-credit ]; then
    # The record proves only the path set, not that the hand commit has gated content.
    local cmd64 env64
    cmd64="$(printf '%s' 'true' | jq -Rrs '@base64')"
    env64="$(printf '%s' '' | jq -Rrs '@base64')"
    bash "$TKT_STATE" "$S" journal "tkt-job gate slot=fix1 job=j1 cmd64=$cmd64 env64=$env64" >/dev/null
  fi
  if [ "$name" = blocked-adopt-commits ]; then
    record="$(bash "$REAL_BIN/job-record" j1)"
    jq --arg after "$ADOPT_HEAD" '.result.changeSet.newCommits=[$after] | .result.changeSet.headAfter=$after' \
      "$record" >"$record.tmp" && mv "$record.tmp" "$record" || fail "add committed delta to BLOCKED record"
  elif [ "$name" = blocked-adopt-dirty ]; then
    printf 'dirty\n' >>"$WT/fix.txt"
  fi
}

run_blocked_tree_gate_credit() {
  local run_rc=0 out journal
  prepare_blocked_tree_case blocked-adopt-gate-credit
  out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" -eq 0 ] || fail "blocked adopted head exited $run_rc: $out $(cat "$T/stderr")"
  journal="${S%.state}.journal"
  ! grep -Fq "tkt-fix gate PASS head=$ADOPT_HEAD" "$journal" || fail "adopted head received job-end gate credit: $(cat "$journal")"
  grep -Fxq 'tkt-fix: gate not credited: job head does not match the PR head: j1' "$T/stderr" || fail "adopted head refused for the wrong reason: $(cat "$T/stderr")"
}

run_blocked_tree_adopt() {
  local entry="$1" run_rc=0 out want_round=1
  prepare_blocked_tree_case "blocked-adopt-$entry"
  # #2000: adoption is a collect, not a resume, so it stays outside ROUND-LIMIT past round 2.
  if [ "$entry" = resume-round2 ]; then bash "$TKT_STATE" "$S" set round 2 >/dev/null; want_round=3; fi
  case "$entry" in
    collect|superseded)
      out="$(bash "$TKT" "$S" --verify --collect-fix "$BLOCKED_JOB_ID" 2>"$T/stderr")" || run_rc=$? ;;
    *) out="$(bash "$TKT" "$S" --verify --resume "$BLOCKED_JOB_ID" 2>"$T/stderr")" || run_rc=$? ;;
  esac
  [ "$run_rc" = 0 ] || fail "blocked tree $entry exited $run_rc: $out $(cat "$T/stderr")"
  head -n 1 <<<"$out" | grep -Fq "TKT tkt-fix FIX-OK reviewed=$ADOPT_HEAD" || fail "blocked tree $entry did not finish normal scoped verify: $out"
  [ "$(bash "$TKT_STATE" "$S" get head)" = "$ADOPT_HEAD" ] || fail "blocked tree $entry did not adopt head"
  [ "$(bash "$TKT_STATE" "$S" get round)" = "$want_round" ] || fail "blocked tree $entry did not count one round"
  [ "$(bash "$TKT_STATE" "$S" get fixslot)" = 1 ] || fail "blocked tree $entry changed the closed fixslot"
  [ "$(bash "$TKT_STATE" "$S" get fixopen)" = 0 ] || fail "blocked tree $entry left fixopen set"
  [ "$(bash "$TKT_STATE" "$S" get fix_round.1.start)" = "$OLD" ] || fail "blocked tree $entry changed round start"
  [ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$ADOPT_HEAD" ] || fail "blocked tree $entry did not use normal round-head recording"
  grep -Fq "tkt-fix ADOPT fix1 job=$BLOCKED_JOB_ID head=$OLD..$ADOPT_HEAD" "${S%.state}.journal" || fail "blocked tree $entry omitted adopt journal line"
  grep -Fq 'review-pr|run 7 --repo switchyard' "$T/calls.log" || fail "blocked tree $entry did not dispatch scoped verify: $(cat "$T/calls.log")"
  ! grep -Fq -- '--resume j1' "$T/calls.log" || fail "blocked tree $entry resumed the BLOCKED job"
  ! grep -q '^job|' "$T/calls.log" || fail "blocked tree $entry dispatched or recollected the BLOCKED job"
}

run_blocked_tree_refusal() {
  local name="$1" status="$2" gate_passed="$3" files_json="$4" publish="$5" run_rc=0 out state_head
  prepare_blocked_tree_case "$name" "$status" "$gate_passed" "$files_json" "$publish"
  state_head="$(bash "$TKT_STATE" "$S" get head)"
  out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 2 ] || fail "$name exited $run_rc, want refusal 2: $out $(cat "$T/stderr")"
  grep -Fq 'is not the job of open slot fix2 (job.fix2=)' "$T/stderr" || fail "$name changed the closed-slot refusal: $(cat "$T/stderr")"
  [ "$(bash "$TKT_STATE" "$S" get head)" = "$state_head" ] || fail "$name moved state head"
  [ "$(bash "$TKT_STATE" "$S" get round)" = 0 ] || fail "$name moved round"
  if [ -r "${S%.state}.journal" ]; then
    ! grep -Fq 'tkt-fix ADOPT ' "${S%.state}.journal" || fail "$name journaled an invalid adoption"
  fi
  ! grep -q '^review-pr|run ' "$T/calls.log" || fail "$name dispatched scoped verification"
  ! grep -q '^job|' "$T/calls.log" || fail "$name dispatched/recollected a fix job"
}

case "${CASE:-}" in
  blocked-adopt-collect) run_blocked_tree_adopt collect; exit 0 ;;
  blocked-adopt-resume) run_blocked_tree_adopt resume; exit 0 ;;
  blocked-adopt-resume-round2) run_blocked_tree_adopt resume-round2; exit 0 ;;
  blocked-adopt-gate-credit) run_blocked_tree_gate_credit; exit 0 ;;
  blocked-adopt-superseded) run_blocked_tree_adopt superseded; exit 0 ;;
  blocked-adopt-failed-gate) run_blocked_tree_refusal blocked-adopt-failed-gate BLOCKED false '["fix.txt"]' yes; exit 0 ;;
  blocked-adopt-error) run_blocked_tree_refusal blocked-adopt-error ERROR true '["fix.txt"]' yes; exit 0 ;;
  blocked-adopt-ask) run_blocked_tree_refusal blocked-adopt-ask ASK true '["fix.txt"]' yes; exit 0 ;;
  blocked-adopt-non-descendant) run_blocked_tree_refusal blocked-adopt-non-descendant BLOCKED true '["fix.txt"]' yes; exit 0 ;;
  blocked-adopt-file-mismatch) run_blocked_tree_refusal blocked-adopt-file-mismatch BLOCKED true '["different.txt"]' yes; exit 0 ;;
  blocked-adopt-unpushed) run_blocked_tree_refusal blocked-adopt-unpushed BLOCKED true '["fix.txt"]' no; exit 0 ;;
  blocked-adopt-commits) run_blocked_tree_refusal blocked-adopt-commits BLOCKED true '["fix.txt"]' yes; exit 0 ;;
  blocked-adopt-dirty) run_blocked_tree_refusal blocked-adopt-dirty BLOCKED true '["fix.txt"]' yes; exit 0 ;;
  blocked-adopt-head-mismatch) run_blocked_tree_refusal blocked-adopt-head-mismatch BLOCKED true '["fix.txt"]' yes; exit 0 ;;
esac

if [ -z "${CASE:-}" ]; then
  run_blocked_tree_adopt collect
  run_blocked_tree_adopt resume
  run_blocked_tree_adopt resume-round2
  run_blocked_tree_gate_credit
  run_blocked_tree_adopt superseded
  run_blocked_tree_refusal blocked-adopt-failed-gate BLOCKED false '["fix.txt"]' yes
  run_blocked_tree_refusal blocked-adopt-error ERROR true '["fix.txt"]' yes
  run_blocked_tree_refusal blocked-adopt-ask ASK true '["fix.txt"]' yes
  run_blocked_tree_refusal blocked-adopt-non-descendant BLOCKED true '["fix.txt"]' yes
  run_blocked_tree_refusal blocked-adopt-file-mismatch BLOCKED true '["different.txt"]' yes
  run_blocked_tree_refusal blocked-adopt-unpushed BLOCKED true '["fix.txt"]' no
  run_blocked_tree_refusal blocked-adopt-commits BLOCKED true '["fix.txt"]' yes
  run_blocked_tree_refusal blocked-adopt-dirty BLOCKED true '["fix.txt"]' yes
  run_blocked_tree_refusal blocked-adopt-head-mismatch BLOCKED true '["fix.txt"]' yes
fi

if [ "${CASE:-}" = collect-fix-needs-context ]; then
  run_collect_fix_needs_context
  echo "tkt-fix: collect-fix-needs-context passed"
  exit 0
fi

write_ruling_comment() {
  local id="$1" body="$2" ruling_issue="${3:-$(bash "$TKT_STATE" "$S" get issue)}" author_association="${4:-OWNER}" created_at="${5:-2026-11-14T00:00:00Z}"
  local ruling_repo html_url
  ruling_repo="$(bash "$TKT_STATE" "$S" get repo)"
  html_url="https://github.com/switchyard/switchyard/issues/$ruling_issue#issuecomment-$id"
  if [ "$ruling_issue" = "$(bash "$TKT_STATE" "$S" get pr 2>/dev/null || true)" ]; then
    html_url="https://github.com/switchyard/switchyard/pull/$ruling_issue#issuecomment-$id"
  fi
  jq -n --arg body "$body" --arg author_association "$author_association" \
    --arg issue_url "https://api.github.com/repos/$ruling_repo/issues/$ruling_issue" \
    --arg html_url "$html_url" \
    --arg created_at "$created_at" \
    '{body:$body, author_association:$author_association, issue_url:$issue_url, html_url:$html_url, created_at:$created_at}' \
    >"$T/comment-$id.json"
}

expect_ruling_refused() {
  local name="$1" reason="$2" id="$3" run_rc=0 out
  out="$(bash "$TKT" "$S" --verify --ruling "$id" 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 2 ] || fail "$name exited $run_rc, want 2: $out $(cat "$T/stderr")"
  grep -Fq "TKT tkt-fix RULING-REFUSED reason=$reason comment=$id" <<<"$out" || fail "$name refusal is missing: $out"
  ! grep -q '^job|' "$T/calls.log" || fail "$name dispatched a fix job: $(cat "$T/calls.log")"
  [ -z "$(bash "$TKT_STATE" "$S" get fix_round.1.start 2>/dev/null || true)" ] || fail "$name wrote fix_round.1.start"
  refused_out="$out"
}

expect_findings_empty_refusal() {
  local name="$1" path="$2" out="$3" rc="$4" before_fixslot="$5"
  [ "$rc" = 2 ] || fail "$name exited $rc, want 2: $out $(cat "$T/stderr")"
  grep -Fq "TKT tkt-fix FINDINGS-EMPTY file=$path" <<<"$out" || fail "$name missing FINDINGS-EMPTY verdict: $out"
  grep -Fq "$path" <<<"$out" || fail "$name did not name its findings file: $out"
  grep -Fq "tkt-verify $S --findings $path" <<<"$out" || fail "$name did not point to tkt-verify: $out"
  [ "$before_fixslot" = "$(bash "$TKT_STATE" "$S" get fixslot 2>/dev/null || true)" ] || fail "$name changed fixslot"
  ! grep -Eq '^(fix_round[.]|job[.])' "$S" || fail "$name wrote fix round or job state: $(grep -E '^(fix_round[.]|job[.])' "$S")"
  ! grep -q '^job|' "$T/calls.log" || fail "$name started a delegate job: $(cat "$T/calls.log")"
}

seed_prior_findings() {
  local contents="${1:-same}"
  ROUND1_FINDINGS="$CDIR/prior-findings.md"
  if [ "$contents" = same ]; then
    cp "$CDIR/findings.md" "$ROUND1_FINDINGS" || fail "copy prior findings"
  else
    printf 'P1 prior.txt:1 — prior round finding\n' >"$ROUND1_FINDINGS"
  fi
  bash "$TKT_STATE" "$S" set round 1 >/dev/null || fail "seed prior findings round"
  bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null || fail "seed prior findings slot"
  bash "$TKT_STATE" "$S" set fix_round.1.findings "$ROUND1_FINDINGS" >/dev/null || fail "record prior findings"
  # A verify ran on slot fix1, so its job finished and its findings were acted on.
  bash "$TKT_STATE" "$S" set fix_round.1.verify_slot fix1 >/dev/null || fail "record prior verified slot"
}

expect_findings_stale_refusal() {
  local name="$1" path="$2" out="$3" rc="$4"
  [ "$rc" = 2 ] || fail "$name exited $rc, want 2: $out $(cat "$T/stderr")"
  grep -Fq "TKT tkt-fix FINDINGS-STALE file=$path round=1" <<<"$out" || fail "$name missing FINDINGS-STALE verdict: $out"
  grep -Fq 'pass --findings <file> holding this round' <<<"$out" || fail "$name omitted the explicit findings remedy: $out"
  [ "$(bash "$TKT_STATE" "$S" get fixslot)" = 1 ] || fail "$name changed fixslot"
  [ -z "$(bash "$TKT_STATE" "$S" get job.fix2 2>/dev/null || true)" ] || fail "$name recorded a fix2 job"
  ! grep -q '^job|' "$T/calls.log" || fail "$name started a delegate job: $(cat "$T/calls.log")"
}

run_ruling_refutes_row() {
  local name="$1" row="$2" prefix="$3" ruling_issue="${4:-$(bash "$TKT_STATE" "$S" get issue)}" run_rc=0 out history
  setup_case "$name"
  printf 'P1 fix.txt:1 — a\n%s\n' "$row" >"$CDIR/findings.md"
  bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
  write_ruling_comment 99 "refutes: $prefix" "$ruling_issue"
  printf 'ruling' >"$T/vermode"
  out="$(bash "$TKT" "$S" --verify --ruling 99 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 1 ] || fail "$name exited $run_rc, want 1: $out $(cat "$T/stderr")"
  grep -Fq 'FIX-INCOMPLETE round=1' <<<"$out" || fail "$name did not preserve P1: $out"
  awk -v target="$row" 'index($0, target) == 1 { if (getline <= 0 || $0 !~ /^refuted: recorded ruling /) exit 1; found=1 } END { exit !found }' \
    "$T/verify-input-1.md" || fail "$name did not put its ruling directly under the row"
  history="$(bash "$TKT_STATE" "$S" get findings_history)"
  grep -F "$row [tkt-history:" "$history" | grep -Fq 'status=closed in fix round 1' || \
    fail "$name did not close its row in history: $(cat "$history")"
}

run_ruling_refutes_pr() {
  run_ruling_refutes_row roundgrant-refutes-pr 'P1 base.txt:1 — a' 'P1 base.txt:1' 7
}

if [ "${CASE:-}" = roundgrant-refutes-pr ]; then
  run_ruling_refutes_pr
  exit 0
fi

run_ruling_no_match_row() {
  local name="$1" row="$2" prefix="$3"
  setup_case "$name"
  printf '%s\n' "$row" >"$CDIR/findings.md"
  bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
  write_ruling_comment 99 "refutes: $prefix"
  expect_ruling_refused "$name" no-match 99
}

expect_fix_grant_refused() {
  local name="$1" reason="$2" id="$3" initial_round="${4:-2}" run_rc=0 out
  out="$(bash "$TKT" "$S" --verify --ruling "$id" 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 2 ] || fail "$name exited $run_rc, want 2: $out $(cat "$T/stderr")"
  grep -Fq "TKT tkt-fix RULING-REFUSED reason=$reason comment=$id" <<<"$out" || fail "$name refusal is missing: $out"
  ! grep -q '^job|' "$T/calls.log" || fail "$name dispatched a fix job: $(cat "$T/calls.log")"
  ! grep -q '^grant[.]' "$S" || fail "$name wrote grant state: $(grep '^grant[.]' "$S")"
  [ "$(bash "$TKT_STATE" "$S" get round)" = "$initial_round" ] || fail "$name changed round"
  refused_out="$out"
}

run_ruling_refutes_all() {
  local run_rc=0 out expected_hint findings_file history_file
  setup_case ruling-refutes-all
  findings_file="$CDIR/findings.md"
  history_file="$CDIR/findings-history.md"
  printf 'P1 fix.txt:1 — a\nP2 fix.txt:2 — b\n' >"$findings_file"
  printf '# Findings history\nP3 old.txt:3 — c [tkt-history: raised=raised in review round 0; status=open; unverified=none]\n' >"$history_file"
  bash "$TKT_STATE" "$S" set findings "$findings_file" >/dev/null
  bash "$TKT_STATE" "$S" set findings_history "$history_file" >/dev/null
  write_ruling_comment 99 $'refutes: P1 fix.txt:1\nrefutes: P3 old.txt:3'
  write_ruling_comment 100 'refutes: P2 fix.txt:2'
  mkdir -p "$HOME/.agents/skills/review-loop/briefs"
  printf 'Synthetic fix prompt.\n' >"$HOME/.agents/skills/review-loop/briefs/fix.md"

  cat >"$T/bin/delegate" <<EOF
#!/usr/bin/env bash
printf 'delegate|%s\\n' "\$*" >>"$T/delegate-calls.log"
case "\${1:-}" in
  run) printf 'synthetic-job\\n' ;;
  watch|model-check) ;;
  *) exit 2 ;;
esac
EOF
  chmod +x "$T/bin/delegate"
  : >"$T/delegate-calls.log"
  rm "$T/bin/tkt-job"
  ln -s "$REAL_BIN/tkt-job" "$T/bin/tkt-job" || fail "ruling-refutes-all: link real tkt-job"

  out="$(bash "$TKT" "$S" --verify --findings "$findings_file" --ruling 99 --ruling 100 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 2 ] || fail "ruling-refutes-all exited $run_rc, want refusal 2: $out $(cat "$T/stderr")"
  grep -Fq 'TKT tkt-fix RULING-REFUSED reason=all-refuted comment=99' <<<"$out" \
    || fail "ruling-refutes-all did not refuse: $out"
  expected_hint="tkt-verify $(printf '%q' "$S") --findings $(printf '%q' "$findings_file") --ruling 99 --ruling 100"
  grep -Fxq "$expected_hint" <<<"$out" || fail "ruling-refutes-all omitted tkt-verify hint '$expected_hint': $out"
  ! grep -q '^delegate|run ' "$T/delegate-calls.log" \
    || fail "ruling-refutes-all called delegate run: $(cat "$T/delegate-calls.log")"

  rm "$T/bin/tkt-job"
  cp "$T/tkt-job-stub" "$T/bin/tkt-job"
  cp "$T/delegate-stub" "$T/bin/delegate"
}

if want ruling-refutes-all; then run_ruling_refutes_all; fi

# A ruling closes only the named finding, and is passed as recorded context.
if want ruling-refutes-one; then
setup_case ruling-refutes-one
printf 'P1 fix.txt:1 — a\nP2 fix.txt:2 — b\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
repo="$(bash "$TKT_STATE" "$S" get repo)"
issue="$(bash "$TKT_STATE" "$S" get issue)"
html_url="https://github.com/switchyard/switchyard/issues/$issue#issuecomment-99"
jq -n --arg body 'refutes: P2 fix.txt:2' \
  --arg issue_url "https://api.github.com/repos/$repo/issues/$issue" \
  --arg html_url "$html_url" \
  '{body:$body, author_association:"OWNER", issue_url:$issue_url, html_url:$html_url, created_at:"2026-11-14T00:00:00Z"}' \
  >"$T/comment-99.json"
printf 'ruling' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 99 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "ruling-refutes-one exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq 'FIX-INCOMPLETE round=1' <<<"$out" || fail "ruling-refutes-one did not preserve the P1 finding: $out"
grep -Fq "P2 fix.txt:2 — b" "$T/verify-input-1.md" || fail "ruling-refutes-one verify input lost P2"
awk '/^P2 fix.txt:2 — b/ { if (getline <= 0 || $0 !~ /^refuted: recorded ruling /) exit 1; found=1 } END { exit !found }' "$T/verify-input-1.md" || fail "ruling-refutes-one did not put its ruling directly under P2"
if awk '/^P1 fix.txt:1 — a/ { if (getline > 0 && $0 ~ /^refuted:/) found=1 } END { exit !found }' "$T/verify-input-1.md"; then fail "ruling-refutes-one attached a ruling to P1"; fi
grep -Fq 'refuted: recorded ruling' "$T/verify-input-1.md" || fail "ruling-refutes-one verify input has no recorded ruling"
grep -Fq 'refuted: recorded ruling' "$SCRIPT_DIR/../skills/review-loop/briefs/verify.md" || fail "ruling-refutes-one verify brief lacks the recorded-ruling rule"
grep -Fq 'refutes: P2 fix.txt:2' "$T/verify-context-1-ruling-99.md" || fail "ruling-refutes-one did not pass ruling body as context"
grep -Fq 'refutes: P2 fix.txt:2' "$T/job-findings.md" || fail "ruling-refutes-one fix job did not receive ruling text"
history="$(bash "$TKT_STATE" "$S" get findings_history)"
! grep -q '^refuted:' "$history" || fail "ruling-refutes-one wrote ruling evidence to the persistent history"
grep -Fq 'P2 fix.txt:2 — b' "$history" && grep -Fq 'status=closed in fix round 1' "$history" || fail "ruling-refutes-one did not close P2 in history"
grep -Fq 'P1 fix.txt:1 — a' "$history" && grep -Fq 'status=open' "$history" || fail "ruling-refutes-one did not leave P1 open"
grep -Fq "ruling: $html_url" <<<"$out" || fail "ruling-refutes-one output lacks ruling URL: $out"
journal="${S%.state}.journal"
grep -Fq "ruling $html_url refutes P2 fix.txt:2" "$journal" || fail "ruling-refutes-one journal lacks ruling record"
fi

# #2532: a refute journaled in an earlier round marks the re-listed row with no --ruling.
if want ruling-refutes-carry; then
setup_case ruling-refutes-carry
printf 'P1 fix.txt:1 — a\nP2 fix.txt:2 — b\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
repo="$(bash "$TKT_STATE" "$S" get repo)"
issue="$(bash "$TKT_STATE" "$S" get issue)"
html_url="https://github.com/switchyard/switchyard/issues/$issue#issuecomment-99"
printf '2026-11-14T00:00:00Z ruling %s refutes P2 fix.txt:2 — b\n2026-11-14T00:00:00Z ruling %s refutes P1 fix.txt:1\n' "$html_url" "$html_url" >>"${S%.state}.journal"
write_ruling_comment 99 $'refutes: P2 fix.txt:2 — b, because'
printf 'ruling' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "ruling-refutes-carry exited $run_rc, want 1: $out $(cat "$T/stderr")"
awk '/^P2 fix.txt:2 — b/ { if (getline <= 0 || $0 !~ /^refuted: recorded ruling /) exit 1; found=1 } END { exit !found }' "$T/verify-input-1.md" || fail "ruling-refutes-carry did not mark P2"
if awk '/^P1 fix.txt:1 — a/ { if (getline > 0 && $0 ~ /^refuted:/) found=1 } END { exit !found }' "$T/verify-input-1.md"; then fail "ruling-refutes-carry carried a location-only refute onto P1"; fi
grep -Fxq "ruling $html_url refutes P2 fix.txt:2 — b (carried)" <<<"$out" || fail "ruling-refutes-carry output lacks the carried line: $out"
grep -Fxq "ruling $html_url refutes P2 fix.txt:2 — b (carried)" <(cut -d' ' -f2- "${S%.state}.journal") || fail "ruling-refutes-carry journal lacks the carried line"
fi

if want ruling-refutes-backtick; then
  run_ruling_refutes_row ruling-refutes-backtick 'P2 `fix.txt:2` — b' 'P2 fix.txt:2'
fi

if want ruling-refutes-backtick-prefix; then
  run_ruling_refutes_row ruling-refutes-backtick-prefix 'P2 `fix.txt:2` — b' 'P2 `fix.txt:2`'
fi

if want ruling-bad-refutes-markup-only; then
setup_case ruling-bad-refutes-markup-only
write_ruling_comment 99 'refutes: P2 **'
expect_ruling_refused ruling-bad-refutes-markup-only bad-refutes 99
fi

if want ruling-refutes-markdown; then
  run_ruling_refutes_row ruling-refutes-markdown 'P2 **fix.txt:2** — b' 'P2 fix.txt:2'
fi

if want ruling-refutes-range; then
  run_ruling_refutes_row ruling-refutes-range 'P2 fix.txt:2-4 — b' 'P2 fix.txt:2-4'
fi

if want ruling-refutes-no-path; then
  run_ruling_refutes_row ruling-refutes-no-path 'P3 mutant shards unread: run 1 head abc — x' 'P3 mutant shards unread:'
fi

if want ruling-no-match; then
setup_case ruling-no-match
write_ruling_comment 99 'refutes: P2 missing.sh:1'
expect_ruling_refused ruling-no-match no-match 99
fi

if want ruling-history-only; then
setup_case ruling-history-only
history_file="$CDIR/findings-history.md"
printf '# Findings history\nP2 legacy.txt:1 — fixed historical finding [tkt-history: raised=review round 0; status=closed in fix round 1; unverified=none]\n' >"$history_file"
bash "$TKT_STATE" "$S" set findings_history "$history_file" >/dev/null
write_ruling_comment 100 'refutes: P2 legacy.txt:1'
expect_ruling_refused ruling-history-only no-match 100
fi

# A normalized row closed in round 1 can be raised with different markdown in
# round 2; the closed copy must not shadow the open --findings row.
if want ruling-refutes-reopened; then
setup_case ruling-refutes-reopened
ROUND1_FINDINGS="$CDIR/round1-findings.md"
ROUND2_FINDINGS="$CDIR/round2-findings.md"
printf 'P1 **fix.txt:1** — a\n' >"$ROUND1_FINDINGS"
printf 'P1 fix.txt:1 — a\nP2 other.txt:2 — remains open\n' >"$ROUND2_FINDINGS"
bash "$TKT_STATE" "$S" set findings "$ROUND1_FINDINGS" >/dev/null
fixture_commit fix.txt 'round one fix' 'fix: round one'
ROUND1_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529 || fail 'ruling-refutes-reopened could not push round one'
bash "$TKT_STATE" "$S" set head "$ROUND1_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
record_test_round 1 "$ROUND1_HEAD"
history_file="$CDIR/findings-history-r1.md"
printf '# Findings history\nP1 **fix.txt:1** — a [tkt-history: raised=raised in review round 0; status=closed in fix round 1; unverified=none]\n' >"$history_file"
bash "$TKT_STATE" "$S" set findings_history "$history_file" >/dev/null
write_ruling_comment 99 'refutes: P1 fix.txt:1'
printf 'ruling' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --findings "$ROUND2_FINDINGS" --ruling 99 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "ruling-refutes-reopened exited $run_rc, want 1: $out $(cat "$T/stderr")"
! grep -Fq 'RULING-REFUSED' <<<"$out" || fail "ruling-refutes-reopened refused the open re-raised row: $out"
grep -Fq 'FIX-INCOMPLETE round=2 STOP-AT-TWO' <<<"$out" || fail "ruling-refutes-reopened did not reach verification: $out"
awk '/^P1 fix.txt:1 — a \[tkt-history: .*status=open/ { if (getline <= 0 || $0 !~ /^refuted: recorded ruling /) exit 1; found=1 } END { exit !found }' \
  "$T/verify-input-1.md" || fail "ruling-refutes-reopened did not apply the ruling to the open row: $(cat "$T/verify-input-1.md")"
grep -Fq 'P1 **fix.txt:1** — a [tkt-history:' "$T/verify-input-1.md" || fail 'ruling-refutes-reopened lost the closed round-one row'
fi

# A reason after a prefix that matches no row is refused before dispatch.
if want ruling-trailing-prose; then
setup_case ruling-trailing-prose
printf 'P1 fix.txt:1 — a\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
write_ruling_comment 99 'refutes: P1 other.txt:1 — a because the concern is unfounded'
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 99 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "ruling-trailing-prose exited $run_rc, want refusal: $out $(cat "$T/stderr")"
grep -Fq 'TKT tkt-fix RULING-REFUSED reason=no-match comment=99' <<<"$out" || fail "ruling-trailing-prose had wrong refusal: $out"
grep -Fq "Use a column-0 \`refutes: <row prefix>\` line; the prefix starts with \`P<n> \`, ends where the row has a space, a \`:\`, or a \`,\`, \`.\` or \`;\` followed by a space or the row's end, and matches exactly one open row. Put any reason on the next line, or after \`, \` or \` — \` on the same line. Omit \`:<line>\` from the prefix to avoid line drift." <<<"$out" || fail "ruling-trailing-prose form hint is missing: $out"
! grep -q '^job|' "$T/calls.log" || fail "ruling-trailing-prose dispatched a fix job: $(cat "$T/calls.log")"
fi

# A prefix matching rows at two locations stays ambiguous.
if want ruling-ambiguous; then
setup_case ruling-ambiguous
printf 'P2 crates/x.rs:10 — x\nP2 crates/x.rs:20 — y\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
write_ruling_comment 99 'refutes: P2 crates/x.rs'
expect_ruling_refused ruling-ambiguous ambiguous 99
fi

# One finding re-reported in other words keeps its severity and location
# (fiber#5109): a location-only prefix refutes the current and history rows.
if want ruling-refutes-same-location; then
setup_case ruling-refutes-same-location
printf 'P1 fix.txt:1 — a\nP2 crates/x.rs:10 — wording A\n' >"$CDIR/findings.md"
printf '# Findings history\nP2 crates/x.rs:10 — wording B [tkt-history: raised=raised in review round 0; status=open; unverified=none]\n' >"$CDIR/findings-history.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
bash "$TKT_STATE" "$S" set findings_history "$CDIR/findings-history.md" >/dev/null
write_ruling_comment 99 'refutes: P2 crates/x.rs:10'
printf 'ruling' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 99 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "ruling-refutes-same-location exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq 'FIX-INCOMPLETE round=1' <<<"$out" || fail "ruling-refutes-same-location did not reach verification: $out"
for row in 'P2 crates/x.rs:10 — wording A' 'P2 crates/x.rs:10 — wording B'; do
  awk -v target="$row" 'index($0, target) == 1 { if (getline <= 0 || $0 !~ /^refuted: recorded ruling /) exit 1; found=1 } END { exit !found }' \
    "$T/verify-input-1.md" || fail "ruling-refutes-same-location did not refute '$row': $(cat "$T/verify-input-1.md")"
done
[ "$(grep -c '^refuted: ' "$T/verify-input-1.md")" -eq 2 ] || fail "ruling-refutes-same-location marked other rows: $(cat "$T/verify-input-1.md")"
journal="${S%.state}.journal"
[ "$(grep -Fc 'refutes P2 crates/x.rs:10' "$journal")" -eq 1 ] || fail "ruling-refutes-same-location journal records the ruling once"
fi

if want ruling-range-prefix-longer; then
  run_ruling_no_match_row ruling-range-prefix-longer 'P2 fix.txt:2-40 — b' 'P2 fix.txt:2-4'
fi

if want ruling-range-prefix-shorter; then
  setup_case ruling-range-prefix-shorter
  printf 'P2 fix.txt:2-4 — b\n' >"$CDIR/findings.md"
  bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
  write_ruling_comment 99 'refutes: P2 fix.txt:2'
  expect_ruling_refused ruling-range-prefix-shorter all-refuted 99
  expected_hint="tkt-verify $(printf '%q' "$S") --findings $(printf '%q' "$CDIR/findings.md") --ruling 99"
  grep -Fxq "$expected_hint" <<<"$refused_out" \
    || fail "ruling-range-prefix-shorter did not direct the closed finding to tkt-verify: $refused_out"
fi

if want ruling-ambiguous-prefix; then
  setup_case ruling-ambiguous-prefix
  printf 'P2 mutant shards unread: run 1 head abc — x\nP2 mutant shards unread: run 2 head def — y\n' >"$CDIR/findings.md"
  bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
  write_ruling_comment 99 'refutes: P2 mutant shards unread:'
  expect_ruling_refused ruling-ambiguous-prefix ambiguous 99
fi

if want ruling-prefix; then
setup_case ruling-prefix
printf 'P2 a.sh:12 — x\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
write_ruling_comment 99 'refutes: P2 a.sh:1'
expect_ruling_refused ruling-prefix all-refuted 99
fi

if want ruling-bad-refutes-bare; then
setup_case ruling-bad-refutes-bare
write_ruling_comment 99 'refutes: P2'
expect_ruling_refused ruling-bad-refutes-bare bad-refutes 99
fi

if want ruling-refutes-no-line-no-match; then
setup_case ruling-refutes-no-line-no-match
write_ruling_comment 99 'refutes: P2 fix.txt'
expect_ruling_refused ruling-refutes-no-line-no-match no-match 99
fi

if want ruling-author-none; then
setup_case ruling-author-none
write_ruling_comment 99 'refutes: P1 base.txt:1' '' NONE
expect_ruling_refused ruling-author-none author 99
fi

if want ruling-author-contributor; then
setup_case ruling-author-contributor
write_ruling_comment 99 'refutes: P1 base.txt:1' '' CONTRIBUTOR
expect_ruling_refused ruling-author-contributor author 99
fi

if want ruling-crlf; then
setup_case ruling-crlf
printf 'P1 fix.txt:1 — a\nP2 fix.txt:2 — b\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
write_ruling_comment 99 $'refutes: P2 fix.txt:2\r\nThis finding is not valid.\r\n'
printf 'ruling' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 99 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "ruling-crlf exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq 'FIX-INCOMPLETE round=1' <<<"$out" || fail "ruling-crlf did not preserve the P1 finding: $out"
history="$(bash "$TKT_STATE" "$S" get findings_history)"
grep -Fq 'P2 fix.txt:2 — b' "$history" && grep -Fq 'status=closed in fix round 1' "$history" || fail "ruling-crlf did not close P2 in history"
fi

if want ruling-no-refutes; then
setup_case ruling-no-refutes
write_ruling_comment 99 'The issue needs more evidence.'
expect_ruling_refused ruling-no-refutes no-refutes 99
fi

if want ruling-no-refutes-at-limit; then
setup_case ruling-no-refutes-at-limit
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 99 'The issue needs more evidence.'
expect_ruling_refused ruling-no-refutes-at-limit no-refutes 99
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "ruling-no-refutes-at-limit changed the round"
fi

if want ruling-other-issue; then
setup_case ruling-other-issue
issue="$(bash "$TKT_STATE" "$S" get issue)"
write_ruling_comment 99 'refutes: P1 heading' "$((issue + 1))"
expect_ruling_refused ruling-other-issue issue 99
fi

if want ruling-fetch-fail; then
setup_case ruling-fetch-fail
rm -f "$T/comment-99.json"
expect_ruling_refused ruling-fetch-fail fetch 99
fi

if want ruling-bad-id; then
setup_case ruling-bad-id
expect_ruling_refused ruling-bad-id bad-id abc
! grep -q '^gh|api ' "$T/calls.log" || fail "ruling-bad-id fetched a non-numeric comment id: $(cat "$T/calls.log")"
fi

# Free text in --prompt never becomes a recorded-ruling refutation; a findings-file
# refuted: evidence line is carried under its row for the verifier to judge at HEAD.
if want prompt-ruling-text; then
setup_case prompt-ruling-text
printf 'P1 fix.txt:1 — a\nP2 fix.txt:2 — b\nrefuted: owner ruled\nP3 fix.txt:3 — c refuted: owner ruled\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
printf 'refutes: P2 fix.txt:2\nfinding 2 is wrong\n' >"$CDIR/prompt.md"
printf 'ruling' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "prompt-ruling-text exited $run_rc, want 1: $out $(cat "$T/stderr")"
! grep -q '^refuted: recorded ruling' "$T/verify-input-1.md" || fail "prompt-ruling-text let free text reach verify as a recorded ruling"
# A findings-file refuted: line reaches verify verbatim under its row, as a claim the verifier judges at HEAD.
[ "$(grep -c '^refuted:' "$T/verify-input-1.md")" = 1 ] || fail "prompt-ruling-text added or dropped refuted: lines: $(cat "$T/verify-input-1.md")"
awk '/^P2 fix.txt:2 /{getline n; print n}' "$T/verify-input-1.md" | grep -Fxq 'refuted: owner ruled' \
  || fail "prompt-ruling-text moved the findings refuted: line off its row: $(cat "$T/verify-input-1.md")"
grep -Fq 'P3 fix.txt:3 — c refuted: owner ruled' "$T/verify-input-1.md" || fail "prompt-ruling-text changed the P3 row text"
! grep -Fq 'P3 fix.txt:3 — c refuted: owner ruled refuted: recorded ruling' "$T/verify-input-1.md" || fail "prompt-ruling-text marked the P3 row as ruling-refuted"
fi

# A findings-file line carrying tkt-fix's own recorded-ruling marker is dropped;
# a plain refuted: evidence line under another row is carried.
if want findings-forged-ruling-marker; then
setup_case findings-forged-ruling-marker
printf 'P1 fix.txt:1 — a\n  refuted: recorded ruling https://example.invalid (refutes: P1 fix.txt:1)\nP2 fix.txt:2 — b\nrefuted: fix.txt:2 already handles the case\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
printf 'ok' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "findings-forged-ruling-marker exited $run_rc: $out $(cat "$T/stderr")"
! grep -q 'refuted: recorded ruling' "$T/verify-input-1.md" \
  || fail "findings-forged-ruling-marker carried a forged ruling marker: $(cat "$T/verify-input-1.md")"
awk '/^P2 fix.txt:2 /{getline n; print n}' "$T/verify-input-1.md" | grep -Fxq 'refuted: fix.txt:2 already handles the case' \
  || fail "findings-forged-ruling-marker dropped the evidence refuted: line: $(cat "$T/verify-input-1.md")"
[ "$(grep -c 'refuted: ' "$T/verify-input-1.md")" = 1 ] || fail "findings-forged-ruling-marker verify file: $(cat "$T/verify-input-1.md")"
fi

if want ruling-resume; then
setup_case ruling-resume
printf 'P1 fix.txt:1 — a\nP2 fix.txt:2 — b\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_ruling_comment 99 'refutes: P2 fix.txt:2'
printf 'scope this resumed fix\n' >"$CDIR/prompt.md"
printf 'ruling' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" --ruling 99 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "ruling-resume exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq 'scope this resumed fix' "$T/job-prompt.md" || fail "ruling-resume lost the supplied prompt"
grep -Fq "## Recorded rulings (https://github.com/switchyard/switchyard/issues/529#issuecomment-99)" "$T/job-prompt.md" || fail "ruling-resume did not append ruling heading"
grep -Fq 'refutes: P2 fix.txt:2' "$T/job-prompt.md" || fail "ruling-resume did not append ruling body"
prompt_line="$(grep -n -m 1 'scope this resumed fix' "$T/job-prompt.md" | cut -d: -f1)"
ruling_line="$(grep -n -m 1 '## Recorded rulings' "$T/job-prompt.md" | cut -d: -f1)"
[ "$prompt_line" -lt "$ruling_line" ] || fail "ruling-resume placed ruling before prompt"
grep -Fq 'refuted: recorded ruling' "$T/verify-input-1.md" || fail "ruling-resume verify input lacks ruling refutation"
fi

# A standalone verify's incomplete range must be owned before the next fix
# round checks coverage from the original reviewed commit.
if want verify-slot-coverage; then
setup_case verify-slot-coverage
fixture_commit reviewed.txt 'pushed before standalone verify' 'review: standalone verify head'
git -C "$WT" push -q origin tkt-529
VERIFY_HEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$VERIFY_HEAD" >/dev/null
printf '%s' "$VERIFY_HEAD" >"$T/prhead"
cat >"$T/bin/gh" <<EOF
#!/usr/bin/env bash
printf 'gh|%s\\n' "\$*" >>"$T/calls.log"
if [ "\${1:-}" = api ] && [[ "\${2:-}" == repos/*/labels/yard-off ]]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
if [ "\${1:-}" = pr ] && [ "\${2:-}" = view ]; then
  n="\$((\$(cat "$T/gh-count") + 1))"
  printf '%s' "\$n" >"$T/gh-count"
  printf 'gh-count=%s\\n' "\$n" >>"$T/calls.log"
  content="\$(cat "$T/prhead")"
  case "\$content" in
    WT:*) head="\$(git -C "\${content#WT:}" rev-parse HEAD)";;
    *) head="\$content";;
  esac
  if [ "\$n" = 1 ]; then jq -cn --arg head "\$head" '{headRefOid:\$head}'
  else printf '%s\\n' "\$head"; fi
  exit \$?
fi
exit 2
EOF
chmod +x "$T/bin/gh"
printf '0' >"$T/gh-count"
printf 'incomplete' >"$T/vermode"
run_rc=0; out="$(bash "$TKT_VERIFY" "$S" --findings "$CDIR/findings.md" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "standalone incomplete verify exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -q 'TKT tkt-verify FIX-INCOMPLETE' <<<"$out" || fail "standalone verify did not return FIX-INCOMPLETE: $out calls=$(cat "$T/calls.log")"
# Only the PR-head read is needed; verify does not query PR-body text.
[ "$(grep -c '^gh|.*--json headRefOid' "$T/calls.log")" = 1 ] \
  && [ "$(grep -c '^gh|.*--json body' "$T/calls.log" || true)" = 0 ] \
  && [ "$(cat "$T/gh-count")" = 1 ] || fail "standalone verify made unexpected gh calls: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.start)" = "$OLD" ] || fail "standalone verify did not record round 1 start"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$VERIFY_HEAD" ] || fail "standalone verify did not record round 1 head"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.findings)" = "$CDIR/findings.md" ] || fail "standalone verify did not record its input findings"
printf 'WT:%s' "$WT" >"$T/prhead"
printf 'incomplete' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "tkt-fix after standalone verify exited $run_rc, want 1: $out $(cat "$T/stderr") gh-count=$(cat "$T/gh-count") calls=$(cat "$T/calls.log")"
! grep -q 'FINDINGS-UNACCOUNTED' <<<"$out" || fail "standalone verify slot did not account for the reviewed..HEAD commits: $out"
cp "$T/gh-original" "$T/bin/gh"
fi

# History: a later verify receives round 0's finding with its original round
# label, alongside findings raised by the first verify round.
if want history; then
setup_case history
printf 'P1 round 0 original finding\n' >"$CDIR/findings.md"
printf 'history-one' >"$T/vermode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "history round 1 incomplete exited 0"
rc=$?; [ "$rc" = "1" ] || fail "history round 1 exited $rc, want 1"
grep -q 'FIX-INCOMPLETE round=1' <<<"$out" || fail "history round 1 verdict missing"
printf 'history-two' >"$T/vermode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "history round 2 exited $?"
grep -q 'FIX-OK' <<<"$out" || fail "history round 2 did not verify"
input="$T/verify-input-2.md"
grep -Fq 'P1 round 0 original finding' "$input" || fail "round 2 verify input lost round 0's finding"
grep -Fq 'raised in review round 0' "$input" || fail "round 2 verify input does not label round 0"
grep -Fq 'P1 finding raised in round 1' "$input" || fail "round 2 verify input lost round 1's finding"
grep -Fq 'status=closed in fix round 1' "$input" || fail "round 2 verify input lost round 0's closure round"
grep -Fq 'Earlier fix rounds in this diff: 1' "$input" || fail "round 2 verify input does not state earlier-round coverage"

fi

if want findings-overwrite-repair; then
setup_case findings-overwrite-repair
FINDINGS_PATH="$CDIR/run/switchyard-529-fix-round-1-findings.md"
printf 'existing findings\n' >"$FINDINGS_PATH"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>&1)" || run_rc=$?
[ "$run_rc" = "2" ] || fail "findings-overwrite-repair exited $run_rc, want 2: $out"
grep -Fq 'refusing to overwrite unrecorded round findings' <<<"$out" || fail "findings-overwrite-repair did not refuse overwrite: $out"
grep -Fq 'stop: report this refusal to flywheel; a role repairs it with tkt-state --repair <ruling URL> ...' <<<"$out" || fail "findings-overwrite-repair omitted the stop/report route: $out"
grep -Fq "tkt-state --repair <ruling URL> $S set fix_round.1.findings $FINDINGS_PATH" <<<"$out" || fail "findings-overwrite-repair omitted concrete re-record command: $out"
fi

if want missing-round-findings; then
setup_case missing-round-findings
printf 'round one fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
  git -C "$WT" commit -qm 'fix: round one'
git -C "$WT" push -q origin tkt-529
ROUND1_HEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$ROUND1_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.head "$ROUND1_HEAD" >/dev/null
FIX_ROUND_FINDINGS="$CDIR/run/switchyard-529-fix-round-1-findings.md"
REPAIR_PROMPT="$CDIR/missing-round-findings-prompt.md"
printf 'verify only the repaired round delta\n' >"$REPAIR_PROMPT"
bash "$TKT_STATE" "$S" set job.fix2 j1 >/dev/null
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$REPAIR_PROMPT" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "missing-round-findings exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq "FINDINGS-UNACCOUNTED commits=$ROUND1_HEAD" <<<"$out" || fail "missing-round-findings did not list its commit: $(head -n 1 <<<"$out")"
grep -Fq "rounds missing findings=1" <<<"$out" || fail "missing-round-findings did not name round 1: $out"
repair_command="$(sed -n 's/^repair command: //p' <<<"$out")"
[ -n "$repair_command" ] || fail "missing-round-findings omitted repair command: $out"
grep -Fq -- "--resume j1 --prompt $REPAIR_PROMPT" <<<"$repair_command" || fail "missing-round-findings repair did not retain its supplied prompt: $repair_command"
printf 'P1 fix.txt:1 — round one finding\n' >"$FIX_ROUND_FINDINGS"
# This repair resumes a NEEDS_CONTEXT continuation after the round-2 boundary.
write_job_record j1 "$ROUND1_HEAD" "$ROUND1_HEAD" "" NEEDS_CONTEXT
repair_command="${repair_command//<ruling URL>/https://github.com/switchyard/switchyard/issues/2474#issuecomment-2474001}"
repair_out="$(eval "$repair_command" 2>"$T/stderr")" || fail "printed missing-round-findings repair failed: $(head -n 3 <<<"$repair_out") $(cat "$T/stderr")"
head -n 1 <<<"$repair_out" | grep -q 'TKT tkt-fix FIX-OK' || fail "printed missing-round-findings repair did not pass coverage: $(head -n 1 <<<"$repair_out")"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.findings)" = "$FIX_ROUND_FINDINGS" ] || fail "missing-round-findings repair did not record the restored file"
grep -q '^review-pr|' "$T/calls.log" || fail "missing-round-findings repair did not reach review-pr"
fi

if want findings-empty-argument; then
setup_case findings-empty-argument
EMPTY_FINDINGS="$CDIR/empty-findings.md"
printf 'no open findings\n' >"$EMPTY_FINDINGS"
before_fixslot="$(bash "$TKT_STATE" "$S" get fixslot 2>/dev/null || true)"
run_rc=0; out="$(bash "$TKT" "$S" --verify --findings "$EMPTY_FINDINGS" 2>"$T/stderr")" || run_rc=$?
expect_findings_empty_refusal findings-empty-argument "$EMPTY_FINDINGS" "$out" "$run_rc" "$before_fixslot"
fi

# Readers match column-0 `P[123] `, so a bulleted, bolded or P0-only row is no row.
if want findings-empty-markup; then
setup_case findings-empty-markup
EMPTY_FINDINGS="$CDIR/markup-findings.md"
before_fixslot="$(bash "$TKT_STATE" "$S" get fixslot 2>/dev/null || true)"
for row in '- P1 x' '**P1** x' 'P0 x'; do
  printf '%s\n' "$row" >"$EMPTY_FINDINGS"
  run_rc=0; out="$(bash "$TKT" "$S" --verify --findings "$EMPTY_FINDINGS" 2>"$T/stderr")" || run_rc=$?
  expect_findings_empty_refusal "findings-empty-markup ($row)" "$EMPTY_FINDINGS" "$out" "$run_rc" "$before_fixslot"
done
fi

if want findings-empty-state-ruling; then
setup_case findings-empty-state-ruling
EMPTY_FINDINGS="$CDIR/empty-state-findings.md"
printf 'no open findings\n' >"$EMPTY_FINDINGS"
bash "$TKT_STATE" "$S" set findings "$EMPTY_FINDINGS" >/dev/null
bash "$TKT_STATE" "$S" set round 2 >/dev/null
issue="$(bash "$TKT_STATE" "$S" get issue)"
write_ruling_comment 99 'grants: round 3' "$issue" OWNER '2026-11-14T00:00:00Z'
before_fixslot="$(bash "$TKT_STATE" "$S" get fixslot 2>/dev/null || true)"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 99 2>"$T/stderr")" || run_rc=$?
expect_findings_empty_refusal findings-empty-state-ruling "$EMPTY_FINDINGS" "$out" "$run_rc" "$before_fixslot"
fi

if want findings-stale-state; then
setup_case findings-stale-state
seed_prior_findings same
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
expect_findings_stale_refusal findings-stale-state "$CDIR/findings.md" "$out" "$run_rc"
fi

if want findings-stale-explicit; then
setup_case findings-stale-explicit
seed_prior_findings same
run_rc=0; out="$(bash "$TKT" "$S" --verify --findings "$CDIR/findings.md" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "findings-stale-explicit exited $run_rc: $out $(cat "$T/stderr")"
grep -Fq 'TKT tkt-fix FIX-OK' <<<"$out" || fail "findings-stale-explicit did not complete its dispatch: $out"
expect_slot fix2
cmp -s "$CDIR/findings.md" "$T/job-findings.md" || fail "findings-stale-explicit did not dispatch the explicit findings file"
fi

if want findings-stale-different; then
setup_case findings-stale-different
seed_prior_findings different
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "findings-stale-different exited $run_rc: $out $(cat "$T/stderr")"
grep -Fq 'TKT tkt-fix FIX-OK' <<<"$out" || fail "findings-stale-different did not dispatch: $out"
expect_slot fix2
cmp -s "$CDIR/findings.md" "$T/job-findings.md" || fail "findings-stale-different dispatched the wrong findings file"
fi

if want findings-stale-unverified; then
setup_case findings-stale-unverified
seed_prior_findings same
# The slot's job never finished (STOP-LIST, cancelled, errored, STALLED or
# BLOCKED): its findings were recorded but never verified, so resending is correct.
bash "$TKT_STATE" "$S" set fix_round.1.verify_slot "" >/dev/null || fail "unverify prior slot"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "findings-stale-unverified exited $run_rc: $out $(cat "$T/stderr")"
grep -Fq 'FINDINGS-STALE' <<<"$out" && fail "findings-stale-unverified refused an unverified slot: $out"
grep -Fq 'TKT tkt-fix FIX-OK' <<<"$out" || fail "findings-stale-unverified did not dispatch: $out"
expect_slot fix2
fi

if want no-p-round-findings; then
setup_case no-p-round-findings
printf 'round one fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: round one'
ROUND1_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$ROUND1_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.head "$ROUND1_HEAD" >/dev/null
ROUND1_FINDINGS="$CDIR/run/switchyard-529-fix-round-1-findings.md"
printf 'no open findings\n' >"$ROUND1_FINDINGS"
bash "$TKT_STATE" "$S" set fix_round.1.findings "$ROUND1_FINDINGS" >/dev/null
REPAIR_PROMPT="$CDIR/no-p-round-findings-prompt.md"
printf 'verify only the repaired round delta\n' >"$REPAIR_PROMPT"
bash "$TKT_STATE" "$S" set job.fix2 j1 >/dev/null
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$REPAIR_PROMPT" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "no-p-round-findings exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq "FINDINGS-UNACCOUNTED commits=$ROUND1_HEAD" <<<"$out" || fail "no-p-round-findings did not leave the commit unaccounted: $out"
grep -Fq "round 1 findings file has no column-0 P1/P2/P3 lines: $ROUND1_FINDINGS" <<<"$out" || fail "no-p-round-findings did not name the file: $out"
grep -Fq 'round 1 findings must be written as column-0 P<n> <path>:<line> — ... lines' <<<"$out" || fail "no-p-round-findings omitted the required format: $out"
grep -Fq 'write a NEW findings file' <<<"$out" || fail "no-p-round-findings did not require a new append-only file: $out"
new_path="$(sed -n 's/^write a NEW findings file for round 1 (originals are append-only; do not edit): //p' <<<"$out")"
[ -n "$new_path" ] || fail "no-p-round-findings omitted a new file path: $out"
[ "$new_path" != "$ROUND1_FINDINGS" ] || fail "no-p-round-findings proposed editing the original findings file"
repair_command="$(sed -n 's/^repair command: //p' <<<"$out")"
grep -Fq "tkt-state --repair <ruling URL> $S set fix_round.1.findings $new_path" <<<"$repair_command" || fail "no-p-round-findings repair command did not record the new file: $repair_command"
grep -Fq -- "--resume j1 --prompt $REPAIR_PROMPT" <<<"$repair_command" || fail "no-p-round-findings repair did not retain its supplied prompt: $repair_command"
printf 'P1 fix.txt:1 — replacement finding\n' >"$new_path"
# The follow-up is a NEEDS_CONTEXT continuation, so it stays exempt at round 2.
write_job_record j1 "$ROUND1_HEAD" "$ROUND1_HEAD" "" NEEDS_CONTEXT
repair_command="${repair_command//<ruling URL>/https://github.com/switchyard/switchyard/issues/2474#issuecomment-2474001}"
repair_out="$(eval "$repair_command" 2>"$T/stderr")" || fail "printed no-p-round-findings repair failed: $(head -n 3 <<<"$repair_out") $(cat "$T/stderr")"
head -n 1 <<<"$repair_out" | grep -q 'TKT tkt-fix FIX-OK' || fail "printed no-p-round-findings repair did not pass coverage: $(head -n 1 <<<"$repair_out")"
[ "$(cat "$ROUND1_FINDINGS")" = 'no open findings' ] || fail "no-p-round-findings modified the append-only original"
fi

if want no-p-round-findings-many-commits; then
setup_case no-p-round-findings-many-commits
ROUND1_FINDINGS="$CDIR/run/switchyard-529-fix-round-1-findings.md"
printf 'no open findings\n' >"$ROUND1_FINDINGS"
for ((n=1; n<=22; n++)); do
  printf 'commit %s\n' "$n" >"$WT/fix.txt"
  git -C "$WT" add fix.txt
  git -C "$WT" commit -qm "fix: commit $n"
done
ROUND1_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$ROUND1_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.head "$ROUND1_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.findings "$ROUND1_FINDINGS" >/dev/null
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "no-p-round-findings-many-commits exited $run_rc, want 1: $out $(cat "$T/stderr")"
[ "$(grep -F -c "round 1 findings file has no column-0 P1/P2/P3 lines: $ROUND1_FINDINGS" <<<"$out" || true)" = "1" ] || fail "no-p-round-findings-many-commits did not dedupe the invalid-file note: $out"
[ "$(grep -F -c 'round 1 findings must be written as column-0 P<n> <path>:<line> — ... lines' <<<"$out" || true)" = "1" ] || fail "no-p-round-findings-many-commits did not dedupe the format note: $out"
repair_command="$(sed -n 's/^repair command: //p' <<<"$out")"
[ -n "$repair_command" ] || fail "no-p-round-findings-many-commits lost its repair command: $out"
[ "$(tail -n 1 <<<"$out")" = "repair command: $repair_command" ] || fail "no-p-round-findings-many-commits did not leave the repair command last: $out"
fi

if want since-not-ancestor; then
setup_case since-not-ancestor
# The reviews covered a lane commit, then the branch was rewritten onto main.
printf 'reviewed lane\n' >>"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'lane: reviewed head'
OLD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set reviewed "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set head "$OLD" >/dev/null
git -C "$WT" checkout -q main
git -C "$WT" checkout -q -B tkt-529 main
printf 'rebased lane\n' >>"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'lane: rebased head'
REBASED_HEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$REBASED_HEAD" >/dev/null
printf 'done' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "since-not-ancestor exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq "SINCE-NOT-ANCESTOR since=$OLD head=" <<<"$out" || fail "since-not-ancestor verdict missing: $out"
grep -Fq 'FINDINGS-UNACCOUNTED' <<<"$out" && fail "since-not-ancestor reported unaccounted findings: $out"
grep -Fq 'branch history was rewritten after the review' <<<"$out" || fail "since-not-ancestor did not explain the rewrite: $out"
grep -Fq 'no tool re-reviews a rewritten history yet (#1781); stop and ask the steward' <<<"$out" || fail "since-not-ancestor omitted its stop-and-ask route: $out"
grep -Fq -- '--from review' <<<"$out" && fail "since-not-ancestor routes to tkt-build --from review, which refuses a set reviewed: $out"
grep -Fq 'rebased equivalent' <<<"$out" && fail "since-not-ancestor still routes to a hand write of reviewed: $out"
fi

if want unknown-gap-repair; then
setup_case unknown-gap-repair
# This hand commit landed after review but before round 1's recorded start.
printf 'hand commit\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'hand: between review and round start'
HAND_HEAD="$(git -C "$WT" rev-parse HEAD)"
printf 'round start marker\n' >>"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'round: start marker'
ROUND_START="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" merge-base --is-ancestor "$HAND_HEAD" "$ROUND_START" || fail "unknown-gap-repair hand commit is not before round start"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$ROUND_START" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.start "$ROUND_START" >/dev/null
printf 'done' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "unknown-gap-repair exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq 'FINDINGS-UNACCOUNTED' <<<"$out" || fail "unknown-gap-repair did not report uncovered hand work: $out"
grep -Fq "tkt-state --repair <ruling URL> $S set fix_round.1.start $OLD && tkt-fix $S --verify --since $OLD" <<<"$out" || fail "unknown-gap-repair omitted repair command: $out"
grep -Fq 'stop: report this refusal to flywheel; a role repairs it with tkt-state --repair <ruling URL> ...' <<<"$out" || fail "unknown-gap-repair omitted stop/report route: $out"
[ -n "$HAND_HEAD" ] || fail "unknown-gap-repair fixture did not make its hand commit"
fi

if want unknown-gap-round2; then
setup_case unknown-gap-round2
printf 'P1 fix.txt:1 — round one\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
printf 'round one fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: round one'
ROUND1_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$ROUND1_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
record_test_round 1 "$ROUND1_HEAD"
printf 'hand commit\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'hand: before round two start'
HAND_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$HAND_HEAD" >/dev/null
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "unknown-gap-round2 no-prompt exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq "FINDINGS-UNACCOUNTED commits=$HAND_HEAD" <<<"$out" || fail "unknown-gap-round2 did not report its hand commit: $out"
repair_command="$(sed -n 's/^repair command: //p' <<<"$out")"
grep -Fq -- "tkt-fix $S --verify --since $OLD --resume j1 --prompt <file>" <<<"$repair_command" || fail "unknown-gap-round2 no-prompt repair omitted the literal prompt placeholder: $repair_command"
grep -Fq "write a prompt scoping the verify to the round's delta" <<<"$out" || fail "unknown-gap-round2 no-prompt omitted its scoped prompt note: $out"
[[ "$repair_command" != *"$HOME/.agents/skills/review-loop/briefs/fix.md"* ]] || fail "unknown-gap-round2 no-prompt used the fix brief as its verify prompt: $repair_command"
# A supplied prompt must survive the refusal and appear in the printed repair.
REPAIR_PROMPT="$CDIR/round-two-delta.md"
printf 'verify only the round two delta\n' >"$REPAIR_PROMPT"
write_job_record j1 "$ROUND1_HEAD" "$HAND_HEAD" "" NEEDS_CONTEXT
write_ruling_comment 99 'refutes: P1 fix.txt:1'
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$REPAIR_PROMPT" --ruling 99 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "unknown-gap-round2 supplied-prompt exited $run_rc, want 1: $out $(cat "$T/stderr")"
repair_command="$(sed -n 's/^repair command: //p' <<<"$out")"
grep -Fq -- "tkt-fix $S --verify --since $OLD --resume j1 --prompt $REPAIR_PROMPT --ruling 99" <<<"$repair_command" || fail "unknown-gap-round2 repair omitted the supplied prompt or ruling: $repair_command"
# The repair note asks for ownership metadata. Once recorded, the printed
# command must be executable and move past coverage.
ROUND2_HEAD="$(bash "$TKT_STATE" "$S" get fix_round.2.head)"
bash "$TKT_STATE" "$S" set fix_round.2.start "$ROUND1_HEAD" >/dev/null
repair_out="$(eval "$repair_command" 2>"$T/stderr")" || fail "printed unknown-gap-round2 repair failed: $(head -n 3 <<<"$repair_out") $(cat "$T/stderr")"
head -n 1 <<<"$repair_out" | grep -q 'TKT tkt-fix FIX-OK' || fail "printed unknown-gap-round2 repair did not pass coverage: $(head -n 1 <<<"$repair_out")"
[ -n "$ROUND2_HEAD" ] || fail "unknown-gap-round2 had no recorded round head"
fi

run_grant_unaccounted_repair() {
  local name="$1" grant_id="$2" body="$3" run_rc=0 out repair_command hand_head fix_head repair_prompt repair_out repair_rc=0
  printf 'P1 fix.txt:1 — granted fix finding\nP2 fix.txt:2 — another open finding\n' >"$CDIR/findings.md"
  bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
  bash "$TKT_STATE" "$S" set round 4 >/dev/null
  bash "$TKT_STATE" "$S" set fixslot 4 >/dev/null
  fixture_commit base.txt 'hand commit before granted fix' 'hand: before granted fix'
  hand_head="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" push -q origin tkt-529
  bash "$TKT_STATE" "$S" set head "$hand_head" >/dev/null
  write_ruling_comment "$grant_id" "$body"
  : >"$T/log-git-pushes"

  out="$(bash "$TKT" "$S" --verify --ruling "$grant_id" 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 1 ] || fail "$name initial granted fix exited $run_rc, want FINDINGS-UNACCOUNTED: $out $(cat "$T/stderr")"
  grep -Fq "FINDINGS-UNACCOUNTED commits=$hand_head" <<<"$out" \
    || fail "$name did not report the pre-dispatch commit as unaccounted: $out"
  [ "$(bash "$TKT_STATE" "$S" get grant.5 | cut -d' ' -f1)" = "$grant_id" ] \
    || fail "$name did not record grant.5 at dispatch"
  [ "$(bash "$TKT_STATE" "$S" get fix_round.6.grant)" = "$grant_id" ] \
    || fail "$name did not record the dispatched slot's grant"
  fix_head="$(git -C "$WT" rev-parse HEAD)"
  [ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$fix_head" ] \
    || fail "$name granted fix was not pushed"
  grep -q ' push ' "$T/git-pushes.log" || fail "$name did not exercise the push path"

  repair_command="$(sed -n 's/^repair command: //p' <<<"$out")"
  [[ "$repair_command" == *"tkt-fix $S --verify --since $OLD --resume j1 --prompt <file>"* ]] \
    || fail "$name printed an unexpected repair command: $repair_command"
  repair_prompt="$CDIR/round-delta.md"
  printf 'Verify the granted round delta.\n' >"$repair_prompt"
  write_job_record j1 "$hand_head" "$fix_head" "" NEEDS_CONTEXT
  printf 'pushed' >"$T/jobmode"
  repair_command="${repair_command//<file>/$repair_prompt}"
  repair_out="$(eval "$repair_command" 2>"$T/stderr")" || repair_rc=$?
  ! grep -Fq "RULING-REFUSED reason=reused comment=$grant_id" <<<"$repair_out" \
    || fail "$name printed repair command repeated its spent grant and was refused reused: $repair_out"
  [[ "$repair_command" != *"--ruling $grant_id"* ]] \
    || fail "$name printed repair command still repeats its spent grant: $repair_command"
  [ "$repair_rc" = 1 ] || fail "$name repair exited $repair_rc, want the remaining coverage report: $repair_out $(cat "$T/stderr")"
  grep -Fq 'FINDINGS-UNACCOUNTED' <<<"$repair_out" \
    || fail "$name repair did not reach round verification: $repair_out"
  grep -q '^job|.*--resume j1' "$T/calls.log" \
    || fail "$name printed repair command did not resume the recorded fix job: $(cat "$T/calls.log")"
}

if want grant-unaccounted-repair; then
setup_case grant-unaccounted-repair
run_grant_unaccounted_repair grant-unaccounted-repair 960 'grants: round 5'
fi

if want grant-mixed-unaccounted-repair; then
setup_case grant-mixed-unaccounted-repair
run_grant_unaccounted_repair grant-mixed-unaccounted-repair 961 $'grants: round 5\nrefutes: P2 fix.txt:2'
fi

if want grant-unspent-recovery-hint; then
setup_case grant-unspent-recovery-hint
printf 'no column-zero finding rows\n' >"$CDIR/findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/findings.md" >/dev/null
bash "$TKT_STATE" "$S" set round 4 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 4 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
fixture_commit fix.txt 'un-pushed round four fix' 'fix: un-pushed round four fix'
UNPUSHED_HEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set fix_round.4.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.4.head "$UNPUSHED_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set job.fix4 j4 >/dev/null
write_job_record j4 "$OLD" "$UNPUSHED_HEAD"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
write_ruling_comment 962 'grants: round 5'
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 962 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "grant-unspent-recovery-hint exited $run_rc, want FINDINGS-UNACCOUNTED: $out $(cat "$T/stderr")"
grep -Fq "FINDINGS-UNACCOUNTED commits=$UNPUSHED_HEAD" <<<"$out" \
  || fail "grant-unspent-recovery-hint did not report the missing round findings: $out"
repair_command="$(sed -n 's/^repair command: //p' <<<"$out")"
grep -Fq -- "--ruling 962" <<<"$repair_command" \
  || fail "grant-unspent-recovery-hint dropped its not-yet-spent grant: $repair_command"
[ -z "$(bash "$TKT_STATE" "$S" get grant.5 2>/dev/null || true)" ] \
  || fail "grant-unspent-recovery-hint recorded grant.5 without dispatch"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.4.grant 2>/dev/null || true)" ] \
  || fail "grant-unspent-recovery-hint recorded a slot grant without dispatch"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$UNPUSHED_HEAD" ] \
  || fail "grant-unspent-recovery-hint did not recover and push the existing fix"
fi

if want unknown-gap-fresh-prompt; then
setup_case unknown-gap-fresh-prompt
printf 'round one fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: round one'
ROUND1_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$ROUND1_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
record_test_round 1 "$ROUND1_HEAD"
printf 'hand commit\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'hand: before round two start'
HAND_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$HAND_HEAD" >/dev/null
FRESH_CONTEXT="$CDIR/fresh-context.md"
printf 'context for a fresh fix job\n' >"$FRESH_CONTEXT"
run_rc=0; out="$(bash "$TKT" "$S" --verify --prompt "$FRESH_CONTEXT" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "unknown-gap-fresh-prompt exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq "FINDINGS-UNACCOUNTED commits=$HAND_HEAD" <<<"$out" || fail "unknown-gap-fresh-prompt did not report the hand commit: $out"
repair_command="$(sed -n 's/^repair command: //p' <<<"$out")"
grep -Fq -- "tkt-fix $S --verify --since $OLD --resume j1 --prompt <file>" <<<"$repair_command" || fail "unknown-gap-fresh-prompt repair did not keep the prompt placeholder: $repair_command"
[[ "$repair_command" != *"$FRESH_CONTEXT"* ]] || fail "unknown-gap-fresh-prompt was misused as a resume prompt: $repair_command"
[ -s "$T/job-findings.md" ] || fail "unknown-gap-fresh-prompt did not deliver a fresh-job findings payload"
fi

if want round-ownership; then
setup_case round-ownership
# A prior commit is in the verify range, but round 1 has no ownership record.
# The round-2 head must not make that earlier commit look like round 2's work.
printf 'earlier round fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: unrecorded earlier round'
git -C "$WT" push -q origin tkt-529
EARLIER_HEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$EARLIER_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.1.head 2>/dev/null || true)" ] || fail "round-ownership: round 1 unexpectedly has a head record"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.1.findings 2>/dev/null || true)" ] || fail "round-ownership: round 1 unexpectedly has findings"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" -ne 0 ] || fail "round-ownership accepted an earlier commit with no round-1 record: $out"
[ "$run_rc" = "1" ] || fail "round-ownership exited $run_rc, want 1"
grep -Fq "FINDINGS-UNACCOUNTED commits=$EARLIER_HEAD" <<<"$out" || fail "round-ownership did not refuse the earlier commit: $out"
grep -q '^review-pr|' "$T/calls.log" && fail "round-ownership ran review-pr on uncovered commits"
fi

# Merging main into the branch brings main's own commits into since..head.
# Coverage walks the branch's first-parent chain, so clean main merges before
# a round need the exemption while merges with hand edits need an owner.

# Advance main by one commit, push it, and merge main into the branch.
# Sets MAIN_COMMIT and MERGE.
merge_main() {
  git -C "$WT" checkout -q main
  printf 'main moved\n' >>"$WT/main.txt"
  git -C "$WT" add main.txt
  git -C "$WT" commit -qm 'main: unrelated commit'
  MAIN_COMMIT="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" push -q origin main
  git -C "$WT" checkout -q tkt-529
  git -C "$WT" merge -q --no-edit main
  if [ "${1:-}" = hand-edit ]; then
    printf 'manual merge edit\n' >>"$WT/main.txt"
    git -C "$WT" add main.txt
    git -C "$WT" commit --amend -q --no-edit
  fi
  MERGE="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" push -q origin tkt-529
}

# $1 is the case name; $2 is "in" (round 1 ends at the merge) or "after"
# (round 1 ends before it). Optional $3 creates a hand-edited merge.
# Sets ROUND1_FIX, MAIN_COMMIT, MERGE.
setup_main_merge() {
  setup_case "$1"
  # A lane commit, so the reviewed head (and round 1's start) is on the
  # branch and main's later commit does not descend from it.
  printf 'lane\n' >>"$WT/base.txt"
  git -C "$WT" add base.txt
  git -C "$WT" commit -qm 'lane: work'
  OLD="$(git -C "$WT" rev-parse HEAD)"
  bash "$TKT_STATE" "$S" set reviewed "$OLD" >/dev/null
  printf 'round one fix\n' >"$WT/fix.txt"
  git -C "$WT" add fix.txt
  git -C "$WT" commit -qm 'fix: round one'
  ROUND1_FIX="$(git -C "$WT" rev-parse HEAD)"
  merge_main "${3:-}"
  bash "$TKT_STATE" "$S" set head "$MERGE" >/dev/null
  bash "$TKT_STATE" "$S" set round 1 >/dev/null
  bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
  if [ "$2" = in ]; then record_test_round 1 "$MERGE"; else record_test_round 1 "$ROUND1_FIX"; fi
}

if want main-merge-before-round; then
setup_case main-merge-before-round
# A clean main merge landed after review and before round 1 began.
printf 'lane\n' >>"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'lane: work'
OLD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set reviewed "$OLD" >/dev/null
merge_main
printf 'round one fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: round one'
ROUND1_FIX="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$ROUND1_FIX" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
record_test_round 1 "$ROUND1_FIX"
bash "$TKT_STATE" "$S" set fix_round.1.start "$MERGE" >/dev/null
AUTO_TREE="$(git -C "$WT" merge-tree --write-tree "$MERGE^1" "$MERGE^2")" || fail "main-merge-before-round could not compute automatic merge tree"
[ "$(git -C "$WT" rev-parse "$MERGE^{tree}")" = "$AUTO_TREE" ] || fail "main-merge-before-round merge tree is not clean"
git -C "$WT" merge-base --is-ancestor "$MERGE^2" origin/main || fail "main-merge-before-round second parent is not on origin/main"
out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || fail "main-merge-before-round exited $?: $(head -n 3 <<<"$out") $(cat "$T/stderr")"
grep -Fq 'FINDINGS-UNACCOUNTED' <<<"$out" && fail "main-merge-before-round reported unowned clean merge: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "main-merge-before-round bad verdict: $(head -n 1 <<<"$out")"
fi

if want carried-reviewed; then
# State as tkt-verify's carry-forward leaves it (#2577): reviewed = a clean merge of
# main onto the reviewed head R, journaled. The next fix round starts at the merge.
setup_case carried-reviewed
printf 'lane\n' >>"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'lane: work'
CARRY_R="$(git -C "$WT" rev-parse HEAD)"
merge_main
bash "$TKT_STATE" "$S" set reviewed "$MERGE" >/dev/null
bash "$TKT_STATE" "$S" set head "$MERGE" >/dev/null
bash "$TKT_STATE" "$S" journal "tkt-verify carry-reviewed $CARRY_R -> $MERGE merge-of-main patch-id $(printf '%040d' 1)" >/dev/null
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$CARRY_R" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "carried-reviewed --since R exited $run_rc, want 2: $out"
grep -Fq "tkt-fix: --since $CARRY_R conflicts with reviewed $MERGE" "$T/stderr" \
  || fail "carried-reviewed --since R refusal missing: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "carried-reviewed --since R dispatched a job"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "carried-reviewed exited $?: $(head -n 3 <<<"$out") $(cat "$T/stderr")"
NEW="$(git -C "$WT" rev-parse HEAD)"
[ "$NEW" != "$MERGE" ] || fail "carried-reviewed fix round made no commit"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "carried-reviewed bad verdict: $(head -n 1 <<<"$out")"
grep -Fq 'FINDINGS-UNACCOUNTED' <<<"$out" && fail "carried-reviewed left the round's commit unaccounted: $out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.start)" = "$MERGE" ] \
  || fail "carried-reviewed round start is not the merge: $(bash "$TKT_STATE" "$S" get fix_round.1.start)"
grep -Fq -- "--head $NEW " "$T/calls.log" || fail "carried-reviewed verify did not review head $NEW: $(cat "$T/calls.log")"
grep -Fq -- "--since $MERGE" "$T/calls.log" \
  || fail "carried-reviewed verify did not run $MERGE..$NEW: $(cat "$T/calls.log")"
fi

if want main-merge; then
setup_main_merge main-merge in
out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || fail "main-merge exited $?: $(head -n 3 <<<"$out") $(cat "$T/stderr")"
grep -Fq "$MAIN_COMMIT" <<<"$out" && fail "main-merge reported main's commit: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "main-merge bad verdict: $(head -n 1 <<<"$out")"

setup_main_merge main-merge-unowned after hand-edit
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || run_rc=$?
AUTO_TREE="$(git -C "$WT" merge-tree --write-tree "$MERGE^1" "$MERGE^2")" || fail "main-merge-unowned could not compute automatic merge tree"
[ "$(git -C "$WT" rev-parse "$MERGE^{tree}")" != "$AUTO_TREE" ] || fail "main-merge-unowned merge tree has no hand edit"
[ "$run_rc" = "1" ] || fail "main-merge-unowned exited $run_rc, want 1: $out"
grep -Fq "FINDINGS-UNACCOUNTED commits=$MERGE" <<<"$out" || fail "main-merge-unowned did not report only the merge: $(head -n 1 <<<"$out")"
grep -Fq "$MAIN_COMMIT" <<<"$out" && fail "main-merge-unowned reported main's commit: $(head -n 1 <<<"$out")"
grep -q '^review-pr|' "$T/calls.log" && fail "main-merge-unowned ran review-pr on uncovered commits"
grep -Fq "conflicted-merge-of-main" "${S%.state}.journal" && fail "main-merge-unowned: moved a start over a conflict-free merge"
fi

if want main-merge-multi; then
# Two main merges with a fix commit between them, across two rounds:
# round 1 is fix, merge; round 2 is fix, merge.
setup_main_merge main-merge-multi in
MAIN1="$MAIN_COMMIT"
printf 'round two fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: round two'
merge_main
MAIN2="$MAIN_COMMIT"
bash "$TKT_STATE" "$S" set head "$MERGE" >/dev/null
# round counts verify rounds; 1 keeps this run under the two-round limit.
bash "$TKT_STATE" "$S" set fixslot 2 >/dev/null
record_test_round 2 "$MERGE"
out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || fail "main-merge-multi exited $?: $(head -n 3 <<<"$out") $(cat "$T/stderr")"
grep -Fq "$MAIN1" <<<"$out" && fail "main-merge-multi reported main's first commit: $(head -n 1 <<<"$out")"
grep -Fq "$MAIN2" <<<"$out" && fail "main-merge-multi reported main's second commit: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "main-merge-multi bad verdict: $(head -n 1 <<<"$out")"
fi

# A resolve job's conflicted merge of main between rounds belongs to the round
# before it (#2537, DECISION-2537-1). Without a job record it is a lane's merge:
# round 2's start moves back over it while round 2 has no verify (#2562), and
# it stays unaccounted once that verify has run.
if want job-merge; then
for jm_mode in job nojob nojob-verified; do
setup_case "job-merge-$jm_mode"
printf 'lane\n' >>"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'lane: work'
OLD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set reviewed "$OLD" >/dev/null
git -C "$WT" checkout -q main
printf 'main side\n' >"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'main: base'
git -C "$WT" push -q origin main
git -C "$WT" checkout -q tkt-529
printf 'round one side\n' >"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'fix: round one'
ROUND1_FIX="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-edit main >/dev/null 2>&1 && fail "job-merge: expected conflict"
printf 'both sides\n' >"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m 'resolve main' || fail "job-merge: resolve"
MERGE="$(git -C "$WT" rev-parse HEAD)"
printf 'round two fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: round two'
ROUND2_FIX="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$ROUND2_FIX" >/dev/null
bash "$TKT_STATE" "$S" set fixslot 2 >/dev/null
record_test_round 1 "$ROUND1_FIX"
record_test_round 2 "$ROUND2_FIX"
bash "$TKT_STATE" "$S" set fix_round.2.start "$MERGE" >/dev/null
[ "$jm_mode" != nojob-verified ] || bash "$TKT_STATE" "$S" set fix_round.2.verify_job jobverify2 >/dev/null
mkdir -p "$T/jm-jobs"; rm -f "$T/jm-jobs"/*
if [ "$jm_mode" = job ]; then
  jq -n --args '{result:{changeSet:{newCommits:$ARGS.positional}}}' "$MERGE" >"$T/jm-jobs/jobaaaa1.json"
  bash "$TKT_STATE" "$S" set job.fix1 jobaaaa1 >/dev/null
fi
export DELEGATE_JOBS_DIR="$T/jm-jobs"
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || run_rc=$?
unset DELEGATE_JOBS_DIR
if [ "$jm_mode" = job ]; then
  [ "$run_rc" = 0 ] || fail "job-merge exited $run_rc: $(head -n 3 <<<"$out") $(cat "$T/stderr")"
  grep -Fq FINDINGS-UNACCOUNTED <<<"$out" && fail "job-merge: merge still unaccounted: $out"
  head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "job-merge bad verdict: $(head -n 1 <<<"$out")"
  [ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$MERGE" ] || fail "job-merge: round 1 head not advanced to the merge"
  grep -Fq "job-merge-of-main $MERGE round=1 resolved=base.txt" "${S%.state}.journal" || fail "job-merge: journal"
elif [ "$jm_mode" = nojob ]; then
  [ "$run_rc" = 0 ] || fail "job-merge-nojob exited $run_rc: $(head -n 3 <<<"$out") $(cat "$T/stderr")"
  grep -Fq FINDINGS-UNACCOUNTED <<<"$out" && fail "job-merge-nojob: merge still unaccounted: $out"
  [ "$(bash "$TKT_STATE" "$S" get fix_round.2.start)" = "$ROUND1_FIX" ] || fail "job-merge-nojob: round 2 start not moved over the merge"
  grep -Fq "conflicted-merge-of-main $MERGE round=2 start $MERGE -> $ROUND1_FIX" "${S%.state}.journal" || fail "job-merge-nojob: journal"
else
  [ "$run_rc" = 1 ] || fail "job-merge-nojob-verified exited $run_rc, want 1: $out"
  grep -Fq "FINDINGS-UNACCOUNTED commits=$MERGE" <<<"$out" || fail "job-merge-nojob-verified: want the merge unaccounted: $(head -n 1 <<<"$out")"
  grep -Fq "job-merge-of-main refused $MERGE: not-a-job-commit" "$T/stderr" || fail "job-merge-nojob-verified: stderr: $(cat "$T/stderr")"
  [ "$(bash "$TKT_STATE" "$S" get fix_round.2.start)" = "$MERGE" ] || fail "job-merge-nojob-verified: round 2 start moved"
fi
done
fi

# #2562: a lane's conflicted merge of main onto the reviewed head, recorded as
# round 1's start, joins round 1 while round 1 has no verify; after the verify
# it stays unaccounted. In then-clean, a clean merge of main follows it and is
# the recorded start; in then-commit, an ordinary commit follows it and is the
# recorded start. Either way the start moves over the conflicted merge.
if want lane-merge; then
for lm_mode in open verified then-clean then-commit; do
setup_case "lane-merge-$lm_mode"
printf 'lane\n' >>"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'lane: work'
OLD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set reviewed "$OLD" >/dev/null
git -C "$WT" checkout -q main
printf 'main side\n' >"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" commit -qm 'main: base'
git -C "$WT" push -q origin main
git -C "$WT" checkout -q tkt-529
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-edit main >/dev/null 2>&1 && fail "lane-merge: expected conflict"
printf 'both sides\n' >"$WT/base.txt"
git -C "$WT" add base.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m 'resolve main' || fail "lane-merge: resolve"
MERGE="$(git -C "$WT" rev-parse HEAD)"
START="$MERGE"
if [ "$lm_mode" = then-clean ]; then
  merge_main
  CLEAN_MERGE="$MERGE"; MERGE="$(git -C "$WT" rev-parse "$CLEAN_MERGE^1")"; START="$CLEAN_MERGE"
  [ "$(git -C "$WT" merge-tree --write-tree "$CLEAN_MERGE^1" "$CLEAN_MERGE^2")" = "$(git -C "$WT" rev-parse "$CLEAN_MERGE^{tree}")" ] || fail "lane-merge-then-clean: second merge is not clean"
elif [ "$lm_mode" = then-commit ]; then
  printf 'lane after merge\n' >"$WT/after.txt"
  git -C "$WT" add after.txt
  git -C "$WT" commit -qm 'lane: after merge'
  START="$(git -C "$WT" rev-parse HEAD)"
fi
printf 'round one fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: round one'
ROUND1_FIX="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$ROUND1_FIX" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
record_test_round 1 "$ROUND1_FIX"
bash "$TKT_STATE" "$S" set fix_round.1.start "$START" >/dev/null
[ "$lm_mode" != verified ] || bash "$TKT_STATE" "$S" set fix_round.1.verify_job jobverify1 >/dev/null
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || run_rc=$?
if [ "$lm_mode" != verified ]; then
  [ "$run_rc" = 0 ] || fail "lane-merge-$lm_mode exited $run_rc: $(head -n 3 <<<"$out") $(cat "$T/stderr")"
  grep -Fq FINDINGS-UNACCOUNTED <<<"$out" && fail "lane-merge-$lm_mode: merge still unaccounted: $out"
  head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "lane-merge-$lm_mode bad verdict: $(head -n 1 <<<"$out")"
  [ "$(bash "$TKT_STATE" "$S" get fix_round.1.start)" = "$OLD" ] || fail "lane-merge-$lm_mode: round 1 start not moved to the reviewed head"
  grep -Fq "conflicted-merge-of-main $MERGE round=1 start $START -> $OLD" "${S%.state}.journal" || fail "lane-merge-$lm_mode: journal"
  [ "$(grep -c 'conflicted-merge-of-main' "${S%.state}.journal")" = 1 ] || fail "lane-merge-$lm_mode: journaled a merge other than the conflicted one"
else
  [ "$run_rc" = 1 ] || fail "lane-merge-verified exited $run_rc, want 1: $out"
  grep -Fq "FINDINGS-UNACCOUNTED commits=$MERGE" <<<"$out" || fail "lane-merge-verified: want the merge unaccounted: $(head -n 1 <<<"$out")"
  [ "$(bash "$TKT_STATE" "$S" get fix_round.1.start)" = "$MERGE" ] || fail "lane-merge-verified: round 1 start moved"
  grep -Fq "conflicted-merge-of-main" "${S%.state}.journal" && fail "lane-merge-verified: journaled a move"
fi
done
fi

# FIX-OK followed by punctuation and prose flows through the tkt-fix consumer.
if want punct-verify; then
setup_case punct-verify
printf 'punct' >"$T/vermode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "punct verify exited $?: $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=" || fail "punct verify is FIX-OK: $(head -n 1 <<<"$out")"
punct_round="$(bash "$TKT_STATE" "$S" get round)"
punct_verify_job="$(bash "$TKT_STATE" "$S" get "fix_round.$punct_round.verify_job")"
[ "$punct_verify_job" = verify-job-1 ] || fail "punct verify records the printed verify job id"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "punct verify sets reviewed at the fixed head"
fi

# A BAD-VERDICT verify can be collected again without starting a third round.
if want collect-verify; then
setup_case collect-verify
bash "$TKT_STATE" "$S" set round 1 >/dev/null
printf 'bad' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "bad verify exited $run_rc, want VERIFY-FAIL: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix VERIFY-FAIL rc=1' || fail "bad verify route is VERIFY-FAIL: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "bad verify consumed exactly round 2"
verify_job="$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job)"
[ "$verify_job" = verify-job-1 ] || fail "tkt-fix records the verify id printed by review-pr"
verify_head="$(bash "$TKT_STATE" "$S" get fix_round.2.verify_head)"
[ "$verify_head" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "tkt-fix records the verify head"
grep -Fq "tkt-fix $S --collect-verify $verify_job" <<<"$out" || fail "VERIFY-FAIL names the collect-verify recovery command"

# A job recorded for another round is refused before review-pr collect.
bash "$TKT_STATE" "$S" set fix_round.1.verify_job verify-job-old >/dev/null
calls_before="$(grep -c '^review-pr|collect ' "$T/calls.log" || true)"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify verify-job-old 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "other-round verify exited $run_rc, want refusal: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix VERIFY-FAIL reason=collect-verify' || fail "other-round refusal uses VERIFY-FAIL"
[ "$(grep -c '^review-pr|collect ' "$T/calls.log" || true)" = "$calls_before" ] || fail "other-round verify was not collected"

# A recorded id is refused when its review-pr state says it is not a verify.
printf 'role=standards\n' >"$TMPDIR/review-pr/$verify_job"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify "$verify_job" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "non-verify job exited $run_rc, want refusal: $out"
grep -Fq 'is not a verify' <<<"$out" || fail "non-verify refusal names the role"
printf 'role=verify\n' >"$TMPDIR/review-pr/$verify_job"

# A recorded verify is refused when its slot no longer records the produced head.
bash "$TKT_STATE" "$S" set fix_round.2.head different-head >/dev/null
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify "$verify_job" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "changed slot-head verify exited $run_rc, want refusal: $out"
grep -Fq 'verify head does not match slot fix2 produced head' <<<"$out" || fail "slot-head refusal names the mismatch"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "slot-head refusal does not add to round"
bash "$TKT_STATE" "$S" set fix_round.2.head "$verify_head" >/dev/null

# A current-round verify is refused when the PR head no longer matches its slot.
printf 'different-head' >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify "$verify_job" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "moved-head verify exited $run_rc, want refusal: $out"
grep -Fq 'PR head does not match verify head' <<<"$out" || fail "moved-head refusal names the mismatch"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "collect refusal does not add to round"
printf 'WT:%s' "$WT" >"$T/prhead"

# FIX-INCOMPLETE uses the normal result handler and leaves the round unchanged.
printf 'incomplete' >"$T/collectmode"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify "$verify_job" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "incomplete collect-verify exited $run_rc, want round-two stop: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-INCOMPLETE round=2 STOP-AT-TWO' || fail "collect-verify applies FIX-INCOMPLETE: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "incomplete collect-verify does not add to round"
[ "$(bash "$TKT_STATE" "$S" get reviewed 2>/dev/null || true)" != "$verify_head" ] || fail "incomplete collect-verify does not set reviewed"
incomplete_findings="$(bash "$TKT_STATE" "$S" get findings)"
grep -Fq 'P1 open finding' "$incomplete_findings" || fail "incomplete collect-verify records open findings"

# The recorded verify collects, updates findings, and does not add to round.
# A state findings file with no finding rows does not block a collect (#1879).
printf 'no open findings\n' >"$CDIR/collect-empty-findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/collect-empty-findings.md" >/dev/null
printf 'ok' >"$T/collectmode"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify "$verify_job" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "valid collect-verify exited $run_rc: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$verify_head" || fail "collect-verify applies FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$verify_head" ] || fail "collect-verify sets reviewed to the collected head"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "collect-verify does not add to round"
collect_history="$(bash "$TKT_STATE" "$S" get findings_history)"
[[ "$collect_history" == *'-findings-history-r2.md' ]] || fail "collect-verify writes history for its recorded round: $collect_history"
[ "$(bash "$TKT_STATE" "$S" get fix_round.2.history)" = "$collect_history" ] || fail "collect-verify records history on its recorded round"

# A legacy round without verify_* metadata can be collected only when the
# review-pr and delegate records prove the verify's role, start time and head.
prepare_legacy_collect_case legacy-collect-valid legacy-verify-job verify slot 1700000000000
legacy_head="$(bash "$TKT_STATE" "$S" get fix_round.3.head)"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-verify-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "legacy collect-verify exited $run_rc: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$legacy_head" || fail "legacy collect-verify did not apply FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.verify_job)" = legacy-verify-job ] || fail "legacy collect-verify records verify_job on the newer round"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.verify_head)" = "$legacy_head" ] || fail "legacy collect-verify records the proven verify head"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.verify_slot)" = fix3 ] || fail "legacy collect-verify derives the slot from fixslot"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$legacy_head" ] || fail "legacy FIX-OK sets reviewed to the proven head"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "legacy collect-verify advances to the newer round"
collect_history="$(bash "$TKT_STATE" "$S" get findings_history)"
[[ "$collect_history" == *'-findings-history-r3.md' ]] || fail "legacy collect-verify writes history for its newer round: $collect_history"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.history)" = "$collect_history" ] || fail "legacy collect-verify records history on its newer round"

# A legacy verify with another role is refused.
prepare_legacy_collect_case legacy-collect-role legacy-role-job standards slot 1700000000000
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-role-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "legacy non-verify exited $run_rc, want refusal: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix VERIFY-FAIL reason=collect-verify' || fail "legacy non-verify refusal uses VERIFY-FAIL"
grep -Fq 'is not a verify (role=standards)' <<<"$out" || fail "legacy non-verify refusal names the role"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job 2>/dev/null || true)" ] || fail "legacy non-verify writes no verify metadata"

# A legacy verify whose recorded run head differs from its fix slot is refused.
prepare_legacy_collect_case legacy-collect-head legacy-head-job verify "$OLD" 1700000000000
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-head-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "legacy mismatched-head verify exited $run_rc, want refusal: $out"
grep -Fq 'verify head does not match slot fix3 produced head' <<<"$out" || fail "legacy head refusal names the slot mismatch"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job 2>/dev/null || true)" ] || fail "legacy head mismatch writes no verify metadata"

# A delegate job that predates the slot-head journal entry is refused.
prepare_legacy_collect_case legacy-collect-start legacy-old-job verify slot 1577836799000
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-old-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "legacy pre-slot verify exited $run_rc, want refusal: $out"
grep -Fq 'started before fix slot head was recorded' <<<"$out" || fail "legacy start-time refusal names the ordering failure"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job 2>/dev/null || true)" ] || fail "legacy early job writes no verify metadata"

# A verify starting anywhere within the journal second is refused.
prepare_legacy_collect_case legacy-collect-same-second legacy-same-second-job verify slot 1577836800500
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-same-second-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "legacy same-second verify exited $run_rc, want refusal: $out"
grep -Fq 'started before fix slot head was recorded' <<<"$out" || fail "legacy same-second refusal names the ordering failure"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job 2>/dev/null || true)" ] || fail "legacy same-second verify writes no verify metadata"

# A verify starting at the first millisecond after the journal second is accepted.
prepare_legacy_collect_case legacy-collect-next-second legacy-next-second-job verify slot 1577836801000
legacy_head="$(bash "$TKT_STATE" "$S" get fix_round.3.head)"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-next-second-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "legacy next-second verify exited $run_rc: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$legacy_head" || fail "legacy next-second verify did not apply FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.verify_job)" = legacy-next-second-job ] || fail "legacy next-second verify records its job under the newer round"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.verify_head)" = "$legacy_head" ] || fail "legacy next-second verify records its head"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.verify_slot)" = fix3 ] || fail "legacy next-second verify records its slot"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "legacy next-second verify advances to the newer round"

# A delegate record without review-pr state must prove the run head itself.
prepare_legacy_collect_case legacy-collect-no-head legacy-no-head-job verify '' 1700000000000
rm -f "$TMPDIR/review-pr/legacy-no-head-job"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-no-head-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "legacy unverifiable-head job exited $run_rc, want refusal: $out"
grep -Fq 'cannot prove the head the verify ran at' <<<"$out" || fail "legacy missing-head refusal explains the absent proof"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job 2>/dev/null || true)" ] || fail "legacy missing head writes no verify metadata"

# Without review-pr state, the delegate record's headBefore is accepted when it matches the slot.
prepare_legacy_collect_case legacy-collect-record-head legacy-record-head-job verify '' 1700000000000 slot
rm -f "$TMPDIR/review-pr/legacy-record-head-job"
legacy_head="$(bash "$TKT_STATE" "$S" get fix_round.3.head)"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-record-head-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "legacy delegate-record head proof exited $run_rc: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$legacy_head" || fail "delegate-record head proof did not apply FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.verify_head)" = "$legacy_head" ] || fail "delegate-record head proof records the run head"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.verify_slot)" = fix3 ] || fail "delegate-record head proof derives the slot"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "delegate-record head proof advances to the newer round"

# Without review-pr state, a different delegate head is refused.
prepare_legacy_collect_case legacy-collect-record-mismatch legacy-record-mismatch-job verify '' 1700000000000 "$OLD"
rm -f "$TMPDIR/review-pr/legacy-record-mismatch-job"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-record-mismatch-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "legacy delegate-record mismatched head exited $run_rc, want refusal: $out"
grep -Fq 'verify head does not match slot fix3 produced head' <<<"$out" || fail "delegate-record head mismatch names the slot mismatch"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job 2>/dev/null || true)" ] || fail "delegate-record head mismatch writes no verify metadata"

# Review-pr and delegate head proofs must agree when both are present.
prepare_legacy_collect_case legacy-collect-proof-disagreement legacy-proof-disagreement-job verify slot 1700000000000 "$OLD"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-proof-disagreement-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "legacy disagreeing head proofs exited $run_rc, want refusal: $out"
grep -Fq 'review-pr state head does not match delegate job head' <<<"$out" || fail "legacy proof disagreement names both record sources"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job 2>/dev/null || true)" ] || fail "legacy proof disagreement writes no verify metadata"

# The legacy path is not used when even one verify_* key exists.
prepare_legacy_collect_case legacy-collect-key-mismatch legacy-expected-job verify slot 1700000000000
bash "$TKT_STATE" "$S" set fix_round.2.verify_job expected-verify-job >/dev/null
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify legacy-expected-job 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "legacy keys-present mismatch exited $run_rc, want refusal: $out"
grep -Fq 'is not the verify recorded for latest tkt-fix round 2' <<<"$out" || fail "keys-present mismatch does not enter legacy path"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.2.verify_head 2>/dev/null || true)" ] || fail "keys-present mismatch writes no missing verify metadata"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "legacy refusal does not add a round"
fi

# An unknown verify model is refused before a fix job is dispatched or
# collected, with exit 2 and no state change (#2258).
if want verify-model-unknown; then
setup_case verify-model-unknown
cp "$S" "$CDIR/before.state" || fail "verify-model-unknown: save state"
run_rc=0; out="$(bash "$TKT" "$S" --verify --verify-model unknown-model 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "unknown --verify-model exited $run_rc, want 2: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix PRECONDITION verify-model=unknown-model' \
  || fail "unknown --verify-model verdict: $out"
grep -Fq 'unknown model unknown-model' <<<"$out" || fail "unknown --verify-model omits delegate's reason: $out"
cmp -s "$CDIR/before.state" "$S" || fail "unknown --verify-model changed state"
! grep -q '^job|' "$T/calls.log" || fail "unknown --verify-model dispatched a fix job: $(cat "$T/calls.log")"
! grep -q '^review-pr|' "$T/calls.log" || fail "unknown --verify-model called review-pr: $(cat "$T/calls.log")"

# The state model.verify is checked the same way before --collect-fix watches its job.
bash "$TKT_STATE" "$S" set model.verify unknown-model >/dev/null
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.findings "$CDIR/findings.md" >/dev/null
cp "$S" "$CDIR/before.state" || fail "verify-model-unknown: save collect state"
run_rc=0; out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "unknown model.verify on --collect-fix exited $run_rc, want 2: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix PRECONDITION verify-model=unknown-model' \
  || fail "unknown model.verify on --collect-fix verdict: $out"
cmp -s "$CDIR/before.state" "$S" || fail "unknown model.verify on --collect-fix changed state"
! grep -q '^job|' "$T/calls.log" || fail "unknown model.verify collected a fix job: $(cat "$T/calls.log")"
fi

# A review-pr that exits before it starts a verify job records no verify keys
# and names --verify-only, which dispatches only the latest round's verify (#2258).
if want verify-only; then
setup_case verify-only
printf 'nostart' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "unstarted verify exited $run_rc, want VERIFY-FAIL: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix VERIFY-FAIL rc=2' || fail "unstarted verify verdict: $out"
grep -Fxq "recovery: tkt-fix $S --verify-only [--verify-model <id>]" <<<"$out" \
  || fail "unstarted verify omits the --verify-only recovery: $out"
[ "$(grep -c '^recovery: ' <<<"$out")" = 1 ] || fail "unstarted verify prints exactly one recovery command: $out"
grep -Fq 'no verify job started' <<<"$out" || fail "unstarted verify omits review-pr's reason: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "unstarted verify counts the round"
for key in verify_head verify_slot verify_job; do
  [ -z "$(bash "$TKT_STATE" "$S" get "fix_round.1.$key" 2>/dev/null || true)" ] \
    || fail "unstarted verify recorded fix_round.1.$key"
done
fixed_head="$(git -C "$WT" rev-parse HEAD)"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$fixed_head" ] || fail "unstarted verify did not record the slot head"
[ "$(grep -c '^job|' "$T/calls.log")" = 1 ] || fail "unstarted verify dispatched other than one fix job"

# Each head must equal the slot's produced head; a refusal starts nothing.
expect_verify_only_refused() {
  local label="$1" want="$2" rc=0
  cp "$S" "$CDIR/before.state" || fail "$label: save state"
  : >"$T/calls.log"
  vo_out="$(bash "$TKT" "$S" --verify-only 2>"$T/stderr")" || rc=$?
  [ "$rc" = 2 ] || fail "$label exited $rc, want 2: $vo_out $(cat "$T/stderr")"
  head -n 1 <<<"$vo_out" | grep -q 'TKT tkt-fix PRECONDITION reason=verify-only' || fail "$label verdict: $vo_out"
  grep -Fq "$want" <<<"$vo_out" || fail "$label omits '$want': $vo_out"
  cmp -s "$CDIR/before.state" "$S" || fail "$label changed state"
  ! grep -Eq '^(review-pr|job)\|' "$T/calls.log" || fail "$label started a job: $(cat "$T/calls.log")"
}
printf 'different-head' >"$T/prhead"
expect_verify_only_refused verify-only-pr-head 'PR head does not match verify head'
printf 'WT:%s' "$WT" >"$T/prhead"

# The stuck state from before this fix: head and slot keys set, no job key.
bash "$TKT_STATE" "$S" set fix_round.1.verify_head "$fixed_head" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.verify_slot fix1 >/dev/null
bash "$TKT_STATE" "$S" set head "$OLD" >/dev/null
expect_verify_only_refused verify-only-state-head "state head $OLD does not match verify head $fixed_head"
bash "$TKT_STATE" "$S" set head "$fixed_head" >/dev/null
printf '%s' "$fixed_head" >"$T/prhead"
git -C "$WT" checkout -q --detach "$OLD" || fail "verify-only: detach worktree"
expect_verify_only_refused verify-only-worktree-head 'worktree HEAD does not match verify head'
git -C "$WT" checkout -q tkt-529 || fail "verify-only: restore worktree"
printf 'WT:%s' "$WT" >"$T/prhead"

# --verify-only checks --verify-model the same way before it starts anything.
cp "$S" "$CDIR/before.state" || fail "verify-only: save state"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify-only --verify-model unknown-model 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "verify-only unknown model exited $run_rc: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix PRECONDITION verify-model=unknown-model' || fail "verify-only unknown model verdict: $out"
cmp -s "$CDIR/before.state" "$S" || fail "verify-only unknown model changed state"
! grep -q '^review-pr|' "$T/calls.log" || fail "verify-only unknown model called review-pr"

# A recorded verify job that can no longer give a verdict does not block the
# recovery: one with no review-pr state or delegate record, or one RUNNING
# under a dead supervisor. An open fix slot stands in for a later refusal, so
# each case shows the precheck got past the recorded job.
mkdir -p "$TMPDIR/delegate-jobs"
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.verify_job ghost-verify-job >/dev/null
[ ! -e "$TMPDIR/review-pr/ghost-verify-job" ] && [ ! -e "$TMPDIR/delegate-jobs/ghost-verify-job.json" ] \
  || fail "verify-only: ghost job unexpectedly has a record"
JOB_RECORD_SYSTEM_DIR="$T/no-system-jobs" expect_verify_only_refused verify-only-ghost-job 'fix slot fix1 is still open'
printf '{"status":"RUNNING","supervisorPid":999999999}\n' >"$TMPDIR/delegate-jobs/dead-verify-job.json"
bash "$TKT_STATE" "$S" set fix_round.1.verify_job dead-verify-job >/dev/null
expect_verify_only_refused verify-only-dead-running-job 'fix slot fix1 is still open'
# review-pr state without a delegate record cannot be collected either.
mkdir -p "$TMPDIR/review-pr"
printf 'role=verify\n' >"$TMPDIR/review-pr/stale-state-verify-job"
bash "$TKT_STATE" "$S" set fix_round.1.verify_job stale-state-verify-job >/dev/null
JOB_RECORD_SYSTEM_DIR="$T/no-system-jobs" expect_verify_only_refused verify-only-stale-review-state 'fix slot fix1 is still open'
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null

# With no reviewed key, --verify-only needs --since for the verify's scope.
grep -v '^reviewed=' "$S" >"$CDIR/no-reviewed.state" && cat "$CDIR/no-reviewed.state" >"$S"
[ -z "$(bash "$TKT_STATE" "$S" get reviewed 2>/dev/null || true)" ] || fail "verify-only: could not drop reviewed"
cp "$S" "$CDIR/before.state"; : >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify-only 2>&1)" || run_rc=$?
[ "$run_rc" = 2 ] || fail "verify-only without reviewed or --since exited $run_rc, want 2: $out"
grep -Fq 'missing key: reviewed; pass --since' <<<"$out" || fail "verify-only without reviewed omits the --since route: $out"
cmp -s "$CDIR/before.state" "$S" || fail "verify-only without reviewed changed state"
! grep -Eq '^(review-pr|job)\|' "$T/calls.log" || fail "verify-only without reviewed started a job"

# The recovery verifies the slot head with the given model and finishes the
# round. The recorded verify job ended ERROR before it reviewed, so it gives no
# verdict; the new verify replaces it and the journal names the replaced job.
printf '{"status":"ERROR","result":{"status":"ERROR"}}\n' >"$TMPDIR/delegate-jobs/error-verify-job.json"
bash "$TKT_STATE" "$S" set fix_round.1.verify_job error-verify-job >/dev/null
printf 'ok' >"$T/vermode"
: >"$T/calls.log"; : >"$T/model-check.log"
run_rc=0; out="$(JOB_RECORD_SYSTEM_DIR="$T/no-system-jobs" bash "$TKT" "$S" --verify-only --since "$OLD" --verify-model other-verify-model 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "verify-only exited $run_rc: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$fixed_head" || fail "verify-only applies FIX-OK: $out"
grep -Fq 'model-check other-verify-model' "$T/model-check.log" || fail "verify-only did not check its model"
grep -Fq "review-pr|run 7 --repo switchyard --cwd $WT --head $fixed_head --model other-verify-model --verify " "$T/calls.log" \
  || fail "verify-only did not run the scoped verify at the slot head: $(cat "$T/calls.log")"
grep -Fq -- "--since $OLD" "$T/calls.log" || fail "verify-only did not pass its --since: $(cat "$T/calls.log")"
[ "$(grep -c '^review-pr|run ' "$T/calls.log")" = 1 ] || fail "verify-only started other than one verify"
! grep -q '^job|' "$T/calls.log" || fail "verify-only dispatched a fix job: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "verify-only added a round"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$fixed_head" ] || fail "verify-only did not set reviewed"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.verify_job)" = verify-job-1 ] || fail "verify-only did not record its verify job"
grep -Fq 'tkt-fix verify-only replaces verify job error-verify-job round=1 status=ERROR' "${S%.state}.journal" \
  || fail "verify-only did not journal the replaced job: $(cat "${S%.state}.journal")"

# The recovery above already collected the round's verify job, so --verify-only
# names the recorded verdict instead of routing to --collect-verify again.
printf '{"status":"DONE"}\n' >"$TMPDIR/delegate-jobs/verify-job-1.json"
expect_verify_only_refused verify-only-recorded 'round 1 verify job verify-job-1 was already collected'
grep -Fq "recorded verdict" <<<"$vo_out" \
  || fail "collected-job refusal omits the recorded verdict: $vo_out"
! grep -Fq -- '--collect-verify' <<<"$vo_out" \
  || fail "collected-job refusal still routes to --collect-verify: $vo_out"
# A delegate record that is DONE still holds a verdict, so it refuses and
# names --collect-verify; so does one RUNNING under a live supervisor.
printf '{"status":"DONE"}\n' >"$TMPDIR/delegate-jobs/record-only-verify-job.json"
bash "$TKT_STATE" "$S" set fix_round.1.verify_job record-only-verify-job >/dev/null
expect_verify_only_refused verify-only-recorded-delegate 'round 1 already has verify job record-only-verify-job (status DONE)'
grep -Fq "collect it with: tkt-fix $S --collect-verify record-only-verify-job" <<<"$vo_out" \
  || fail "DONE-record refusal omits the --collect-verify route: $vo_out"
printf '{"status":"RUNNING","supervisorPid":%s}\n' "$$" >"$TMPDIR/delegate-jobs/live-verify-job.json"
bash "$TKT_STATE" "$S" set fix_round.1.verify_job live-verify-job >/dev/null
expect_verify_only_refused verify-only-live-running-job 'round 1 already has verify job live-verify-job (status RUNNING)'
fi

# An empty-diff verify-only round whose findings carry refuted: lines keeps
# each one under its row in the verify file, where review-pr's precheck reads it.
if want verify-only-refuted; then
setup_case verify-only-refuted
printf 'P1 fix.txt:1 — first finding\nP2 fix.txt:2 — second finding\n' >"$CDIR/findings.md"
printf 'nostart' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "verify-only-refuted unstarted verify exited $run_rc: $out"
round_findings="$(bash "$TKT_STATE" "$S" get fix_round.1.findings)"
for refuted_file in "$CDIR/findings.md" "$round_findings"; do
  printf 'P1 fix.txt:1 — first finding\nrefuted: fix.txt:1 already guards the input\nP2 fix.txt:2 — second finding\n  refuted: fix.txt:2 already handles the case\n' >"$refuted_file"
done
printf 'ok' >"$T/vermode"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify-only 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "verify-only-refuted exited $run_rc: $out $(cat "$T/stderr")"
vin="$T/verify-input-$(cat "$T/verify-count").md"
awk '/^P1 fix.txt:1 /{getline n; print n}' "$vin" | grep -Fxq 'refuted: fix.txt:1 already guards the input' \
  || fail "verify-only-refuted lost the first refuted: line: $(cat "$vin")"
awk '/^P2 fix.txt:2 /{getline n; print n}' "$vin" | grep -Fxq '  refuted: fix.txt:2 already handles the case' \
  || fail "verify-only-refuted lost the second refuted: line: $(cat "$vin")"
[ "$(grep -c 'refuted: ' "$vin")" = 2 ] || fail "verify-only-refuted duplicated refuted: lines: $(cat "$vin")"
# Run review-pr's own empty-diff precheck program on the verify file.
sed -n "/^      if awk '\$/,/^      ' \"\$verify_for_job\"; then\$/p" "$SCRIPT_DIR/../bin/review-pr" \
  | sed '1d;$d' >"$CDIR/precheck.awk"
grep -q 'refuted' "$CDIR/precheck.awk" || fail "verify-only-refuted could not extract review-pr's precheck"
! awk -f "$CDIR/precheck.awk" "$vin" || fail "verify-only-refuted verify file fails review-pr's precheck: $(cat "$vin")"
recorded="$(bash "$TKT_STATE" "$S" get fix_round.1.verify_findings)"
cmp -s "$vin" "$recorded" || fail "verify-only-refuted did not record its verify input as fix_round.1.verify_findings"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.verify_model)" = verify-model ] || fail "verify-only-refuted did not record the verify model"
fi

# A collect-verify with an empty state findings key reads the findings its
# round recorded, fix_round.<round>.findings.
if want collect-verify-round-findings; then
setup_case collect-verify-round-findings
printf 'bad' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "round-findings bad verify exited $run_rc, want VERIFY-FAIL: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "round-findings bad verify consumed round 1"
verify_job="$(bash "$TKT_STATE" "$S" get fix_round.1.verify_job)"
verify_head="$(bash "$TKT_STATE" "$S" get fix_round.1.verify_head)"
[ -r "$(bash "$TKT_STATE" "$S" get fix_round.1.findings)" ] || fail "round-findings records a readable fix_round.1.findings"
bash "$TKT_STATE" "$S" set findings "" >/dev/null
printf 'ok' >"$T/collectmode"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify "$verify_job" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "round-findings collect-verify exited $run_rc: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$verify_head" || fail "round-findings collect-verify applies FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "round-findings collect-verify does not add to round"
fi

# A --verify-only after its round's verify was already collected names the
# recorded verdict instead of routing to --collect-verify again (#2264).
if want verify-only-already-collected; then
setup_case verify-only-already-collected
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "already-collected seed verify exited $?: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "already-collected seed verify is not FIX-OK: $out"
collected_job="$(bash "$TKT_STATE" "$S" get fix_round.1.verify_job)"
[ -n "$collected_job" ] || fail "seed verify did not record fix_round.1.verify_job"
mkdir -p "$TMPDIR/delegate-jobs"
printf '{"status":"DONE"}\n' >"$TMPDIR/delegate-jobs/$collected_job.json"
cp "$S" "$CDIR/before.state"
: >"$T/calls.log"
run_rc=0; vo_out="$(bash "$TKT" "$S" --verify-only 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "already-collected verify-only exited $run_rc, want 2: $vo_out $(cat "$T/stderr")"
head -n 1 <<<"$vo_out" | grep -q 'TKT tkt-fix PRECONDITION reason=verify-only' || fail "already-collected verdict: $vo_out"
grep -Fq "was already collected" <<<"$vo_out" || fail "already-collected refusal omits the collected route: $vo_out"
grep -Fq "recorded verdict" <<<"$vo_out" || fail "already-collected refusal omits the recorded verdict: $vo_out"
! grep -Fq -- '--collect-verify' <<<"$vo_out" || fail "already-collected refusal still routes to --collect-verify: $vo_out"
cmp -s "$CDIR/before.state" "$S" || fail "already-collected verify-only changed state"
! grep -Eq '^(review-pr|job)\|' "$T/calls.log" || fail "already-collected verify-only started a job: $(cat "$T/calls.log")"
fi

# After a full re-review reset (round 0), the previous cycle's fix_round.*
# records must not shadow the new round 1: --verify-only reads the new one.
if want verify-only-after-reset; then
setup_case verify-only-after-reset
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "after-reset seed verify exited $?: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "after-reset seed verify is not FIX-OK: $out"
old_job="$(bash "$TKT_STATE" "$S" get fix_round.1.verify_job)"
mkdir -p "$TMPDIR/delegate-jobs"
printf '{"status":"DONE"}\n' >"$TMPDIR/delegate-jobs/$old_job.json"
# The reset as tkt-build did it before the fix: round 0 and no grants, old per-round keys kept.
# A re-review reviews the branch afresh: new findings, reviewed and head at the branch head.
git -C "$WT" reset -q --hard "$OLD" || fail "after-reset: rewind worktree"
printf 'P1 fix.txt:1 — fresh finding\n' >"$CDIR/findings.md"
for kv in "findings=$CDIR/findings.md" "reviewed=$OLD" "head=$OLD" round=0; do
  bash "$TKT_STATE" "$S" set "${kv%%=*}" "${kv#*=}" >/dev/null || fail "after-reset: seed ${kv%%=*}"
done
printf 'WT:%s' "$WT" >"$T/prhead"
cp "$S" "$CDIR/reset.state"
cp "${S%.state}.journal" "$CDIR/reset.journal" 2>/dev/null || : >"$CDIR/reset.journal"
fresh_round() {
  printf 'nostart' >"$T/vermode"; : >"$T/calls.log"
  run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 1 ] || fail "after-reset fresh round exited $run_rc, want VERIFY-FAIL: $out $(cat "$T/stderr")"
  printf '%s' "$1" >"$T/vermode"; : >"$T/calls.log"
  run_rc=0; vo_out="$(bash "$TKT" "$S" --verify-only 2>"$T/stderr")" || run_rc=$?
}
fresh_round nostart
if [ "$run_rc" = 2 ] && grep -Fq "round 1 verify job $old_job was already collected" <<<"$vo_out"; then
  : # the old behaviour, reproduced: the stale round-1 record wins
else
  fail "after-reset without the unset did not reproduce the stale round-1 refusal ($run_rc): $vo_out"
fi
# Now the reset retires the previous cycle's per-round keys.
cp "$CDIR/reset.state" "$S"; cp "$CDIR/reset.journal" "${S%.state}.journal"
git -C "$WT" reset -q --hard "$OLD" || fail "after-reset: rewind worktree"
# tkt-build's retire_fix_rounds also sets the old round findings files aside.
mv -f "$CDIR/run/switchyard-529-fix-round-1-findings.md" "$CDIR/run/switchyard-529-fix-round-1-findings.md.prev-cycle" || fail "after-reset: set old round findings aside"
bash "$TKT_STATE" --repair "https://github.com/example/repo/issues/1#issuecomment-1" "$S" unset fix-rounds || fail "after-reset: unset fix-rounds"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.1.verify_job 2>/dev/null || true)" ] || fail "after-reset: old verify job survived"
fresh_round ok
[ "$run_rc" = 0 ] || fail "after-reset verify-only exited $run_rc, want 0: $vo_out $(cat "$T/stderr")"
head -n 1 <<<"$vo_out" | grep -q 'TKT tkt-fix FIX-OK' || fail "after-reset verify-only is not FIX-OK: $vo_out"
! grep -Fq "was already collected" <<<"$vo_out" || fail "after-reset verify-only still reads the old round 1: $vo_out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.verify_job)" != "$old_job" ] || fail "after-reset verify-only did not record a new round-1 verify job"
fi

# A --collect-verify with no reviewed key reads the since its round's verify
# used; with neither a recorded since nor --since it refuses instead of
# misreporting SINCE-NOT-ANCESTOR (#2264).
if want collect-verify-recorded-since; then
setup_case collect-verify-recorded-since
bash "$TKT_STATE" "$S" set round 1 >/dev/null
grep -v '^reviewed=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
[ -z "$(bash "$TKT_STATE" "$S" get reviewed 2>/dev/null || true)" ] || fail "recorded-since: could not drop reviewed"
printf 'bad' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "recorded-since bad verify exited $run_rc, want VERIFY-FAIL: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "recorded-since bad verify consumed exactly round 2"
[ "$(bash "$TKT_STATE" "$S" get fix_round.2.since)" = "$OLD" ] || fail "verify did not record fix_round.2.since"
verify_job="$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job)"
verify_head="$(bash "$TKT_STATE" "$S" get fix_round.2.verify_head)"
printf 'ok' >"$T/collectmode"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify "$verify_job" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "recorded-since collect-verify exited $run_rc: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$verify_head" || fail "recorded-since collect-verify applies FIX-OK: $out"

setup_case collect-verify-no-recorded-since
bash "$TKT_STATE" "$S" set round 1 >/dev/null
grep -v '^reviewed=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf 'bad' >"$T/vermode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "no-recorded-since bad verify exited $run_rc, want VERIFY-FAIL: $out"
verify_job="$(bash "$TKT_STATE" "$S" get fix_round.2.verify_job)"
grep -v '^fix_round.2.since=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.2.since 2>/dev/null || true)" ] || fail "no-recorded-since: could not drop fix_round.2.since"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify "$verify_job" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "no-recorded-since collect-verify exited $run_rc, want refusal: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix VERIFY-FAIL reason=collect-verify' || fail "no-recorded-since refusal uses VERIFY-FAIL: $out"
grep -Fq 'no reviewed key and no recorded since; pass --since' <<<"$out" || fail "no-recorded-since refusal omits the --since route: $out"
! grep -Fq 'SINCE-NOT-ANCESTOR' <<<"$out" || fail "no-recorded-since refusal misreports rewritten history: $out"
run_rc=0; out="$(bash "$TKT" "$S" --collect-verify "$verify_job" --since "$OLD" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "explicit --since collect-verify exited $run_rc: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "explicit --since collect-verify applies FIX-OK: $out"
fi

if [ -z "${CASE:-}" ] || [ "$CASE" = model-family-dispatch ]; then
  # Old synthetic state with a same-family verify model stops before dispatch.
  setup_case model-family-dispatch
  bash "$TKT_STATE" "$S" set model.lane claude/claude-sonnet-5-5 >/dev/null
  bash "$TKT_STATE" "$S" set model.fix codex/gpt-6-luna:medium >/dev/null
  bash "$TKT_STATE" "$S" set model.verify codex/gpt-6-luna:medium >/dev/null
  run_rc=0
  out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 2 ] || fail "model-family-dispatch exited $run_rc, want 2: $out $(cat "$T/stderr")"
  grep -Fq 'PRECONDITION model-family=codex' <<<"$out" \
    || fail "model-family-dispatch verdict missing: $out"
  grep -Fq 'model.verify=codex/gpt-6-luna:medium' <<<"$out" \
    || fail "model-family-dispatch omitted verify model id: $out"
  grep -Fq 'model.fix=codex/gpt-6-luna:medium' <<<"$out" \
    || fail "model-family-dispatch omitted fix model id: $out"
  ! grep -q '^job|' "$T/calls.log" || fail "model-family-dispatch dispatched a fix job: $(cat "$T/calls.log")"
  ! grep -q '^review-pr|run ' "$T/calls.log" || fail "model-family-dispatch dispatched a verify: $(cat "$T/calls.log")"
  [ "$(bash "$TKT_STATE" "$S" get round)" = 0 ] || fail "model-family-dispatch changed the round"
fi

if [ -z "${CASE:-}" ] || [ "$CASE" = model-family-fix-override ]; then
  setup_case model-family-fix-override
  bash "$TKT_STATE" "$S" set model.lane claude/claude-sonnet-5-5 >/dev/null
  bash "$TKT_STATE" "$S" set model.verify codex/gpt-6-luna:medium >/dev/null
  run_rc=0
  out="$(bash "$TKT" "$S" --verify --fix-model codex/gpt-6-luna:medium 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 2 ] || fail "model-family-fix-override exited $run_rc, want 2: $out $(cat "$T/stderr")"
  grep -Fq 'PRECONDITION model-family=codex' <<<"$out" \
    || fail "model-family-fix-override verdict missing: $out"
  grep -Fq 'model.verify=codex/gpt-6-luna:medium' <<<"$out" \
    || fail "model-family-fix-override omitted verify model id: $out"
  grep -Fq 'model.fix=codex/gpt-6-luna:medium' <<<"$out" \
    || fail "model-family-fix-override omitted fix model id: $out"
  ! grep -q '^job|' "$T/calls.log" || fail "model-family-fix-override dispatched a fix job: $(cat "$T/calls.log")"
  ! grep -q '^review-pr|run ' "$T/calls.log" || fail "model-family-fix-override dispatched a verify: $(cat "$T/calls.log")"
  [ "$(bash "$TKT_STATE" "$S" get round)" = 0 ] \
    || fail "model-family-fix-override changed the round"
fi

if [ -z "${CASE:-}" ] || [ "$CASE" = model-fiber-verify ]; then
  setup_case model-fiber-verify
  bash "$TKT_STATE" "$S" set model.verify fiber/claude-haiku-5-5 >/dev/null
  out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "model-fiber-verify exited $?: $out $(cat "$T/stderr")"
  head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' \
    || fail "model-fiber-verify did not finish FIX-OK: $out"
  grep -Fq -- '--model claude-haiku-5-5' "$T/calls.log" \
    || fail "model-fiber-verify did not pass the canonical Claude model to review-pr: $(cat "$T/calls.log")"
  ! grep -Fq -- '--model fiber/claude-haiku-5-5' "$T/calls.log" \
    || fail "model-fiber-verify passed the invalid fiber/ Claude prefix: $(cat "$T/calls.log")"
fi

# Short delegate ids resolve before slot ownership, collection comparisons and
# writes, so state and tkt-job continue to use the full id.
if want fix-prefix-resume; then
setup_case fix-prefix-resume
full_job_id=a1b2c3d4-1234-5678-9abc-def012345678
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 "$full_job_id" >/dev/null
write_job_record "$full_job_id" "$OLD" "$OLD" "" NEEDS_CONTEXT
record_test_round 1 "$OLD"
printf 'answer\n' >"$CDIR/prompt.md"
out="$(bash "$TKT" "$S" --verify --resume "${full_job_id:0:8}" --prompt "$CDIR/prompt.md" 2>"$T/stderr")" \
  || fail "prefix resume exited $?: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "prefix resume did not complete: $out"
grep -Fq "job|$S --slot fix1 --resume $full_job_id" "$T/calls.log" \
  || fail "prefix resume did not resolve full id before slot_owner and tkt-job: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get job.fix1)" = "$full_job_id" ] || fail "prefix resume did not preserve the full slot id"
fi

if want fix-prefix-collect-fix; then
setup_case fix-prefix-collect-fix
full_job_id=b1c2d3e4-aaaa-bbbb-cccc-000000000000
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 "$full_job_id" >/dev/null
record_test_round 1 "$OLD"
write_job_record "$full_job_id" "$OLD" "$OLD" "" DONE
out="$(bash "$TKT" "$S" --verify --collect-fix "${full_job_id:0:8}" 2>"$T/stderr")" \
  || fail "prefix collect-fix exited $?: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "prefix collect-fix did not complete: $out"
[ "$(bash "$TKT_STATE" "$S" get job.fix1)" = "$full_job_id" ] || fail "prefix collect-fix changed the full slot id"
fi

if want fix-prefix-collect-verify; then
full_job_id=c1d2e3f4-1234-5678-9abc-def012345678
prepare_legacy_collect_case fix-prefix-collect-verify "$full_job_id" verify slot 1700000000000
out="$(bash "$TKT" "$S" --collect-verify "${full_job_id:0:8}" 2>"$T/stderr")" \
  || fail "prefix collect-verify exited $?: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "prefix collect-verify did not complete: $out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.3.verify_job)" = "$full_job_id" ] \
  || fail "prefix collect-verify did not store the full verify id under the newer round"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "prefix collect-verify did not advance the newer round"
fi

# A recovery dispatch refused before delegate starts must not close a slot or
# persist the attempted round's findings/head without a job id.
if want recover-gate-fail-grant-refused; then
setup_case recover-gate-fail-grant-refused
set_closed_round 2
fixture_commit fix.txt "round two fix" "fix: round two fix"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$OLD" "$A"
record_test_round 2 "$A"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`false`
EOF
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
write_ruling_comment 954 'grants: round 3'
printf 'precondition' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 954 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "recover-gate-fail-grant-refused exited $run_rc, want 2: $out"
grep -Fq 'PRECONDITION' <<<"$out" || fail "recovery dispatch refusal was not passed through: $out"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = 2 ] || fail "refused recovery dispatch moved fixslot"
for key in fix_round.3.head fix_round.3.findings fix_round.3.findings_pending fix_round.4.head fix_round.4.findings fix_round.4.findings_pending; do
  [ -z "$(bash "$TKT_STATE" "$S" get "$key" 2>/dev/null || true)" ] || fail "refused recovery dispatch wrote $key"
done
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "refused recovery dispatch spent the grant round"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 0 ] || fail "refused recovery dispatch left fixopen set"
[ -z "$(bash "$TKT_STATE" "$S" get job.fix3 2>/dev/null || true)" ] || fail "refused recovery dispatch wrote job.fix3"
[ -z "$(bash "$TKT_STATE" "$S" get job.fix4 2>/dev/null || true)" ] || fail "refused recovery dispatch wrote job.fix4"
fi

if want collect-verify-round-advance; then
full_job_id=facefeed-1234-5678-9abc-def012345678
prepare_legacy_collect_case collect-verify-round-advance "$full_job_id" verify slot 1700000000000
legacy_head="$(bash "$TKT_STATE" "$S" get fix_round.3.head)"
bash "$TKT_STATE" "$S" set round 6 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 7 >/dev/null
bash "$TKT_STATE" "$S" set job.fix7 fix-job-round-7 >/dev/null
bash "$TKT_STATE" "$S" set grant.7 '955 https://github.com/switchyard/switchyard/issues/529#issuecomment-955' >/dev/null
record_test_round 7 "$legacy_head"
printf '2020-01-01T00:00:00Z fix round head write fix7 %s\n' "$legacy_head" >"${S%.state}.journal"
out="$(bash "$TKT" "$S" --collect-verify "$full_job_id" 2>"$T/stderr")" \
  || fail "out-of-round legacy collect exited $?: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -Fq "TKT tkt-fix FIX-OK reviewed=$legacy_head" \
  || fail "out-of-round legacy collect did not apply FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.7.verify_job)" = "$full_job_id" ] \
  || fail "out-of-round legacy collect did not store verify_job under round 7"
[ "$(bash "$TKT_STATE" "$S" get fix_round.7.verify_head)" = "$legacy_head" ] \
  || fail "out-of-round legacy collect did not store verify_head under round 7"
[ "$(bash "$TKT_STATE" "$S" get fix_round.7.verify_slot)" = fix7 ] \
  || fail "out-of-round legacy collect did not store verify_slot under round 7"
[ "$(bash "$TKT_STATE" "$S" get round)" = 7 ] || fail "out-of-round legacy collect did not advance round to 7"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.6.verify_job 2>/dev/null || true)" ] \
  || fail "out-of-round legacy collect wrote verify metadata under stale round 6"
fi

if want wrapper-death-findings-recovery; then
setup_case wrapper-death-findings-recovery
run_wrapper_death wrapper-death-findings-recovery
out="$(bash "$TKT" "$S" --verify --collect-fix j1 --no-body 2>"$T/stderr")" \
  || fail "wrapper-death findings recovery exited $?: $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "wrapper-death findings recovery did not collect FIX-OK: $out"
[ -r "$(bash "$TKT_STATE" "$S" get fix_round.1.findings)" ] \
  || fail "wrapper-death findings recovery did not record the proven dispatch findings"
fi

# #2587: round 1 was rebuilt. The earlier attempt's findings write and file
# predate this job's dispatch, so they do not block adopting its snapshot.
if want wrapper-death-rebuilt-round; then
setup_case wrapper-death-rebuilt-round
run_wrapper_death wrapper-death-rebuilt-round
journal="${S%.state}.journal"
old_findings="$CDIR/run/switchyard-529-fix-round-1-findings.md"
printf 'P1 pre-rebuild finding\n' >"$old_findings"
touch -t 202001010000 "$old_findings"
{ printf '2020-01-01T00:00:00Z fix round findings write %s\n' "$old_findings"
  printf '2020-01-01T00:00:01Z tkt-job dispatch slot=rebuild id=r0\n'
  cat "$journal"; } >"$journal.tmp" && mv "$journal.tmp" "$journal"
out="$(bash "$TKT" "$S" --verify --collect-fix j1 --no-body 2>"$T/stderr")" \
  || fail "rebuilt-round collect exited $?: $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "rebuilt-round collect did not collect FIX-OK: $out"
recorded="$(bash "$TKT_STATE" "$S" get fix_round.1.findings)"
grep -Fq 'P1 heading from review' "$recorded" || fail "rebuilt-round collect did not record this dispatch's snapshot"
! grep -Fq 'P1 pre-rebuild finding' "$recorded" || fail "rebuilt-round collect kept the pre-rebuild findings"
dispatch_at="$(grep ' tkt-job dispatch slot=fix1 id=j1$' "$journal" | tail -n 1 | cut -d' ' -f1)"
aside="$old_findings.before-${dispatch_at//:/}"
grep -Fq "P1 pre-rebuild finding" "$aside" || fail "rebuilt-round collect lost the pre-rebuild findings"
grep -Fq "fix round findings set aside $old_findings -> $aside" "$journal" || fail "rebuilt-round collect did not journal the set-aside path"
fi

# An existing set-aside file for the same dispatch is never overwritten.
if want wrapper-death-rebuilt-aside-exists; then
setup_case wrapper-death-rebuilt-aside-exists
run_wrapper_death wrapper-death-rebuilt-aside-exists
journal="${S%.state}.journal"
old_findings="$CDIR/run/switchyard-529-fix-round-1-findings.md"
printf 'P1 pre-rebuild finding\n' >"$old_findings"
touch -t 202001010000 "$old_findings"
dispatch_at="$(grep ' tkt-job dispatch slot=fix1 id=j1$' "$journal" | tail -n 1 | cut -d' ' -f1)"
aside="$old_findings.before-${dispatch_at//:/}"
printf 'P1 earlier aside\n' >"$aside"
run_rc=0; bash "$TKT" "$S" --verify --collect-fix j1 --no-body >"$T/aside-exists.out" 2>"$T/stderr" || run_rc=$?
[ "$run_rc" = 2 ] || fail "collect over an existing set-aside file exited $run_rc, want 2"
grep -Fq "tkt-fix: refusing to overwrite set-aside round findings: $aside" "$T/stderr" || fail "aside collision did not explain the refusal: $(cat "$T/stderr")"
grep -Fq 'P1 earlier aside' "$aside" || fail "aside collision overwrote the earlier set-aside findings"
grep -Fq 'P1 pre-rebuild finding' "$old_findings" || fail "aside collision moved the pre-rebuild findings"
fi

# A resumed dispatch journals " resume=<id>" after the job id; it still adopts.
if want wrapper-death-resumed-dispatch; then
setup_case wrapper-death-resumed-dispatch
run_wrapper_death wrapper-death-resumed-dispatch
journal="${S%.state}.journal"
grep -q ' tkt-job dispatch slot=fix1 id=j1$' "$journal" || fail "resumed-dispatch fixture has no plain dispatch line: $(cat "$journal")"
perl -pi -e 's/( tkt-job dispatch slot=fix1 id=j1)$/$1 resume=j0/' "$journal"
out="$(bash "$TKT" "$S" --verify --collect-fix j1 --no-body 2>"$T/stderr")" \
  || fail "resumed-dispatch collect exited $?: $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "resumed-dispatch collect did not collect FIX-OK: $out"
fi

if want wrapper-death-findings-snapshot; then
setup_case wrapper-death-findings-snapshot
run_wrapper_death wrapper-death-findings-snapshot
write_ruling_comment 923 'refutes: P1 heading from review'
printf 'P1 state-only decoy\n' >"$CDIR/decoy-findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/decoy-findings.md" >/dev/null
out="$(bash "$TKT" "$S" --verify --collect-fix j1 --ruling 923 2>"$T/stderr")" \
  || fail "wrapper-death snapshot collect exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK reviewed=' || fail "wrapper-death snapshot did not verify FIX-OK: $out"
grep -Fq 'P1 heading from review' "$T/verify-input-1.md" || fail "wrapper-death snapshot lost the staged finding"
! grep -Fq 'P1 state-only decoy' "$T/verify-input-1.md" || fail "wrapper-death snapshot used changed state findings"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.1.findings_pending 2>/dev/null || true)" ] \
  || fail "wrapper-death snapshot did not clear its pending metadata"
fi

if want wrapper-death-grant-refusal; then
setup_case wrapper-death-grant-refusal
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 920 'grants: round 3'
run_wrapper_death wrapper-death-grant-refusal --ruling 920
cp "$S" "$T/state-before-grant-collect"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --collect-fix j1 --ruling 920 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "collect with consumed grant exited $run_rc, want 2: $out"
grep -Fq 'TKT tkt-fix RULING-REFUSED reason=bad-grant comment=920' <<<"$out" \
  || fail "collect with consumed grant did not refuse: $out"
cmp -s "$S" "$T/state-before-grant-collect" || fail "refusing a grant on collect changed state"
! grep -q '^job|' "$T/calls.log" || fail "refusing a grant on collect called tkt-job"
out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" \
  || fail "collect without consumed grant exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK reviewed=' || fail "collect without grant did not finish FIX-OK: $out"
[ -r "$(bash "$TKT_STATE" "$S" get fix_round.4.findings)" ] || fail "collect without grant did not promote staged findings"
fi

if want round-open-stale-grant-replaced; then
setup_case round-open-stale-grant-replaced
bash "$TKT_STATE" "$S" set round 3 >/dev/null
drop_state_key verdict_at
printf '2026-11-13T00:00:00Z tkt-verify FIX-OK reviewed=head\n' >"${S%.state}.journal"
bash "$TKT_STATE" "$S" set grant.4 '935 https://github.com/switchyard/switchyard/issues/529#issuecomment-935' >/dev/null
write_ruling_comment 935 'grants: round 4' 529 OWNER '2026-11-12T00:00:00Z'
write_ruling_comment 936 'grants: round 4'
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 936 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "stale round-open grant replacement exited $run_rc: $out $(cat "$T/stderr")"
grep -Fq 'TKT tkt-fix FIX-OK' <<<"$out" || fail "stale round-open grant replacement did not dispatch: $out"
expect_slot fix5
[ "$(bash "$TKT_STATE" "$S" get grant.4)" = '936 https://github.com/switchyard/switchyard/issues/529#issuecomment-936' ] \
  || fail "stale round-open grant was not replaced: $(bash "$TKT_STATE" "$S" get grant.4)"
[ "$(bash "$TKT_STATE" "$S" get fix_round.5.grant)" = 936 ] \
  || fail "stale round-open replacement did not bind the new grant to fix5"
fi

mkdir -p "$TMPDIR/review-pr"
case "${CASE:-}" in punct-verify|collect-verify|collect-verify-round-findings|model-fiber-verify|verify-model-unknown|verify-only|verify-only-already-collected|collect-verify-recorded-since|fix-prefix-resume|fix-prefix-collect-fix|fix-prefix-collect-verify|recover-gate-fail-grant-refused|collect-verify-round-advance|round-open-stale-grant-replaced|wrapper-death-findings-recovery|wrapper-death-rebuilt-round|wrapper-death-resumed-dispatch|wrapper-death-rebuilt-aside-exists|wrapper-death-findings-snapshot|wrapper-death-grant-refusal) exit 0;; esac

# 1. Verify OK on an already-pushed head: no CI wait, slot fix1, reviewed set.
setup_case ok
printf 'fixed\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt"
git -C "$WT" push -q origin tkt-529
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$NEW" >/dev/null
record_test_round 1 "$NEW"
printf 'pushed' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "verify OK exited $?: $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "bad verdict: $(head -n 1 <<<"$out")"
expect_slot fix1
grep -q "gh-ci|" "$T/calls.log" && fail "gh-ci wait ran on a pushed head"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$NEW" ] || fail "reviewed not set"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "round not 1"
grep -Eq '^verdict_at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$S" || fail "FIX-OK did not write verdict_at"
fr="$CDIR/run/switchyard-529-findings-r1.md"
[ -f "$fr" ] || fail "findings-r1.md missing"
grep -q "no open findings" "$fr" || fail "findings-r1.md should hold the no-findings line"
grep -q -- "--model verify-model" "$T/calls.log" || fail "verify model not passed to review-pr"
grep -q "FINDINGS=@$CDIR/findings.md" "$T/calls.log" || fail "FINDINGS not passed to tkt-job"

# 2. Incomplete at round 2: slot fix2 (not a re-printed fix1), STOP-AT-TWO.
setup_case round2
bash "$TKT_STATE" "$S" set round 1 >/dev/null
printf 'incomplete' >"$T/vermode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "incomplete at round 2 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "incomplete at round 2 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=2 STOP-AT-TWO" || fail "bad verdict: $(head -n 1 <<<"$out")"
expect_slot fix2
grep -q "P1 open finding" <<<"$out" || fail "finding headlines missing from digest"
[ "$(bash "$TKT_STATE" "$S" get round)" = "2" ] || fail "round not 2"
fr="$CDIR/run/switchyard-529-findings-r2.md"
grep -q "P1 open finding in fix.txt" "$fr" || fail "findings-r2.md missing the open lines"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$OLD" ] || fail "FIX-INCOMPLETE with P1/P2 advanced reviewed"

if want head-fill; then
# #2520: a round whose commits landed outside dispatch gets its head filled.
# (a) round 2 opens: round 1 head fills from the branch head, journal says so.
setup_case head-fill-open
printf 'incomplete' >"$T/vermode"
printf 'inline fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: inline round one'
INLINE_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$INLINE_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
record_test_round 1 "$OLD"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || true
! grep -q 'FINDINGS-UNACCOUNTED' <<<"$out" || fail "head-fill-open left the inline round unaccounted: $out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$INLINE_HEAD" ] || fail "head-fill-open did not fill round 1 head"
grep -Fq "fix_round.1.head filled from branch head $INLINE_HEAD at" "${S%.state}.journal" || fail "head-fill-open wrote no journal line"

# (b) a hand-collected round, then --verify: no FINDINGS-UNACCOUNTED.
setup_case head-fill-verify
printf 'pushed' >"$T/jobmode"
printf 'hand collected\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: hand collected'
HC_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$HC_HEAD" >/dev/null
record_test_round 1 "$OLD"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "head-fill-verify exited $?: $out $(cat "$T/stderr")"
! grep -q 'FINDINGS-UNACCOUNTED' <<<"$out" || fail "head-fill-verify reported unaccounted: $out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$HC_HEAD" ] || fail "head-fill-verify did not fill round 1 head"

# (c) a round whose head already differs from start is unchanged.
setup_case head-fill-differs
printf 'pushed' >"$T/jobmode"
printf 'dispatch fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: dispatched'
D_HEAD="$(git -C "$WT" rev-parse HEAD)"
printf 'later\n' >"$WT/later.txt"
git -C "$WT" add later.txt
git -C "$WT" commit -qm 'later'
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$(git -C "$WT" rev-parse HEAD)" >/dev/null
record_test_round 1 "$D_HEAD"
bash "$TKT" "$S" --verify >/dev/null 2>&1 || true
! grep -q 'filled from branch head' "${S%.state}.journal" 2>/dev/null || fail "head-fill-differs journaled a fill"

# (d) branch not moved: nothing filled.
setup_case head-fill-unmoved
printf 'pushed' >"$T/jobmode"
record_test_round 1 "$OLD"
bash "$TKT" "$S" --verify >/dev/null 2>&1 || true
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$OLD" ] || fail "head-fill-unmoved filled a head though the branch did not move"
! grep -q 'filled from branch head' "${S%.state}.journal" 2>/dev/null || fail "head-fill-unmoved journaled a fill"
fi
case "${CASE:-}" in head-fill) exit 0;; esac

# A bullet-formatted incomplete verify is rejected without replacing findings.
setup_case incomplete-bullets
printf 'bullet-incomplete' >"$T/vermode"
run_rc=0
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "bullet-incomplete exited $run_rc, want 1: $out"
grep -q '^TKT tkt-fix VERIFY-FAIL reason=no-finding-rows' <<<"$out" \
  || fail "bullet-incomplete did not fail for missing bare finding rows: $out"
fr="$CDIR/run/switchyard-529-findings-r1.md"
[ ! -e "$fr" ] || fail "bullet-incomplete wrote a findings file: $(cat "$fr")"
[ "$(bash "$TKT_STATE" "$S" get findings)" = "$CDIR/findings.md" ] \
  || fail "bullet-incomplete changed the findings state key"

# P3-only FIX-INCOMPLETE advances reviewed so ship-pr can file the P3 findings.
setup_case incomplete-p3
printf 'p3-incomplete' >"$T/vermode"
run_rc=0
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "P3-only FIX-INCOMPLETE exited $run_rc, want 1: $out"
verify_head="$(git -C "$WT" rev-parse HEAD)"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=1" || fail "P3-only verdict changed: $out"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$verify_head" ] \
  || fail "P3-only FIX-INCOMPLETE did not advance reviewed to $verify_head"
fr="$CDIR/run/switchyard-529-findings-r1.md"
grep -Fq 'P3 fix.txt:3 — non-blocking finding' "$fr" || fail "P3-only findings file lost the P3 row"

# A mixed result containing P2 leaves reviewed at the prior verified head.
setup_case incomplete-p2
printf 'p2-incomplete' >"$T/vermode"
run_rc=0
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "P2 FIX-INCOMPLETE exited $run_rc, want 1: $out"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=1" || fail "P2 verdict changed: $out"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$OLD" ] || fail "P2 FIX-INCOMPLETE changed reviewed"

# A fixed P2 under Fixed does not block reviewed from advancing in review-pr's digest.
setup_case incomplete-p2-fixed
printf 'p2-fixed-p3-incomplete' >"$T/vermode"
run_rc=0
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "fixed-P2 FIX-INCOMPLETE exited $run_rc, want 1: $out"
verify_head="$(git -C "$WT" rev-parse HEAD)"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=1" || fail "fixed-P2 verdict changed: $out"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$verify_head" ] \
  || fail "fixed P2 prevented reviewed from advancing"
fr="$CDIR/run/switchyard-529-findings-r1.md"
grep -Fq 'P2 fix.txt:2: fixed.' "$fr" || fail "fixed P2 row was not preserved"
grep -Fq 'P3 fix.txt:3 — non-blocking finding' "$fr" || fail "open P3 row was not preserved"

if want review-incomplete-trailing-whitespace; then
  # Trailing whitespace does not stop a fixed P2 from advancing reviewed.
  setup_case incomplete-p2-fixed-trailing
  printf 'p2-fixed-trailing-p3-incomplete' >"$T/vermode"
  run_rc=0
  out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 1 ] || fail "fixed-P2-trailing FIX-INCOMPLETE exited $run_rc, want 1: $out"
  verify_head="$(git -C "$WT" rev-parse HEAD)"
  [ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$verify_head" ] \
    || fail "trailing whitespace on fixed P2 prevented reviewed from advancing"

  # Trailing whitespace does not hide an open P2 from the reviewed gate.
  setup_case incomplete-p2-open-trailing
  printf 'p2-open-trailing-incomplete' >"$T/vermode"
  run_rc=0
  out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" = 1 ] || fail "open-P2-trailing FIX-INCOMPLETE exited $run_rc, want 1: $out"
  [ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$OLD" ] \
    || fail "trailing whitespace on open P2 advanced reviewed"
fi

# A P1 under a Not judged heading has no `: fixed.` suffix, so it holds reviewed.
setup_case incomplete-p1-not-judged
printf 'p1-not-judged-incomplete' >"$T/vermode"
run_rc=0
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "not-judged-P1 FIX-INCOMPLETE exited $run_rc, want 1: $out"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=1" || fail "not-judged-P1 verdict changed: $out"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$OLD" ] || fail "P1 under Not judged advanced reviewed"

# P0 plus P3 remains incomplete and leaves reviewed unchanged; both rows persist.
setup_case incomplete-p0-p3
printf 'p0-p3-incomplete' >"$T/vermode"
run_rc=0
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "P0+P3 FIX-INCOMPLETE exited $run_rc, want 1: $out"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=1" || fail "P0+P3 verdict changed: $out"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$OLD" ] || fail "P0+P3 FIX-INCOMPLETE changed reviewed"
grep -Fq 'P0 fix.txt:0 — critical finding' <<<"$out" || fail "P0 digest row missing: $out"
fr="$CDIR/run/switchyard-529-findings-r1.md"
grep -Fq 'P0 fix.txt:0 — critical finding' "$fr" || fail "P0+P3 findings file lost the P0 row"

# P0-only FIX-INCOMPLETE is a recorded incomplete result, not a missing-row failure.
setup_case incomplete-p0-only
printf 'p0-only-incomplete' >"$T/vermode"
run_rc=0
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "P0-only FIX-INCOMPLETE exited $run_rc, want 1: $out"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=1" || fail "P0-only result was not FIX-INCOMPLETE: $out"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$OLD" ] || fail "P0-only FIX-INCOMPLETE changed reviewed"
[ "$(bash "$TKT_STATE" "$S" get findings)" = "$CDIR/run/switchyard-529-findings-r1.md" ] \
  || fail "P0-only FIX-INCOMPLETE did not record findings"
grep -Fq 'P0 fix.txt:0 — critical finding' "$CDIR/run/switchyard-529-findings-r1.md" \
  || fail "P0-only findings file lost the P0 row"
grep -Fq 'P0 fix.txt:0 — critical finding' <<<"$out" || fail "P0-only digest row missing: $out"

# 3. Ready, not pushed: CI wait runs, the push lands, failed jobs reach the digest.
setup_case unpushed
printf '1' >"$T/cimode"
printf 'failing: nightly\n' >"$T/ciout"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "unpushed exited $?"
grep -q "gh-ci|wait 7" "$T/calls.log" || fail "gh-ci wait did not run"
grep -q "gh-ci|wait 7 --repo switchyard" "$T/calls.log" || fail "gh-ci wait missed --repo switchyard"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "push did not land"
grep -F -q "claim --lane fiber-529 --diff $WT" "$T/file-claim.log" || fail "successful push records changed hunks"
grep -F -q 'OVERLAP fix.txt lane:fiber-999' "$T/stderr" || fail "overlapping claim is reported after push"
grep -q "failing: nightly" <<<"$out" || fail "failed CI jobs missing from digest"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK" || fail "bad verdict: $(head -n 1 <<<"$out")"

# Fresh and resumed fix prompts never ask for a PR-body handoff.
if want commit-only-handoff; then
  setup_case commit-only-handoff
  mkdir -p "$HOME/.agents/skills/review-loop/briefs"
  cat >"$HOME/.agents/skills/review-loop/briefs/fix.md" <<'EOF'
Synthetic fix prompt.

__EXTRA__
EOF
  bash "$TKT_STATE" "$S" set extra 'Keep the existing extra instructions.' >/dev/null
  printf 'handoff' >"$T/jobmode"
  touch "$T/log-git-pushes"
  : >"$T/git-pushes.log"
  : >"$T/handoff-order.log"
  run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" -eq 0 ] || fail "commit-only-handoff exited $run_rc: $out $(cat "$T/stderr")"
  grep -Fq 'Commit only; do not push, do not run `gh-ci wait`, and report `ready, not pushed`.' "$T/job-prompt.md" \
    || fail "dispatched prompt omits the commit-only instruction: $(cat "$T/job-prompt.md")"
  grep -Fq 'Do not run `gh pr edit`.' "$T/job-prompt.md" || fail "dispatched prompt does not forbid gh pr edit"
  grep -Fq 'Keep the existing extra instructions.' "$T/job-prompt.md" || fail "dispatch dropped state extra content"
  ! grep -Fq 'PR body' "$T/job-prompt.md" || fail "dispatched prompt still asks the fix job to handle the PR body"
  ! grep -Fq 'Write the full new PR body to:' "$T/job-prompt.md" || fail "dispatched prompt names a body file"
  grep -Fq -- "-C $WT push origin tkt-529" "$T/git-pushes.log" || fail "tkt-fix did not push the commit-only job HEAD"
  [ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "commit-only job HEAD did not reach origin"
  [ "$(head -n 1 "$T/handoff-order.log")" = git-push ] || fail "tkt-fix did not push the fix"
  [ "$(wc -l <"$T/handoff-order.log" | tr -d '[:space:]')" = 1 ] || fail "tkt-fix ran a PR-body edit after push"
  ! grep -q '^gh|pr edit ' "$T/calls.log" || fail "tkt-fix published a PR body"
  rm -f "$T/log-git-pushes"

  setup_case commit-only-no-body
  touch "$T/log-git-pushes"
  : >"$T/handoff-order.log"
  out="$(bash "$TKT" "$S" --verify --no-body 2>"$T/stderr")" || fail "commit-only-no-body exited $?: $(cat "$T/stderr")"
  ! grep -q '^gh|pr edit ' "$T/calls.log" || fail "--no-body path invoked gh pr edit"
  [ "$(bash "$TKT_STATE" "$S" get body.locked 2>/dev/null || true)" = '' ] \
    || fail "--no-body persisted the obsolete body lock"
  [ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "no-body round did not push"
  rm -f "$T/log-git-pushes"

  setup_case commit-only-resume
  printf 'Resume context.\n' >"$CDIR/prompt.md"
  out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" \
    || fail "commit-only-resume exited $?: $(cat "$T/stderr")"
  grep -Fq 'Commit only; do not push, do not run `gh-ci wait`, and report `ready, not pushed`.' "$T/job-prompt.md" \
    || fail "resume prompt omits the commit-only instruction: $(cat "$T/job-prompt.md")"
  grep -Fq 'Do not run `gh pr edit`.' "$T/job-prompt.md" || fail "resume prompt does not forbid gh pr edit"
  ! grep -Fq 'PR body' "$T/job-prompt.md" || fail "resume prompt asks the fix job to handle the PR body"
  ! grep -Fq 'Write the full new PR body to:' "$T/job-prompt.md" || fail "resume prompt names a body file"
  grep -Fq 'Resume context.' "$T/job-prompt.md" || fail "resume prompt dropped the caller's --prompt content"

  setup_case commit-only-edit-fail
  mkdir -p "$HOME/.agents/skills/review-loop/briefs"
  cat >"$HOME/.agents/skills/review-loop/briefs/fix.md" <<'EOF'
Synthetic fix prompt.

__EXTRA__
EOF
  printf 'body-write-fail' >"$T/jobmode"
  : >"$T/handoff-order.log"
  : >"$T/git-pushes.log"
  touch "$T/log-git-pushes" "$T/gh-edit-fail"
  run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" -eq 0 ] || fail "body-write-fail fixture changed successful tkt-fix status ($run_rc): $out $(cat "$T/stderr")"
  [ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$(git -C "$WT" rev-parse HEAD)" ] \
    || fail "body-write-fail fixture undid the push"
  ! grep -q '^gh|pr edit ' "$T/calls.log" || fail "body-write-fail fixture attempted a PR-body edit"
  rm -f "$T/log-git-pushes" "$T/gh-edit-fail"
fi

# Legacy --no-body and body.locked inputs are accepted no-ops.
if want no-body-dispatch; then
  setup_case no-body-dispatch
  mkdir -p "$HOME/.agents/skills/review-loop/briefs"
  cat >"$HOME/.agents/skills/review-loop/briefs/fix.md" <<'EOF'
Synthetic fix prompt.

__EXTRA__
EOF
  printf 'handoff' >"$T/jobmode"
  run_rc=0; out="$(bash "$TKT" "$S" --verify --no-body 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" -eq 0 ] || fail "no-body-dispatch exited $run_rc: $out $(cat "$T/stderr")"
  grep -Fq 'Do not run `gh pr edit`.' "$T/job-prompt.md" || fail "locked dispatch lost the gh pr edit prohibition"
  ! grep -Fq 'PR body' "$T/job-prompt.md" || fail "--no-body prompt still mentions the PR body"
  ! grep -Fq 'Write the full new PR body to:' "$T/job-prompt.md" || fail "dispatch prompt names a body file"
  [ "$(bash "$TKT_STATE" "$S" get body.locked 2>/dev/null || true)" = '' ] \
    || fail "--no-body changed state instead of being a no-op"
fi

if want no-body-resume; then
  setup_case no-body-resume
  bash "$TKT_STATE" "$S" set body.locked 1 >/dev/null
  printf 'Resume context.\n' >"$CDIR/prompt.md"
  out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" \
    || fail "no-body-resume exited $?: $(cat "$T/stderr")"
  grep -Fq 'Do not run `gh pr edit`.' "$T/job-prompt.md" || fail "locked resume lost the gh pr edit prohibition"
  ! grep -Fq 'PR body' "$T/job-prompt.md" || fail "legacy body.locked changed the prompt"
  ! grep -Fq 'Write the full new PR body to:' "$T/job-prompt.md" || fail "legacy body.locked resume names a body file"
  grep -Fq 'Resume context.' "$T/job-prompt.md" || fail "legacy body.locked resume dropped caller prompt"
  [ "$(bash "$TKT_STATE" "$S" get body.locked)" = 1 ] || fail "legacy body.locked value was changed"
fi

if want no-body-skips-publish; then
  setup_case no-body-skips-publish
  mkdir -p "$HOME/.agents/skills/review-loop/briefs"
  cat >"$HOME/.agents/skills/review-loop/briefs/fix.md" <<'EOF'
Synthetic fix prompt.

__EXTRA__
EOF
  bash "$TKT_STATE" "$S" set body.locked 1 >/dev/null
  printf 'write-body-anyway' >"$T/jobmode"
  body_file="$CDIR/run/switchyard-529-fix-round-1-pr-body.md"
  printf '%s' "$body_file" >"$T/write-body-file"
  out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" \
    || fail "legacy body.locked state exited $?: $(cat "$T/stderr")"
  [ -s "$body_file" ] || fail "fix job fixture did not create its unrequested body file"
  ! grep -Fq 'PR body' "$T/job-prompt.md" || fail "legacy lock prompted on PR-body behavior"
  ! grep -q '^gh|pr edit ' "$T/calls.log" || fail "legacy body.locked state invoked gh pr edit"
  ! grep -Fq 'BODY-SKIPPED' "${S%.state}.journal" || fail "legacy body.locked state created a skip record"
  ! grep -Fq 'body-skipped=' <<<"$out" || fail "legacy body.locked state changed the report"
  [ "$(bash "$TKT_STATE" "$S" get body.locked)" = 1 ] || fail "legacy body.locked was changed"
fi

if want no-body-collect; then
  setup_case no-body-collect
  run_wrapper_death no-body-collect-wrapper
  body_file="$CDIR/run/switchyard-529-fix-round-1-pr-body.md"
  printf 'Unauthorized replacement body\n' >"$body_file"
  cp "$body_file" "$T/body-file-before"
  printf '%s' "$body_file" >"$T/write-body-file"
  : >"$T/calls.log"
  out="$(bash "$TKT" "$S" --verify --collect-fix j1 --no-body 2>"$T/stderr")" \
    || fail "no-body-collect exited $?: $(cat "$T/stderr")"
  cmp -s "$body_file" "$T/body-file-before" || fail "collect changed the existing PR-body file"
  [ -r "$(bash "$TKT_STATE" "$S" get fix_round.1.findings)" ] || fail "collect did not recover findings after wrapper death"
  ! grep -q '^gh|pr edit ' "$T/calls.log" || fail "collect published a PR body"
  ! grep -Fq 'BODY-SKIPPED' "${S%.state}.journal" || fail "collect with --no-body added a skip journal row"
  ! grep -Fq 'body-skipped=' <<<"$out" || fail "collect with --no-body changed its report"
  [ "$(bash "$TKT_STATE" "$S" get body.locked 2>/dev/null || true)" = '' ] \
    || fail "collect with --no-body persisted the obsolete body lock"
fi

if want no-body-persists; then
  setup_case no-body-persists
  mkdir -p "$HOME/.agents/skills/review-loop/briefs"
  cat >"$HOME/.agents/skills/review-loop/briefs/fix.md" <<'EOF'
Synthetic fix prompt.

__EXTRA__
EOF
  printf 'handoff' >"$T/jobmode"
  printf 'incomplete' >"$T/vermode"
  body_file="$CDIR/run/switchyard-529-fix-round-1-pr-body.md"
  printf '%s' "$body_file" >"$T/write-body-file"
  run_rc=0; out="$(bash "$TKT" "$S" --verify --no-body 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" -eq 1 ] || fail "no-body-noop initial verification exited $run_rc, want FIX-INCOMPLETE: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
  head -n 1 <<<"$out" | grep -Fq 'TKT tkt-fix FIX-INCOMPLETE round=1' || fail "no-body-noop initial verify did not preserve a finding: $out"
  [ "$(bash "$TKT_STATE" "$S" get body.locked 2>/dev/null || true)" = '' ] \
    || fail "initial --no-body changed state"
  bash "$TKT_STATE" "$S" set body.locked 1 >/dev/null
  printf 'write-body-anyway' >"$T/jobmode"
  printf 'ok' >"$T/vermode"
  out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" \
    || fail "legacy body.locked follow-up exited $?: $(cat "$T/stderr")"
  [ -s "$body_file" ] || fail "follow-up fix job fixture did not write its unrequested body file"
  ! grep -Fq 'PR body' "$T/job-prompt.md" || fail "legacy body.locked changed later prompt"
  ! grep -Fq 'Write the full new PR body to:' "$T/job-prompt.md" || fail "later prompt names a body file"
  ! grep -q '^gh|pr edit ' "$T/calls.log" || fail "legacy body.locked follow-up invoked gh pr edit"
  ! grep -Fq 'BODY-SKIPPED' "${S%.state}.journal" || fail "legacy body.locked follow-up wrote a skip entry"
  ! grep -Fq 'body-skipped=' <<<"$out" || fail "legacy body.locked follow-up changed the report"
fi

# 4. A stop-list breach after the fix passes through with the gate's verdict.
setup_case fence
printf 'stop-list' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "stop-list breach exited 0"
rc=$?; [ "$rc" = "1" ] || fail "stop-list breach exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix STOP-LIST n=1" || fail "bad verdict: $(head -n 1 <<<"$out")"
grep -Fq 'docs/outside.md — contract change: ask first' <<<"$out" || fail "stop-list path and reason missing from digest: $out"

# 6. A fix job ASK passes through; nothing downstream runs.
setup_case ask
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "ASK exited 0"
rc=$?; [ "$rc" = "1" ] || fail "ASK exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ASK id=j1" || fail "bad verdict: $(head -n 1 <<<"$out")"
grep -q "which design rules the retry?" <<<"$out" || fail "ASK question missing from digest"
grep -q "gh-ci|" "$T/calls.log" && fail "push ran after ASK"
[ "$(bash "$TKT_STATE" "$S" get round)" = "0" ] || fail "round moved after ASK"

# 7. Resume forwards the job id and prompt; usage errors exit 2.
setup_case resume
printf 'resume brief\n' >"$CDIR/prompt.md"
out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "resume exited $?"
resume_call="$(grep '^job|' "$T/calls.log" | head -n 1)"
[[ "$resume_call" == *"--resume j9"* && "$resume_call" == *"--prompt $T/tmp/tkt-fix."* \
  && "$resume_call" == *"/resume-prompt.md"* && "$resume_call" == *"--gate-from-plan"* ]] \
  || fail "resume args not forwarded with --gate-from-plan: $resume_call"
grep -q 'job|.*--model' "$T/calls.log" && fail "resume without --fix-model passed a model"

# A fresh --prompt is appended to the findings value delivered to tkt-job.
if want fresh-prompt; then
setup_case fresh-prompt
cat >"$CDIR/findings.md" <<'EOF'
P1 original finding from review
Additional findings detail
EOF
cat >"$CDIR/prompt.md" <<'EOF'
Orchestrator context that must guide this fresh fix.
A second context line.
EOF
out="$(bash "$TKT" "$S" --verify --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "fresh-prompt exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
expect_slot fix1
grep -Fq "FINDINGS=@$CDIR/run/" "$T/calls.log" || fail "fresh-prompt did not pass a run-backed findings value to tkt-job: $(cat "$T/calls.log")"
grep -q 'job|.*--template' "$T/calls.log" || fail "fresh-prompt did not dispatch a fresh template job"
grep -q 'job|.*--resume' "$T/calls.log" && fail "fresh-prompt resumed a job"
expected="$(cat <<'EOF'
P1 original finding from review
Additional findings detail

## Context from the orchestrator

Context, not findings: do not fix or report these lines as findings.

Orchestrator context that must guide this fresh fix.
A second context line.
EOF
)"
actual="$(cat "$T/job-findings.md")"
[ "$actual" = "$expected" ] || fail "fresh-prompt findings payload differs; got: $actual"
[ "$(cat "$CDIR/findings.md")" = "$(printf 'P1 original finding from review\nAdditional findings detail')" ] || fail "fresh-prompt modified the source findings"
fi

# A plan-declared Fix gate substitutes the pre-fix HEAD for <since> and is
# passed as both the job gate and the fresh fix brief's GATE value.
if want fix-gate; then
setup_case fix-gate
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`true`

## Fix gate

`bash test/run --since <since> && bash bin/check-pack`
EOF
bash "$TKT_STATE" "$S" set env 'FOO=1 BAR=2' >/dev/null
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "fix-gate exited $?: $(cat "$T/stderr")"
expected_gate="bash test/run --since $OLD && bash bin/check-pack"
grep -Fq -- "--gate FOO=1 BAR=2 $expected_gate" "$T/calls.log" || fail "fix-gate job gate was not substituted with env: $(cat "$T/calls.log")"
! grep -Fq -- '--gate-from-plan' "$T/calls.log" || fail "fix-gate passed --gate-from-plan: $(cat "$T/calls.log")"
grep -Fq "GATE=$expected_gate" "$T/calls.log" || fail "fix-gate brief did not name substituted gate: $(cat "$T/calls.log")"
grep -Fq 'tkt-fix: scoped Fix gate ran; no full-Gate credit' "$T/stderr" || fail "fix-gate did not print the scoped-credit note: $(cat "$T/stderr")"
! grep -Fq 'gate not credited' "$T/stderr" || fail "fix-gate printed a credit mismatch for a scoped round: $(cat "$T/stderr")"
fi

# A resumed fix job also receives its plan-declared gate with the round-start SHA.
if want fix-gate-resume; then
setup_case fix-gate-resume
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`true`

## Fix gate

`bash test/run --since <since> && bash bin/check-pack`
EOF
printf 'pre-resume fix\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm 'fix: pre-resume change'
git -C "$WT" push -q origin tkt-529
PRE_JOB_HEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$PRE_JOB_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set reviewed "$PRE_JOB_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set env 'FOO=1' >/dev/null
printf 'resume brief\n' >"$CDIR/prompt.md"
out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "fix-gate-resume exited $?: $(cat "$T/stderr")"
expected_gate="bash test/run --since $OLD && bash bin/check-pack"
grep -Fq -- "--gate FOO=1 $expected_gate" "$T/calls.log" || fail "fix-gate-resume did not pass substituted gate with env: $(cat "$T/calls.log")"
! grep -Fq -- '--gate-from-plan' "$T/calls.log" || fail "fix-gate-resume passed --gate-from-plan: $(cat "$T/calls.log")"
fi

# Without a Fix gate the fresh job keeps --gate-from-plan and GATE is the full Gate.
if want fix-gate-fallback; then
# First exercise the real tkt-job gate builder. The mocked fix job below also
# moves scratch files, so this assertion pins the guard that runs before its gate.
setup_case fix-gate-fallback-gate-script
mkdir -p "$T/tmp/delegate-jobs" "$T/no-system-jobs"
printf 'test brief\n' >"$T/gate-test-brief.md"
cat >"$T/bin/delegate" <<EOF
#!/usr/bin/env bash
set -euo pipefail
cmd="\${1:-}"; shift || true
case "\$cmd" in
  run)
    cwd=""; gate=""
    while [ \$# -gt 0 ]; do
      case "\$1" in
        --cwd) cwd="\$2"; shift 2 ;;
        --gate) gate="\$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    id=gate-job-1
    mkdir -p "\$cwd/run"
    printf 'fix scratch log\\n' >"\$cwd/run/fix.log"
    gate_rc=0
    (cd "\$cwd" && DELEGATE_JOB_ID="\$id" DELEGATE_JOB_CHAIN="\$id" /bin/sh -c "\$gate") >"$T/real-gate-output" 2>&1 || gate_rc=\$?
    head="\$(git -C "\$cwd" rev-parse HEAD)"
    jq -n --arg id "\$id" --arg cwd "\$cwd" --arg gate "\$gate" --arg head "\$head" --argjson gate_rc "\$gate_rc" \\
      '{status:"DONE",result:{status:"DONE",text:"fix gate fixture",gateResult:{passed:(\$gate_rc == 0),command:\$gate,exitCode:\$gate_rc,outputTail:"ok",outputPath:"/tmp/gate.log",startedAtMs:1700000000000,durationMs:0},changeSet:{headBefore:\$head,headAfter:\$head,newCommits:[],uncommittedFiles:[],filesChanged:[],diffstat:"",dirtyAfter:false},concerns:null},supervisorPid:1,startedAtMs:1700000000000,endedAtMs:1700000001000,caller:"test",callerPid:1,callerCommand:"test",callerCwd:\$cwd,resume:{model:"fix-model",backend:"test",cwd:\$cwd,sessionId:null,gate:\$gate,toolIdleMs:7200000,idleMs:null,wallMs:null,addDirs:[]}}' \\
      >"\$DELEGATE_JOBS_DIR/\$id.json"
    printf '%s\\n' "\$id"
    ;;
  watch|model-check) ;;
  *) echo "stub delegate: unknown \$cmd" >&2; exit 2 ;;
esac
EOF
chmod +x "$T/bin/delegate"
DELEGATE_JOBS_DIR="$T/tmp/delegate-jobs" JOB_RECORD_SYSTEM_DIR="$T/no-system-jobs" TKT_FIX_DISPATCH=1 \
  bash "$REAL_BIN/tkt-job" "$S" --slot fix1 --brief "$T/gate-test-brief.md" --model fix-model --gate-from-plan \
  >"$T/real-job.out" 2>"$T/real-job.err" || fail "real gate-builder fix job failed: $(cat "$T/real-job.err")"
gate_script="$(find "$CDIR/run" -type f -name 'switchyard-529-fix1-gate-*.sh' -print -quit)"
[ -n "$gate_script" ] || fail "fix-gate-fallback: real fix job did not write its gate script"
grep -Fq 'tkt-stray-run.sh' "$gate_script" || fail "fix-gate-fallback: real fix gate script omits tkt-stray-run.sh"
[ ! -e "$WT/run/fix.log" ] || fail "fix-gate-fallback: real fix gate left the stray log in the worktree"
grep -qx 'fix scratch log' "$CDIR/run/stray-gate-job-1-fix.log" || fail "fix-gate-fallback: real fix gate did not move the stray log"

setup_case fix-gate-fallback
printf 'stray-run' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "fix-gate-fallback exited $?: $(cat "$T/stderr")"
grep -Fq -- '--gate-from-plan' "$T/calls.log" || fail "fix-gate-fallback did not pass --gate-from-plan: $(cat "$T/calls.log")"
grep -Fq 'GATE=true' "$T/calls.log" || fail "fix-gate-fallback brief did not retain full gate: $(cat "$T/calls.log")"
! grep -Fq 'Fix gate' "$T/stderr" || fail "fix-gate-fallback printed plan-gate's missing-heading note: $(cat "$T/stderr")"
[ ! -e "$WT/run/fix.log" ] || fail "fix-gate-fallback left the stray log in the worktree"
grep -qx 'fix scratch log' "$CDIR/run/stray-fix-job-77-fix.log" || fail "fix-gate-fallback did not move the stray log"
grep -Fq 'tkt-build stray-run moved path=run/fix.log' "$CDIR/tkt.journal" || fail "fix-gate-fallback did not journal the moved log"
git -C "$WT" show HEAD:fix.txt | grep -qx fixed-1 || fail "fix-gate-fallback did not proceed to commit the fix"
fi

# --fix-model overrides the stored model for a resume.
if want RESUME-MODEL; then
setup_case resume-model
printf 'resume brief\n' >"$CDIR/prompt.md"
out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" --fix-model requested-model 2>"$T/stderr")" || fail "resume-model exited $?"
resume_call="$(grep '^job|' "$T/calls.log" | head -n 1)"
[[ "$resume_call" == *"--resume j9"* && "$resume_call" == *"--prompt $T/tmp/tkt-fix."* \
  && "$resume_call" == *"/resume-prompt.md"* && "$resume_call" == *"--model requested-model"* \
  && "$resume_call" == *"--gate-from-plan"* ]] \
  || fail "resume-model did not forward the fix model and generated prompt: $resume_call"
fi

# A backend switch refusal keeps delegate's message and points to a fresh fix job.
if want RESUME-BACKEND-REFUSAL; then
setup_case resume-backend-refusal
printf 'resume brief\n' >"$CDIR/prompt.md"
printf 'backend-refusal' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" --fix-model requested-model 2>"$T/stderr")" && fail "resume backend refusal exited 0"
rc=$?; [ "$rc" = "3" ] || fail "resume backend refusal exited $rc, want 3"
grep -Fq 'cannot resume j9: model requested-model uses backend "anthropic", but stored-model ran on backend "openai"' "$T/stderr" || fail "delegate backend refusal missing from stderr: $(cat "$T/stderr")"
grep -Fq 'tkt-fix: start a fresh fix job (drop --resume) with --fix-model requested-model' "$T/stderr" || fail "backend refusal fresh-job hint missing: $(cat "$T/stderr")"
grep -q 'job|.*--model requested-model' "$T/calls.log" || fail "backend refusal did not pass requested model to tkt-job"
fi

# 7b. With gate.script set, a resume whose plan Gate line skips the script stops before dispatch.
setup_case resume-gate-script
printf 'gate.script=%s\n' scripts/check >>"$S"
printf 'resume brief\n' >"$CDIR/prompt.md"
bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" >/dev/null 2>"$T/stderr" && fail "resume-gate-script exited 0"
grep -q "job|" "$T/calls.log" && fail "resume-gate-script dispatched a job"
bash "$TKT" "$S" 2>"$T/stderr" && fail "bare flags exited 0"
rc=$?; [ "$rc" = "2" ] || fail "bare flags exited $rc, want 2"
grep -Fq -- '--fix-model <id> overrides the stored model on --resume' "$T/stderr" || fail "usage does not explain --fix-model on resume: $(cat "$T/stderr")"
# 7a. Round 2 refuses a fresh fix before any slot or dispatch.
if want R2; then
setup_case round-limit
bash "$TKT_STATE" "$S" set round 2 >/dev/null
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "round 2 fix exited 0"
rc=$?; [ "$rc" = "1" ] || fail "round 2 fix exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=2" || fail "bad verdict: $(head -n 1 <<<"$out")"
grep -q "tkt-fix .*--resume <job id> --prompt <file>" <<<"$out" || fail "ROUND-LIMIT names the resume command and prompt"
grep -q "NEEDS_CONTEXT" <<<"$out" || fail "ROUND-LIMIT does not limit the resume escape to NEEDS_CONTEXT jobs"
grep -q "job|" "$T/calls.log" && fail "round 2 fix dispatched a job"
[ "$(bash "$TKT_STATE" "$S" get round)" = "2" ] || fail "round moved on ROUND-LIMIT"
fi
if want R6; then
setup_case round-resume
prepare_round_two_resume NEEDS_CONTEXT
printf 'resume brief\n' >"$CDIR/prompt.md"
out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "NEEDS_CONTEXT round-2 resume exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "ROUND-LIMIT" && fail "NEEDS_CONTEXT resume at round 2 is refused"
grep -q "job|.*--slot fix2.*--resume j9" "$T/calls.log" || fail "NEEDS_CONTEXT resume at round 2 does not dispatch on its owned slot"
[ "$(bash "$TKT_STATE" "$S" get grant.3 2>/dev/null || true)" = "" ] || fail "NEEDS_CONTEXT resume unexpectedly required or consumed a grant"
# --resume without --prompt remains a usage error with exit 2.
run_rc=0; bash "$TKT" "$S" --verify --resume j9 2>"$T/stderr" || run_rc=$?
[ "$run_rc" = "2" ] || fail "resume without prompt exited $run_rc, want 2"
grep -Fq 'usage: tkt-fix ' "$T/stderr" || fail "resume without prompt did not print usage: $(cat "$T/stderr")"
fi

# A DONE job resume at round 2 is limited and cannot dispatch without a grant.
if want round-resume-done-refused; then
setup_case round-resume-done-refused
prepare_round_two_resume DONE
printf 'resume brief\n' >"$CDIR/prompt.md"
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "DONE round-2 resume exited $run_rc, want ROUND-LIMIT: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix ROUND-LIMIT round=2' || fail "DONE round-2 resume returned the wrong verdict: $out"
! grep -q '^job|' "$T/calls.log" || fail "DONE round-2 resume dispatched without a grant"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "refused DONE resume changed the round"
fi

# A column-0 grant authorizes a limited DONE-job resume through --ruling.
if want round-resume-done-grant; then
setup_case round-resume-done-grant
prepare_round_two_resume DONE
write_ruling_comment 945 'grants: round 3'
printf 'resume brief\n' >"$CDIR/prompt.md"
out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" --ruling 945 2>"$T/stderr")" \
  || fail "granted DONE round-2 resume exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "granted DONE resume did not finish: $out"
grep -q 'job|.*--slot fix2.*--resume j9' "$T/calls.log" || fail "grant did not dispatch the DONE resume on its owned slot"
! grep -q 'RULING-REFUSED reason=not-limited' <<<"$out" || fail "grant was rejected as not-limited"
[ "$(bash "$TKT_STATE" "$S" get grant.3 | cut -d' ' -f1)" = 945 ] || fail "DONE resume did not record grant.3"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "granted DONE resume did not count round 3"
fi

# A NEEDS_CONTEXT job that no slot of this state owns is limited at round 2.
if want round-resume-unowned-needs-context; then
setup_case round-resume-unowned-needs-context
prepare_round_two_resume DONE
write_job_record j8 "$OLD" "$OLD" "" NEEDS_CONTEXT
printf 'resume brief\n' >"$CDIR/prompt.md"
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j8 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "unowned NEEDS_CONTEXT round-2 resume exited $run_rc, want ROUND-LIMIT: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix ROUND-LIMIT round=2' || fail "unowned NEEDS_CONTEXT resume returned the wrong verdict: $out"
! grep -q '^job|' "$T/calls.log" || fail "unowned NEEDS_CONTEXT resume dispatched without a grant"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "refused unowned resume changed the round"
fi

# An unreadable or missing resume record fails closed at round 2.
if want round-resume-unreadable-record; then
setup_case round-resume-unreadable-record
set_closed_round 2
bash "$TKT_STATE" "$S" set job.fix2 j9 >/dev/null
printf 'resume brief\n' >"$CDIR/prompt.md"
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "missing-record round-2 resume exited $run_rc, want ROUND-LIMIT: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix ROUND-LIMIT round=2' || fail "missing-record resume returned the wrong verdict: $out"
! grep -q '^job|' "$T/calls.log" || fail "missing-record resume dispatched without a grant"
fi

# R1: round 2 recovers and pushes a closed-slot commit owned by its job record.
if want R1; then
setup_case r1
set_closed_round 2
fixture_commit fix.txt "round two fix" "fix: round two"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$OLD" "$A"
record_test_round 2 "$A"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
cat >"$CDIR/plan.md" <<EOF
# Plan

## Files

- \`base.txt\`
- \`fix.txt\`

## Gate

\`printf recovery-gate-ran >> '$T/gate-ran'\`
EOF
cp -R "$CDIR/run" "$CDIR/check-before-run" || fail "R1 save CHECK-OK recovery run directory"
cp "$S" "$CDIR/check-before.state" || fail "R1 save CHECK-OK recovery state"
: >"$T/calls.log"
check_rc=0; check_out="$(bash "$TKT" "$S" --verify --check 2>"$T/stderr")" || check_rc=$?
[ "$check_rc" = 0 ] || fail "R1 recovery --check exited $check_rc: $check_out $(cat "$T/stderr")"
grep -Fq "TKT tkt-fix CHECK-OK gate and push recovered commits for fix2" <<<"$check_out" || fail "R1 recovery --check did not name its gate and push: $check_out"
cmp -s "$CDIR/check-before.state" "$S" || fail "R1 recovery --check changed state bytes"
diff -r "$CDIR/check-before-run" "$CDIR/run" || fail "R1 recovery --check wrote into run"
[ ! -e "$T/gate-ran" ] || fail "R1 recovery --check ran the gate"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "R1 recovery --check pushed the commit"
! grep -q '^job|' "$T/calls.log" || fail "R1 recovery --check dispatched a fix job"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "R1 exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$A" || fail "R1 bad verdict: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q "ROUND-LIMIT" && fail "R1 was blocked by ROUND-LIMIT"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A" ] || fail "R1 state head did not advance"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "0" ] || fail "R1 left fixopen set"
[ "$(bash "$TKT_STATE" "$S" get round)" = "3" ] || fail "R1 round did not advance from 2 to 3"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$A" ] || fail "R1 did not push the recovery commit"
grep -q "job|" "$T/calls.log" && fail "R1 dispatched a fix job"
fi

# R3: a round-2 open-slot recovery remains behind ROUND-LIMIT.
if want R3; then
setup_case r3
set_closed_round 2
fixture_commit fix.txt "open round two fix" "fix: open round two"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$A"
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "R3 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "R3 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=2" || fail "R3 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "R3 state head changed"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "1" ] || fail "R3 fixopen changed"
[ "$(bash "$TKT_STATE" "$S" get round)" = "2" ] || fail "R3 round changed"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "R3 pushed"
grep -q "job|" "$T/calls.log" && fail "R3 dispatched a fix job"
fi

# R4: round-2 drift that cannot recover keeps the ROUND-LIMIT verdict.
if want R4; then
setup_case r4
set_closed_round 2
fixture_commit fix.txt "state-only head" "fix: state-only head"
SHEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$SHEAD" >/dev/null
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "R4 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "R4 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=2" || fail "R4 bad verdict: $(head -n 1 <<<"$out")"
grep -q "TKT tkt-fix DRIFT" <<<"$out" && fail "R4 returned DRIFT instead of ROUND-LIMIT"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$SHEAD" ] || fail "R4 state head changed"
grep -q "job|" "$T/calls.log" && fail "R4 dispatched a fix job"
fi

# R5: a dirty closed-slot recovery remains behind ROUND-LIMIT.
if want R5; then
setup_case r5
set_closed_round 2
fixture_commit fix.txt "dirty round two fix" "fix: dirty round two"
printf 'untracked\n' >"$WT/untracked.txt"
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "R5 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "R5 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=2" || fail "R5 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "R5 state head changed"
[ -f "$WT/untracked.txt" ] || fail "R5 dirty worktree changed"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "R5 pushed"
grep -q "job|" "$T/calls.log" && fail "R5 dispatched a fix job"
fi

# R7: round 3 remains at ROUND-LIMIT even when the heads agree.
if want R7; then
setup_case r7
bash "$TKT_STATE" "$S" set round 3 >/dev/null
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "R7 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "R7 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=3" || fail "R7 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "R7 state head changed"
[ "$(bash "$TKT_STATE" "$S" get round)" = "3" ] || fail "R7 round changed"
! grep -q '^grant[.]' "$S" || fail "R7 wrote a grant despite the unchanged round limit"
grep -q "job|" "$T/calls.log" && fail "R7 dispatched a fix job"
fi

# R8: round 3 refuses the same closed-slot recovery accepted at round 2.
if want R8; then
setup_case r8
set_closed_round 3
fixture_commit fix.txt "round three fix" "fix: round three"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$OLD" "$A"
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "R8 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "R8 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=3" || fail "R8 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "R8 state head changed"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "R8 pushed"
grep -q "job|" "$T/calls.log" && fail "R8 dispatched a fix job"
fi

# R9: a round-2 outside commit above the recorded head is not recoverable.
if want R9; then
setup_case r9
set_closed_round 2
fixture_commit fix.txt "round two own fix" "fix: round two own"
A="$(git -C "$WT" rev-parse HEAD)"
fixture_commit outside.txt "outside commit" "outside: round two"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$OLD" "$A"
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "R9 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "R9 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=2" || fail "R9 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "R9 state head changed"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "R9 pushed"
grep -q "job|" "$T/calls.log" && fail "R9 dispatched a fix job"
fi

# R10: round-2 closed-slot recovery without a job record remains limited.
if want R10; then
setup_case r10
set_closed_round 2
rm -f "$TMPDIR/delegate-jobs/j2.json"
fixture_commit fix.txt "round two unrecorded fix" "fix: round two unrecorded"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "R10 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "R10 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=2" || fail "R10 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "R10 state head changed"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "R10 pushed"
grep -q "job|" "$T/calls.log" && fail "R10 dispatched a fix job"
fi

# H1: state-owned closed-slot commits recover at round 0 with a matching record.
if want H1; then
setup_case h1
set_closed_round 0
fixture_commit fix.txt "first owned fix" "fix: first owned"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second owned fix" "fix: second owned"
A2="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$A2" >/dev/null
bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix3 j3 >/dev/null
write_job_record j1 "$OLD" "$A1"
write_job_record j2 "$A1" "$A2"
write_job_record j3 "$A2" "$A2"
record_test_round 3 "$A2"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "H1 exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$A2" || fail "H1 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$A2" ] || fail "H1 did not push the recovery commits"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A2" ] || fail "H1 state head did not advance"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "H1 round did not advance to 1"
grep -q "job|" "$T/calls.log" && fail "H1 dispatched a fix job"
fi

# H2: a mismatched headAfter does not prove ownership of state-owned commits.
if want H2; then
setup_case h2
set_closed_round 0
fixture_commit fix.txt "first owned fix" "fix: first owned"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second owned fix" "fix: second owned"
A2="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$A2" >/dev/null
bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
bash "$TKT_STATE" "$S" set job.fix3 j3 >/dev/null
write_job_record j3 "$A2" "$A1"
record_test_round 3 "$A2"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "H2 exited $run_rc, want DRIFT 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "H2 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "H2 pushed without ownership"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A2" ] || fail "H2 changed state head"
grep -q "job|" "$T/calls.log" && fail "H2 dispatched a fix job"
fi

# H3: a missing job record does not prove ownership of state-owned commits.
if want H3; then
setup_case h3
set_closed_round 0
fixture_commit fix.txt "first owned fix" "fix: first owned"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second owned fix" "fix: second owned"
A2="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$A2" >/dev/null
bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
bash "$TKT_STATE" "$S" set job.fix3 j3 >/dev/null
rm -f "$TMPDIR/delegate-jobs/j3.json"
record_test_round 3 "$A2"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "H3 exited $run_rc, want DRIFT 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "H3 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "H3 pushed without a job record"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A2" ] || fail "H3 changed state head"
grep -q "job|" "$T/calls.log" && fail "H3 dispatched a fix job"
fi

# H4: owned state-head recovery remains exempt at round 2 and advances to 3.
if want H4; then
setup_case h4
set_closed_round 2
fixture_commit fix.txt "first owned fix" "fix: first owned"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second owned fix" "fix: second owned"
A2="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$A2" >/dev/null
bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix3 j3 >/dev/null
write_job_record j1 "$OLD" "$A1"
write_job_record j2 "$A1" "$A2"
write_job_record j3 "$A2" "$A2"
record_test_round 3 "$A2"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "H4 exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$A2" || fail "H4 bad verdict: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q "ROUND-LIMIT" && fail "H4 was blocked by ROUND-LIMIT"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$A2" ] || fail "H4 did not push the recovery commits"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A2" ] || fail "H4 state head did not advance"
[ "$(bash "$TKT_STATE" "$S" get round)" = "3" ] || fail "H4 round did not advance from 2 to 3"
grep -q "job|" "$T/calls.log" && fail "H4 dispatched a fix job"
fi

# H5: round-2 state-head recovery without its job record remains limited.
if want H5; then
setup_case h5
set_closed_round 2
fixture_commit fix.txt "first owned fix" "fix: first owned"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second owned fix" "fix: second owned"
A2="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$A2" >/dev/null
bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
bash "$TKT_STATE" "$S" set job.fix3 j3 >/dev/null
rm -f "$TMPDIR/delegate-jobs/j3.json"
record_test_round 3 "$A2"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "H5 exited $run_rc, want ROUND-LIMIT: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=2" || fail "H5 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "H5 pushed without a job record"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A2" ] || fail "H5 changed state head"
[ "$(bash "$TKT_STATE" "$S" get round)" = "2" ] || fail "H5 changed the round"
grep -q "job|" "$T/calls.log" && fail "H5 dispatched a fix job"
fi

# H6: state ownership does not recover when the PR head is a sibling commit.
if want H6; then
setup_case h6
set_closed_round 0
fixture_commit sibling.txt "sibling PR head" "pr: sibling head"
PPR="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin HEAD:pr-head
git -C "$WT" reset -q --hard "$OLD"
fixture_commit fix.txt "state-owned sibling" "fix: state-owned sibling"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$A" >/dev/null
bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
bash "$TKT_STATE" "$S" set job.fix3 j3 >/dev/null
write_job_record j3 "$A" "$A"
record_test_round 3 "$A"
printf 'ORIGIN:%s:refs/heads/pr-head' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "H6 exited $run_rc, want DRIFT 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "H6 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/pr-head)" = "$PPR" ] || fail "H6 PR head changed"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "H6 pushed a non-descendant"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A" ] || fail "H6 changed state head"
grep -q "job|" "$T/calls.log" && fail "H6 dispatched a fix job"
fi

# H7: the H1 state on a dirty tree drifts; arm 2 still requires a clean tree.
if want H7; then
setup_case h7
set_closed_round 0
fixture_commit fix.txt "first owned fix" "fix: first owned"
fixture_commit fix.txt "second owned fix" "fix: second owned"
A2="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$A2" >/dev/null
bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
bash "$TKT_STATE" "$S" set job.fix3 j3 >/dev/null
write_job_record j3 "$A2" "$A2"
record_test_round 3 "$A2"
printf 'untracked\n' >"$WT/untracked.txt"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "H7 exited $run_rc, want DRIFT 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "H7 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "H7 pushed from a dirty tree"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A2" ] || fail "H7 changed state head"
[ -f "$WT/untracked.txt" ] || fail "H7 dirty worktree changed"
grep -q "job|" "$T/calls.log" && fail "H7 dispatched a fix job"
fi

# 7b. A takeover uses its recorded gate without a plan file.
setup_case takeover
rm -f "$CDIR/plan.md"
drop_state_key plan
bash "$TKT_STATE" "$S" set plan 'takeover #123' >/dev/null
bash "$TKT_STATE" "$S" set gate 'bash test/run && bash bin/check-pack' >/dev/null
bash "$TKT_STATE" "$S" add fence fix.txt >/dev/null
bash "$TKT_STATE" "$S" set env 'FOO=1 BAR=2' >/dev/null
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "takeover exited $? (stderr: $(cat "$T/stderr"); calls: $(cat "$T/calls.log"))"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=" || fail "takeover bad verdict: $(head -n 1 <<<"$out")"
grep -F -q 'GATE=bash test/run && bash bin/check-pack' "$T/calls.log" || fail "takeover gate not passed to fix brief"
grep -F -q -- '--gate FOO=1 BAR=2 bash test/run && bash bin/check-pack' "$T/calls.log" || fail "takeover gate not passed to tkt-job with state env"

setup_case takeover-resume
rm -f "$CDIR/plan.md"
drop_state_key plan
bash "$TKT_STATE" "$S" set plan 'takeover #123' >/dev/null
bash "$TKT_STATE" "$S" set gate 'bash test/run && bash bin/check-pack' >/dev/null
bash "$TKT_STATE" "$S" add fence fix.txt >/dev/null
bash "$TKT_STATE" "$S" set env 'FOO=1 BAR=2' >/dev/null
printf 'resume brief\n' >"$CDIR/prompt.md"
out="$(bash "$TKT" "$S" --verify --resume j9 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "takeover resume exited $? (stderr: $(cat "$T/stderr"))"
resume_call="$(grep '^job|' "$T/calls.log" | head -n 1)"
[[ "$resume_call" == *"--resume j9"* && "$resume_call" == *"--prompt $T/tmp/tkt-fix."* \
  && "$resume_call" == *"/resume-prompt.md"* && "$resume_call" == *"--gate FOO=1 BAR=2 bash test/run && bash bin/check-pack"* ]] \
  || fail "takeover resume did not pass the stored gate with its generated prompt: $resume_call"
grep -q 'job|.*--gate-from-plan' "$T/calls.log" && fail "takeover resume requested a nonexistent plan gate"

# Ordinary states without a plan, bare takeover values, and takeover without a
# gate remain refusals before a fix job is dispatched.
setup_case no-plan
rm -f "$CDIR/plan.md"
drop_state_key plan
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "ordinary missing plan exited 0"
rc=$?; [ "$rc" = "2" ] || fail "ordinary missing plan exited $rc, want 2"
grep -q 'missing key: plan' "$T/stderr" || fail "ordinary missing plan did not name plan"
grep -q 'job|' "$T/calls.log" && fail "ordinary missing plan dispatched a job"

setup_case bare-takeover
rm -f "$CDIR/plan.md"
drop_state_key plan
bash "$TKT_STATE" "$S" set plan takeover >/dev/null
bash "$TKT_STATE" "$S" set gate 'bash test/run' >/dev/null
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "bare takeover exited 0"
rc=$?; [ "$rc" = "2" ] || fail "bare takeover exited $rc, want 2"
grep -Fq 'invalid takeover plan value' "$T/stderr" || fail "bare takeover refusal did not identify its invalid value"
grep -q 'job|' "$T/calls.log" && fail "bare takeover dispatched a job"

setup_case takeover-no-gate
rm -f "$CDIR/plan.md"
drop_state_key plan
bash "$TKT_STATE" "$S" set plan 'takeover #123' >/dev/null
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "takeover without gate exited 0"
rc=$?; [ "$rc" = "2" ] || fail "takeover without gate exited $rc, want 2"
grep -qi 'takeover.*gate\|missing.*gate' "$T/stderr" || fail "takeover without gate did not name its missing gate"
grep -q 'job|' "$T/calls.log" && fail "takeover without gate dispatched a job"

# The fix brief gets the plan gate as GATE (fix.md fills __GATE__).
setup_case gatefill
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "gatefill exited $?"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=" || fail "gatefill bad verdict: $(head -n 1 <<<"$out")"
grep -F -q "GATE=true" "$T/calls.log" || fail "gatefill: GATE=true not passed to tkt-job"

# 7c. A STOP-LIST stop closes its slot without counting a round; the next call
# dispatches fix2, not RECOVER on fix1.
setup_case gatefail
printf 'stop-list' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "gatefail exited 0"
rc=$?; [ "$rc" = "1" ] || fail "gatefail exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix STOP-LIST n=1" || fail "bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get round)" = "0" ] || fail "STOP-LIST changed round"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = "1" ] || fail "STOP-LIST did not close its slot"
printf 'done' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")"
grep -q "RECOVER" <<<"$out" && fail "second call printed RECOVER"
expect_slot fix2


# --- a clean merge of main onto the state head is not drift (DECISION-2506-1) ---
if want cm; then
cm_main_commit() {
  git -C "$WT" checkout -q --detach origin/main || fail "cm: checkout main"
  printf '%s\n' "$2" >"$WT/$1"
  git -C "$WT" add "$1"
  git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m "main $1" || fail "cm: commit main"
  git -C "$WT" push -q origin HEAD:main || fail "cm: push main"
  CM_MAIN="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" checkout -q tkt-529 || fail "cm: return to branch"
}
cm_merge() { git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-ff -m m1 "$1" >/dev/null 2>&1; }
cm_run() { printf 'WT:%s' "$WT" >"$T/prhead"; run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?; }

setup_case cm-clean
cm_main_commit docs-one.md one
cm_merge "$CM_MAIN" || fail "cm-clean: merge"
MH="$(git -C "$WT" rev-parse HEAD)"
cm_run
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" && fail "cm-clean drifted: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" != "$OLD" ] || fail "cm-clean: head not advanced"
grep -q "merge-of-main head $OLD -> $MH" "${S%.state}.journal" || fail "cm-clean: journal lacks merge-of-main"

setup_case cm-conflict
fixture_commit clash.txt ours "ours"
OURS="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529
bash "$TKT_STATE" "$S" set head "$OURS" >/dev/null
cm_main_commit clash.txt theirs
cm_merge "$CM_MAIN" && fail "cm-conflict: expected conflict"
printf 'resolved\n' >"$WT/clash.txt"; git -C "$WT" add clash.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m resolved || fail "cm-conflict: commit"
cm_run
[ "$run_rc" = "3" ] || fail "cm-conflict exited $run_rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "cm-conflict bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OURS" ] || fail "cm-conflict: head moved"

setup_case cm-edit
cm_main_commit docs-one.md one
cm_merge "$CM_MAIN" || fail "cm-edit: merge"
printf 'extra\n' >"$WT/extra.txt"; git -C "$WT" add extra.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --amend --no-edit || fail "cm-edit: amend"
cm_run
[ "$run_rc" = "3" ] || fail "cm-edit exited $run_rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "cm-edit bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "cm-edit: head moved"

setup_case cm-offmain
git -C "$WT" checkout -q --detach "$OLD" || fail "cm-offmain: detach"
printf 'side\n' >"$WT/side.txt"; git -C "$WT" add side.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m side || fail "cm-offmain: side"
SIDE="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" checkout -q tkt-529
cm_merge "$SIDE" || fail "cm-offmain: merge"
cm_run
[ "$run_rc" = "3" ] || fail "cm-offmain exited $run_rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "cm-offmain bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "cm-offmain: head moved"
fi

# --- an unpushed head that recorded jobs or a clean main merge account for is
# not drift (DECISION-2575-1, #2575) ---
if want owned-head; then
oh_counters() { grep -E '^(round|fixslot|fix_round\.[0-9]+\.(head|findings|grant))=' "$S" | sort; }
oh_unpushed() { printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"; }
# oh_rerun <name> <want head> [args...]: re-run with dispatch refused, so only
# the drift check can change the round counters (round, slots and the round
# records the two-failure stop reads); they must not change.
oh_rerun() {
  local name="$1" want_head="$2" before origin_before
  shift 2
  before="$(oh_counters)"
  origin_before="$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)"
  printf precondition >"$T/jobmode"
  run_rc=0; out="$(bash "$TKT" "$S" --verify "$@" 2>"$T/stderr")" || run_rc=$?
  ! head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "$name drifted: $out"
  [ "$run_rc" = 2 ] && grep -Fq 'PRECONDITION' <<<"$out" || fail "$name did not reach dispatch (rc=$run_rc): $out $(cat "$T/stderr")"
  [ "$(bash "$TKT_STATE" "$S" get head)" = "$want_head" ] || fail "$name: head not moved to $want_head"
  [ "$(oh_counters)" = "$before" ] || fail "$name: accepting the head changed round counters: $(diff <(printf '%s\n' "$before") <(oh_counters))"
  [ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$origin_before" ] || fail "$name: drift check pushed"
}

# fiber #6149: a granted round's gate failed; its commit was never pushed or
# recorded. The failed round counts: its grant is spent, and the next round
# needs a fresh grant. Accepting its head leaves the count alone.
setup_case owned-gatefail-grant
bash "$TKT_STATE" "$S" set round 2 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 2 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
write_ruling_comment 954 'grants: round 3'
printf gate-fail >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 954 2>"$T/stderr")" || run_rc=$?
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix GATE-FAIL' || fail "owned-gatefail-grant: first run: $out"
NEW="$(git -C "$WT" rev-parse HEAD)"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "owned-gatefail-grant: gate-failed round recorded its head"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "owned-gatefail-grant: the gate-failed granted round did not count"
write_job_record j1 "$OLD" "$NEW" "" DONE
oh_unpushed
printf precondition >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 954 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] && grep -Fq 'RULING-REFUSED' <<<"$out" || fail "owned-gatefail-grant: the spent grant was reused (rc=$run_rc): $out"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "owned-gatefail-grant: a refused run moved the head"
# Under a fresh grant the closed slot's recorded job owns the unpushed head:
# the run recovers it (gate, push, verify) instead of reporting DRIFT, and the
# round stays counted.
write_ruling_comment 955 'grants: round 4'
printf done >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 955 2>"$T/stderr")" || run_rc=$?
! head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "owned-gatefail-grant drifted: $out"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "owned-gatefail-grant: the gate-failed head was not recovered (rc=$run_rc): $out $(cat "$T/stderr")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "owned-gatefail-grant: head not moved to $NEW"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "owned-gatefail-grant: recovering the head changed the round"

# Two gate-failed rounds, the first head accepted, still stop at two.
setup_case owned-two-gatefail
printf gate-fail >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix GATE-FAIL' || fail "owned-two-gatefail: first run: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "owned-two-gatefail: first gate-failed round did not count"
GF1="$(git -C "$WT" rev-parse HEAD)"
write_job_record j1 "$OLD" "$GF1" "" DONE
# A state an older run left (before #2634 closed the gate-failed slot): fixopen
# still names the slot, so the rerun dispatches a second round from the head.
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
oh_unpushed
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix GATE-FAIL' || fail "owned-two-gatefail: second run: $out $(cat "$T/stderr")"
[ "$(git -C "$WT" rev-parse HEAD^)" = "$GF1" ] || fail "owned-two-gatefail: second round did not start from the accepted head"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "owned-two-gatefail: second gate-failed round did not count"
GF2="$(git -C "$WT" rev-parse HEAD)"
write_job_record j1 "$GF1" "$GF2" "" DONE
printf done >"$T/jobmode"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix ROUND-LIMIT round=2' || fail "owned-two-gatefail: did not stop at two (rc=$run_rc): $out"
! grep -q '^job|' "$T/calls.log" || fail "owned-two-gatefail: dispatched past the stop"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "owned-two-gatefail: the stop changed the round"

# #2634: an ungranted fix job that commits and gate-fails has its round findings
# discarded; it must not leave fixopen set, or the next run refuses with DRIFT.
setup_case gate-fail-closes-open-slot
printf 'gate-fail' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "gate-fail-closes-open-slot exited $run_rc, want 1: $out $(cat "$T/stderr")"
[ "$(git -C "$WT" rev-parse HEAD)" != "$OLD" ] || fail "gate-fail-closes-open-slot job left no commits"
grep -Fq 'fix round findings discard' "$CDIR/tkt.journal" || fail "gate-fail-closes-open-slot did not discard findings"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 0 ] || fail "gate-fail-closes-open-slot left fixopen set after the discard"
run_rc=0; out="$(bash "$TKT" "$S" --verify-only 2>"$T/stderr")" || run_rc=$?
! grep -Fq 'is still open' <<<"$out" || fail "gate-fail-closes-open-slot verify-only refused on the open slot: $out"
write_job_record j1 "$OLD" "$(git -C "$WT" rev-parse HEAD)" "" DONE
oh_unpushed # the gate-failed commits were never pushed
printf 'done' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
! grep -q 'DRIFT' <<<"$out$(cat "$T/stderr")" || fail "gate-fail-closes-open-slot next run drifted: $out $(cat "$T/stderr")"
[ "$run_rc" = 0 ] || fail "gate-fail-closes-open-slot next run exited $run_rc: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
# #2634: after a gate-failed round's findings are discarded, a collect and a
# --resume of its job both get past the drift check with no role repair.
setup_case gate-fail-collect-resume
printf 'gate-fail' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix GATE-FAIL' || fail "gate-fail-collect-resume: first run: $out"
write_job_record j1 "$OLD" "$(git -C "$WT" rev-parse HEAD)" "" DONE
oh_unpushed
printf 'resume prompt\n' >"$CDIR/prompt.md"
printf 'done' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || run_rc=$?
# The collect cannot work without findings: it refuses with a RECOVER line that
# names --resume, and that --resume then proceeds. No repair either way.
[ "$run_rc" = 3 ] && head -n 1 <<<"$out" | grep -q 'TKT tkt-fix RECOVER' || fail "gate-fail-collect-resume: collect (rc=$run_rc): $out $(cat "$T/stderr")"
grep -Fq -- "--resume j1 --prompt" <<<"$out" || fail "gate-fail-collect-resume: RECOVER does not name --resume: $out"
! grep -q 'tkt-state --repair\|missing recorded round findings\|DRIFT' <<<"$out$(cat "$T/stderr")" || fail "gate-fail-collect-resume: collect asked for a repair: $out $(cat "$T/stderr")"
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] && head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "gate-fail-collect-resume: resume (rc=$run_rc): $out $(cat "$T/stderr")"
! grep -q 'tkt-state --repair\|missing recorded round findings\|DRIFT' <<<"$out$(cat "$T/stderr")" || fail "gate-fail-collect-resume: resume asked for a repair: $out $(cat "$T/stderr")"
# DECISION-2575-1: a granted round that fails its gate counts too. Two gate
# failures stop at two; a grant for round 3 dispatches a third, which fails its
# gate and spends the grant; the next run stops at three, not before.
setup_case owned-gatefail-third
printf gate-fail >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix GATE-FAIL' || fail "owned-gatefail-third: first run: $out"
GT1="$(git -C "$WT" rev-parse HEAD)"
write_job_record j1 "$OLD" "$GT1" "" DONE
# State an older run left (before #2634): fixopen still names the gate-failed slot.
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
oh_unpushed
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix GATE-FAIL' || fail "owned-gatefail-third: second run: $out $(cat "$T/stderr")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "owned-gatefail-third: two gate failures did not reach round 2"
GT2="$(git -C "$WT" rev-parse HEAD)"
# The stub names every job j1; give each round its own record, as delegate does.
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$GT1" "$GT2" "" DONE
bash "$TKT_STATE" "$S" set fixopen 2 >/dev/null # as above, the older run state
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix ROUND-LIMIT round=2' || fail "owned-gatefail-third: no stop at two without a grant (rc=$run_rc): $out"
! grep -q '^job|' "$T/calls.log" || fail "owned-gatefail-third: dispatched at two without a grant"
# A real grant is posted after the two failures' verdict stamps.
write_ruling_comment 956 'grants: round 3' '' OWNER 2099-01-01T00:00:00Z
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 956 2>"$T/stderr")" || run_rc=$?
! head -n 1 <<<"$out" | grep -q 'ROUND-LIMIT' || fail "owned-gatefail-third: the granted third round stopped before dispatch: $out"
grep -q '^job|' "$T/calls.log" || fail "owned-gatefail-third: the granted third round did not dispatch"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix GATE-FAIL' || fail "owned-gatefail-third: third run (rc=$run_rc): $out $(cat "$T/stderr")"
[ "$(git -C "$WT" rev-parse HEAD^)" = "$GT2" ] || fail "owned-gatefail-third: third round did not start from the accepted head"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "owned-gatefail-third: the granted gate-failed round did not count"
GT3="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix3 j3 >/dev/null
write_job_record j3 "$GT2" "$GT3" "" DONE
printf done >"$T/jobmode"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix ROUND-LIMIT round=3' || fail "owned-gatefail-third: did not stop at three (rc=$run_rc): $out"
! grep -q '^job|' "$T/calls.log" || fail "owned-gatefail-third: dispatched past the third failure"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "owned-gatefail-third: the stop changed the round"

# The PR head is a pushed round between the state head and HEAD, on its
# first-parent path; every commit from the state head is a recorded job's.
setup_case owned-pr-mid
fixture_commit mid-a.txt a "job a" || fail "owned-pr-mid: commit a"
MID_A="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin "HEAD:refs/heads/tkt-529" || fail "owned-pr-mid: push a"
fixture_commit mid-b.txt b "job b" || fail "owned-pr-mid: commit b"
MID_B="$(git -C "$WT" rev-parse HEAD)"
write_job_record ja "$OLD" "$MID_A" "" DONE
write_job_record jb "$MID_A" "$MID_B" "" DONE
bash "$TKT_STATE" "$S" set job.lane ja >/dev/null
bash "$TKT_STATE" "$S" set job.resolve jb >/dev/null
oh_unpushed
oh_rerun owned-pr-mid "$MID_B"
grep -Fq "job-commits head $OLD -> $MID_B jobs=ja,jb commits=$MID_A:ja,$MID_B:jb" "${S%.state}.journal" || fail "owned-pr-mid: journal: $(cat "${S%.state}.journal")"

# fiber #6103: an unpushed clean merge of origin/main onto the state head.
# Diagnosis: 7e7257e3 was a clean merge of main that the lane had not pushed; the old
# code required worktree HEAD == PR head, so it read as drift. On origin/main 6c452888
# this case and tkt-gate's pr-main-merge-unpushed / pr-main-merge-repaired fail with
# DRIFT / "head drift" (exit 3); they pass with tkt_accept_owned_worktree.
setup_case owned-main-merge
git -C "$WT" checkout -q --detach origin/main || fail "owned-main-merge: checkout main"
printf 'one\n' >"$WT/docs-one.md"; git -C "$WT" add docs-one.md
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m "main docs-one" || fail "owned-main-merge: main commit"
git -C "$WT" push -q origin HEAD:main || fail "owned-main-merge: push main"
OH_MAIN="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" checkout -q tkt-529 || fail "owned-main-merge: branch"
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-ff -m "merge main" "$OH_MAIN" >/dev/null 2>&1 || fail "owned-main-merge: merge"
MH="$(git -C "$WT" rev-parse HEAD)"
oh_unpushed
oh_rerun owned-main-merge "$MH"
grep -Fq "merge-of-main head $OLD -> $MH" "${S%.state}.journal" || fail "owned-main-merge: journal: $(cat "${S%.state}.journal")"

# fiber #6182: a recorded resolve job merged origin/main into the PR head with a
# real conflict, resolved it and committed; its gate was red, so the merge is
# unpushed. The state head was then set to the merge: state head = HEAD, PR
# head behind. The job's headBefore..headAfter range owns the merge.
setup_case owned-conflict-merge
fixture_commit clash.txt ours "ours" || fail "owned-conflict-merge: branch commit"
OC_PR="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin tkt-529 || fail "owned-conflict-merge: push branch"
git -C "$WT" checkout -q --detach origin/main || fail "owned-conflict-merge: checkout main"
printf 'theirs\n' >"$WT/clash.txt"; git -C "$WT" add clash.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m "main clash" || fail "owned-conflict-merge: main commit"
git -C "$WT" push -q origin HEAD:main || fail "owned-conflict-merge: push main"
OC_MAIN="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" checkout -q tkt-529 || fail "owned-conflict-merge: branch"
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-ff -m "merge main" "$OC_MAIN" >/dev/null 2>&1 \
  && fail "owned-conflict-merge: expected a conflict"
printf 'resolved\n' >"$WT/clash.txt"; git -C "$WT" add clash.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --no-edit || fail "owned-conflict-merge: commit resolution"
OC_MERGE="$(git -C "$WT" rev-parse HEAD)"
[ "$(git -C "$WT" rev-parse "$OC_MERGE^2")" = "$OC_MAIN" ] || fail "owned-conflict-merge: merge parents"
write_job_record jr1 "$OC_PR" "$OC_MERGE" "" DONE
jq --arg m "$OC_MAIN" --arg h "$OC_MERGE" \
  '.result.changeSet.newCommits = [$m, $h] | .result.gateResult = {passed:false,command:"true",exitCode:1,outputTail:"red",outputPath:"/tmp/gate.log",startedAtMs:1700000000000,durationMs:0}' \
  "$TMPDIR/delegate-jobs/jr1.json" >"$TMPDIR/delegate-jobs/jr1.json.tmp" \
  && mv "$TMPDIR/delegate-jobs/jr1.json.tmp" "$TMPDIR/delegate-jobs/jr1.json" || fail "owned-conflict-merge: red gate record"
bash "$TKT_STATE" "$S" set job.resolve1 jr1 >/dev/null
bash "$TKT_STATE" "$S" set head "$OC_MERGE" >/dev/null
oh_unpushed
oh_rerun owned-conflict-merge "$OC_MERGE"
grep -Fq "job-commits head $OC_PR -> $OC_MERGE jobs=jr1 commits=$OC_MERGE:jr1" "${S%.state}.journal" || fail "owned-conflict-merge: journal: $(cat "${S%.state}.journal")"

# Negative: an unpushed child commit no job record names still drifts.
setup_case owned-unowned
fixture_commit stray.txt stray "stray commit"
STRAY="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$OLD" "" DONE
oh_unpushed
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 3 ] || fail "owned-unowned exited $run_rc, want 3: $out"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "owned-unowned bad verdict: $out"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "owned-unowned: head moved"
! grep -q '^job|' "$T/calls.log" || fail "owned-unowned dispatched a fix job"
fi

# 8. DRIFT A: forward worktree commit with no job recorded exits 3.
setup_case drifta
printf 'outside\n' >"$WT/evil.txt"
git -C "$WT" add evil.txt
git -C "$WT" commit -qm "outside: evil.txt"
NEW="$(git -C "$WT" rev-parse HEAD)"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "drift-a exited 0"
rc=$?; [ "$rc" = "3" ] || fail "drift-a exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "bad verdict: $(head -n 1 <<<"$out")"
grep -q "state head=$OLD" <<<"$out" || fail "state head missing from DRIFT digest"
grep -q "PR head=$NEW" <<<"$out" || fail "PR head missing from DRIFT digest"
grep -q "worktree HEAD=$NEW" <<<"$out" || fail "worktree sha missing from DRIFT digest"
grep -qF "tkt-state --repair <ruling URL> $S set head $NEW" <<<"$out" || fail "set-head repair route missing from DRIFT A digest"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "head moved on DRIFT A"
grep -q "job|" "$T/calls.log" && fail "fix job dispatched on DRIFT A"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$OLD" ] || fail "drift-a commit was pushed"

# DRIFT A2: an unpushed commit above the PR head gets the hand-push route only.
setup_case drifta-unpushed
fixture_commit main.txt "merged main work" "merge: main"
NEW="$(git -C "$WT" rev-parse HEAD)"
printf '%s' "$OLD" >"$T/prhead"
[ -z "$(git -C "$WT" status --porcelain)" ] || fail "DRIFT A2 fixture is not clean"
git -C "$WT" merge-base --is-ancestor "$OLD" "$NEW" || fail "DRIFT A2 commit does not descend from PR head"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "DRIFT A2 exited $run_rc, want 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "DRIFT A2 bad verdict: $(head -n 1 <<<"$out")"
route_wt="$(cd "$WT" && pwd)"
route_state="$(cd "$(dirname "$S")" && pwd)/$(basename "$S")"
route_branch="$(bash "$TKT_STATE" "$S" get branch)"
route="after an unpushed main merge, push first with: git -C $route_wt push origin $route_branch
stop: report this refusal to flywheel; a role repairs it with tkt-state --repair <ruling URL> ...
tkt-state --repair <ruling URL> $route_state set head $NEW"
grep -Fq "$route" <<<"$out" || fail "DRIFT A2 hand-push route missing: $route; got: $out"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "DRIFT A2 moved state head"
! grep -q '^job\.fix[0-9]*=' "$S" || fail "DRIFT A2 recorded a fix job"
grep -q "job|" "$T/calls.log" && fail "DRIFT A2 dispatched a fix job"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$OLD" ] || fail "DRIFT A2 pushed the unpushed commit"

# 9. RECOVER: a stored job for this round's slot exits 3, no dispatch, no push.
setup_case recover
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "recover exited 0"
rc=$?; [ "$rc" = "3" ] || fail "recover exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix RECOVER" || fail "bad verdict: $(head -n 1 <<<"$out")"
grep -q "job=j1" <<<"$out" || fail "job id missing from RECOVER digest"
grep -q "slot=fix1" <<<"$out" || fail "slot missing from RECOVER digest"
recovery="tkt-fix $(printf '%q' "$S") --verify --collect-fix $(printf '%q' j1)"
grep -Fq "recovery: $recovery" <<<"$out" || fail "RECOVER omitted collect-fix recovery command: $out"
grep -q "job|" "$T/calls.log" && fail "fix job dispatched on RECOVER"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$OLD" ] || fail "recover pushed"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "head moved on RECOVER"

# Running and ended-but-uncollected jobs keep the existing RECOVER route.
for stale_status in RUNNING DONE; do
  setup_case "recover-retained-$stale_status"
  write_job_record j1 "$OLD" "$OLD" "" "$stale_status"
  bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
  bash "$TKT_STATE" "$S" journal 'tkt-job dispatch slot=fix1 id=j1' >/dev/null
  out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "$stale_status stale slot exited 0"
  rc=$?; [ "$rc" = "3" ] || fail "$stale_status stale slot exited $rc, want RECOVER"
  head -n 1 <<<"$out" | grep -q 'TKT tkt-fix RECOVER' || fail "$stale_status stale slot did not keep RECOVER: $out"
  [ "$(bash "$TKT_STATE" "$S" get job.fix1)" = j1 ] || fail "$stale_status stale slot was cleared"
done

# A terminal job without a journal dispatch is a hand-set slot and stays untouched.
setup_case recover-hand-set
write_job_record j1 "$OLD" "$OLD" "" DONE
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
bash "$TKT_STATE" "$S" journal 'tkt-job DONE id=j1' >/dev/null
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "hand-set stale slot exited 0"
rc=$?; [ "$rc" = "3" ] || fail "hand-set stale slot exited $rc, want RECOVER"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix RECOVER' || fail "hand-set stale slot did not keep RECOVER: $out"
[ "$(bash "$TKT_STATE" "$S" get job.fix1)" = j1 ] || fail "hand-set stale slot was cleared"

# A collected terminal job dispatched by tkt-* is cleared before the next fix round.
setup_case recover-collected
write_job_record j1 "$OLD" "$OLD" "" DONE
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
bash "$TKT_STATE" "$S" journal 'tkt-job dispatch slot=fix1 id=j1' >/dev/null
bash "$TKT_STATE" "$S" journal 'tkt-job DONE id=j1' >/dev/null
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" \
  || fail "collected stale slot did not continue (rc=$?): $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "collected stale slot did not proceed through fix: $out"
! grep -q 'TKT tkt-fix RECOVER' <<<"$out" || fail "collected stale slot kept RECOVER: $out"
grep -q 'tkt-fix slot fix1 cleared job=j1: collected result on PR head' "$CDIR/tkt.journal" || fail "collected stale slot clear is journaled"
grep -q '^job|' "$T/calls.log" || fail "collected stale slot dispatched the next fix"

# A bare stored job id is not proof that a tkt-fix dispatch passed ROUND-LIMIT.
setup_case collect-fix-unrecorded-job
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
: >"$T/calls.log"
run_rc=0; bash "$TKT" "$S" --verify --collect-fix j1 >"$T/unrecorded-job.out" 2>"$T/stderr" || run_rc=$?
[ "$run_rc" = 2 ] || fail "collect with only a stored job id exited $run_rc, want 2"
grep -Fq 'tkt-fix: missing recorded round findings: fix_round.1.findings' "$T/stderr" || fail "unrecorded job collect did not explain the refusal: $(cat "$T/stderr")"
! grep -q '^job|' "$T/calls.log" || fail "collect with only a stored job id called tkt-job"

# --collect-fix only collects the id recorded for the computed open slot.
setup_case collect-fix-wrong
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
cp "$S" "$T/state-before-wrong-collect"
run_rc=0; bash "$TKT" "$S" --verify --collect-fix j2 >"$T/wrong.out" 2>"$T/stderr" || run_rc=$?
[ "$run_rc" = 2 ] || fail "wrong collect-fix id exited $run_rc, want 2"
grep -Fq 'tkt-fix: --collect-fix j2 is not the job of open slot fix1 (job.fix1=j1)' "$T/stderr" || fail "wrong collect-fix id did not name both ids: $(cat "$T/stderr")"
cmp -s "$S" "$T/state-before-wrong-collect" || fail "wrong collect-fix id changed state"
grep -q 'job|' "$T/calls.log" && fail "wrong collect-fix id called tkt-job"

# A stored failed-gate fix in fixopen is recollected from its open slot even
# though fixslot has already advanced; a passing gate retry continues one round.
setup_case collect-fix-open-slot
fixture_commit fix.txt "fix 1 committed" "fix: open fix slot"
OPEN_HEAD="$(git -C "$WT" rev-parse HEAD)"
OPEN_FINDINGS="$CDIR/fix-round-1-findings.md"
cp "$CDIR/findings.md" "$OPEN_FINDINGS"
drop_state_key round
drop_state_key reviewed
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.findings "$OPEN_FINDINGS" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.head "$OPEN_HEAD" >/dev/null
mkdir -p "$TMPDIR/delegate-jobs"
jq -n --arg before "$OLD" --arg after "$OPEN_HEAD" --arg cwd "$WT" \
  '{status:"DONE_WITH_CONCERNS",result:{status:"DONE_WITH_CONCERNS",text:"gate failed on a test flake",gateResult:{command:"bash gate.sh",exitCode:1,passed:false,outputPath:"gate.log",outputTail:"flaky test failed"},changeSet:{headBefore:$before,headAfter:$after,newCommits:[$after],uncommittedFiles:[],filesChanged:["fix.txt"],diffstat:"1 file changed",dirtyAfter:false},concerns:null},resume:{cwd:$cwd,gate:"bash gate.sh"}}' \
  >"$TMPDIR/delegate-jobs/j1.json" || fail "write open-slot failed-gate job record"
printf 'pass' >"$T/collect-gate-mode"
printf '%s' "$OPEN_HEAD" >"$T/collect-gate-head"
printf 'ORIGIN:%s:%s' "$CDIR/origin.git" refs/heads/tkt-529 >"$T/prhead"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --since "$OLD" --collect-fix j1 2>"$T/stderr")" \
  || fail "open-slot collect exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK reviewed=' || fail "open-slot collect did not continue through verify: $out"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$OPEN_HEAD" ] || fail "open-slot collect lost fix1's head"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "open-slot collect did not count exactly one round"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = 1 ] || fail "open-slot collect changed the already closed fixslot"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 0 ] || fail "open-slot collect left fixopen set"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$OPEN_HEAD" ] || fail "open-slot collect did not push the fix head"
grep -Fq "job|$S --slot fix1 --expect-commits" "$T/calls.log" || fail "open-slot collect did not watch fix1: $(cat "$T/calls.log")"
grep -Fq 'tkt-gate|' "$T/calls.log" || fail "open-slot collect did not invoke tkt-gate for the deferred full gate: $(cat "$T/calls.log")"
grep -Fq "tkt-gate|$S --expect-head $OPEN_HEAD" "$T/calls.log" || fail "open-slot collect gate did not use the collected head: $(cat "$T/calls.log")"
[ "$(grep -c '^job|' "$T/calls.log")" = 1 ] || fail "open-slot collect dispatched a new fix job"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OPEN_HEAD" ] || fail "open-slot collect did not persist the pushed head"


# When the collected fix head is already pushed and equals the PR/state/worktree
# heads, tkt-job retries the gate directly and tkt-fix verifies without pushing.
setup_case collect-fix-open-slot-pushed
fixture_commit fix.txt "fix 2 committed" "fix: open pushed fix slot"
OPEN_HEAD="$(git -C "$WT" rev-parse HEAD)"
OPEN_FINDINGS="$CDIR/fix-round-2-findings.md"
cp "$CDIR/findings.md" "$OPEN_FINDINGS"
drop_state_key round
drop_state_key reviewed
bash "$TKT_STATE" "$S" set fixslot 2 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
bash "$TKT_STATE" "$S" set head "$OPEN_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.2.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.2.findings "$OPEN_FINDINGS" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.2.head "$OPEN_HEAD" >/dev/null
mkdir -p "$TMPDIR/delegate-jobs"
jq -n --arg before "$OLD" --arg after "$OPEN_HEAD" --arg cwd "$WT" \
  '{status:"DONE_WITH_CONCERNS",result:{status:"DONE_WITH_CONCERNS",text:"gate failed on a test flake",gateResult:{command:"bash gate.sh",exitCode:1,passed:false,outputPath:"gate.log",outputTail:"flaky test failed"},changeSet:{headBefore:$before,headAfter:$after,newCommits:[$after],uncommittedFiles:[],filesChanged:["fix.txt"],diffstat:"1 file changed",dirtyAfter:false},concerns:null},resume:{cwd:$cwd,gate:"bash gate.sh"}}' \
  >"$TMPDIR/delegate-jobs/j2.json" || fail "write pushed open-slot failed-gate job record"
git -C "$WT" push -q origin tkt-529
git -C "$WT" fetch -q origin tkt-529
printf 'pass' >"$T/collect-gate-mode"
printf '%s' "$OPEN_HEAD" >"$T/collect-gate-head"
[ -z "$(git -C "$WT" status --porcelain --untracked-files=all)" ] || fail "pushed open-slot fixture is not clean"
touch "$T/log-git-pushes"
: >"$T/git-pushes.log"
: >"$T/calls.log"
PUSH_BEFORE="$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)"
out="$(bash "$TKT" "$S" --verify --since "$OLD" --collect-fix j2 2>"$T/stderr")" \
  || fail "pushed open-slot collect exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK reviewed=' || fail "pushed open-slot collect did not continue through verify: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "pushed open-slot collect did not count one round"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = 2 ] || fail "pushed open-slot collect incremented an already closed slot"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 0 ] || fail "pushed open-slot collect left fixopen set"
grep -Fq "job|$S --slot fix2 --expect-commits" "$T/calls.log" || fail "pushed open-slot collect did not watch fix2: $(cat "$T/calls.log")"
grep -Fq "tkt-gate|$S --expect-head $OPEN_HEAD" "$T/calls.log" || fail "pushed open-slot collect did not retry the full gate at fix2 head: $(cat "$T/calls.log")"
[ ! -s "$T/git-pushes.log" ] || fail "pushed open-slot collect invoked git push again: $(cat "$T/git-pushes.log")"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$PUSH_BEFORE" ] || fail "pushed open-slot collect changed the pushed head"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OPEN_HEAD" ] || fail "pushed open-slot collect changed state head"
[ "$(grep -c '^job|' "$T/calls.log")" = 1 ] || fail "pushed open-slot collect dispatched another fix job"

# #4646's shape with a failing rerun: round=1, fix2 pushed. The rerun gate
# judges the round, so a red rerun counts it (1 -> 2) and stops.
setup_case collect-fix-open-slot-pushed-fail
fixture_commit fix.txt "fix 2 committed" "fix: open pushed fix slot"
OPEN_HEAD="$(git -C "$WT" rev-parse HEAD)"
OPEN_FINDINGS="$CDIR/fix-round-2-findings.md"
cp "$CDIR/findings.md" "$OPEN_FINDINGS"
drop_state_key reviewed
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 2 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
bash "$TKT_STATE" "$S" set head "$OPEN_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.2.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.2.findings "$OPEN_FINDINGS" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.2.head "$OPEN_HEAD" >/dev/null
mkdir -p "$TMPDIR/delegate-jobs"
jq -n --arg before "$OLD" --arg after "$OPEN_HEAD" --arg cwd "$WT" \
  '{status:"DONE_WITH_CONCERNS",result:{status:"DONE_WITH_CONCERNS",text:"gate failed",gateResult:{command:"bash gate.sh",exitCode:1,passed:false,outputPath:"gate.log",outputTail:"test failed"},changeSet:{headBefore:$before,headAfter:$after,newCommits:[$after],uncommittedFiles:[],filesChanged:["fix.txt"],diffstat:"1 file changed",dirtyAfter:false},concerns:null},resume:{cwd:$cwd,gate:"bash gate.sh"}}' \
  >"$TMPDIR/delegate-jobs/j2.json" || fail "write pushed failing-rerun job record"
git -C "$WT" push -q origin tkt-529
git -C "$WT" fetch -q origin tkt-529
printf 'fail' >"$T/collect-gate-mode"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" --collect-fix j2 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "failing rerun collect exited $run_rc, want 1: $out $(cat "$T/stderr")"
grep -Fq "tkt-gate|$S --expect-head $OPEN_HEAD" "$T/calls.log" || fail "failing rerun collect did not rerun the full gate: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "failing rerun collect did not count the round (want 1 -> 2)"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 0 ] || fail "failing rerun collect left fixopen set"

# The same pushed shape where tkt-job's gate rerun got tkt-gate RETRY (exit
# 75): GATE-REFUSED with gateRetry=retry, so no round is counted and no FAIL.
setup_case collect-fix-open-slot-pushed-retry
fixture_commit fix.txt "fix 2 committed" "fix: open pushed fix slot"
OPEN_HEAD="$(git -C "$WT" rev-parse HEAD)"
OPEN_FINDINGS="$CDIR/fix-round-2-findings.md"
cp "$CDIR/findings.md" "$OPEN_FINDINGS"
drop_state_key reviewed
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 2 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
bash "$TKT_STATE" "$S" set head "$OPEN_HEAD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.2.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.2.findings "$OPEN_FINDINGS" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.2.head "$OPEN_HEAD" >/dev/null
bash "$TKT_STATE" "$S" journal "tkt-gate PASS head=$OLD tip=pushed" >/dev/null
mkdir -p "$TMPDIR/delegate-jobs"
jq -n --arg before "$OLD" --arg after "$OPEN_HEAD" --arg cwd "$WT" \
  '{status:"DONE_WITH_CONCERNS",result:{status:"DONE_WITH_CONCERNS",text:"gate failed",gateResult:{command:"bash gate.sh",exitCode:1,passed:false,outputPath:"gate.log",outputTail:"test failed"},changeSet:{headBefore:$before,headAfter:$after,newCommits:[$after],uncommittedFiles:[],filesChanged:["fix.txt"],diffstat:"1 file changed",dirtyAfter:false},concerns:null},resume:{cwd:$cwd,gate:"bash gate.sh"}}' \
  >"$TMPDIR/delegate-jobs/j2.json" || fail "write pushed retry-rerun job record"
git -C "$WT" push -q origin tkt-529
git -C "$WT" fetch -q origin tkt-529
printf 'gate-retry' >"$T/jobmode"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" --collect-fix j2 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "retry rerun collect exited $run_rc, want 1: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix GATE-REFUSED rc=75' || fail "retry rerun collect did not report GATE-REFUSED: $out"
grep -q 'FAIL' <<<"$out" && fail "retry rerun collect reported a FAIL: $out"
grep -q 'tkt-gate|' "$T/calls.log" && fail "retry rerun collect ran another gate: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "retry rerun collect counted a round (want 1 -> 1)"
grep -q "tkt-gate PASS head=$OLD tip=pushed$" "${S%.state}.journal" || fail "retry rerun collect cleared the earlier PASS"

# An unpushed collected fix whose deferred full gate exits 75 (tkt-gate RETRY):
# tkt-fix runs that gate itself, counts no round and passes RETRY through.
setup_case collect-fix-open-slot-retry
fixture_commit fix.txt "fix 1 committed" "fix: open fix slot"
OPEN_HEAD="$(git -C "$WT" rev-parse HEAD)"
OPEN_FINDINGS="$CDIR/fix-round-1-findings.md"
cp "$CDIR/findings.md" "$OPEN_FINDINGS"
drop_state_key reviewed
bash "$TKT_STATE" "$S" set round 0 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.start "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.findings "$OPEN_FINDINGS" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.1.head "$OPEN_HEAD" >/dev/null
bash "$TKT_STATE" "$S" journal "tkt-gate PASS head=$OLD tip=pushed" >/dev/null
mkdir -p "$TMPDIR/delegate-jobs"
jq -n --arg before "$OLD" --arg after "$OPEN_HEAD" --arg cwd "$WT" \
  '{status:"DONE_WITH_CONCERNS",result:{status:"DONE_WITH_CONCERNS",text:"gate failed on a test flake",gateResult:{command:"bash gate.sh",exitCode:1,passed:false,outputPath:"gate.log",outputTail:"flaky test failed"},changeSet:{headBefore:$before,headAfter:$after,newCommits:[$after],uncommittedFiles:[],filesChanged:["fix.txt"],diffstat:"1 file changed",dirtyAfter:false},concerns:null},resume:{cwd:$cwd,gate:"bash gate.sh"}}' \
  >"$TMPDIR/delegate-jobs/j1.json" || fail "write unpushed retry job record"
printf 'retry' >"$T/collect-gate-mode"
printf 'ORIGIN:%s:%s' "$CDIR/origin.git" refs/heads/tkt-529 >"$T/prhead"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --since "$OLD" --collect-fix j1 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 75 ] || fail "unpushed retry collect exited $run_rc, want 75: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix RETRY rc=75' || fail "unpushed retry collect did not pass RETRY through: $out"
grep -Fq "tkt-gate|$S --expect-head $OPEN_HEAD" "$T/calls.log" || fail "unpushed retry collect did not run the full gate: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 0 ] || fail "unpushed retry collect counted a round (want 0 -> 0)"
grep -q "tkt-gate PASS head=$OLD tip=pushed$" "${S%.state}.journal" || fail "unpushed retry collect cleared the earlier PASS"

# NEEDS_CONTEXT closes its slot without a round; collect refuses it and names resume.
if want collect-fix-needs-context; then run_collect_fix_needs_context; fi

# A wrapper dies during the fix-job wait. The job then commits and leaves a
# completed delegate record; collecting it records and verifies the round.
setup_case collect-fix-wrapper-death
run_wrapper_death wrapper
[ "$(bash "$TKT_STATE" "$S" get job.fix1)" = j1 ] || fail "wrapper death did not preserve job.fix1"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 1 ] || fail "wrapper death did not preserve open fix slot"
[ "$(bash "$TKT_STATE" "$S" get round)" = 0 ] || fail "wrapper death changed round"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.1.head 2>/dev/null || true)" ] || fail "wrapper death recorded fix_round.1.head before collection"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.start)" = "$OLD" ] || fail "wrapper death did not record round start"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.1.findings 2>/dev/null || true)" ] \
  || fail "wrapper death wrote round findings before tkt-fix received the job id"
pending_findings="$(bash "$TKT_STATE" "$S" get fix_round.1.findings_pending)"
[ -r "$pending_findings" ] || fail "wrapper death lost the staged findings snapshot"
grep -Fq 'P1 heading from review' "$pending_findings" || fail "staged findings snapshot lost the original finding"
collected_record="$(bash "$REAL_BIN/job-record" j1)"
[ -r "$collected_record" ] || fail "job-record did not locate the completed collected job"
jq -e '.result.status == "DONE" and (.result.text | contains("gate PASS")) and .result.gateResult == null and (.result.changeSet.newCommits | length) == 1' "$collected_record" >/dev/null || fail "wrapper-death fixture does not copy the completed job record shape"
printf 'P1 state-only decoy\n' >"$CDIR/decoy-findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/decoy-findings.md" >/dev/null
write_ruling_comment 923 'refutes: P1 heading from review'
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --collect-fix j1 --ruling 923 2>"$T/stderr")" || fail "collect-fix with refutes ruling exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK reviewed=' || fail "collect-fix did not apply the normal verify path: $out"
[ -r "$(bash "$TKT_STATE" "$S" get fix_round.1.findings)" ] || fail "collect-fix did not recover the dispatched round findings"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.1.findings_pending 2>/dev/null || true)" ] \
  || fail "collect-fix did not clear the staged findings snapshot"
collected_head="$(git -C "$WT" rev-parse HEAD)"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$collected_head" ] || fail "collect-fix did not record fix_round.1.head"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$collected_head" ] || fail "collect-fix did not record head"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "collect-fix did not bump round"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = 1 ] || fail "collect-fix did not close the slot"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.verify_head)" = "$collected_head" ] || fail "collect-fix did not record verify_head"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.verify_slot)" = fix1 ] || fail "collect-fix did not record verify_slot"
grep -Fq "job|$S --slot fix1 --expect-commits" "$T/calls.log" || fail "collect-fix did not use the watch-only tkt-job call: $(cat "$T/calls.log")"
grep -q '^job|.*--slot fix1.*--expect-commits|fix-dispatch=1$' "$T/calls.log" || fail "collect-fix did not pass TKT_FIX_DISPATCH=1 to tkt-job"
grep -Fq 'P1 heading from review' "$T/verify-input-1.md" || fail "collect-fix verify omitted the dispatch's recorded findings"
! grep -Fq 'P1 state-only decoy' "$T/verify-input-1.md" || fail "collect-fix used state findings instead of the dispatch's recorded findings"
grep -Fq 'refuted: recorded ruling' "$T/verify-input-1.md" || fail "collect-fix did not apply the refutes ruling to the recorded finding"
! grep -q 'tkt-fix gate PASS ' "${S%.state}.journal" || fail "collect-fix credited a report-only gate PASS without a passing record gateResult"

# Collect refuses missing or unreadable findings recorded for the dispatched slot.
setup_case collect-fix-missing-findings
run_wrapper_death missing-findings
bash "$TKT_STATE" "$S" journal "fix round findings write $CDIR/run/switchyard-529-fix-round-1-findings.md" >/dev/null
drop_state_key 'fix_round.1.findings'
: >"$T/calls.log"
run_rc=0; bash "$TKT" "$S" --verify --collect-fix j1 >"$T/missing-findings.out" 2>"$T/stderr" || run_rc=$?
[ "$run_rc" = 2 ] || fail "collect with missing recorded findings exited $run_rc, want 2"
grep -Fq 'tkt-fix: missing recorded round findings: fix_round.1.findings' "$T/stderr" || fail "missing recorded findings did not explain the refusal: $(cat "$T/stderr")"
! grep -q '^job|' "$T/calls.log" || fail "collect with missing recorded findings called tkt-job"

setup_case collect-fix-unreadable-findings
run_wrapper_death unreadable-findings
bash "$TKT_STATE" "$S" set fix_round.1.findings "$CDIR/missing-findings.md" >/dev/null
: >"$T/calls.log"
run_rc=0; bash "$TKT" "$S" --verify --collect-fix j1 >"$T/unreadable-findings.out" 2>"$T/stderr" || run_rc=$?
[ "$run_rc" = 2 ] || fail "collect with unreadable recorded findings exited $run_rc, want 2"
grep -Fq 'tkt-fix: cannot read recorded round findings: fix_round.1.findings=' "$T/stderr" || fail "unreadable recorded findings did not explain the refusal: $(cat "$T/stderr")"
! grep -q '^job|' "$T/calls.log" || fail "collect with unreadable recorded findings called tkt-job"

# A failed job-end gate result never receives gate credit, even when its report says PASS.
setup_case collect-fix-failed-gate
run_wrapper_death failed-gate
collected_record="$(bash "$REAL_BIN/job-record" j1)"
jq '.result.gateResult = {command:"bash gate.sh",exitCode:1,passed:false,outputTail:"failed"}' "$collected_record" >"$collected_record.tmp" \
  && mv "$collected_record.tmp" "$collected_record" || fail "set failing wrapper-death gate result"
jq -e '.result.text | contains("gate PASS")' "$collected_record" >/dev/null || fail "failed-gate fixture report does not claim PASS"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || fail "failed-gate collect exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
! grep -q 'tkt-fix gate PASS ' "${S%.state}.journal" || fail "collect credited a failed gateResult as PASS"

# A round-2 grant is consumed by the dispatch, not by collecting its job.
setup_case collect-fix-roundgrant
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 920 'grants: round 3'
run_wrapper_death grant-wrapper --ruling 920
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "grant dispatch advanced round before collection"
[ "$(bash "$TKT_STATE" "$S" get grant.3)" = '920 https://github.com/switchyard/switchyard/issues/529#issuecomment-920' ] || fail "grant dispatch did not record grant.3"
[ "$(bash "$TKT_STATE" "$S" get job.fix4)" = j1 ] || fail "grant dispatch did not store job.fix4"
cp "$S" "$T/state-before-grant-collect"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --collect-fix j1 --ruling 920 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "collect with the consumed grant exited $run_rc, want 2: $out $(cat "$T/stderr")"
grep -Fq 'TKT tkt-fix RULING-REFUSED reason=bad-grant comment=920' <<<"$out" || fail "collect with grant did not return RULING-REFUSED: $out"
grep -Fq 'a collect needs no grant because the collected dispatch already passed the round limit' <<<"$out" || fail "collect with grant omitted explanation: $out"
cmp -s "$S" "$T/state-before-grant-collect" || fail "refusing a grant on collect changed state"
! grep -q '^job|' "$T/calls.log" || fail "refusing a grant on collect called tkt-job"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || fail "collect without a grant exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK reviewed=' || fail "round-2 grant collect did not finish normal verify: $out"
! grep -q 'ROUND-LIMIT' <<<"$out" || fail "round-2 grant collect hit ROUND-LIMIT: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "round-2 grant collect did not advance to round 3"
[ "$(bash "$TKT_STATE" "$S" get fix_round.4.head)" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "round-2 grant collect did not record fix_round.4.head"
grep -Fq "job|$S --slot fix4 --expect-commits" "$T/calls.log" || fail "round-2 grant collect did not use the watch-only job path: $(cat "$T/calls.log")"
[ "$(grep -c '^job|' "$T/calls.log")" = 1 ] || fail "round-2 grant collect dispatched another job: $(cat "$T/calls.log")"

# --collect-fix refuses dispatch modifiers and conflicting collection modes.
setup_case collect-fix-usage
for usage_case in resume prompt fix-model findings collect-verify duplicate; do
  args=(--verify --collect-fix j1)
  case "$usage_case" in
    resume) args+=(--resume j1 --prompt "$CDIR/prompt.md");;
    prompt) args+=(--prompt "$CDIR/prompt.md");;
    fix-model) args+=(--fix-model alternate);;
    findings) args+=(--findings "$CDIR/findings.md");;
    collect-verify) args+=(--collect-verify verify-j1);;
    duplicate) args+=(--collect-fix j2);;
  esac
  run_rc=0; bash "$TKT" "$S" "${args[@]}" >"$T/usage.out" 2>"$T/stderr" || run_rc=$?
  [ "$run_rc" = 2 ] || fail "collect-fix $usage_case combination exited $run_rc, want usage 2"
  grep -Fq 'usage: tkt-fix ' "$T/stderr" || fail "collect-fix $usage_case did not print usage: $(cat "$T/stderr")"
done

case "${CASE:-}" in collect-fix) exit 0;; esac

# 10. DRIFT B: PR head rewound to an ancestor of state head exits 3.
setup_case driftb
printf 'fixed\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt"
git -C "$WT" push -q origin tkt-529
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$NEW" >/dev/null
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "drift-b exited 0"
rc=$?; [ "$rc" = "3" ] || fail "drift-b exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "bad verdict: $(head -n 1 <<<"$out")"
grep -q "state head=$NEW" <<<"$out" || fail "state head missing from DRIFT digest"
grep -q "PR head=$OLD" <<<"$out" || fail "PR head missing from DRIFT digest"
grep -q "worktree HEAD=$NEW" <<<"$out" || fail "worktree sha missing from DRIFT digest"
grep -q "set head" <<<"$out" && fail "set-head route printed on DRIFT B"
grep -q "push origin" <<<"$out" && fail "hand-push route printed on DRIFT B"
grep -q "job|" "$T/calls.log" && fail "fix job dispatched on DRIFT B"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$NEW" ] || fail "drift-b moved origin"

# A. After an abnormal (ASK) exit, the next fresh call advances to fix2.
if want A; then
setup_case a
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A call 1 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "A call 1 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ASK id=j1" || fail "A bad verdict: $(head -n 1 <<<"$out")"
grep -q "job|.*--slot fix1" "$T/calls.log" || fail "A call 1 did not dispatch fix1"
grep -q '^job|.*--slot fix1.*|fix-dispatch=1$' "$T/calls.log" || fail "fresh fix dispatch did not pass TKT_FIX_DISPATCH=1 to tkt-job"
[ "$(bash "$TKT_STATE" "$S" get round)" = "0" ] || fail "A round moved after ASK"
: >"$T/calls.log"
printf 'done' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "A call 2 exited $?"
grep -q "RECOVER" <<<"$out" && fail "A call 2 printed RECOVER"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK" || fail "A bad verdict: $(head -n 1 <<<"$out")"
expect_slot fix2
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "A round not 1"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = "2" ] || fail "A fixslot not 2"
[ "$(bash "$TKT_STATE" "$S" get job.fix1)" = "j1" ] || fail "A job.fix1 lost"
fi

# A2. A resume after ASK stays on the slot that owns the id.
if want A2; then
setup_case a2
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A2 call 1 exited 0"
printf 'done' >"$T/jobmode"
printf 'resume brief\n' >"$CDIR/prompt.md"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "A2 resume exited $?"
grep -q "job|.*--slot fix1.*--resume j1" "$T/calls.log" || fail "A2 resume did not dispatch fix1 (log: $(cat "$T/calls.log"))"
grep -q '^job|.*--slot fix1.*--resume j1.*|fix-dispatch=1$' "$T/calls.log" || fail "fix resume did not pass TKT_FIX_DISPATCH=1 to tkt-job"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "A2 round not 1"
fi

# A3. Resume slot lookup follows supersededBy, ends on a cycle, and exits 2
# on an id that is not a job id at all.
if want A3; then
rm -f "$TMPDIR/delegate-jobs"/j1.json "$TMPDIR/delegate-jobs"/j2.json
setup_case a3walk
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j2 >/dev/null
mkdir -p "$TMPDIR/delegate-jobs"
printf '{"supersededBy":"j2"}' >"$TMPDIR/delegate-jobs/j1.json"
printf 'resume brief\n' >"$CDIR/prompt.md"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "A3 walk exited $?"
grep -q "job|.*--slot fix1" "$T/calls.log" || fail "A3 walk: resume j1 did not dispatch fix1"
setup_case a3cycle
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j3 >/dev/null
printf '{"supersededBy":"j2"}' >"$TMPDIR/delegate-jobs/j1.json"
printf '{"supersededBy":"j1"}' >"$TMPDIR/delegate-jobs/j2.json"
printf 'resume brief\n' >"$CDIR/prompt.md"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "A3 cycle exited $?"
grep -q "job|.*--slot fix2" "$T/calls.log" || fail "A3 cycle: resume j1 did not fall back to fix2"
setup_case a3zz
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j2 >/dev/null
rm -f "$TMPDIR/delegate-jobs"/j1.json "$TMPDIR/delegate-jobs"/j2.json
printf 'resume brief\n' >"$CDIR/prompt.md"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --resume zz --prompt "$CDIR/prompt.md" 2>"$T/stderr")" && fail "A3 zz exited 0"
rc=$?; [ "$rc" = "2" ] || fail "A3 zz exited $rc, want 2"
grep -q "zz" "$T/stderr" || fail "A3 zz: stderr does not name zz"
grep -q "job|" "$T/calls.log" && fail "A3 zz dispatched a job"
fi

if want STALE-RESUME; then
# STALE-RESUME: when delegate cannot find a resumed record and its locator
# points at a deleted target, tkt-fix refuses with triage guidance. It does not
# turn the owned slot into permission to start a fresh job.
setup_case stale-resume
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
mkdir -p "$XDG_CACHE_HOME/delegate/locators"
printf '%s\n' "$CDIR/deleted-jobs/j1.json" >"$XDG_CACHE_HOME/delegate/locators/j1"
printf 'resume brief\n' >"$CDIR/prompt.md"
printf 'stale-resume' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" && fail "stale resume exited 0"
rc=$?; [ "$rc" = "3" ] || fail "stale resume exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix UNKNOWN" || fail "stale resume verdict: $(head -n 1 <<<"$out")"
grep -qi "triage" <<<"$out" || fail "stale resume does not name triage recovery: $out"
grep -q "slot fix1" <<<"$out" || fail "stale resume does not preserve owned slot: $out"
grep -q "job|.*--slot fix1.*--resume j1" "$T/calls.log" || fail "stale resume did not stay on the owned slot"
grep -q "unknown job j1 (record missing)" <<<"$out" && fail "stale resume exposed the bare delegate error"
fi

# UNKNOWN verdicts preserve stderr from a sub-tool that writes no TKT line;
# completely silent tools get an explicit detail instead of blank lines.
if want STDERR; then
setup_case brief-lint-status
printf 'brief-lint' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "brief-lint refusal exited 0"
rc=$?; [ "$rc" = "1" ] || fail "brief-lint refusal exited $rc, want 1"
head -n 1 <<<"$out" | grep -Fq "TKT tkt-fix BRIEF-LINT brief-lint: $T/fix-brief.md:4: refused token --no-verify" || fail "tkt-fix names brief-lint path, line and token: $(head -n 1 <<<"$out")"
grep -Fq "brief-lint: $T/fix-brief.md:4: refused token --no-verify" "$T/stderr" || fail "tkt-fix leaves the brief-lint diagnostic on stderr"
[ "$(bash "$TKT_STATE" "$S" get round)" = "0" ] || fail "brief-lint refusal consumes no fix round"

setup_case stderr-only
printf 'stderr-only' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "stderr-only sub-tool exited 0"
rc=$?; [ "$rc" = "3" ] || fail "stderr-only sub-tool exited $rc, want 3"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix UNKNOWN tool=tkt-job' || fail "stderr-only UNKNOWN verdict: $(head -n 1 <<<"$out")"
grep -qx 'tkt-job refused: missing required context' <<<"$out" || fail "sub-tool stderr did not reach lane output: [$out]"

setup_case no-output
printf 'no-output' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "silent sub-tool exited 0"
rc=$?; [ "$rc" = "3" ] || fail "silent sub-tool exited $rc, want 3"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix UNKNOWN tool=tkt-job' || fail "silent UNKNOWN verdict: $(head -n 1 <<<"$out")"
grep -qx 'tkt-job wrote no output' <<<"$out" || fail "silent sub-tool detail missing: [$out]"
fi

# A4. An UNKNOWN (exit 3) close keeps RECOVER: the slot does not advance.
if want A4; then
setup_case a4
printf 'unknown' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A4 call 1 exited 0"
rc=$?; [ "$rc" = "3" ] || fail "A4 call 1 exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix UNKNOWN" || fail "A4 bad verdict: $(head -n 1 <<<"$out")"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A4 call 2 exited 0"
rc=$?; [ "$rc" = "3" ] || fail "A4 call 2 exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix RECOVER" || fail "A4 bad verdict: $(head -n 1 <<<"$out")"
grep -q "slot=fix1" <<<"$out" || fail "A4 slot missing from RECOVER digest"
grep -q "job|" "$T/calls.log" && fail "A4 call 2 dispatched a job"
fi

# A5. Abnormal exits consume no round: ASK, incomplete, incomplete reaches
# round 2 and STOP-AT-TWO, and the next fresh call hits ROUND-LIMIT.
if want A5; then
setup_case a5
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A5 call 1 exited 0"
printf 'done' >"$T/jobmode"
printf 'p2-only-incomplete' >"$T/vermode"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A5 call 2 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "A5 call 2 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=1" || fail "A5 bad verdict: $(head -n 1 <<<"$out")"
grep -q "STOP-AT-TWO" <<<"$out" && fail "A5 call 2 printed STOP-AT-TWO"
expect_slot fix2
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "A5 round not 1"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A5 call 3 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "A5 call 3 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=2 STOP-AT-TWO" || fail "A5 bad verdict: $(head -n 1 <<<"$out")"
expect_slot fix3
[ "$(bash "$TKT_STATE" "$S" get round)" = "2" ] || fail "A5 round not 2"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A5 call 4 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "A5 call 4 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ROUND-LIMIT round=2" || fail "A5 bad verdict: $(head -n 1 <<<"$out")"
grep -q "job|" "$T/calls.log" && fail "A5 call 4 dispatched a job"

# The state produced by tkt-fix's two incomplete verifies supplies its own
# verify head and output findings to tkt-verify --ruling.
fix_verify_head="$(bash "$TKT_STATE" "$S" get fix_round.2.verify_head)"
fix_output="$(bash "$TKT_STATE" "$S" get findings)"
[ "$fix_verify_head" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "A5 ruling fixture lost tkt-fix's verify head"
[ "$(cat "$fix_output")" = 'P2 fix.txt:2 — one open finding' ] || fail "A5 ruling fixture did not retain exactly one open P2"
! grep -q '^verify.head=' "$S" || fail "A5 ruling fixture unexpectedly has standalone verify.head metadata"
! grep -q '^verify.findings=' "$S" || fail "A5 ruling fixture unexpectedly has standalone verify input metadata"
jq -n --arg body 'refutes: P2 fix.txt:2' \
  --arg issue_url 'https://api.github.com/repos/switchyard/issues/529' \
  --arg html_url 'https://github.com/switchyard/switchyard/issues/529#issuecomment-990' \
  '{body:$body,author_association:"OWNER",issue_url:$issue_url,html_url:$html_url,created_at:"2026-11-14T00:00:00Z"}' \
  >"$T/comment-990.json"
printf 'RULING-529-1\n\nrefutes: P2 fix.txt:2\n\ncomment: 990\n' >"$CDIR/run/switchyard-529-ruling-1.md"
rc=0
out="$(bash "$TKT_VERIFY" "$S" --findings "$CDIR/findings.md" --ruling 990 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "A5 archived ruling exited $rc, want FIX-OK: $out $(cat "$T/stderr")"
grep -Fq "TKT tkt-verify FIX-OK reviewed=$fix_verify_head" <<<"$out" || fail "A5 ruling did not accept tkt-fix's recorded verify head: $out"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$fix_verify_head" ] || fail "A5 ruling did not set reviewed to tkt-fix's verify head"
! grep -q '^review-pr|' "$T/calls.log" || fail "A5 ruling invoked an unnecessary review: $(cat "$T/calls.log")"
fi

# A6. A resume of a slot below round still adds a round when it verifies.
if want A6; then
setup_case a6
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A6 call 1 exited 0"
printf 'done' >"$T/jobmode"
printf 'incomplete' >"$T/vermode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "A6 call 2 exited 0"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "A6 round not 1"
printf 'ok' >"$T/vermode"
printf 'resume brief\n' >"$CDIR/prompt.md"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "A6 resume exited $?"
grep -q "job|.*--slot fix1" "$T/calls.log" || fail "A6 resume did not dispatch fix1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK" || fail "A6 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get round)" = "2" ] || fail "A6 round not 2"
fi

# B. Drift the fix job's own push caused is accepted: the job commits, ends
# abnormally, and pushes; the next call proceeds on fix2 instead of DRIFT.
if want B; then
setup_case b
printf 'stalled' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "B call 1 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "B call 1 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix NEEDS_CONTEXT id=j1" || fail "B bad verdict: $(head -n 1 <<<"$out")"
git -C "$WT" push -q origin tkt-529
: >"$T/calls.log"
printf 'done' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "B call 2 exited $?"
grep -q "DRIFT" <<<"$out" && fail "B call 2 printed DRIFT"
grep -q "RECOVER" <<<"$out" && fail "B call 2 printed RECOVER"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK" || fail "B bad verdict: $(head -n 1 <<<"$out")"
expect_slot fix2
[ "$(bash "$TKT_STATE" "$S" get head)" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "B head not the worktree HEAD"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "B round not 1"
fi

# B1. A fix job CONCERNS continues to the gate and the verify, which gets the
# concerns file as --context; the digest names the file. Nothing stops, no drift.
if want B1; then
setup_case concerns-fix
printf 'partial' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "B1 exited $? (want 0): $(head -n 1 <<<"$out")"
CF="$CDIR/run/switchyard-529-concerns-fix1.md"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=" || fail "B1 bad verdict: $(head -n 1 <<<"$out")"
grep -q "DRIFT" <<<"$out" && fail "B1 printed DRIFT"
expect_slot fix1
[ "$(bash "$TKT_STATE" "$S" get head)" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "B1 head not the worktree HEAD"
[ "$(sed -n '2p' <<<"$out")" = "head=$(git -C "$WT" rev-parse HEAD)" ] || fail "B1 digest line 2 is not head="
grep -qxF "concerns=$CF" <<<"$out" || fail "B1 digest lacks concerns=$CF: $out"
[ "$(bash "$TKT_STATE" "$S" get concerns.fix1)" = "$CF" ] || fail "B1 concerns.fix1 not stored"
printf 'fix job is unsure about X\n' | cmp - "$CF" || fail "B1 concerns file text"
grep -qF -- "--context $CF" "$T/calls.log" || fail "B1 verify got no --context: $(cat "$T/calls.log")"
grep -q "review-pr|run 7" "$T/calls.log" || fail "B1 verify did not run: $(cat "$T/calls.log")"
! grep -q '^review-pr|.*--base' "$T/calls.log" || fail "B1 verify without a state base got --base"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "B1 round not 1"

# #2414: a state base passes --base to the scoped verify.
setup_case base-fix
part_base_sha=0123456789abcdef0123456789abcdef01234567
bash "$TKT_STATE" "$S" set base "$part_base_sha" || fail "B1 base: set base"
printf 'done' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "B1 base exited $?: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=" || fail "B1 base bad verdict: $(head -n 1 <<<"$out")"
grep -q "^review-pr|run 7 .*--base $part_base_sha" "$T/calls.log" || fail "B1 base verify got no --base: $(cat "$T/calls.log")"
fi

# B2. A later clean round carries no stale context: the verify has no --context.
if want B2; then
setup_case concerns-then-clean
printf 'partial' >"$T/jobmode"
bash "$TKT" "$S" --verify >/dev/null 2>"$T/stderr" || fail "B2 first round exited $?"
: >"$T/calls.log"
printf 'P1 later round finding\n' >"$CDIR/round2-findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/round2-findings.md" >/dev/null
printf 'done' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "B2 clean round exited $?: $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK" || fail "B2 bad verdict: $(head -n 1 <<<"$out")"
grep -q -- "--context" "$T/calls.log" && fail "B2 clean round sent stale context: $(cat "$T/calls.log")"
grep -q "concerns=" <<<"$out" && fail "B2 clean round digest names stale concerns"
expect_slot fix2
fi

# B3. A concerns round whose verify is incomplete still names the concerns file.
if want B3; then
setup_case concerns-incomplete
printf 'partial' >"$T/jobmode"
printf 'incomplete' >"$T/vermode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "B3 incomplete exited 0"
rc=$?; [ "$rc" = "1" ] || fail "B3 incomplete exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-INCOMPLETE round=1" || fail "B3 bad verdict: $(head -n 1 <<<"$out")"
grep -qxF "concerns=$CDIR/run/switchyard-529-concerns-fix1.md" <<<"$out" || fail "B3 digest lacks concerns line"
fi

# B4. NO-COMMITS checks the pushed head and verifies the findings.
if want B4; then
setup_case no-commits
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`false`
EOF
printf 'no-commits' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "B4 exited $? (want gate/verify verdict 0): $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$OLD" || fail "B4 bad verdict: $(head -n 1 <<<"$out")"
grep -q "tkt-gate PASS" "$CDIR/tkt.journal" || fail "B4 checks-only gate did not run"
grep -q "review-pr|run 7" "$T/calls.log" || fail "B4 scoped verify did not run"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "B4 round not 1"
grep -q '^.*tkt-fix round=1 no commits$' "$CDIR/tkt.journal" || fail "B4 no-commits round was not journaled"
grep -qxF "no commits" <<<"$(tail -n +2 <<<"$out")" || fail "B4 digest lacks no-commits line: $out"
fi

# C1. A PR head that does not descend from the state head still exits DRIFT.
if want C1; then
setup_case c1
printf 'sibling\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "sibling: fix.txt"
SIB="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" reset -q --hard "$OLD"
printf 'other\n' >"$WT/evil.txt"
git -C "$WT" add evil.txt
git -C "$WT" commit -qm "other: evil.txt"
OTHER="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$SIB" >/dev/null
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
printf '%s' "$OTHER" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "C1 exited 0"
rc=$?; [ "$rc" = "3" ] || fail "C1 exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "C1 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$SIB" ] || fail "C1 head moved"
grep -q "job|" "$T/calls.log" && fail "C1 dispatched a job"
fi

# D. A no-commit abnormal close clears the open slot, so a later unrelated
# commit still exits DRIFT instead of passing as the job's own drift.
if want D; then
setup_case d
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "D call 1 exited 0"
printf 'outside\n' >"$WT/evil.txt"
git -C "$WT" add evil.txt
git -C "$WT" commit -qm "outside: evil.txt"
NEW="$(git -C "$WT" rev-parse HEAD)"
: >"$T/calls.log"
printf 'done' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "D call 2 exited 0"
rc=$?; [ "$rc" = "3" ] || fail "D call 2 exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "D bad verdict: $(head -n 1 <<<"$out")"
grep -q "PR head=$NEW" <<<"$out" || fail "D PR head missing from DRIFT digest"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "D head moved"
grep -q "job|" "$T/calls.log" && fail "D call 2 dispatched a job"
fi

# C2. A worktree behind the PR head still exits DRIFT.
if want C2; then
setup_case c2
printf 'one\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt"
ONE="$(git -C "$WT" rev-parse HEAD)"
printf 'two\n' >>"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt again"
TWO="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" reset -q --hard "$ONE"
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
printf '%s' "$TWO" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "C2 exited 0"
rc=$?; [ "$rc" = "3" ] || fail "C2 exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "C2 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "C2 head moved"
grep -q "job|" "$T/calls.log" && fail "C2 dispatched a job"
fi

prepare_pr_ahead_gate_case() {
  local name="$1" gate_exit="$2" refused="$3"
  setup_case "$name"
  printf 'fix committed before gate refusal\n' >"$WT/fix.txt"
  git -C "$WT" add fix.txt
  git -C "$WT" -c user.email=t@t -c user.name=t commit -qm "fix: pushed by open slot"
  NEW="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" push -q origin HEAD:tkt-529 || fail "$name push PR head"
  git -C "$WT" reset -q --hard "$OLD" || fail "$name restore worktree to pre-fix head"
  git -C "$WT" update-ref refs/remotes/origin/tkt-529 "$OLD" || fail "$name stale local remote-tracking ref"
  printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
  bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
  bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
  write_refused_gate_job_record j1 "$OLD" "$NEW" "$gate_exit" "$refused"
  record_test_round 1 "$NEW"
}

# C3. A refused exit-75 gate permits only its recorded open slot's pushed
# transition: fetch, fast-forward the clean worktree and persist the PR head.
if want pr-ahead-gate75; then
prepare_pr_ahead_gate_case pr-ahead-gate75 75 true
out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || fail "C3 collect exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "C3 bad verdict: $(head -n 1 <<<"$out")"
! grep -q 'DRIFT' <<<"$out" || fail "C3 still reports DRIFT: $out"
[ "$(git -C "$WT" rev-parse HEAD)" = "$NEW" ] || fail "C3 did not fast-forward the worktree to the PR head"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "C3 did not persist the PR head to state"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$NEW" ] || fail "C3 did not fetch the verified PR branch tip"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$NEW" ] || fail "C3 changed the PR branch tip"
grep -q '^job|.*--slot fix1 --expect-commits' "$T/calls.log" || fail "C3 did not collect the open fix job: $(cat "$T/calls.log")"
grep -q '^review-pr|run 7 ' "$T/calls.log" || fail "C3 did not verify the recovered head: $(cat "$T/calls.log")"
fi

# C3a. A PR may advance during collection, after the entry drift check. A
# refused open-job gate is the last source-side opportunity to reconcile it.
if want pr-ahead-gate75-during-collect; then
setup_case pr-ahead-gate75-during-collect
fixture_commit fix.txt 'pushed by the open fix job' 'fix: publish open-slot commit'
NEW="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" push -q origin HEAD:tkt-529 || fail "C3a push PR head"
git -C "$WT" reset -q --hard "$OLD" || fail "C3a restore old worktree head"
git -C "$WT" update-ref refs/remotes/origin/tkt-529 "$OLD" || fail "C3a stale local remote-tracking ref"
printf '%s' "$OLD" >"$T/prhead"
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_refused_gate_job_record j1 "$OLD" "$NEW" 75 true
record_test_round 1 "$NEW"
printf remote-refused >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "C3a collect exited $run_rc, want refused gate: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix GATE-REFUSED rc=75' || fail "C3a did not preserve the gate refusal: $out"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "C3a failed to persist the pushed PR head after the refusal"
[ "$(git -C "$WT" rev-parse HEAD)" = "$NEW" ] || fail "C3a failed to fast-forward the worktree after the refusal"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$NEW" ] || fail "C3a did not fetch the PR branch tip"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$NEW" ] || fail "C3a changed the remote PR head"
fi

# C4. Ownership alone is insufficient: a non-refused exit-1 gate does not
# authorize an open slot to reconcile a PR-ahead head.
if want pr-ahead-gate-not75; then
prepare_pr_ahead_gate_case pr-ahead-gate-not75 1 false
out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" && fail "C4 exited 0"
rc=$?; [ "$rc" = "3" ] || fail "C4 exited $rc, want 3"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix DRIFT' || fail "C4 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse HEAD)" = "$OLD" ] || fail "C4 moved the worktree"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "C4 moved state head"
grep -q '^job|' "$T/calls.log" && fail "C4 collected a job on the refused path"
fi

# E. A worktree ahead of the PR head by the open fix job's own unpushed
# commits is not drift: the state and PR heads agree at the old head, the
# worktree descends from it, the job's delegate record owns the worktree
# HEAD, and the next call carries the state head forward to it and then
# stops at RECOVER for that slot instead of stopping at DRIFT.
if want E; then
setup_case e
printf 'fix work\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt"
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
mkdir -p "$TMPDIR/delegate-jobs"
jq -n --arg hb "$OLD" --arg ha "$NEW" '{status:"NEEDS_CONTEXT",result:{status:"NEEDS_CONTEXT",text:"which design rules the retry?",changeSet:{headBefore:$hb,headAfter:$ha,newCommits:[$ha],uncommittedFiles:[],filesChanged:[],diffstat:"",dirtyAfter:false}},supervisorPid:1}' >"$TMPDIR/delegate-jobs/j1.json" || fail "E record write"
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "E exited 0"
rc=$?; [ "$rc" = "3" ] || fail "E exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix RECOVER" || fail "E bad verdict: $(head -n 1 <<<"$out")"
grep -q "job=j1" <<<"$out" || fail "E job id missing from RECOVER digest"
grep -q "slot=fix1" <<<"$out" || fail "E slot missing from RECOVER digest"
grep -q "job|" "$T/calls.log" && fail "E dispatched a job"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$OLD" ] || fail "E pushed"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "E head not carried to the worktree HEAD"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "1" ] || fail "E fixopen changed"
grep -q "tkt-fix: worktree is ahead of the PR head by open fix job fix1's unpushed commits" "$T/stderr" || fail "E stderr line missing: $(cat "$T/stderr")"
fi

# C-a. The open job's record proves a chain from the intermediate stored head.
if want C-a; then
setup_case c-a
fixture_commit fix.txt "first unpushed fix" "fix: first unpushed"
SHEAD="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second unpushed fix" "fix: second unpushed"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$SHEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$SHEAD"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$SHEAD" "$A"
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "C-a exited 0"
rc=$?; [ "$rc" = "3" ] || fail "C-a exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix RECOVER" || fail "C-a bad verdict: $(head -n 1 <<<"$out")"
grep -q "job=j2" <<<"$out" || fail "C-a job id missing from RECOVER digest"
grep -q "slot=fix2" <<<"$out" || fail "C-a slot missing from RECOVER digest"
grep -q "DRIFT" <<<"$out" && fail "C-a returned DRIFT"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A" ] || fail "C-a state head did not advance"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "2" ] || fail "C-a fixopen changed"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "C-a round changed"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "C-a pushed"
grep -q "job|" "$T/calls.log" && fail "C-a dispatched a fix job"
grep -q "tkt-fix: worktree is ahead of the PR head by open fix job fix2's unpushed commits" "$T/stderr" || fail "C-a stderr line missing: $(cat "$T/stderr")"
fi

# PUSH-FAIL leaves a closed fix job's commit recoverable on the next run.
if want recover-push-fail; then
setup_case recover-push-fail
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
cat >"$CDIR/origin.git/hooks/pre-receive" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$CDIR/origin.git/hooks/pre-receive"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "recover-push-fail first run exited $run_rc, want PUSH-FAIL 1: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix PUSH-FAIL' || fail "recover-push-fail first verdict missing: $(head -n 1 <<<"$out")"
NEW="$(git -C "$WT" rev-parse HEAD)"
write_job_record j1 "$OLD" "$NEW"
rm "$CDIR/origin.git/hooks/pre-receive"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "recover-push-fail recovery exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "recover-push-fail recovery verdict missing: $(head -n 1 <<<"$out")"
grep -q 'DRIFT\|RECOVER' <<<"$out" && fail "recover-push-fail recovery reported drift or RECOVER: $out"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$NEW" ] || fail "recover-push-fail did not push NEW to origin"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "recover-push-fail state head is not NEW"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = "1" ] || fail "recover-push-fail did not close fix1"
grep -q '^job|' "$T/calls.log" && fail "recover-push-fail dispatched another fix job"
grep -q 'warning: --resume' "$T/stderr" && fail "recover-push-fail warned about a resume it was not given"
fi

# A --resume passed on a closed-slot recovery run is named in a warning, not dropped silently.
if want recover-drops-resume; then
setup_case recover-drops-resume
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
cat >"$CDIR/origin.git/hooks/pre-receive" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$CDIR/origin.git/hooks/pre-receive"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "recover-drops-resume first run exited $run_rc, want PUSH-FAIL 1: $(head -n 1 <<<"$out")"
NEW="$(git -C "$WT" rev-parse HEAD)"
write_job_record j1 "$OLD" "$NEW"
rm "$CDIR/origin.git/hooks/pre-receive"
printf 'answer\n' >"$T/resume-answer.md"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$T/resume-answer.md" 2>"$T/stderr")" || fail "recover-drops-resume recovery exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "recover-drops-resume recovery verdict missing: $(head -n 1 <<<"$out")"
grep -q 'warning: --resume j1 was not run' "$T/stderr" || fail "recover-drops-resume did not warn about the dropped resume: $(cat "$T/stderr")"
grep -Fq "rerun: tkt-fix $(printf '%q' "$S") --verify --resume j1 --prompt <file>" "$T/stderr" || fail "recover-drops-resume warning does not print a runnable rerun: $(cat "$T/stderr")"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$NEW" ] || fail "recover-drops-resume did not push NEW to origin"
grep -q '^job|' "$T/calls.log" && fail "recover-drops-resume dispatched the resume alongside recovery"
fi

# CI-WAIT rc=2 leaves the same closed fix job recoverable without another wait failure.
if want recover-ci-wait-2; then
setup_case recover-ci-wait-2
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
printf '2' >"$T/cimode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "recover-ci-wait-2 first run exited $run_rc, want CI-WAIT 1: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix CI-WAIT rc=2' || fail "recover-ci-wait-2 first verdict missing: $(head -n 1 <<<"$out")"
grep -q 'gh-ci|wait 7 --repo switchyard' "$T/calls.log" || fail "recover-ci-wait-2 did not wait for CI"
NEW="$(git -C "$WT" rev-parse HEAD)"
write_job_record j1 "$OLD" "$NEW"
printf '0' >"$T/cimode"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "recover-ci-wait-2 recovery exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "recover-ci-wait-2 recovery verdict missing: $(head -n 1 <<<"$out")"
grep -q 'DRIFT\|RECOVER' <<<"$out" && fail "recover-ci-wait-2 recovery reported drift or RECOVER: $out"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$NEW" ] || fail "recover-ci-wait-2 did not push NEW to origin"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "recover-ci-wait-2 state head is not NEW"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = "1" ] || fail "recover-ci-wait-2 did not close fix1"
grep -q '^job|' "$T/calls.log" && fail "recover-ci-wait-2 dispatched another fix job"
fi

# A skipped slot is recovered by scanning from fresh slot 5 down, not from fixslot 3.
if want recover-skipped-slot; then
setup_case recover-skipped-slot
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
bash "$TKT_STATE" "$S" set round 4 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
printf 'resume slot five\\n' >"$CDIR/prompt.md"
write_job_record j1 "$OLD" "$OLD" "" NEEDS_CONTEXT
# No slot owns j1 yet, so this round-4 resume is limited (#2000) and needs a grant.
write_ruling_comment 951 'grants: round 5'
cat >"$CDIR/origin.git/hooks/pre-receive" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$CDIR/origin.git/hooks/pre-receive"
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" --ruling 951 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "recover-skipped-slot first run exited $run_rc, want PUSH-FAIL 1: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix PUSH-FAIL' || fail "recover-skipped-slot first verdict missing: $(head -n 1 <<<"$out")"
grep -q 'job|.*--slot fix5' "$T/calls.log" || fail "recover-skipped-slot did not dispatch fix5"
NEW="$(git -C "$WT" rev-parse HEAD)"
write_job_record j1 "$OLD" "$NEW"
rm "$CDIR/origin.git/hooks/pre-receive"
printf 'resume recovered job\n' >"$CDIR/prompt.md"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "recover-skipped-slot recovery exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "recover-skipped-slot recovery verdict missing: $(head -n 1 <<<"$out")"
grep -q 'DRIFT\|RECOVER' <<<"$out" && fail "recover-skipped-slot recovery reported drift or RECOVER: $out"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$NEW" ] || fail "recover-skipped-slot did not push NEW to origin"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = "5" ] || fail "recover-skipped-slot did not close fix5"
grep -q '^job|' "$T/calls.log" && fail "recover-skipped-slot dispatched another fix job"
fi

# A recovery-gate FAIL closes slot 1; the following recovery must write history for slot 1, not fresh slot 2.
if want recover-history-slot; then
setup_case recover-history-slot
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
fixture_commit fix.txt "unpublished fix" "fix: unpushed fix"
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$NEW" >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$NEW"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`false`
EOF
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "recover-history-slot failed-gate run exited $run_rc, want 1: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FAIL rc=1' || fail "recover-history-slot did not fail its recovery gate: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "recover-history-slot gate failure did not bump round"
[ "$(bash "$TKT_STATE" "$S" get fixslot)" = "1" ] || fail "recover-history-slot gate failure did not close fix1"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`true`
EOF
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "recover-history-slot second recovery exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "recover-history-slot second recovery verdict missing: $(head -n 1 <<<"$out")"
[ -f "$CDIR/run/switchyard-529-findings-history-r1.md" ] || fail "recover-history-slot did not write findings-history-r1.md"
[ ! -e "$CDIR/run/switchyard-529-findings-history-r2.md" ] || fail "recover-history-slot wrote history for fresh slot r2 instead of recovered slot r1"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$NEW" ] || fail "recover-history-slot did not push NEW to origin"
grep -q '^job|' "$T/calls.log" && fail "recover-history-slot dispatched another fix job"
fi

# #2630: a recovered unpushed head whose closed job passed this exact gate at
# that head skips the lane's own gate rerun. $1 case, $2 mode: pass, refused,
# other-cmd. A mismatched job head never reaches this gate: drift stops it first.
run_recover_job_gate_case() {
  local name="$1" mode="$2" cmd64 env64 jcmd="touch $T/recovery-gate-ran" record
  setup_case "$name"
  printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
  fixture_commit fix.txt "unpublished fix" "fix: unpushed fix"
  NEW="$(git -C "$WT" rev-parse HEAD)"
  bash "$TKT_STATE" "$S" set head "$NEW" >/dev/null
  bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
  bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
  bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
  write_job_record j1 "$OLD" "$NEW" "" DONE_WITH_CONCERNS
  record="$TMPDIR/delegate-jobs/j1.json"
  jq --argjson r "$([ "$mode" = refused ] && echo true || echo false)" \
    '.result.gateResult={command:"gate",exitCode:0,passed:true,refused:$r}' "$record" >"$record.tmp" \
    && mv "$record.tmp" "$record" || fail "$name: write gate result"
  printf '# Plan\n\n## Files\n\n- `base.txt`\n- `fix.txt`\n\n## Gate\n\n`%s`\n' "$jcmd" >"$CDIR/plan.md"
  [ "$mode" != other-cmd ] || jcmd="true"
  cmd64="$(printf '%s' "$jcmd" | jq -Rrs '@base64')"
  env64="$(printf '%s' '' | jq -Rrs '@base64')"
  bash "$TKT_STATE" "$S" journal "tkt-job gate slot=fix1 job=j1 cmd64=$cmd64 env64=$env64" >/dev/null
  rm -f "$T/recovery-gate-ran"
  : >"$T/calls.log"
  out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "$name exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
  head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "$name verdict missing: $out"
  [ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$NEW" ] || fail "$name did not push NEW"
}
if want recover-job-gate-reused; then
run_recover_job_gate_case recover-job-gate-reused pass
[ ! -e "$T/recovery-gate-ran" ] || fail "recover-job-gate-reused ran the gate script"
grep -Fq "tkt-fix recovery gate from-job id=j1 head=$NEW" "${S%.state}.journal" || fail "recover-job-gate-reused did not journal the reuse"
fi
if want recover-job-gate-refused; then
run_recover_job_gate_case recover-job-gate-refused refused
[ -e "$T/recovery-gate-ran" ] || fail "recover-job-gate-refused skipped the gate script"
fi
if want recover-job-gate-other-cmd; then
run_recover_job_gate_case recover-job-gate-other-cmd other-cmd
[ -e "$T/recovery-gate-ran" ] || fail "recover-job-gate-other-cmd skipped the gate script"
fi

# A failing recovery gate with an accepted grant dispatches a fresh fix job
# from the unpushed head, carrying the gate digest as its findings.
if want recover-gate-fail-grant-dispatches; then
setup_case recover-gate-fail-grant-dispatches
set_closed_round 2
fixture_commit fix.txt "round two fix" "fix: round two fix"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$OLD" "$A"
record_test_round 2 "$A"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`false`
EOF
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
write_ruling_comment 953 'grants: round 3'
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 953 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "0" ] || fail "recover-gate-fail-grant-dispatches exited $run_rc, want 0: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "recover-gate-fail-grant-dispatches verdict missing: $(head -n 1 <<<"$out")"
grep -q '^job|.*--slot fix4 ' "$T/calls.log" || fail "recover-gate-fail-grant-dispatches did not dispatch fix4: $(cat "$T/calls.log")"
grep -Fq 'gatelog=' "$T/job-findings.md" || fail "recover-gate-fail-grant-dispatches findings lack the gate digest: $(cat "$T/job-findings.md")"
grep -Fq 'P1 heading from review' "$T/job-findings.md" || fail "recover-gate-fail-grant-dispatches findings lost the round findings: $(cat "$T/job-findings.md")"
grep -Fq 'recovery gate failed for closed slot fix2; dispatching a fix from the unpushed head' "$T/stderr" || fail "recover-gate-fail-grant-dispatches did not name its dispatch: $(cat "$T/stderr")"
[ "$(bash "$TKT_STATE" "$S" get round)" = "3" ] || fail "recover-gate-fail-grant-dispatches did not count round 3"
[ "$(bash "$TKT_STATE" "$S" get grant.3)" = '953 https://github.com/switchyard/switchyard/issues/529#issuecomment-953' ] || fail "recover-gate-fail-grant-dispatches did not record grant.3"
[ "$(bash "$TKT_STATE" "$S" get job.fix4)" = j1 ] || fail "recover-gate-fail-grant-dispatches did not store the fresh job in fix4"
fi

# A failing recovery gate with --resume resumes the closed slot's job with
# the gate digest in its prompt instead of dropping the resume.
if want recover-gate-fail-resume-dispatches; then
setup_case recover-gate-fail-resume-dispatches
set_closed_round 2
fixture_commit fix.txt "round two fix" "fix: round two fix"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$OLD" "$A"
record_test_round 2 "$A"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`false`
EOF
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
printf 'answer\n' >"$CDIR/prompt.md"
run_rc=0; out="$(bash "$TKT" "$S" --verify --resume j2 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "0" ] || fail "recover-gate-fail-resume-dispatches exited $run_rc, want 0: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "recover-gate-fail-resume-dispatches verdict missing: $(head -n 1 <<<"$out")"
grep -q '^job|.*--slot fix2.*--resume j2' "$T/calls.log" || fail "recover-gate-fail-resume-dispatches did not resume j2: $(cat "$T/calls.log")"
grep -Fq 'Recovery gate failure' "$T/job-prompt.md" || fail "recover-gate-fail-resume-dispatches prompt lacks the recovery header: $(cat "$T/job-prompt.md")"
grep -Fq 'gatelog=' "$T/job-prompt.md" || fail "recover-gate-fail-resume-dispatches prompt lacks the gate digest: $(cat "$T/job-prompt.md")"
grep -q 'was not run' "$T/stderr" && fail "recover-gate-fail-resume-dispatches warned about a resume it ran: $(cat "$T/stderr")"
fi

# A failing recovery gate with neither a grant nor --resume refuses and names
# the route to a fix dispatch from the unpushed head.
if want recover-gate-fail-names-route; then
setup_case recover-gate-fail-names-route
set_closed_round 2
fixture_commit fix.txt "round two fix" "fix: round two fix"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$OLD" "$A"
record_test_round 2 "$A"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`false`
EOF
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "recover-gate-fail-names-route exited $run_rc, want 1: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FAIL rc=1' || fail "recover-gate-fail-names-route verdict missing: $(head -n 1 <<<"$out")"
grep -Fq 'pass --ruling <comment id> or --resume <job> to dispatch a fix from the unpushed head' <<<"$out" || fail "recover-gate-fail-names-route did not name the fix route: $out"
grep -q '^job|' "$T/calls.log" && fail "recover-gate-fail-names-route dispatched a fix job"
[ "$(bash "$TKT_STATE" "$S" get round)" = "3" ] || fail "recover-gate-fail-names-route did not bump round"
fi

# A checks-only gate rc=2 after a pushed fix leaves the same slot at RECOVER.
if want recover-checks-only-2; then
setup_case recover-checks-only-2
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
printf '2' >"$T/gatemode"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "2" ] || fail "recover-checks-only-2 first run exited $run_rc, want 2: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix UNKNOWN' || fail "recover-checks-only-2 first verdict missing: $(head -n 1 <<<"$out")"
NEW="$(git -C "$WT" rev-parse HEAD)"
[ "$(git --git-dir="$CDIR/origin.git" rev-parse refs/heads/tkt-529)" = "$NEW" ] || fail "recover-checks-only-2 first run did not push its fix"
[ "$(bash "$TKT_STATE" "$S" get fixslot 2>/dev/null || printf '0')" = "0" ] || fail "recover-checks-only-2 gate error advanced fixslot"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "recover-checks-only-2 second run exited $run_rc, want RECOVER 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix RECOVER' || fail "recover-checks-only-2 second verdict missing: $(head -n 1 <<<"$out")"
grep -q 'slot=fix1' <<<"$out" || fail "recover-checks-only-2 did not RECOVER on slot fix1"
grep -q '^job|' "$T/calls.log" && fail "recover-checks-only-2 dispatched another fix job"
fi

# C-b. A headBefore that differs from the stored intermediate head is rejected.
if want C-b; then
setup_case c-b
fixture_commit fix.txt "first unpushed fix" "fix: first unpushed"
SHEAD="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second unpushed fix" "fix: second unpushed"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$SHEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$OLD" "$A"
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "C-b exited 0"
rc=$?; [ "$rc" = "3" ] || fail "C-b exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "C-b bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$SHEAD" ] || fail "C-b state head moved"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "2" ] || fail "C-b fixopen changed"
grep -q "job|" "$T/calls.log" && fail "C-b dispatched a fix job"
fi

# C-c. An outside commit above the job's headAfter is rejected.
if want C-c; then
setup_case c-c
fixture_commit fix.txt "first unpushed fix" "fix: first unpushed"
SHEAD="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second unpushed fix" "fix: second unpushed"
A="$(git -C "$WT" rev-parse HEAD)"
fixture_commit outside.txt "outside commit" "outside: on top"
OUTHEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$SHEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$SHEAD" "$A"
printf '%s' "$OLD" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "C-c exited 0"
rc=$?; [ "$rc" = "3" ] || fail "C-c exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "C-c bad verdict: $(head -n 1 <<<"$out")"
grep -q "worktree HEAD=$OUTHEAD" <<<"$out" || fail "C-c DRIFT digest omits outside HEAD"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$SHEAD" ] || fail "C-c state head moved"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "2" ] || fail "C-c fixopen changed"
grep -q "job|" "$T/calls.log" && fail "C-c dispatched a fix job"
fi

# C-d. A moved PR head outside the stored-head chain is rejected.
if want C-d; then
setup_case c-d
fixture_commit fix.txt "first unpushed fix" "fix: first unpushed"
SHEAD="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second unpushed fix" "fix: second unpushed"
A="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" checkout -q --detach "$OLD"
fixture_commit other.txt "moved PR branch" "other: moved PR head"
Q="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" checkout -q tkt-529
bash "$TKT_STATE" "$S" set head "$SHEAD" >/dev/null
bash "$TKT_STATE" "$S" set round 1 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set fixopen 2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$SHEAD" "$A"
printf '%s' "$Q" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "C-d exited 0"
rc=$?; [ "$rc" = "3" ] || fail "C-d exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "C-d bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$SHEAD" ] || fail "C-d state head moved"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "2" ] || fail "C-d fixopen changed"
grep -q "job|" "$T/calls.log" && fail "C-d dispatched a fix job"
fi

# 10a. Missing PR and head are filled from the branch's open PR before dispatch.
setup_case fill-both-ask
drop_state_key pr
drop_state_key head
printf '[{"number":7,"headRefOid":"%s"}]' "$OLD" >"$T/prlist"
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "fill-both ASK exited 0"
rc=$?; [ "$rc" = "1" ] || fail "fill-both ASK exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ASK id=j1" || fail "fill-both bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get pr)" = "7" ] || fail "fill-both did not store PR number"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "fill-both did not store PR head"
grep -Fx "gh|pr list --head tkt-529 --repo switchyard --state open --json number,headRefOid" "$T/calls.log" >/dev/null || fail "fill-both lookup args differ"

# 10b. A filled PR and head work through a pushed fix round.
setup_case fill-both-done
printf 'fixed\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt"
git -C "$WT" push -q origin tkt-529
NEW="$(git -C "$WT" rev-parse HEAD)"
drop_state_key pr
drop_state_key head
record_test_round 1 "$NEW"
printf '[{"number":7,"headRefOid":"%s"}]' "$NEW" >"$T/prlist"
printf 'pushed' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "fill-both pushed round exited $?"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "fill-both pushed round bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get pr)" = "7" ] || fail "fill-both pushed round lost PR number"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "fill-both pushed round lost head"

# 10c. Stored PR and head values suppress lookup and remain unchanged.
setup_case fill-both-stored
printf '[{"number":99,"headRefOid":"different"}]' >"$T/prlist"
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "stored-values ASK exited 0"
rc=$?; [ "$rc" = "1" ] || fail "stored-values ASK exited $rc, want 1"
[ "$(bash "$TKT_STATE" "$S" get pr)" = "7" ] || fail "stored-values PR changed"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "stored-values head changed"
grep -q '^gh|pr list ' "$T/calls.log" && fail "stored values still triggered PR lookup"

# 10d. A stored PR selects its matching entry, not the first entry.
setup_case fill-head-by-pr
drop_state_key head
printf '[{"number":99,"headRefOid":"other"},{"number":7,"headRefOid":"%s"}]' "$OLD" >"$T/prlist"
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "head-by-PR ASK exited 0"
rc=$?; [ "$rc" = "1" ] || fail "head-by-PR ASK exited $rc, want 1"
[ "$(bash "$TKT_STATE" "$S" get pr)" = "7" ] || fail "head-by-PR changed stored PR"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "head-by-PR selected the wrong PR"

# 10e. A missing PR is filled from the first entry without replacing head.
setup_case fill-pr-by-head
drop_state_key pr
printf '[{"number":11,"headRefOid":"%s"},{"number":7,"headRefOid":"other"}]' "$OLD" >"$T/prlist"
printf 'ask' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "PR-by-head ASK exited 0"
rc=$?; [ "$rc" = "1" ] || fail "PR-by-head ASK exited $rc, want 1"
[ "$(bash "$TKT_STATE" "$S" get pr)" = "11" ] || fail "PR-by-head did not select first PR"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "PR-by-head replaced stored head"

# 10f. No open PR fails before dispatch or fixopen writes.
setup_case fill-empty
drop_state_key pr
drop_state_key head
printf '[]' >"$T/prlist"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "empty PR list exited 0"
rc=$?; [ "$rc" = "2" ] || fail "empty PR list exited $rc, want 2"
grep -q 'PRECONDITION missing=pr: no open PR for branch tkt-529 in switchyard' "$T/stderr" || fail "empty PR list error missing: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "empty PR list dispatched a job"
if bash "$TKT_STATE" "$S" get fixopen >/dev/null 2>&1; then fail "empty PR list wrote fixopen"; fi

# 10g. A failed gh lookup is distinguished from an empty list.
setup_case fill-gh-fail
drop_state_key pr
drop_state_key head
printf '[{"number":7,"headRefOid":"%s"}]' "$OLD" >"$T/prlist"
printf '1' >"$T/prlistrc"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "failed PR lookup exited 0"
rc=$?; [ "$rc" = "2" ] || fail "failed PR lookup exited $rc, want 2"
grep -q 'PRECONDITION missing=pr: cannot list PRs for branch tkt-529' "$T/stderr" || fail "failed PR lookup error missing: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "failed PR lookup dispatched a job"

# 10h. Invalid JSON is a failed lookup, not an empty PR list.
setup_case fill-invalid-json
drop_state_key pr
drop_state_key head
printf 'not-json' >"$T/prlist"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "invalid PR JSON exited 0"
rc=$?; [ "$rc" = "2" ] || fail "invalid PR JSON exited $rc, want 2"
grep -q 'PRECONDITION missing=pr: cannot list PRs for branch tkt-529' "$T/stderr" || fail "invalid PR JSON error missing: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "invalid PR JSON dispatched a job"

# 10i. A stored PR missing from the open list fails before dispatch.
setup_case fill-no-match
drop_state_key head
printf '[{"number":99,"headRefOid":"other"}]' >"$T/prlist"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "non-matching PR list exited 0"
rc=$?; [ "$rc" = "2" ] || fail "non-matching PR list exited $rc, want 2"
grep -q '^job|' "$T/calls.log" && fail "non-matching PR list dispatched a job"

# 10j. A matching entry with no head fails before dispatch.
setup_case fill-empty-head
drop_state_key head
printf '[{"number":7,"headRefOid":""}]' >"$T/prlist"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "empty PR head exited 0"
rc=$?; [ "$rc" = "2" ] || fail "empty PR head exited $rc, want 2"
grep -q 'PRECONDITION missing=head:' "$T/stderr" || fail "empty PR head error missing: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "empty PR head dispatched a job"

# part-2 findings name: a part-2 state writes the -part2- file and leaves
# the part-1 file of the old name byte-identical.
setup_case part2-findings
printf 'fixed\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt"
git -C "$WT" push -q origin tkt-529
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$NEW" >/dev/null
bash "$TKT_STATE" "$S" set part 2 >/dev/null
record_test_round 1 "$NEW"
printf 'PART1-FINDINGS\n' >"$CDIR/run/switchyard-529-findings-r1.md"
cp "$CDIR/run/switchyard-529-findings-r1.md" "$T/part1-copy.md"
printf 'pushed' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "part2-findings exited $?"
fr="$CDIR/run/switchyard-529-part2-findings-r1.md"
[ -f "$fr" ] || fail "part2-findings: part2 findings file missing"
[ "$(bash "$TKT_STATE" "$S" get findings)" = "$fr" ] || fail "part2-findings: findings key is [$(bash "$TKT_STATE" "$S" get findings)]"
cmp -s "$CDIR/run/switchyard-529-findings-r1.md" "$T/part1-copy.md" || fail "part2-findings: part-1 findings file changed"
grep -q "no open findings" "$fr" || fail "part2-findings: part2 file should hold the no-findings line"

# findings-overwrite guard: an existing destination the state did not write
# is refused with exit 2 and left byte-identical.
setup_case findings-refuse
printf 'fixed\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt"
git -C "$WT" push -q origin tkt-529
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$NEW" >/dev/null
record_test_round 1 "$NEW"
printf 'UNRELATED-CONTENT\n' >"$CDIR/run/switchyard-529-findings-r1.md"
cp "$CDIR/run/switchyard-529-findings-r1.md" "$T/findings-refuse-copy.md"
printf 'pushed' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "findings-refuse exited 0"
rc=$?; [ "$rc" = "2" ] || fail "findings-refuse exited $rc, want 2"
grep -F -q "tkt-fix: refusing to overwrite $CDIR/run/switchyard-529-findings-r1.md: switchyard-529-findings-r1.md names are reserved for this ticket's own findings output; write hand-kept notes to switchyard-529-dispositions-r1.md instead" "$T/stderr" || fail "findings-refuse stderr missing refusal: $(cat "$T/stderr")"
cmp -s "$CDIR/run/switchyard-529-findings-r1.md" "$T/findings-refuse-copy.md" || fail "findings-refuse: existing file changed"

# findings-rerun: a destination the state recorded is rewritten.
setup_case findings-rerun
printf 'fixed\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt"
git -C "$WT" push -q origin tkt-529
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$NEW" >/dev/null
printf 'P1 STALE\n' >"$CDIR/run/switchyard-529-findings-r1.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/run/switchyard-529-findings-r1.md" >/dev/null
bash "$TKT_STATE" "$S" journal "findings write $CDIR/run/switchyard-529-findings-r1.md" >/dev/null
record_test_round 1 "$NEW"
printf 'pushed' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "findings-rerun exited $?: $(cat "$T/stderr")"
grep -q "no open findings" "$CDIR/run/switchyard-529-findings-r1.md" || fail "findings-rerun: file not rewritten"
grep -q "STALE" "$CDIR/run/switchyard-529-findings-r1.md" && fail "findings-rerun: stale content remains"

# F1/F2/F3 run the real bin/tkt-job behind a logging wrapper, with a stub
# delegate that really commits in the worktree and mints delegate records,
# so the ahead-recovery path dispatches through tkt-job's head-drift guard
# instead of stopping at RECOVER. The PR head tracks origin/tkt-529 (stale
# until the push lands), and the fix brief comes from a temp-HOME copy of
# the real fix.md. These blocks sit last so the wrapper cannot leak into
# the stub-based cases above.
setup_ahead_dispatch() {
  setup_case "$1"
  printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
  mkdir -p "$T/home/.agents/skills/review-loop/briefs"
  cp "$SCRIPT_DIR/../skills/review-loop/briefs/fix.md" "$T/home/.agents/skills/review-loop/briefs/fix.md" || fail "copy fix brief"
  bash "$TKT_STATE" "$S" set workflow_doc "docs/workflow.md" >/dev/null || fail "set workflow_doc"
  mkdir -p "$T/no-system-jobs"
  export JOB_RECORD_SYSTEM_DIR="$T/no-system-jobs"
  cat >"$T/bin/tkt-job" <<EOF
#!/usr/bin/env bash
printf 'job|%s|fix-dispatch=%s\n' "\$*" "\${TKT_FIX_DISPATCH:-unset}" >>"$T/calls.log"
exec "$REAL_BIN/tkt-job" "\$@"
EOF
  chmod +x "$T/bin/tkt-job"
  printf 'ask' >"$T/delegate-mode"
  printf '0' >"$T/dcounter"
  cat >"$T/bin/delegate" <<EOF
#!/usr/bin/env bash
set -uo pipefail
jobsdir="\${DELEGATE_JOBS_DIR:-\${TMPDIR:-/tmp}/delegate-jobs}"
mode="\$(cat "$T/delegate-mode")"
cmd="\${1:-}"; shift || true
mint_record() {
  if [ "\$5" = "1" ]; then comms="[\"\$4\"]"; else comms="[]"; fi
  jq -n --arg status "\$1" --arg text "\$2" --arg hb "\$3" --arg ha "\$4" --argjson comms "\$comms" --arg resumed "\$7" --arg cwd "\$cwd" \
    '({status: \$status, result: {status: \$status, text: \$text, gateResult: {passed: true, command: "true", exitCode: 0, outputTail: "ok", outputPath: "/tmp/g.log", startedAtMs: 1700000000000, durationMs: 0}, changeSet: {headBefore: \$hb, headAfter: \$ha, newCommits: \$comms, uncommittedFiles: [], filesChanged: [], diffstat: "", dirtyAfter: false}, concerns: null}, supervisorPid: 1, startedAtMs: 1700000000000, endedAtMs: 1700000001000, caller: "test", callerPid: 1, callerCommand: "test", callerCwd: \$cwd, resume: {model: "test-model", backend: "test", cwd: \$cwd, sessionId: "test-session", gate: "true", toolIdleMs: 7200000, idleMs: null, wallMs: null, addDirs: []}} + (if \$resumed == "" then {} else {resumedFrom: \$resumed} end))' \
    >"\$jobsdir/\$6.json" || exit 1
}
commit_fix() {
  printf 'fixed-%s\n' "\$2" >"\$1/fix.txt"
  git -C "\$1" add fix.txt
  git -C "\$1" -c user.email=t@t -c user.name=t commit -qm "fix: fix.txt"
  git -C "\$1" rev-parse HEAD
}
case "\$cmd" in
  run)
    cwd=""; prompt=""
    while [ \$# -gt 0 ]; do
      case "\$1" in
        --cwd) cwd="\$2"; shift 2 ;;
        --prompt-file) prompt="\$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    n="\$((\$(cat "$T/dcounter") + 1))"
    printf '%s' "\$n" >"$T/dcounter"
    id="stub-\$n"
    printf 'delegate|run|new=%s|cwd=%s|prompt=%s\n' "\$id" "\$cwd" "\$prompt" >>"$T/calls.log"
    printf '%s' "\$cwd" >"$T/dcwd"
    mkdir -p "\$jobsdir"
    head_before="\$(git -C "\$cwd" rev-parse HEAD)"
    head="\$(commit_fix "\$cwd" "\$n")"
    if [ "\$mode" = "ask" ]; then mint_record NEEDS_CONTEXT "which design rules the retry?" "\$head_before" "\$head" 1 "\$id" ""
    else mint_record DONE "\$(printf 'done\nSTATUS: DONE')" "\$head_before" "\$head" 1 "\$id" ""; fi
    printf '%s\n' "\$id"
    ;;
  resume)
    from="\${1:-}"; shift || true
    prompt=""
    while [ \$# -gt 0 ]; do
      case "\$1" in
        --prompt-file) prompt="\$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    n="\$((\$(cat "$T/dcounter") + 1))"
    printf '%s' "\$n" >"$T/dcounter"
    id="stub-\$n"
    printf 'delegate|resume|from=%s|new=%s|prompt=%s\n' "\$from" "\$id" "\$prompt" >>"$T/calls.log"
    mkdir -p "\$jobsdir"
    cwd="\$(cat "$T/dcwd")"
    head_before="\$(git -C "\$cwd" rev-parse HEAD)"
    if [ "\$mode" = "ask" ]; then mint_record NEEDS_CONTEXT "which design rules the retry?" "\$head_before" "\$head_before" 0 "\$id" "\$from"
    else mint_record DONE "\$(printf 'done\nSTATUS: DONE')" "\$head_before" "\$head_before" 0 "\$id" "\$from"; fi
    printf '%s\n' "\$id"
    ;;
  model-check) ;;
  watch)
    printf 'watch|%s\n' "\$*" >>"$T/calls.log"
    ;;
  *)
    echo "stub delegate: unknown \$cmd" >&2
    exit 2
    ;;
esac
EOF
  chmod +x "$T/bin/delegate"
}

# F1 (P1). A fix job commits, then ends on ASK. The next
# tkt-fix --resume <id> --prompt <file> dispatches through the real tkt-job:
# the fake delegate sees the resume, and the run reaches push/verify with
# no head drift; the push carries the recovered commit.
if want F1; then
setup_ahead_dispatch f1
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "F1 call 1 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "F1 call 1 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ASK id=stub-1" || fail "F1 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "1" ] || fail "F1 fixopen not 1 after ASK"
RECHEAD="$(git -C "$WT" rev-parse HEAD)"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.head)" = "$RECHEAD" ] || fail "F1 aborted round head was not recorded"
[ "$(bash "$TKT_STATE" "$S" get fix_round.1.start)" = "$OLD" ] || fail "F1 aborted round start was not recorded"
[ -r "$(bash "$TKT_STATE" "$S" get fix_round.1.findings)" ] || fail "F1 aborted round findings were not recorded"
printf 'P1 replacement input\n' >"$CDIR/replacement-findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/replacement-findings.md" >/dev/null
printf 'done' >"$T/delegate-mode"
printf 'resume brief\n' >"$CDIR/prompt.md"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --resume stub-1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "F1 resume exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$RECHEAD" || fail "F1 bad verdict: $(head -n 1 <<<"$out")"
grep -q "delegate|resume|from=stub-1" "$T/calls.log" || fail "F1 delegate saw no resume of stub-1: $(cat "$T/calls.log")"
grep -Fq 'P1 heading from review' "$T/verify-input-1.md" || fail "F1 verify lost aborted round findings"
grep -Fq 'P1 replacement input' "$T/verify-input-1.md" || fail "F1 verify lost current findings input"
grep -Fq 'raised in review round 0' "$T/verify-input-1.md" || fail "F1 verify did not label the aborted round findings"
grep -qi "head drift" <<<"$out" && fail "F1 verdict names head drift"
grep -qi "head drift" "$T/stderr" && fail "F1 stderr names head drift: $(cat "$T/stderr")"
grep -q "UNKNOWN" <<<"$out" && fail "F1 verdict is UNKNOWN"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$RECHEAD" ] || fail "F1 push did not carry the recovered commit"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$RECHEAD" ] || fail "F1 head not the worktree HEAD"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "F1 round not 1"
fi

# F2 (P1). The same recovery, but a fresh call (no --resume) after the ASK
# closed fix1 dispatches fix2 through the real tkt-job and verifies.
if want F2; then
setup_ahead_dispatch f2
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "F2 call 1 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "F2 call 1 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ASK id=stub-1" || fail "F2 bad verdict: $(head -n 1 <<<"$out")"
printf 'done' >"$T/delegate-mode"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "F2 call 2 exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=" || fail "F2 bad verdict: $(head -n 1 <<<"$out")"
grep -q "job|.*--slot fix2" "$T/calls.log" || fail "F2 call 2 did not dispatch fix2: $(cat "$T/calls.log")"
grep -q "delegate|run|" "$T/calls.log" || fail "F2 delegate saw no run"
grep -q "delegate|resume|" "$T/calls.log" && fail "F2 call 2 resumed"
grep -qi "head drift" <<<"$out" && fail "F2 verdict names head drift"
grep -qi "head drift" "$T/stderr" && fail "F2 stderr names head drift: $(cat "$T/stderr")"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "F2 push did not land"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$(git -C "$WT" rev-parse HEAD)" ] || fail "F2 head not the worktree HEAD"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "F2 round not 1"
fi

# F3 (P2). A fix job commits and ends on ASK, then an extra outside commit
# lands on top. The next call exits DRIFT and dispatches nothing: the
# worktree HEAD no longer equals the job record's headAfter.
if want F3; then
setup_ahead_dispatch f3
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "F3 call 1 exited 0"
rc=$?; [ "$rc" = "1" ] || fail "F3 call 1 exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix ASK id=stub-1" || fail "F3 bad verdict: $(head -n 1 <<<"$out")"
printf 'outside\n' >"$WT/evil.txt"
git -C "$WT" add evil.txt
git -C "$WT" commit -qm "outside: evil.txt"
OUTHEAD="$(git -C "$WT" rev-parse HEAD)"
printf 'done' >"$T/delegate-mode"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "F3 call 2 exited 0"
rc=$?; [ "$rc" = "3" ] || fail "F3 call 2 exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "F3 bad verdict: $(head -n 1 <<<"$out")"
grep -q "worktree HEAD=$OUTHEAD" <<<"$out" || fail "F3 worktree sha missing from DRIFT digest"
grep -q "delegate|" "$T/calls.log" && fail "F3 dispatched a job"
grep -q "job|" "$T/calls.log" && fail "F3 dispatched a job"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "F3 head moved"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "1" ] || fail "F3 fixopen changed"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$OLD" ] || fail "F3 pushed"
fi

# F4 (P1). RECOVER followed by the instructed resume dispatches through the
# real tkt-job: the first call carries the state head to the worktree HEAD
# and stops at RECOVER; the resume then reaches FIX-OK with no DRIFT and
# no head drift, and the push carries the recovered commit.
if want F4; then
setup_ahead_dispatch f4
printf 'fix work\n' >"$WT/fix.txt"
git -C "$WT" add fix.txt
git -C "$WT" commit -qm "fix: fix.txt"
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$NEW"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "F4 call 1 exited 0"
rc=$?; [ "$rc" = "3" ] || fail "F4 call 1 exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix RECOVER" || fail "F4 bad verdict: $(head -n 1 <<<"$out")"
grep -q "job=j1" <<<"$out" || fail "F4 job id missing from RECOVER digest"
grep -q "slot=fix1" <<<"$out" || fail "F4 slot missing from RECOVER digest"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "F4 head not carried to the worktree HEAD"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "1" ] || fail "F4 fixopen changed"
printf 'done' >"$T/delegate-mode"
printf 'resume brief\n' >"$CDIR/prompt.md"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --resume j1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "F4 resume exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "F4 bad verdict: $(head -n 1 <<<"$out")"
grep -q "DRIFT" <<<"$out" && fail "F4 verdict names DRIFT"
grep -qi "head drift" <<<"$out" && fail "F4 verdict names head drift"
grep -qi "head drift" "$T/stderr" && fail "F4 stderr names head drift: $(cat "$T/stderr")"
grep -q "job|.*--slot fix1.*--resume j1" "$T/calls.log" || fail "F4 resume did not dispatch fix1 through tkt-job: $(cat "$T/calls.log")"
grep -q "delegate|resume|from=j1" "$T/calls.log" || fail "F4 delegate saw no resume of j1: $(cat "$T/calls.log")"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$NEW" ] || fail "F4 push did not carry the recovered commit"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "F4 head not the worktree HEAD"
[ "$(bash "$TKT_STATE" "$S" get round)" = "1" ] || fail "F4 round not 1"
fi

# G. A closed fix job's clean, unpublished commit is gated before it is pushed,
# then the same call continues through the scoped verify without dispatching a
# new fix job.
if want G; then
setup_case g
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
printf 'stalled' >"$T/jobmode"
first_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || first_rc=$?
[ "$first_rc" = "1" ] || fail "G first call exited $first_rc, want 1: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix NEEDS_CONTEXT id=j1" || fail "G first call bad verdict: $(head -n 1 <<<"$out")"
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$NEW"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "G recovery exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "G recovery bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$NEW" ] || fail "G recovery did not push the stalled commit"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW" ] || fail "G recovery did not store the pushed head"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = "0" ] || fail "G recovery left fixopen set"
grep -q "job|" "$T/calls.log" && fail "G recovery dispatched a new fix job"
grep -q "review-pr|run 7" "$T/calls.log" || fail "G recovery did not verify"
grep -q "tkt-fix: pushed unpushed fix job head $OLD -> $NEW" "$T/stderr" || fail "G recovery stderr missing old and new heads: $(cat "$T/stderr")"
fi

# G5. Closed-slot recovery maps a bare scripts/check gate before pushing,
# then the next --resume invocation dispatches the fix job without re-gating
# the recovered head (fiber#5228 re-gated the same red head on every rerun).
if want G5; then
setup_case g5
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
mkdir -p "$WT/scripts"
export CHECK_ARGS="$T/check-args"
cat >"$WT/scripts/check" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CHECK_ARGS"
[[ " $* " == *' --rules-by-path '* ]]
EOF
chmod +x "$WT/scripts/check"
git -C "$WT" add scripts/check
git -C "$WT" -c user.email=t@t -c user.name=t commit -qm 'test: add check gate stub'
git -C "$WT" push -q origin HEAD:tkt-529
OLD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$OLD" >/dev/null
bash "$TKT_STATE" "$S" set reviewed "$OLD" >/dev/null
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`
- `scripts/check`

## Gate

scripts/check
EOF
bash "$TKT_STATE" "$S" set gate.script scripts/check >/dev/null
cat >"$T/bin/file-claim" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$T/bin/file-claim"
printf 'stalled' >"$T/jobmode"
first_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || first_rc=$?
[ "$first_rc" = "1" ] || fail "G5 first call exited $first_rc, want 1: $(head -n 1 <<<"$out")"
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$NEW"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "G5 recovery exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "G5 recovery did not verify: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$NEW" ] || fail "G5 recovery did not push"
grep -Fxq -- '--rules-by-path' "$T/check-args" || fail "G5 recovery gate omitted --rules-by-path: $(cat "$T/check-args")"
grep -q '^job|' "$T/calls.log" && fail "G5 recovery dispatched a fix job"
printf 'fresh round context\n' >"$CDIR/prompt.md"
printf 'done' >"$T/jobmode"
: >"$T/calls.log"
rm -f "$T/check-args"
out="$(bash "$TKT" "$S" --verify --findings "$CDIR/findings.md" --resume j1 --prompt "$CDIR/prompt.md" 2>"$T/stderr")" || fail "G5 next fix invocation exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
grep -q 'job|.*--resume j1' "$T/calls.log" || fail "G5 next invocation did not dispatch the fix job: $(cat "$T/calls.log")"
[ ! -s "$T/check-args" ] || fail "G5 next invocation re-gated the recovered head: $(cat "$T/check-args")"
fi

# G2. A failed gate on a closed job's unpublished commit exits with the gate
# verdict and leaves the remote branch untouched.
if want G2; then
setup_case g2
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
printf 'stalled' >"$T/jobmode"
first_rc=0; bash "$TKT" "$S" --verify >/dev/null 2>"$T/stderr" || first_rc=$?
[ "$first_rc" = "1" ] || fail "G2 first call exited $first_rc, want 1"
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$NEW"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`false`
EOF
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "G2 recovery exited 0"
rc=$?; [ "$rc" = "1" ] || fail "G2 recovery exited $rc, want 1"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FAIL rc=1" || fail "G2 bad gate verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$OLD" ] || fail "G2 pushed after a failed gate"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "G2 moved state head after a failed gate"
[ "$(git -C "$WT" rev-parse HEAD)" = "$NEW" ] || fail "G2 moved the worktree head"
grep -q "job|" "$T/calls.log" && fail "G2 dispatched a new fix job"
grep -q "review-pr|" "$T/calls.log" && fail "G2 verified after the failed gate"
fi

# G3. An unpublished commit with a dirty worktree still exits DRIFT.
if want G3; then
setup_case g3
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
printf 'stalled' >"$T/jobmode"
first_rc=0; bash "$TKT" "$S" --verify >/dev/null 2>"$T/stderr" || first_rc=$?
[ "$first_rc" = "1" ] || fail "G3 first call exited $first_rc, want 1"
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
NEW="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$NEW"
printf 'untracked\n' >"$WT/untracked.txt"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "G3 recovery exited 0"
rc=$?; [ "$rc" = "3" ] || fail "G3 recovery exited $rc, want 3"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "G3 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$OLD" ] || fail "G3 pushed a dirty worktree"
grep -q "job|" "$T/calls.log" && fail "G3 dispatched a new fix job"
fi

# G4. An unpublished commit that does not descend from the PR head still exits DRIFT.
if want G4; then
setup_case g4
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
printf 'stalled' >"$T/jobmode"
first_rc=0; bash "$TKT" "$S" --verify >/dev/null 2>"$T/stderr" || first_rc=$?
[ "$first_rc" = "1" ] || fail "G4 first call exited $first_rc, want 1"
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null
STALLED_HEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null
write_job_record j1 "$OLD" "$STALLED_HEAD"
git -C "$WT" push -q origin tkt-529
PRHEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" reset -q --hard "$OLD"
printf 'sibling\n' >"$WT/sibling.txt"
git -C "$WT" add sibling.txt
git -C "$WT" commit -qm "outside: sibling"
: >"$T/calls.log"
recovery_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || recovery_rc=$?
[ "$recovery_rc" = "3" ] || fail "G4 recovery exited $recovery_rc, want 3: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix DRIFT" || fail "G4 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse "origin/tkt-529")" = "$PRHEAD" ] || fail "G4 pushed a non-fast-forward worktree"
grep -q "job|" "$T/calls.log" && fail "G4 dispatched a new fix job"
fi
# 10k. No open PR with job.lane set names the lane resume command.
setup_case prepr-lane
drop_state_key pr
drop_state_key head
bash "$TKT_STATE" "$S" set job.lane lane-job-1 >/dev/null || fail "prepr-lane: set job.lane"
printf '[]' >"$T/prlist"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "prepr-lane exited 0"
rc=$?; [ "$rc" = "2" ] || fail "prepr-lane exited $rc, want 2"
grep -q 'PRECONDITION missing=pr: no open PR for branch tkt-529 in switchyard' "$T/stderr" || fail "prepr-lane first line missing: $(cat "$T/stderr")"
grep -F -q "tkt-fix: a lane blocked before its PR resumes with: tkt-job $S --slot lane --resume lane-job-1 --prompt <answer file> --gate-from-plan --expect-commits; then tkt-build $S --from gate" "$T/stderr" || fail "prepr-lane resume line missing: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "prepr-lane dispatched a job"

# 10l. No open PR without job.lane names --from lane.
setup_case prepr-nolane
drop_state_key pr
drop_state_key head
printf '[]' >"$T/prlist"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "prepr-nolane exited 0"
rc=$?; [ "$rc" = "2" ] || fail "prepr-nolane exited $rc, want 2"
grep -q 'PRECONDITION missing=pr: no open PR for branch tkt-529 in switchyard' "$T/stderr" || fail "prepr-nolane first line missing: $(cat "$T/stderr")"
grep -F -q "tkt-build $S --from lane" "$T/stderr" || fail "prepr-nolane lane line missing: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "prepr-nolane dispatched a job"

# --since supplies the reviewed head when reviews ran outside tkt-build.
setup_case since-missing-reviewed
drop_state_key reviewed
out="$(bash "$TKT" "$S" --verify --since "${OLD:0:8}" 2>"$T/stderr")" || fail "since-missing-reviewed exited $?: $(cat "$T/stderr")"
NEW="$(git -C "$WT" rev-parse HEAD)"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "since-missing-reviewed bad verdict: $(head -n 1 <<<"$out")"
grep -F -q "review-pr|run 7 --repo switchyard --cwd $WT --head $NEW --model verify-model --verify $CDIR/run/switchyard-529-findings-history-r1.md --since $OLD" "$T/calls.log" || fail "since-missing-reviewed did not pass the full since sha: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get reviewed)" = "$NEW" ] || fail "since-missing-reviewed did not update reviewed after FIX-OK"

# Without either source for the reviewed head, fail with a useful instruction.
setup_case since-missing
drop_state_key reviewed
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" && fail "since-missing exited 0"
rc=$?; [ "$rc" = "2" ] || fail "since-missing exited $rc, want 2"
grep -F -q 'tkt-fix: missing key: reviewed; pass --since <sha of the head the reviews covered>' "$T/stderr" || fail "since-missing message missing: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "since-missing dispatched a job"

# An explicit since must agree with an existing reviewed commit.
setup_case since-mismatch
printf 'other\n' >"$WT/other.txt"
git -C "$WT" add other.txt
git -C "$WT" commit -qm 'outside: another commit'
OTHER="$(git -C "$WT" rev-parse HEAD)"
out="$(bash "$TKT" "$S" --verify --since "$OTHER" 2>"$T/stderr")" && fail "since-mismatch exited 0"
rc=$?; [ "$rc" = "2" ] || fail "since-mismatch exited $rc, want 2"
grep -F -q "$OLD" "$T/stderr" || fail "since-mismatch message omitted reviewed sha $OLD: $(cat "$T/stderr")"
grep -F -q "$OTHER" "$T/stderr" || fail "since-mismatch message omitted --since sha $OTHER: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "since-mismatch dispatched a job"

# The matching explicit since proceeds and scopes the verify to that commit.
setup_case since-matching
out="$(bash "$TKT" "$S" --verify --since "$OLD" 2>"$T/stderr")" || fail "since-matching exited $?: $(cat "$T/stderr")"
NEW="$(git -C "$WT" rev-parse HEAD)"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$NEW" || fail "since-matching bad verdict: $(head -n 1 <<<"$out")"
grep -F -q -- "--since $OLD" "$T/calls.log" || fail "since-matching did not pass --since $OLD: $(cat "$T/calls.log")"

# A removed --no-verify flag is an argument error.
setup_case removed-flag-usage
run_rc=0; bash "$TKT" "$S" --no-verify >"$T/removed-flag.out" 2>"$T/stderr" || run_rc=$?
[ "$run_rc" = 2 ] || fail "removed --no-verify exited $run_rc, want usage exit 2"
grep -Fq 'usage: tkt-fix ' "$T/stderr" || fail "removed --no-verify did not print usage: $(cat "$T/stderr")"
run_rc=0; bash "$TKT" "$S" --collect-fix j1 >"$T/missing-verify.out" 2>"$T/stderr" || run_rc=$?
[ "$run_rc" -eq 2 ] || fail "--collect-fix without --verify exited $run_rc, want usage exit 2"
grep -Fq 'usage: tkt-fix ' "$T/stderr" || fail "--collect-fix without --verify did not print usage: $(cat "$T/stderr")"

# Reject an unresolvable commit before dispatching a fix job.
setup_case since-invalid
out="$(bash "$TKT" "$S" --verify --since not-a-commit 2>"$T/stderr")" && fail "since-invalid exited 0"
rc=$?; [ "$rc" = "2" ] || fail "since-invalid exited $rc, want 2"
grep -F -q 'tkt-fix: --since does not resolve to a commit in worktree: not-a-commit' "$T/stderr" || fail "since-invalid message missing: $(cat "$T/stderr")"
grep -q '^job|' "$T/calls.log" && fail "since-invalid dispatched a job"

# K1: the #4598 three-slot chain proves ownership on the open-slot path,
# including a no-op final job, then reports RECOVER with the carried head.
if want K1; then
setup_case K1
fixture_commit fix.txt "first fix" "fix: first"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second fix" "fix: second"
A2="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set fixopen 3 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 k1a >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 k1b >/dev/null
bash "$TKT_STATE" "$S" set job.fix3 k1c >/dev/null
write_job_record k1a "$OLD" "$A1"
write_job_record k1b "$A1" "$A2"
write_job_record k1c "$A2" "$A2"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "K1 exited $run_rc, want RECOVER 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix RECOVER' || fail "K1 bad verdict: $(head -n 1 <<<"$out")"
grep -q 'job=k1a' <<<"$out" || fail "K1 missing job digest: $out"
grep -q 'slot=fix1' <<<"$out" || fail "K1 missing slot digest: $out"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A2" ] || fail "K1 state head did not advance"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "K1 pushed"
fi

# K2: a no-op job cannot claim a hand commit, at round 0 or under ROUND-LIMIT.
if want K2; then
setup_case K2
fixture_commit fix.txt "hand commit" "outside: hand commit"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 k2a >/dev/null
write_job_record k2a "$A" "$A"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "K2 round 0 exited $run_rc, want DRIFT 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix DRIFT' || fail "K2 round 0 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "K2 round 0 changed state head"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "K2 round 0 pushed"

setup_case K2-round2
fixture_commit fix.txt "hand commit" "outside: hand commit"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set round 2 >/dev/null
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 k2b >/dev/null
write_job_record k2b "$A" "$A"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "1" ] || fail "K2 round 2 exited $run_rc, want ROUND-LIMIT 1: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix ROUND-LIMIT round=2' || fail "K2 round 2 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD" ] || fail "K2 round 2 changed state head"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "K2 round 2 pushed"
fi

# K3: a hand commit between two recorded jobs leaves a gap in ownership.
if want K3; then
setup_case K3
fixture_commit fix.txt "first fix" "fix: first"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit outside.txt "hand commit" "outside: gap"
A2="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second fix" "fix: second"
A3="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set fixslot 2 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 k3a >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 k3b >/dev/null
write_job_record k3a "$OLD" "$A1"
write_job_record k3b "$A2" "$A3"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "K3 exited $run_rc, want DRIFT 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix DRIFT' || fail "K3 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "K3 pushed"
fi

# K4: a declared slot with no record breaks the chain even if older and newer
# records otherwise point toward the worktree head.
if want K4; then
setup_case K4
fixture_commit fix.txt "first fix" "fix: first"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit outside.txt "middle hand commit" "outside: middle"
A2="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "third fix" "fix: third"
A3="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set fixslot 3 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 k4a >/dev/null
bash "$TKT_STATE" "$S" set job.fix2 k4missing >/dev/null
bash "$TKT_STATE" "$S" set job.fix3 k4c >/dev/null
write_job_record k4a "$OLD" "$A1"
write_job_record k4c "$A2" "$A3"
rm -f "$TMPDIR/delegate-jobs/k4missing.json"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "K4 exited $run_rc, want DRIFT 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix DRIFT' || fail "K4 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "K4 pushed"
fi

# K5: a resume within fix1 follows resumedFrom and proves its predecessor.
if want K5; then
setup_case K5
fixture_commit fix.txt "first fix" "fix: first"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "resumed fix" "fix: resumed"
A2="$(git -C "$WT" rev-parse HEAD)"
write_job_record k5a "$OLD" "$A1"
j1_record="$TMPDIR/delegate-jobs/k5a.json"
jq '. + {supersededBy:"k5b"}' "$j1_record" >"$j1_record.tmp" && mv "$j1_record.tmp" "$j1_record" || fail "K5 supersededBy write"
write_job_record k5b "$A1" "$A2" k5a
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 k5b >/dev/null
record_test_round 1 "$A2"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || fail "K5 exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$A2" || fail "K5 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$A2" ] || fail "K5 did not push the recovered chain"
fi

# K6: the open-slot stored-head == actual shortcut still needs a full chain.
if want K6; then
setup_case K6
fixture_commit fix.txt "hand commit" "outside: hand commit"
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head "$A" >/dev/null
bash "$TKT_STATE" "$S" set fixopen 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 k6a >/dev/null
write_job_record k6a "$A" "$A"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "K6 exited $run_rc, want DRIFT 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix DRIFT' || fail "K6 bad verdict: $(head -n 1 <<<"$out")"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$A" ] || fail "K6 changed state head"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "K6 pushed"
fi

# K7: a resumedFrom cycle is rejected without hanging.
if want K7; then
setup_case K7
fixture_commit fix.txt "first commit" "fix: first"
A1="$(git -C "$WT" rev-parse HEAD)"
fixture_commit fix.txt "second commit" "fix: second"
A2="$(git -C "$WT" rev-parse HEAD)"
write_job_record k7a "$A1" "$A1" k7b
write_job_record k7b "$A1" "$A2" k7a
bash "$TKT_STATE" "$S" set fixslot 1 >/dev/null
bash "$TKT_STATE" "$S" set job.fix1 k7b >/dev/null
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = "3" ] || fail "K7 exited $run_rc, want DRIFT 3: $(head -n 1 <<<"$out")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix DRIFT' || fail "K7 bad verdict: $(head -n 1 <<<"$out")"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$OLD" ] || fail "K7 pushed"
fi

# A grant advances the state before the fix slot is selected; collection must
# use that same slot and the current review's findings.
if want roundgrant-dispatch-collect-slot; then
setup_case roundgrant-dispatch-collect-slot
bash "$TKT_STATE" "$S" set round 2 >/dev/null
printf 'P1 obsolete review finding\n' >"$CDIR/old-findings.md"
printf 'P1 latest review finding\n' >"$CDIR/latest-findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/latest-findings.md" >/dev/null
write_ruling_comment 947 'grants: round 3'
run_wrapper_death roundgrant-dispatch-collect-slot --ruling 947
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-dispatch-collect-slot did not advance round at dispatch"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 4 ] || fail "roundgrant-dispatch-collect-slot did not leave fix4 open"
[ "$(bash "$TKT_STATE" "$S" get job.fix4)" = j1 ] || fail "roundgrant-dispatch-collect-slot did not store the job in fix4"
expect_slot fix4
grep -Fq 'P1 latest review finding' "$T/job-findings.md" || fail "roundgrant-dispatch-collect-slot brief omitted latest findings: $(cat "$T/job-findings.md")"
! grep -Fq 'P1 obsolete review finding' "$T/job-findings.md" || fail "roundgrant-dispatch-collect-slot brief included obsolete findings: $(cat "$T/job-findings.md")"
head_after="$(git -C "$WT" rev-parse HEAD)"
write_refused_gate_job_record j1 "$OLD" "$head_after" 75 true
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "roundgrant-dispatch-collect-slot collect exited $run_rc: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "roundgrant-dispatch-collect-slot collect did not finish FIX-OK: $out"
grep -q '^job|.*--slot fix4 --expect-commits' "$T/calls.log" || fail "roundgrant-dispatch-collect-slot collected a different slot: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-dispatch-collect-slot counted the granted round twice"
fi

# Round grants buy one counted fix round, and retries reuse the same slot token.
if want roundgrant-one; then
setup_case roundgrant-one
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 920 'grants: round 3'
out="$(bash "$TKT" "$S" --verify --ruling 920 2>"$T/stderr")" || fail "roundgrant-one exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "roundgrant-one did not finish FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-one did not count round 3"
[ "$(bash "$TKT_STATE" "$S" get grant.3)" = '920 https://github.com/switchyard/switchyard/issues/529#issuecomment-920' ] || fail "roundgrant-one did not store grant.3"
grep -Fq 'ruling https://github.com/switchyard/switchyard/issues/529#issuecomment-920 grants round 3' "$CDIR/tkt.journal" || fail "roundgrant-one journal omitted grant"
grep -Fq 'Recorded round grant: https://github.com/switchyard/switchyard/issues/529#issuecomment-920 (round 3)' <<<"$out" || fail "roundgrant-one output omitted the state-backed grant note"
! grep -Fq 'add this line to the PR body' <<<"$out" || fail "roundgrant-one output still tells the user to edit the PR body"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 920 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "roundgrant-one reuse exited $run_rc, want 2: $out"
grep -Fq 'TKT tkt-fix RULING-REFUSED reason=reused comment=920' <<<"$out" || fail "roundgrant-one reuse was not refused: $out"
! grep -q '^job|' "$T/calls.log" || fail "roundgrant-one reuse dispatched a fix job"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 0 ] || fail "roundgrant-one next call exited $run_rc, want adoption: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK reviewed=' || fail "roundgrant-one next call did not adopt its FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-one adoption opened a round"
! grep -q '^job|' "$T/calls.log" || fail "roundgrant-one next call dispatched a fix job"
fi

# A grant lets recovery pass its gate but is spent only by a fix dispatch.
if want roundgrant-closed-recovery; then
setup_case roundgrant-closed-recovery
set_closed_round 2
fixture_commit fix.txt 'round two granted recovery' 'fix: round two granted recovery'
A="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set job.fix2 j2 >/dev/null
write_job_record j2 "$OLD" "$A"
record_test_round 2 "$A"
write_ruling_comment 944 'grants: round 3'
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
out="$(bash "$TKT" "$S" --verify --ruling 944 2>"$T/stderr")" || fail "roundgrant-closed-recovery exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$A" || fail "roundgrant-closed-recovery did not verify: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "roundgrant-closed-recovery spent a round without dispatch"
[ -z "$(bash "$TKT_STATE" "$S" get grant.3 2>/dev/null || true)" ] || fail "roundgrant-closed-recovery consumed grant.3"
[ "$(git -C "$WT" rev-parse origin/tkt-529)" = "$A" ] || fail "roundgrant-closed-recovery did not push the owned commit"
! grep -q '^job|' "$T/calls.log" || fail "roundgrant-closed-recovery dispatched a fix job during recovery"
printf 'done' >"$T/jobmode"
: >"$T/calls.log"
out="$(bash "$TKT" "$S" --verify --ruling 944 --findings "$CDIR/findings.md" 2>"$T/stderr")" || fail "roundgrant-closed-recovery grant retry exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "roundgrant-closed-recovery grant retry did not finish: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-closed-recovery dispatched grant did not advance round 3"
[ "$(bash "$TKT_STATE" "$S" get grant.3)" != '' ] || fail "roundgrant-closed-recovery dispatch did not record grant.3"
[ "$(bash "$TKT_STATE" "$S" get job.fix4)" = j1 ] || fail "roundgrant-closed-recovery grant did not dispatch fix4"
grep -q '^job|.*--slot fix4 ' "$T/calls.log" || fail "roundgrant-closed-recovery grant used the wrong slot: $(cat "$T/calls.log")"
fi

# An abnormal fix end does not count the grant's round, so the same grant retries.
if want roundgrant-retry; then
setup_case roundgrant-retry
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 921 'grants: round 3'
printf 'ask' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 921 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "roundgrant-retry first run exited $run_rc, want ASK: $out"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix ASK' || fail "roundgrant-retry first run did not stop abnormally: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "roundgrant-retry abnormal end counted a round"
[ "$(bash "$TKT_STATE" "$S" get grant.3)" != '' ] || fail "roundgrant-retry did not retain grant.3"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.4.grant)" ] || fail "roundgrant-retry retained the failed slot's grant marker"
printf 'done' >"$T/jobmode"
out="$(bash "$TKT" "$S" --verify --ruling 921 2>"$T/stderr")" || fail "roundgrant-retry second run exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "roundgrant-retry did not rerun FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-retry did not count round 3"
[ "$(grep -c ' grants round 3$' "$CDIR/tkt.journal")" = 1 ] || fail "roundgrant-retry repeated the grant journal entry"
fi

# A granted job in fix4 whose collect finds no open slot: its id names the slot.
if want roundgrant-collect-shifted-slot; then
setup_case roundgrant-collect-shifted-slot
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 949 'grants: round 3'
run_wrapper_death roundgrant-collect-shifted-slot --ruling 949
[ "$(bash "$TKT_STATE" "$S" get job.fix4)" = j1 ] || fail "roundgrant-collect-shifted-slot did not store j1 in fix4"
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null || fail "roundgrant-collect-shifted-slot could not clear fixopen"
git -C "$WT" reset --hard "$OLD" >/dev/null || fail "roundgrant-collect-shifted-slot could not drop the job's commits"
write_refused_gate_job_record j1 "$OLD" "$OLD" 0 false
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || run_rc=$?
! grep -q 'is not the job of open slot' "$T/stderr" || fail "roundgrant-collect-shifted-slot refused its own job: $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q '^TKT tkt-fix ' || fail "roundgrant-collect-shifted-slot did not reach a verdict: $out $(cat "$T/stderr")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-collect-shifted-slot changed the granted round"
fi

# The same collect still finds its slot after an abnormal end put round back.
if want roundgrant-collect-restored-round; then
setup_case roundgrant-collect-restored-round
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 947 'grants: round 3'
run_wrapper_death roundgrant-collect-restored-round --ruling 947
[ "$(bash "$TKT_STATE" "$S" get job.fix4)" = j1 ] || fail "roundgrant-collect-restored-round did not store j1 in fix4"
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null || fail "roundgrant-collect-restored-round could not clear fixopen"
bash "$TKT_STATE" "$S" set round 2 >/dev/null || fail "roundgrant-collect-restored-round could not restore round"
git -C "$WT" reset --hard "$OLD" >/dev/null || fail "roundgrant-collect-restored-round could not drop the job's commits"
write_refused_gate_job_record j1 "$OLD" "$OLD" 0 false
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || run_rc=$?
! grep -q 'is not the job of open slot' "$T/stderr" || fail "roundgrant-collect-restored-round refused its own job: $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q '^TKT tkt-fix ' || fail "roundgrant-collect-restored-round did not reach a verdict: $out $(cat "$T/stderr")"
fi

# A gate-failed granted slot whose round findings were discarded, in the state
# such a round left before DECISION-2575-1, is abandoned: the next run under
# the same grant closes it and dispatches fresh.
if want roundgrant-gate-fail-abandon; then
setup_case roundgrant-gate-fail-abandon
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 948 'grants: round 3'
run_wrapper_death roundgrant-gate-fail-abandon --ruling 948
[ "$(bash "$TKT_STATE" "$S" get job.fix4)" = j1 ] || fail "roundgrant-gate-fail-abandon did not store j1 in fix4"
# The state a gate-failed round left before DECISION-2575-1: round restored and the slot's grant marker dropped.
git -C "$WT" reset --hard "$OLD" >/dev/null || fail "roundgrant-gate-fail-abandon could not drop the job's commits"
bash "$TKT_STATE" "$S" set round 2 >/dev/null || fail "roundgrant-gate-fail-abandon could not restore round"
bash "$TKT_STATE" "$S" set fix_round.4.grant "" >/dev/null || fail "roundgrant-gate-fail-abandon could not clear the slot grant"
bash "$TKT_STATE" "$S" journal "tkt-job GATE-FAIL rc=1 gatelog=-" >/dev/null || fail "roundgrant-gate-fail-abandon journal verdict"
bash "$TKT_STATE" "$S" journal "fix round findings discard fix4" >/dev/null || fail "roundgrant-gate-fail-abandon journal discard"
bash "$TKT_STATE" "$S" set fix_round.4.findings "" >/dev/null || fail "roundgrant-gate-fail-abandon clear findings"
printf 'done' >"$T/jobmode"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 948 2>"$T/stderr")" || run_rc=$?
! grep -q 'RECOVER' <<<"$out" || fail "roundgrant-gate-fail-abandon offered recovery: $out"
! grep -q -- '--collect-fix' <<<"$out" || fail "roundgrant-gate-fail-abandon offered collect: $out"
[ "$run_rc" = 0 ] || fail "roundgrant-gate-fail-abandon exited $run_rc: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "roundgrant-gate-fail-abandon did not finish FIX-OK: $out"
grep -q '^job|.*--slot fix4 ' "$T/calls.log" || fail "roundgrant-gate-fail-abandon did not dispatch fresh in fix4: $(cat "$T/calls.log")"
grep -Fq 'abandoned slot fix4 job=j1' "$CDIR/tkt.journal" || fail "roundgrant-gate-fail-abandon did not journal the abandoned slot"
fi

# fiber#5875 (#2499): a granted fix4 ended GATE-FAIL with commits. That end
# closed fix4 (fixslot=4), restored round 2, cleared fix_round.4.grant and
# discarded the round findings; a role then hand-set them. The collect finds
# j1 in fix<fixslot> itself, because no tkt-job verdict names id=j1.
if want roundgrant-collect-gate-fail-fixslot; then
setup_case roundgrant-collect-gate-fail-fixslot
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 946 'grants: round 3'
run_wrapper_death roundgrant-collect-gate-fail-fixslot --ruling 946
[ "$(bash "$TKT_STATE" "$S" get job.fix4)" = j1 ] || fail "roundgrant-collect-gate-fail-fixslot did not store j1 in fix4"
GF_HEAD="$(git -C "$WT" rev-parse HEAD)"
[ "$GF_HEAD" != "$OLD" ] || fail "roundgrant-collect-gate-fail-fixslot job left no commits"
bash "$TKT_STATE" "$S" set round 2 >/dev/null || fail "roundgrant-collect-gate-fail-fixslot restore round"
bash "$TKT_STATE" "$S" set fixslot 4 >/dev/null || fail "roundgrant-collect-gate-fail-fixslot close fix4"
bash "$TKT_STATE" "$S" set fixopen 0 >/dev/null || fail "roundgrant-collect-gate-fail-fixslot clear fixopen"
bash "$TKT_STATE" "$S" set fix_round.4.grant "" >/dev/null || fail "roundgrant-collect-gate-fail-fixslot clear slot grant"
bash "$TKT_STATE" "$S" journal "tkt-job GATE-FAIL rc=1 gatelog=x" >/dev/null || fail "roundgrant-collect-gate-fail-fixslot journal verdict"
bash "$TKT_STATE" "$S" journal "fix round findings discard fix4" >/dev/null || fail "roundgrant-collect-gate-fail-fixslot journal discard"
bash "$TKT_STATE" "$S" journal "tkt-fix GATE-FAIL rc=1 gatelog=x" >/dev/null || fail "roundgrant-collect-gate-fail-fixslot journal fix verdict"
bash "$TKT_STATE" "$S" set fix_round.4.findings_pending "" >/dev/null || fail "roundgrant-collect-gate-fail-fixslot clear pending findings"
cp "$CDIR/findings.md" "$CDIR/run/round4-hand-findings.md"
bash "$TKT_STATE" "$S" set fix_round.4.findings "$CDIR/run/round4-hand-findings.md" >/dev/null || fail "roundgrant-collect-gate-fail-fixslot hand-set findings"
bash "$TKT_STATE" "$S" set fix_round.4.head "$GF_HEAD" >/dev/null || fail "roundgrant-collect-gate-fail-fixslot record head"
bash "$TKT_STATE" "$S" set head "$GF_HEAD" >/dev/null || fail "roundgrant-collect-gate-fail-fixslot record state head"
jq -n --arg before "$OLD" --arg after "$GF_HEAD" --arg cwd "$WT" \
  '{status:"DONE_WITH_CONCERNS",result:{status:"DONE_WITH_CONCERNS",text:"gate failed",gateResult:{command:"bash gate.sh",exitCode:1,passed:false,outputPath:"gate.log",outputTail:"test failed"},changeSet:{headBefore:$before,headAfter:$after,newCommits:[$after],uncommittedFiles:[],filesChanged:["fix.txt"],diffstat:"1 file changed",dirtyAfter:false},concerns:null},resume:{cwd:$cwd,gate:"bash gate.sh"}}' \
  >"$TMPDIR/delegate-jobs/j1.json" || fail "roundgrant-collect-gate-fail-fixslot write gate-failed record"
printf 'pass' >"$T/collect-gate-mode"
printf '%s' "$GF_HEAD" >"$T/collect-gate-head"
printf 'ORIGIN:%s:refs/heads/tkt-529' "$CDIR/origin.git" >"$T/prhead"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --collect-fix j1 2>"$T/stderr")" || run_rc=$?
rm -f "$T/collect-gate-mode"
! grep -q 'is not the job of open slot' "$T/stderr" || fail "roundgrant-collect-gate-fail-fixslot refused its own job: $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q '^TKT tkt-fix ' || fail "roundgrant-collect-gate-fail-fixslot did not reach a verdict: $out $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q "TKT tkt-fix FIX-OK reviewed=$GF_HEAD" || fail "roundgrant-collect-gate-fail-fixslot did not verify the job head: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-collect-gate-fail-fixslot did not count the granted round"
# The same slot is refused once a tkt-job verdict has named the job (collected).
bash "$TKT_STATE" "$S" set job.fix4 j1 >/dev/null
bash "$TKT_STATE" "$S" journal "tkt-job DONE id=j1 head=$GF_HEAD commits=1 gate=PASS" >/dev/null
run_rc=0; bash "$TKT" "$S" --verify --check --collect-fix j1 >"$T/collected.out" 2>"$T/stderr" || run_rc=$?
[ "$run_rc" = 2 ] || fail "roundgrant-collect-gate-fail-fixslot collected slot exited $run_rc, want 2: $(cat "$T/collected.out") $(cat "$T/stderr")"
grep -q 'is not the job of open slot' "$T/stderr" || fail "roundgrant-collect-gate-fail-fixslot accepted a collected slot: $(cat "$T/stderr")"
fi

# #2540: a granted dispatch that commits and gate-fails closes its slot: fixopen
# is restored, the abandonment is journaled and --verify-only gets past the
# open-slot check.
if want roundgrant-gate-fail-closes-slot; then
setup_case roundgrant-gate-fail-closes-slot
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 960 'grants: round 3'
printf 'gate-fail' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 960 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 1 ] || fail "roundgrant-gate-fail-closes-slot exited $run_rc, want 1: $out $(cat "$T/stderr")"
[ "$(git -C "$WT" rev-parse HEAD)" != "$OLD" ] || fail "roundgrant-gate-fail-closes-slot job left no commits"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 0 ] || fail "roundgrant-gate-fail-closes-slot left fixopen set"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-gate-fail-closes-slot did not count the gate-failed granted round (DECISION-2575-1)"
grep -Fq 'fix slot fix4 abandoned job=j1' "$CDIR/tkt.journal" || fail "roundgrant-gate-fail-closes-slot did not journal the abandoned slot: $(cat "$CDIR/tkt.journal")"
run_rc=0; out="$(bash "$TKT" "$S" --verify-only 2>"$T/stderr")" || run_rc=$?
! grep -Fq 'is still open' <<<"$out" || fail "roundgrant-gate-fail-closes-slot verify-only still refused on the open slot: $out"
fi

# #2487: a granted job interrupted without a gate failure (wrapper death) stays
# collectable in its shifted slot fix<round+1>, with fixopen still set.
if want roundgrant-collect-open-shifted-slot; then
setup_case roundgrant-collect-open-shifted-slot
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 961 'grants: round 3'
run_wrapper_death roundgrant-collect-open-shifted-slot --ruling 961
[ "$(bash "$TKT_STATE" "$S" get job.fix4)" = j1 ] || fail "roundgrant-collect-open-shifted-slot did not store j1 in fix4"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 4 ] || fail "roundgrant-collect-open-shifted-slot did not leave fixopen=4"
: >"$T/calls.log"
run_rc=0; out="$(bash "$TKT" "$S" --verify --check --collect-fix j1 2>"$T/stderr")" || run_rc=$?
! grep -q 'is not the job of open slot' "$T/stderr" || fail "roundgrant-collect-open-shifted-slot refused its own job: $(cat "$T/stderr")"
fi

# fiber#5875: fixopen=K left in an old state with the slot's findings discarded.
# --verify-only prints the repair, not a collect command, and RECOVER offers no collect.
if want roundgrant-stale-fixopen-discarded; then
setup_case roundgrant-stale-fixopen-discarded
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 962 'grants: round 3'
run_wrapper_death roundgrant-stale-fixopen-discarded --ruling 962
bash "$TKT_STATE" "$S" journal "fix round findings discard fix4" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.4.findings "" >/dev/null
bash "$TKT_STATE" "$S" set fix_round.4.grant "" >/dev/null
bash "$TKT_STATE" "$S" set round 2 >/dev/null
run_rc=0; out="$(bash "$TKT" "$S" --verify-only 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "roundgrant-stale-fixopen-discarded verify-only exited $run_rc, want 2: $out"
grep -Fq 'set fixopen 0' <<<"$out" || fail "roundgrant-stale-fixopen-discarded verify-only gave no repair: $out"
! grep -q -- '--collect-fix' <<<"$out" || fail "roundgrant-stale-fixopen-discarded verify-only offered collect: $out"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 962 2>"$T/stderr")" || run_rc=$?
! grep -q -- '--collect-fix' <<<"$out" || fail "roundgrant-stale-fixopen-discarded RECOVER offered collect: $out"
fi

# A tkt-job refusal (exit 2) dispatched no job, so it spends no part of the grant.
if want roundgrant-precondition-retry; then
setup_case roundgrant-precondition-retry
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 922 'grants: round 3'
printf 'precondition' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 922 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "roundgrant-precondition-retry first run exited $run_rc, want 2: $out"
grep -Fq 'PRECONDITION' <<<"$out" || fail "roundgrant-precondition-retry first run did not pass the refusal through: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "roundgrant-precondition-retry refusal kept the granted round"
[ -z "$(bash "$TKT_STATE" "$S" get fix_round.4.grant 2>/dev/null || true)" ] || fail "roundgrant-precondition-retry retained the refused slot's grant marker"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 0 ] || fail "roundgrant-precondition-retry left fixopen set after a refusal"
printf 'done' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 922 2>"$T/stderr")" || run_rc=$?
! grep -Fq 'RULING-REFUSED reason=reused' <<<"$out" || fail "roundgrant-precondition-retry retry was refused as reused: $out"
[ "$run_rc" = 0 ] || fail "roundgrant-precondition-retry retry exited $run_rc: $(head -n 1 <<<"$out") $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "roundgrant-precondition-retry retry did not finish FIX-OK: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-precondition-retry retry did not count round 3"
fi

# A job dispatched but not recorded (tkt-job exit 4) may still be running, so
# the grant stays spent and the slot stays open: no rollback, no close_slot.
if want roundgrant-dispatch-unrecorded; then
setup_case roundgrant-dispatch-unrecorded
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 923 'grants: round 3'
printf 'dispatch-unrecorded' >"$T/jobmode"
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 923 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" != 0 ] || fail "roundgrant-dispatch-unrecorded exited 0: $out"
grep -Fq 'DISPATCH-UNRECORDED' <<<"$out" || fail "roundgrant-dispatch-unrecorded did not pass the verdict through: $out $(cat "$T/stderr")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-dispatch-unrecorded did not keep the granted round 3: $(bash "$TKT_STATE" "$S" get round)"
[ "$(bash "$TKT_STATE" "$S" get fix_round.4.grant 2>/dev/null || true)" = 923 ] || fail "roundgrant-dispatch-unrecorded cleared the slot's grant marker"
[ "$(bash "$TKT_STATE" "$S" get fixopen)" = 4 ] || fail "roundgrant-dispatch-unrecorded did not keep fixopen set: $(bash "$TKT_STATE" "$S" get fixopen)"
fi

# A new grant for a round still open under its recorded grant is round-open, not reused;
# a comment id already in grant.1..round stays reused.
if want roundgrant-round-open; then
setup_case roundgrant-round-open
bash "$TKT_STATE" "$S" set round 3 >/dev/null
bash "$TKT_STATE" "$S" set grant.4 '935 https://github.com/switchyard/switchyard/issues/529#issuecomment-935' >/dev/null
write_ruling_comment 935 'grants: round 4' 529 OWNER '2026-11-13T00:00:01Z'
write_ruling_comment 936 'grants: round 4'
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 936 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "roundgrant-round-open exited $run_rc, want 2: $out $(cat "$T/stderr")"
grep -Fq 'TKT tkt-fix RULING-REFUSED reason=round-open comment=936' <<<"$out" || fail "roundgrant-round-open was not refused as round-open: $out"
grep -Fq 'round 4 is still open under grant.4 (935); resume the blocked fix job' <<<"$out" \
  || fail "roundgrant-round-open omitted its open-grant hint: $out"
! grep -q '^job|' "$T/calls.log" || fail "roundgrant-round-open dispatched a fix job"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-round-open changed round"
[ "$(bash "$TKT_STATE" "$S" get grant.4)" = '935 https://github.com/switchyard/switchyard/issues/529#issuecomment-935' ] || fail "roundgrant-round-open changed grant.4"

setup_case roundgrant-reused
bash "$TKT_STATE" "$S" set round 3 >/dev/null
bash "$TKT_STATE" "$S" set grant.3 '937 https://github.com/switchyard/switchyard/issues/529#issuecomment-937' >/dev/null
write_ruling_comment 937 'grants: round 4'
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 937 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "roundgrant-reused exited $run_rc, want 2: $out $(cat "$T/stderr")"
grep -Fq 'TKT tkt-fix RULING-REFUSED reason=reused comment=937' <<<"$out" || fail "roundgrant-reused was not refused as reused: $out"
grep -Fq 'grant comment 937 has already been consumed; post a new ruling comment' <<<"$out" || fail "roundgrant-reused did not explain that a new ruling comment is needed: $out"
! grep -Fq 'still open' <<<"$out" || fail "roundgrant-reused printed the round-open hint: $out"
! grep -q '^job|' "$T/calls.log" || fail "roundgrant-reused dispatched a fix job"
fi

# Grant refusals preserve the round and do not dispatch a job.
if want roundgrant-refusals; then
setup_case roundgrant-stale
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 930 'grants: round 3' 529 OWNER '2026-11-12T00:00:00Z'
expect_fix_grant_refused stale stale 930
grep -Fq 'post a new ruling comment with `grants: round 3`' <<<"$refused_out" || fail "roundgrant-stale did not say a new ruling comment is needed: $refused_out"
! grep -Fq 'state round=' <<<"$refused_out" || fail "roundgrant-stale printed the bad-grant hint: $refused_out"

setup_case roundgrant-author
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 931 'grants: round 3' 529 NONE
expect_fix_grant_refused author author 931

setup_case roundgrant-issue
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 932 'grants: round 3' 530
expect_fix_grant_refused issue issue 932

setup_case roundgrant-bad-form
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 933 'grants: round 2'
expect_fix_grant_refused bad-grant bad-grant 933
grep -Fq 'state round=2; this grant must read `grants: round 3` on a single line' <<<"$refused_out" || fail "roundgrant-bad-form hint is missing: $refused_out"

setup_case roundgrant-not-limited
bash "$TKT_STATE" "$S" set round 1 >/dev/null
write_ruling_comment 934 'grants: round 2'
expect_fix_grant_refused not-limited not-limited 934 1

setup_case roundgrant-not-limited-mixed
bash "$TKT_STATE" "$S" set round 1 >/dev/null
printf 'P1 fix.txt:1 — a\n' >"$CDIR/findings.md"
write_ruling_comment 943 $'grants: round 2\nrefutes: P1 fix.txt:1'
expect_fix_grant_refused not-limited-mixed not-limited 943 1

setup_case roundgrant-multiple-lines
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 935 $'grants: round 3\ngrants: round 3'
expect_fix_grant_refused multiple-lines bad-grant 935
grep -Fq 'state round=2; this grant must read `grants: round 3` on a single line' <<<"$refused_out" || fail "roundgrant-multiple-lines hint is missing: $refused_out"

setup_case roundgrant-multiple-comments
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 936 'grants: round 3'
write_ruling_comment 937 'grants: round 3'
run_rc=0; out="$(bash "$TKT" "$S" --verify --ruling 936 --ruling 937 2>"$T/stderr")" || run_rc=$?
[ "$run_rc" = 2 ] || fail "roundgrant-multiple-comments exited $run_rc, want 2: $out"
grep -Fq 'RULING-REFUSED reason=bad-grant comment=936' <<<"$out" || fail "roundgrant-multiple-comments did not refuse bad-grant: $out"
grep -Fq 'only one grants-bearing ruling per run' <<<"$out" || fail "roundgrant-multiple-comments hint is missing: $out"
! grep -q '^job|' "$T/calls.log" || fail "roundgrant-multiple-comments dispatched a fix job"
! grep -q '^grant[.]' "$S" || fail "roundgrant-multiple-comments wrote a grant"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "roundgrant-multiple-comments changed round"
fi

# A grant and a refutation may both live on the PR.
if want roundgrant-pr; then
setup_case roundgrant-pr
bash "$TKT_STATE" "$S" set round 2 >/dev/null
write_ruling_comment 938 'grants: round 3' 7
out="$(bash "$TKT" "$S" --verify --ruling 938 2>"$T/stderr")" || fail "roundgrant-pr exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "roundgrant-pr did not finish: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-pr did not count round 3"
run_ruling_refutes_pr
fi

# A grant posted on this ticket's PR is accepted when the legacy state has no
# stored PR number; branch lookup must resolve that PR before fetching rulings.
if want roundgrant-pr-unset; then
setup_case roundgrant-pr-unset
bash "$TKT_STATE" "$S" set round 2 >/dev/null
drop_state_key pr
jq -n --argjson number 7 --arg head "$OLD" '[{number:$number,headRefOid:$head,isCrossRepository:false}]' >"$T/prlist"
write_ruling_comment 938 'grants: round 3' 7
jq '.html_url = "https://github.com/switchyard/switchyard/pull/7#issuecomment-938"' \
  "$T/comment-938.json" >"$T/comment-938.json.tmp" \
  && mv "$T/comment-938.json.tmp" "$T/comment-938.json" || fail "roundgrant-pr-unset mark the comment as PR-posted"
out="$(bash "$TKT" "$S" --verify --ruling 938 2>"$T/stderr")" \
  || fail "roundgrant-pr-unset exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "roundgrant-pr-unset did not finish: $out"
[ "$(bash "$TKT_STATE" "$S" get round)" = 3 ] || fail "roundgrant-pr-unset did not count round 3"
[ "$(bash "$TKT_STATE" "$S" get pr)" = 7 ] || fail "roundgrant-pr-unset did not resolve and store the branch PR"
fi

# A comment on a different PR stays outside the accepted source set when the
# stored PR key is absent and branch lookup found this ticket's PR #7.
if want roundgrant-pr-unset-other; then
setup_case roundgrant-pr-unset-other
bash "$TKT_STATE" "$S" set round 2 >/dev/null
drop_state_key pr
jq -n --argjson number 7 --arg head "$OLD" '[{number:$number,headRefOid:$head}]' >"$T/prlist"
write_ruling_comment 939 'grants: round 3' 8
jq '.html_url = "https://github.com/switchyard/switchyard/pull/8#issuecomment-939"' \
  "$T/comment-939.json" >"$T/comment-939.json.tmp" \
  && mv "$T/comment-939.json.tmp" "$T/comment-939.json" || fail "roundgrant-pr-unset-other mark the comment as PR-posted"
expect_fix_grant_refused roundgrant-pr-unset-other issue 939
fi

# A fork PR with the same head branch name is never the ticket's PR, even
# when gh lists it first.
if want roundgrant-pr-unset-fork; then
setup_case roundgrant-pr-unset-fork
bash "$TKT_STATE" "$S" set round 2 >/dev/null
drop_state_key pr
jq -n --arg head "$OLD" '[{number:8,headRefOid:"fork",isCrossRepository:true},{number:7,headRefOid:$head,isCrossRepository:false}]' >"$T/prlist"
write_ruling_comment 940 'grants: round 3' 8
jq '.html_url = "https://github.com/switchyard/switchyard/pull/8#issuecomment-940"' \
  "$T/comment-940.json" >"$T/comment-940.json.tmp" \
  && mv "$T/comment-940.json.tmp" "$T/comment-940.json" || fail "roundgrant-pr-unset-fork mark the comment as PR-posted"
expect_fix_grant_refused roundgrant-pr-unset-fork issue 940
fi

# Legacy states use the latest available review-verdict timestamp.
if want roundgrant-legacy; then
setup_case roundgrant-legacy
bash "$TKT_STATE" "$S" set round 2 >/dev/null
grep -v '^verdict_at=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf '%s tkt-fix FIX-INCOMPLETE round=2\n' '2026-11-13T00:00:00Z' >"$CDIR/tkt.journal"
write_ruling_comment 940 'grants: round 3' 529 OWNER '2026-11-12T23:59:59Z'
expect_fix_grant_refused legacy-stale stale 940
write_ruling_comment 941 'grants: round 3' 529 OWNER '2026-11-13T00:00:01Z'
out="$(bash "$TKT" "$S" --verify --ruling 941 2>"$T/stderr")" || fail "roundgrant-legacy fresh comment exited $?: $(head -n 1 <<<"$out"): $(cat "$T/stderr")"
head -n 1 <<<"$out" | grep -q 'TKT tkt-fix FIX-OK' || fail "roundgrant-legacy fresh comment did not pass: $out"
fi

# Gate-credit fixtures exercise the real tkt-fix flow; the job stub writes a
# delegate record and the tkt-job gate journal row from its dispatched gate.
run_gate_credit_test() {
  local name="$1" mode="$2" run_rc=0 out journal new_head hash
  setup_case "$name"
  printf '%s' "$mode" >"$T/job-credit-mode"
  case "$mode" in
    scoped)
      cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `fix.txt`

## Gate

`true`

## Fix gate

`true --since <since>`
EOF
      ;;
    takeover-env|takeover-no-env)
      "$TKT_STATE" "$S" set plan 'takeover #123' >/dev/null
      "$TKT_STATE" "$S" set gate true >/dev/null
      if [ "$mode" = takeover-env ]; then
        "$TKT_STATE" "$S" set env 'RUN_CHECKS=1' >/dev/null
      fi
      ;;
  esac
  out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || run_rc=$?
  [ "$run_rc" -eq 0 ] || fail "$name exited $run_rc: $out $(cat "$T/stderr")"
  grep -q '^TKT tkt-fix FIX-OK ' <<<"$out" || fail "$name changed tkt-fix verdict: $out"
  journal="${S%.state}.journal"
  if [ "$mode" = accepted ] || [ "$mode" = takeover-no-env ] || [ "$mode" = chain-own-row ]; then
    new_head="$(git -C "$WT" rev-parse HEAD)"
    hash="$(printf '%s' 'true' | shasum -a 256 | awk '{print $1}')"
    grep -Fq "tkt-fix gate PASS head=$new_head cmd=$hash" "$journal" || fail "$name did not journal the exact gate credit: $(cat "$journal")"
    ! grep -Eq 'tkt-gate PASS head=[0-9a-fA-F]{40}( tip=[a-z-]+)?$' "$journal" || fail "$name wrote a full tkt-gate PASS line: $(cat "$journal")"
    if [ "$mode" = accepted ] || [ "$mode" = chain-own-row ]; then
      grep -Fq 'tkt-job gate slot=fix1 job=j1 cmd64=' "$journal" || fail "$name lacks its full-gate job journal row"
    fi
    if [ "$mode" = chain-own-row ]; then
      jq -e '.supersededBy == "j2"' "$TMPDIR/delegate-jobs/j1.json" >/dev/null || fail "$name lacks the supersededBy link to j2"
      grep -Fq 'tkt-job gate slot=fix1 job=j2 cmd64=' "$journal" || fail "$name lacks the newest job's own journal row"
    fi
  else
    ! grep -q 'tkt-fix gate PASS ' "$journal" || fail "$name wrote a credit after refusal: $(cat "$journal")"
    if [ "$mode" = scoped ]; then
      grep -Fq 'tkt-fix: scoped Fix gate ran; no full-Gate credit' "$T/stderr" || fail "$name omitted its scoped-credit note: $(cat "$T/stderr")"
    else
      grep -Fq 'tkt-fix: gate not credited:' "$T/stderr" || fail "$name omitted its stderr-only refusal: $(cat "$T/stderr")"
    fi
    if [ "$mode" = earlier-chain ]; then
      jq -e '.supersededBy == "j2"' "$TMPDIR/delegate-jobs/j1.json" >/dev/null || fail "$name lacks the supersededBy link to j2"
      ! grep -Fq 'tkt-job gate slot=fix1 job=j2 ' "$journal" || fail "$name unexpectedly journals the newest chain id"
      grep -Fq 'newest job has no gate journal line of its own: j2' "$T/stderr" || fail "$name refused for the wrong reason: $(cat "$T/stderr")"
    fi
  fi
}

if want gate-credit-accepted; then
  run_gate_credit_test gate-credit-accepted accepted
fi
if want gate-credit-earlier-chain; then
  run_gate_credit_test gate-credit-earlier-chain earlier-chain
fi
if want gate-credit-chain-own-row; then
  run_gate_credit_test gate-credit-chain-own-row chain-own-row
fi
if want gate-credit-scoped; then
  run_gate_credit_test gate-credit-scoped scoped
fi
if want gate-credit-killed; then
  run_gate_credit_test gate-credit-killed killed
fi
if want gate-credit-exit; then
  run_gate_credit_test gate-credit-exit exit
fi
if want gate-credit-head; then
  run_gate_credit_test gate-credit-head head
fi
if want gate-credit-dirty; then
  run_gate_credit_test gate-credit-dirty dirty
fi
if want gate-credit-refused; then
  run_gate_credit_test gate-credit-refused refused
fi
if want gate-credit-no-journal; then
  run_gate_credit_test gate-credit-no-journal no-journal
fi
if want gate-credit-takeover-env; then
  run_gate_credit_test gate-credit-takeover-env takeover-env
fi
if want gate-credit-takeover-no-env; then
  run_gate_credit_test gate-credit-takeover-no-env takeover-no-env
fi

# Per-slot ruling.verify reaches the verify reviewer, and no ruling is journalled.
if want sonnet-verify-ruling; then
VERIFY_RULING='https://github.com/example/repo/issues/1#issuecomment-1'
setup_case sonnet-verify-ruling
bash "$TKT_STATE" "$S" set model.verify claude-sonnet-5-5 >/dev/null || fail "set Sonnet verify model"
bash "$TKT_STATE" "$S" set ruling.verify "$VERIFY_RULING" >/dev/null || fail "set ruling.verify"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")"; rc=$?
[ "$rc" = 0 ] || fail "ruled Sonnet verify exited $rc: $out $(cat "$T/stderr")"
grep -Fq -- "--model claude-sonnet-5-5" "$T/calls.log" || fail "Sonnet verify model reaches review-pr"
grep -Fq -- "--model-ruling $VERIFY_RULING" "$T/calls.log" || fail "ruling.verify reaches review-pr"
! grep -Fq "$VERIFY_RULING" "${S%.state}.journal" || fail "verify ruling is not journalled"
fi

# Without ruling.verify, the review-pr refusal stops the fix round.
if want sonnet-verify-refusal; then
VERIFY_OTHER_SLOT_RULING='https://github.com/example/repo/issues/1#issuecomment-2'
setup_case sonnet-verify-refusal
bash "$TKT_STATE" "$S" set model.verify claude-sonnet-5-5 >/dev/null || fail "set unruled Sonnet verify model"
bash "$TKT_STATE" "$S" set ruling.review "$VERIFY_OTHER_SLOT_RULING" >/dev/null || fail "set wrong-slot review ruling"
out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")"; rc=$?
[ "$rc" = 1 ] || fail "unruled Sonnet verify exits 1 (rc=$rc): $out"
grep -Fq -- '--model-ruling <comment URL>' "$T/stderr" || fail "unruled Sonnet verify surfaces the remedy"
! grep -Fq "$VERIFY_OTHER_SLOT_RULING" "${S%.state}.journal" || fail "wrong-slot verify ruling is not journalled"
fi

# --check follows the existing refusal path and leaves ticket state untouched.
if want tkt-fix-check; then
assert_fix_check_pair() {
  local label="$1" rc=0 check_rc=0 real_out check_out real_line check_line
  shift
  cp "$S" "$CDIR/check-before.state" || fail "$label copy baseline state"
  cp "$S" "$CDIR/real.state" || fail "$label copy real-run state"
  real_out="$(bash "$TKT" "$CDIR/real.state" "$@" 2>"$CDIR/real.stderr")" || rc=$?
  : >"$T/calls.log"
  check_out="$(bash "$TKT" "$S" "$@" --check 2>"$CDIR/check.stderr")" || check_rc=$?
  [ "$check_rc" = "$rc" ] || fail "$label check exit $check_rc differs from real exit $rc: $check_out"
  real_line="$(head -n 1 <<<"$real_out" | sed 's/ log=.*$//')"
  check_line="$(head -n 1 <<<"$check_out" | sed 's/ log=.*$//')"
  [ "$check_line" = "$real_line" ] || fail "$label check verdict [$check_line] differs from real [$real_line]"
  cmp -s "$CDIR/check-before.state" "$S" || fail "$label --check changed state bytes"
  ! grep -q '^job|' "$T/calls.log" || fail "$label --check dispatched a fix job"
  ! grep -q '^review-pr|run ' "$T/calls.log" || fail "$label --check dispatched scoped verify"
}

setup_case check-round-limit
bash "$TKT_STATE" "$S" set round 2 >/dev/null || fail "seed check ROUND-LIMIT"
assert_fix_check_pair check-round-limit --verify

setup_case check-drift
printf 'outside fix slot\n' >"$WT/outside.txt"
git -C "$WT" add outside.txt && git -C "$WT" -c user.email=t@t -c user.name=t commit -qm outside || fail "seed check DRIFT commit"
printf 'WT:%s' "$WT" >"$T/prhead"
assert_fix_check_pair check-drift --verify

setup_case check-drift-grant
bash "$TKT_STATE" "$S" set round 2 >/dev/null || fail "seed granted check DRIFT round"
printf 'outside fix slot\n' >"$WT/outside.txt"
git -C "$WT" add outside.txt && git -C "$WT" -c user.email=t@t -c user.name=t commit -qm outside || fail "seed granted check DRIFT commit"
printf 'WT:%s' "$WT" >"$T/prhead"
write_ruling_comment 946 'grants: round 3'
assert_fix_check_pair check-drift-grant --verify --ruling 946

setup_case check-recover
bash "$TKT_STATE" "$S" set job.fix1 j1 >/dev/null || fail "seed check RECOVER"
assert_fix_check_pair check-recover --verify

setup_case check-findings-empty
: >"$CDIR/empty-findings.md"
bash "$TKT_STATE" "$S" set findings "$CDIR/empty-findings.md" >/dev/null || fail "seed check FINDINGS-EMPTY"
assert_fix_check_pair check-findings-empty --verify

setup_case check-findings-stale
seed_prior_findings same
assert_fix_check_pair check-findings-stale --verify

setup_case check-success
bash "$TKT_STATE" "$S" set fix_round.1.start "$OLD" >/dev/null || fail "seed check round start"
bash "$TKT_STATE" "$S" set fix_round.1.findings "$CDIR/findings.md" >/dev/null || fail "seed check round findings"
before="$CDIR/check-before.state"
cp "$S" "$before" || fail "save CHECK-OK baseline"
rmdir "$CDIR/run" || fail "remove CHECK-OK run directory"
: >"$T/calls.log"
check_rc=0; out="$(bash "$TKT" "$S" --verify --check 2>"$T/stderr")" || check_rc=$?
[ "$check_rc" = 0 ] || fail "CHECK-OK fix exits $check_rc: $out $(cat "$T/stderr")"
grep -Fq 'TKT tkt-fix CHECK-OK dispatch fix slot=fix1' <<<"$out" || fail "CHECK-OK fix names its next step: $out"
cmp -s "$before" "$S" || fail "CHECK-OK fix changed state bytes"
[ ! -e "$CDIR/run" ] || fail "CHECK-OK fix created or wrote the run directory"
! grep -q '^job|' "$T/calls.log" || fail "CHECK-OK fix dispatched a job"

setup_case check-alone-success
bash "$TKT_STATE" "$S" set fix_round.1.start "$OLD" >/dev/null || fail "seed check-alone round start"
bash "$TKT_STATE" "$S" set fix_round.1.findings "$CDIR/findings.md" >/dev/null || fail "seed check-alone round findings"
before="$CDIR/check-before.state"
cp "$S" "$before" || fail "save check-alone baseline"
rmdir "$CDIR/run" || fail "remove check-alone run directory"
: >"$T/calls.log"
check_rc=0; out="$(bash "$TKT" "$S" --check 2>"$T/stderr")" || check_rc=$?
[ "$check_rc" = 0 ] || fail "CHECK-OK alone exits $check_rc: $out $(cat "$T/stderr")"
grep -Fq 'TKT tkt-fix CHECK-OK dispatch fix slot=fix1' <<<"$out" || fail "CHECK-OK alone did not name its next step: $out"
! grep -q 'usage' "$T/stderr" || fail "CHECK-OK alone printed usage: $(cat "$T/stderr")"
cmp -s "$before" "$S" || fail "CHECK-OK alone changed state bytes"
[ ! -e "$CDIR/run" ] || fail "CHECK-OK alone created or wrote the run directory"
! grep -q '^job|' "$T/calls.log" || fail "CHECK-OK alone dispatched a job"

setup_case check-flag-error
cp "$S" "$CDIR/real.state" || fail "copy invalid-flag real state"
real_rc=0; bash "$TKT" "$CDIR/real.state" --verify --bad-flag >"$CDIR/real.out" 2>"$CDIR/real.stderr" || real_rc=$?
check_rc=0; bash "$TKT" "$S" --verify --check --bad-flag >"$CDIR/check.out" 2>"$CDIR/check.stderr" || check_rc=$?
[ "$real_rc" = "$check_rc" ] || fail "invalid fix flag check exit differs from real"
cmp -s "$CDIR/real.stderr" "$CDIR/check.stderr" || fail "invalid fix flag check differs from real usage"
cmp -s "$CDIR/check-before.state" "$S" 2>/dev/null || cmp -s "$CDIR/real.state" "$S" || fail "invalid fix flag check changed state"
fi

# fiber-6283: after a round's FIX-OK, a verify at that same head adopts the
# recorded FIX-OK. It runs no job, no review-pr and opens no round.
if want fix-ok-adopted-at-head; then
setup_case fix-ok-adopted-at-head
printf 1 >"$T/empty-diff-refuse"
printf 'done' >"$T/jobmode"
printf 'ok' >"$T/vermode"
rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-adopted-at-head round 1 exited $rc: $out $(cat "$T/stderr")"
H1="$(git -C "$WT" rev-parse HEAD)"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "fix-ok-adopted-at-head round 1 did not open round 1"
: >"$T/calls.log"
printf 'pushed' >"$T/jobmode"
# tkt-drive re-verifies with --findings <state findings>; that adopts too.
drive_findings="$(bash "$TKT_STATE" "$S" get findings)"
rc=0; out="$(bash "$TKT" "$S" --verify --findings "$drive_findings" 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-adopted-at-head adoption exited $rc: $out $(cat "$T/stderr")"
grep -Fq 'VERIFY-FAIL' <<<"$out" && fail "fix-ok-adopted-at-head ended VERIFY-FAIL: $out"
grep -Fq "FIX-OK reviewed=$H1" <<<"$out" || fail "fix-ok-adopted-at-head did not adopt FIX-OK at $H1: $out"
! grep -q '^review-pr|run ' "$T/calls.log" || fail "fix-ok-adopted-at-head re-ran review-pr: $(cat "$T/calls.log")"
! grep -q '^job|' "$T/calls.log" || fail "fix-ok-adopted-at-head dispatched a fix job: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 1 ] || fail "fix-ok-adopted-at-head opened a new round"
# State from before fix_round.<n>.verdict existed: the journal's FIX-OK stands.
grep -v '^fix_round\.1\.verdict=' "$S" >"$S.legacy"; mv "$S.legacy" "$S"
: >"$T/calls.log"
rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-adopted-at-head legacy adoption exited $rc: $out $(cat "$T/stderr")"
grep -Fq 'adopted: the FIX-OK' <<<"$out" || fail "fix-ok-adopted-at-head did not adopt a legacy FIX-OK: $out"
! grep -q '^review-pr|run ' "$T/calls.log" || fail "fix-ok-adopted-at-head legacy re-ran review-pr: $(cat "$T/calls.log")"
# New rows on the same head are not covered by that verdict: no adoption.
printf 'P1 fix.txt:9 — a new finding\n' >"$CDIR/new-findings.md"
out="$(bash "$TKT" "$S" --verify --findings "$CDIR/new-findings.md" 2>"$T/stderr")" || true
grep -Fq 'adopted: the FIX-OK' <<<"$out" && fail "fix-ok-adopted-at-head adopted FIX-OK over new findings: $out"
rm -f "$T/empty-diff-refuse"
fi

# fiber-6282: review-pr names the since it wants (an ancestor recorded by round
# 1). tkt-fix retries once with it and ends FIX-OK, not VERIFY-FAIL.
if want fix-ok-since-retry; then
setup_case fix-ok-since-retry
printf 'done' >"$T/jobmode"
printf 'ok' >"$T/vermode"
rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-since-retry round 1 exited $rc: $out $(cat "$T/stderr")"
printf '%s' "$OLD" >"$T/want-since"
printf 'P1 fix.txt:2 — a second finding\n' >"$CDIR/round2-findings.md"
: >"$T/calls.log"
rc=0; out="$(bash "$TKT" "$S" --verify --findings "$CDIR/round2-findings.md" 2>"$T/stderr")" || rc=$?
rm -f "$T/want-since"
[ "$rc" = 0 ] || fail "fix-ok-since-retry exited $rc: $out $(cat "$T/stderr") calls=$(cat "$T/calls.log")"
grep -Fq 'VERIFY-FAIL' <<<"$out" && fail "fix-ok-since-retry ended VERIFY-FAIL: $out"
grep -q 'TKT tkt-fix FIX-OK reviewed=' <<<"$out" || fail "fix-ok-since-retry did not end FIX-OK: $out"
[ "$(grep -c '^review-pr|run ' "$T/calls.log")" = 2 ] || fail "fix-ok-since-retry did not retry review-pr exactly once: $(cat "$T/calls.log")"
grep -q "^review-pr|run .*--since $OLD$" "$T/calls.log" || fail "fix-ok-since-retry did not retry with $OLD: $(cat "$T/calls.log")"
fi

# fiber-6283: a reviewed head with no commits since is verified over the latest
# round's own range (its recorded since), never over an empty range at the head.
if want fix-round-base-at-head; then
setup_case fix-round-base-at-head
printf 'done' >"$T/jobmode"
printf 'ok' >"$T/vermode"
rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-round-base-at-head round 1 exited $rc: $out $(cat "$T/stderr")"
drop_state_key fix_round.1.verdict
printf 'pushed' >"$T/jobmode"
printf 'P1 fix.txt:2 — a later finding\n' >"$CDIR/round2-findings.md"
: >"$T/calls.log"
rc=0; out="$(bash "$TKT" "$S" --verify --findings "$CDIR/round2-findings.md" 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-round-base-at-head exited $rc: $out $(cat "$T/stderr") calls=$(cat "$T/calls.log")"
grep -Fq 'VERIFY-FAIL' <<<"$out" && fail "fix-round-base-at-head ended VERIFY-FAIL: $out"
grep -q "^review-pr|run .*--since $OLD " "$T/calls.log" || grep -q "^review-pr|run .*--since $OLD\$" "$T/calls.log" \
  || fail "fix-round-base-at-head did not verify from round 1 start $OLD: $(cat "$T/calls.log")"
fi

# Round 2 returns FIX-OK; a plain --verify at that head, with no grant and no
# --resume, adopts the FIX-OK: no ROUND-LIMIT, no review-pr run, no new round.
if want fix-ok-adopted-round-2; then
setup_case fix-ok-adopted-round-2
printf 'done' >"$T/jobmode"
printf 'ok' >"$T/vermode"
rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-adopted-round-2 round 1 exited $rc: $out $(cat "$T/stderr")"
printf 'P1 fix.txt:2 — a round two finding\n' >"$CDIR/round2-findings.md"
rc=0; out="$(bash "$TKT" "$S" --verify --findings "$CDIR/round2-findings.md" 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-adopted-round-2 round 2 exited $rc: $out $(cat "$T/stderr")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "fix-ok-adopted-round-2 round 2 did not open round 2"
H2="$(git -C "$WT" rev-parse HEAD)"
: >"$T/calls.log"
rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-adopted-round-2 adoption exited $rc: $out $(cat "$T/stderr")"
grep -Fq 'ROUND-LIMIT' <<<"$out" && fail "fix-ok-adopted-round-2 hit ROUND-LIMIT: $out"
grep -Fq 'VERIFY-FAIL' <<<"$out" && fail "fix-ok-adopted-round-2 ended VERIFY-FAIL: $out"
grep -Fq "FIX-OK reviewed=$H2" <<<"$out" || fail "fix-ok-adopted-round-2 did not adopt FIX-OK at $H2: $out"
grep -Fq 'adopted' <<<"$out" || fail "fix-ok-adopted-round-2 did not say adopted: $out"
! grep -q '^review-pr|run ' "$T/calls.log" || fail "fix-ok-adopted-round-2 re-ran review-pr: $(cat "$T/calls.log")"
! grep -q '^job|' "$T/calls.log" || fail "fix-ok-adopted-round-2 dispatched a fix job: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "fix-ok-adopted-round-2 opened a new round"
fi

# fiber-6283: round 2 was FIX-OK only as a trusted review-pr PR comment on the
# head's patch-id. No fix_round.2.verdict, no FIX-OK journal line and no
# verify_head: the PR verdict stands, so no ROUND-LIMIT and no new round.
if want fix-ok-adopted-pr-verdict; then
setup_case fix-ok-adopted-pr-verdict
printf 'done' >"$T/jobmode"
printf 'ok' >"$T/vermode"
rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-adopted-pr-verdict round 1 exited $rc: $out $(cat "$T/stderr")"
printf 'P1 fix.txt:2 — a round two finding\n' >"$CDIR/round2-findings.md"
rc=0; out="$(bash "$TKT" "$S" --verify --findings "$CDIR/round2-findings.md" 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-adopted-pr-verdict round 2 exited $rc: $out $(cat "$T/stderr")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "fix-ok-adopted-pr-verdict round 2 did not open round 2"
H2="$(git -C "$WT" rev-parse HEAD)"
PID2="$(git -C "$WT" diff "origin/main...$H2" | git patch-id --stable | awk '{print $1}')"
[ -n "$PID2" ] || fail "fix-ok-adopted-pr-verdict has no patch-id for $H2"
JOURNAL="${S%.state}.journal"
# The 6283 shape: round 2 has no verdict key, no verify_head and no FIX-OK line.
shape_6283() {
  drop_state_key fix_round.2.verdict
  drop_state_key fix_round.2.verify_head
  grep -v " tkt-fix FIX-OK reviewed=$H2\$" "$JOURNAL" >"$JOURNAL.tmp" && mv "$JOURNAL.tmp" "$JOURNAL"
  [ "$(bash "$TKT_STATE" "$S" get fix_round.2.verdict 2>/dev/null || true)" = "" ] || fail "fix-ok-adopted-pr-verdict kept the verdict key"
  ! grep -q " tkt-fix FIX-OK reviewed=$H2\$" "$JOURNAL" || fail "fix-ok-adopted-pr-verdict kept the FIX-OK journal line"
}
pr_comment() {
  jq -n --arg pid "$PID2" --arg head "${2:-$H2}" --arg body "$1" \
    '[{id:501,created_at:"2026-12-16T10:00:00Z",author_association:"OWNER",body:("review-pr: patch-id "+$pid+", head "+$head+"\n\n"+$body)}]' \
    >"$T/pr-comments.json"
}
shape_6283
pr_comment '## verify (test)

FIX-OK. all findings repaired'
: >"$T/calls.log"
rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
[ "$rc" = 0 ] || fail "fix-ok-adopted-pr-verdict adoption exited $rc: $out $(cat "$T/stderr")"
grep -Fq 'ROUND-LIMIT' <<<"$out" && fail "fix-ok-adopted-pr-verdict hit ROUND-LIMIT: $out"
grep -Fq 'VERIFY-FAIL' <<<"$out" && fail "fix-ok-adopted-pr-verdict ended VERIFY-FAIL: $out"
grep -Fq "FIX-OK reviewed=$H2" <<<"$out" || fail "fix-ok-adopted-pr-verdict did not adopt FIX-OK at $H2: $out"
grep -Fq 'adopted: the FIX-OK' <<<"$out" || fail "fix-ok-adopted-pr-verdict did not say adopted: $out"
! grep -q '^review-pr|run ' "$T/calls.log" || fail "fix-ok-adopted-pr-verdict re-ran review-pr: $(cat "$T/calls.log")"
! grep -q '^job|' "$T/calls.log" || fail "fix-ok-adopted-pr-verdict dispatched a fix job: $(cat "$T/calls.log")"
[ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "fix-ok-adopted-pr-verdict opened a new round"
# A CHANGES verdict on the same patch-id, and no verdict at all, do not adopt.
for shape in changes missing otherhead; do
  setup_case "fix-ok-pr-verdict-$shape"
  printf 'done' >"$T/jobmode"
  printf 'ok' >"$T/vermode"
  rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
  [ "$rc" = 0 ] || fail "fix-ok-pr-verdict-$shape round 1 exited $rc: $out $(cat "$T/stderr")"
  printf 'P1 fix.txt:2 — a round two finding\n' >"$CDIR/round2-findings.md"
  rc=0; out="$(bash "$TKT" "$S" --verify --findings "$CDIR/round2-findings.md" 2>"$T/stderr")" || rc=$?
  [ "$(bash "$TKT_STATE" "$S" get round)" = 2 ] || fail "fix-ok-pr-verdict-$shape round 2 did not open round 2"
  H2="$(git -C "$WT" rev-parse HEAD)"
  PID2="$(git -C "$WT" diff "origin/main...$H2" | git patch-id --stable | awk '{print $1}')"
  JOURNAL="${S%.state}.journal"
  shape_6283
  if [ "$shape" = changes ]; then
    pr_comment '## spec (test)

VERDICT spec: CHANGES'
  elif [ "$shape" = otherhead ]; then
    # Same patch-id, but the approving comment names another head.
    pr_comment '## verify (test)

FIX-OK. all findings repaired' "$(git -C "$WT" rev-parse HEAD~1)"
  else
    rm -f "$T/pr-comments.json"
  fi
  : >"$T/calls.log"
  rc=0; out="$(bash "$TKT" "$S" --verify 2>"$T/stderr")" || rc=$?
  grep -Fq 'ROUND-LIMIT' <<<"$out" || fail "fix-ok-pr-verdict-$shape did not hit ROUND-LIMIT: $out"
  grep -Fq 'adopted: the FIX-OK' <<<"$out" && fail "fix-ok-pr-verdict-$shape adopted FIX-OK: $out"
  ! grep -q '^review-pr|run ' "$T/calls.log" || fail "fix-ok-pr-verdict-$shape re-ran review-pr: $(cat "$T/calls.log")"
done
fi

echo "tkt-fix assertions passed"
