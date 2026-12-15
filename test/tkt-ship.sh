#!/usr/bin/env bash
# Tests for bin/tkt-ship: run ship-pr from state, rerun on 124, digest red CI.
# Stubs for ship-pr, gh-ci, gh and plan-gate live on a temp TKT_BIN; the stub
# ship-pr exits per $T/exitcodes (one code per call, last repeats) and prints
# $T/shiplog to stderr. The gh stub serves $T/prhead for headRefOid queries
# and $T/ghstate otherwise. Real git on throwaway repos for drift and diff
# flags. HOME and TMPDIR point at temp dirs; nothing touches the network.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TKT="$SCRIPT_DIR/../bin/tkt-ship"
TKT_VERIFY="$SCRIPT_DIR/../bin/tkt-verify"
REAL_BIN="$SCRIPT_DIR/../bin"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-tkt-ship.XXXXXX")"
T="$(cd "$T" && pwd)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/tmp" "$T/bin" "$T/cases"
export HOME="$T/home" TMPDIR="$T/tmp" TKT_BIN="$T/bin"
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
FIXTURE_STATE="$T/bin/tkt-state-fixture"
export PATH="$T/bin:$PATH"
export TEST_LANECHECK_CALLS="$T/lanecheck-calls.log"

[ -x "$REAL_BIN/plan-gate" ] || fail "real plan-gate missing"
ln -s "$REAL_BIN/plan-gate" "$T/bin/plan-gate" || fail "symlink plan-gate"

cat >"$T/bin/ship-pr" <<EOF
#!/usr/bin/env bash
printf 'ship-pr|cwd=%s|%s\n' "\$(pwd)" "\$*" >>"$T/calls.log"
for a in "\$@"; do printf 'arg|%s\n' "\$a" >>"$T/calls.log"; done
if [ -f "$T/scratch-e2e" ]; then
  e2e_repo=""; e2e_pr="\$1"; previous=""
  for a in "\$@"; do
    [ "\$previous" != --repo ] || e2e_repo="\$a"
    previous="\$a"
  done
  [ "\$e2e_repo" = scratch/repo ] && [ -n "\$e2e_pr" ] || exit 2
  gh pr merge "\$e2e_pr" --repo "\$e2e_repo" || exit \$?
  echo 'merged deadbeef1234567890'
  exit 0
fi
if [ -r "$T/incomplete-p3-expected" ]; then
  expected="\$(cat "$T/incomplete-p3-expected")"
  reviewed_arg=""; previous=""
  for a in "\$@"; do
    [ "\$previous" != --reviewed ] || reviewed_arg="\$a"
    previous="\$a"
  done
  if [ "\$reviewed_arg" != "\$expected" ]; then
    echo 'ship-pr: refused REVIEW because reviewed head is not the P3 verify head' >&2
    exit 5
  fi
  echo 'review-verdict: incomplete-p3' >&2
fi
[ -z "\${STUB_LOCKPID:-}" ] || cp "\$STUB_LOCKPID" "$T/lockseen"
n="\$(cat "$T/count")"; printf '%s' "\$((n+1))" >"$T/count"
codes="\$(cat "$T/exitcodes")"
code="\$(printf '%s' "\$codes" | awk -v i="\$((n+1))" '{print (i<=NF ? \$i : \$NF)}')"
[ -f "$T/shiplog" ] && cat "$T/shiplog" >&2
if [ "\$code" = "0" ]; then echo "merged \$(cat "$T/sha" 2>/dev/null || printf deadbeef1234567890)"; fi
exit "\$code"
EOF
chmod +x "$T/bin/ship-pr"

cat >"$T/bin/gh-ci" <<EOF
#!/usr/bin/env bash
printf 'gh-ci|LINES=%s|cwd=%s|%s\n' "\${GH_CI_LOG_LINES:-}" "\$(pwd)" "\$*" >>"$T/calls.log"
if [ "\${1:-}" = "failures" ]; then
  [ -f "$T/failures-log" ] && cat "$T/failures-log"
  [ ! -f "$T/ghci-fail" ] || exit 1
fi
exit 0
EOF
chmod +x "$T/bin/gh-ci"

cat >"$T/bin/gh" <<EOF
#!/usr/bin/env bash
printf 'gh|%s\n' "\$*" >>"$T/calls.log"
if [ -f "$T/scratch-e2e" ]; then
  case " \$* " in
    *" pr merge 7 --repo scratch/repo "*) printf 'merged\\n'; exit 0 ;;
    *" api repos/scratch/repo/labels/yard-off "*) echo 'gh: API error (HTTP 404)' >&2; exit 1 ;;
    *" issue view 7 --repo scratch/repo --json labels "*) printf '{"labels":[]}\\n'; exit 0 ;;
    *" pr list --repo scratch/repo --state merged "*) printf '[]\\n'; exit 0 ;;
    *" api --paginate repos/scratch/repo/issues/7/comments "*)
      if [ -f "$T/e2e-comment.json" ]; then jq -s '[.[]]' "$T/e2e-comment.json"; else printf '[]\\n'; fi
      exit 0 ;;
    *" issue comment 7 --repo scratch/repo --body-file "*)
      previous=""; body_file=""
      for arg in "\$@"; do [ "\$previous" != --body-file ] || body_file="\$arg"; previous="\$arg"; done
      jq -n --arg body "\$(cat "\$body_file")" \\
        --arg issue_url 'https://api.github.com/repos/scratch/repo/issues/7' \\
        --arg html_url 'https://github.com/scratch/repo/issues/7#issuecomment-901' \\
        '{id:901,body:\$body,issue_url:\$issue_url,html_url:\$html_url,author_association:"OWNER"}' \\
        >"$T/e2e-comment.json"
      printf 'https://github.com/scratch/repo/issues/7#issuecomment-901\\n'
      exit 0 ;;
    *" api repos/scratch/repo/issues/comments/901 "*) cat "$T/e2e-comment.json"; exit 0 ;;
  esac
fi
if [ "\${1:-}" = "pr" ] && [ "\${2:-}" = "edit" ]; then
  [ ! -f "$T/body-write-fail" ] || exit 1
  previous=""
  for arg in "\$@"; do
    if [ "\$previous" = "--body-file" ]; then cat "\$arg" >"$T/prbody"; fi
    previous="\$arg"
  done
  exit 0
fi
if [ "\${1:-}" = "pr" ] && [ "\${2:-}" = "list" ] && [[ " \$* " == *" --json number "* ]]; then
  [ ! -f "$T/pr-list-fail" ] || exit 1
  cat "$T/pr-list"
  exit 0
fi
case " \$* " in
  *" headRefOid "*)
    if [[ " \$* " == *" --jq .headRefOid "* ]]; then
      cat "$T/prhead"
    else
      jq -cn --arg head "\$(cat "$T/prhead")" '{headRefOid:\$head}'
    fi
    exit 0 ;;
  *"--json body"*) [ ! -f "$T/body-read-fail" ] || exit 1; { cat "$T/prbody" 2>/dev/null || printf ''; }; exit 0 ;;
esac
if [ "\${1:-}" = "pr" ]; then cat "$T/ghstate"; fi
exit 0
EOF
chmod +x "$T/bin/gh"

cat >"$T/bin/lanecheck" <<EOF
#!/usr/bin/env bash
printf 'lanecheck|%s|FW_RUN=%s\n' "\$*" "\${FW_RUN:-}" >>"$TEST_LANECHECK_CALLS"
if [ -f "$T/lanecheck-forbidden" ]; then
  printf 'called\n' >"$T/lanecheck-called"
  echo 'lanecheck must not be called by tkt-ship' >&2
  exit 99
fi
exit 0
EOF
chmod +x "$T/bin/lanecheck"

# Reset per-case stub controls.
reset_stub() {
  printf '0' >"$T/count"
  : >"$T/calls.log"
  rm -f "$T/shiplog" "$T/failures-log" "$T/ghci-fail" "$T/sha" "$T/ghstate" "$T/exitcodes" "$T/body-read-fail" "$T/body-write-fail" "$T/incomplete-p3-expected" "$T/pr-list-fail"
  printf '7' >"$T/exitcodes"
  printf 'OPEN' >"$T/ghstate"
  : >"$T/prhead"
  : >"$T/prbody"
  printf '[]' >"$T/pr-list"
  rm -f "$T/lanecheck-forbidden" "$T/lanecheck-called"
  printf '0' >"$T/lanecheck-rc"
  : >"$TEST_LANECHECK_CALLS"
}

# New case dir with run dir, git worktree and base state (head set, PR head
# matches: no drift). Sets CDIR, WT, S and H.
setup_case() {
  CDIR="$T/cases/$1"
  mkdir -p "$CDIR/run" "$CDIR/wt"
  WT="$CDIR/wt"
  S="$CDIR/tkt.state"
  H="$(fresh_repo "$WT")"
  printf '%s' "$H" >"$T/prhead"
  {
    printf 'repo=%s\n' acme/repo
    printf 'issue=%s\n' 515
    printf 'pr=%s\n' 7
    printf 'reviewed=%s\n' rev123
    printf 'worktree=%s\n' "$WT"
    printf 'run=%s\n' "$CDIR/run"
    printf 'head=%s\n' "$H"
  } >"$S"
}

setup_missing_pr_plan() {
  local outcome="$1"
  grep -v '^pr=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
  printf 'branch=topic-branch\nplan=%s\n' "$CDIR/plan.md" >>"$S"
  printf 'Outcome: %s\n' "$outcome" >"$CDIR/plan.md"
}

# Throwaway git repo: one commit on origin/main, then a commit touching
# src/a.go. Prints HEAD; sets nothing.
fresh_repo() {
  git init -q "$1"
  git -C "$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  git -C "$1" update-ref refs/remotes/origin/main HEAD
  mkdir -p "$1/src"
  printf 'x\n' >"$1/src/a.go"
  git -C "$1" -c user.email=t@t -c user.name=t add -A
  git -C "$1" -c user.email=t@t -c user.name=t commit -q -m change
  git -C "$1" rev-parse HEAD
}

# Advance origin/main on a separate path, then merge it into the gated head.
# The resulting head has the same patch-id against its new merge base.
merge_main_into_gated_head() {
  local gated="$1" base main
  base="$(git -C "$WT" rev-parse "$gated^")" || fail "merge fixture: read gated base"
  git -C "$WT" checkout -q --detach "$base" || fail "merge fixture: checkout main base"
  mkdir -p "$WT/src"
  printf 'main change\n' >"$WT/src/main.go"
  git -C "$WT" add src/main.go || fail "merge fixture: stage main change"
  git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m 'advance main' || fail "merge fixture: commit main change"
  main="$(git -C "$WT" rev-parse HEAD)" || fail "merge fixture: read main head"
  git -C "$WT" update-ref refs/remotes/origin/main "$main" || fail "merge fixture: advance origin/main"
  git -C "$WT" checkout -q --detach "$gated" || fail "merge fixture: checkout gated head"
  git -C "$WT" -c user.email=t@t -c user.name=t merge --no-ff -m 'merge origin/main' "$main" >/dev/null || fail "merge fixture: merge main"
  git -C "$WT" rev-parse HEAD || fail "merge fixture: read merge head"
}

# Run tkt-ship on $S; sets OUT (stdout) and RC. Never fails the suite itself.
# With a directory argument, run from there instead of this shell's cwd.
run_ship() {
  OUT=""
  RC=0
  if [ $# -gt 0 ]; then
    OUT="$( (cd "$1" && bash "$TKT" "$S" 2>"$CDIR/stderr") )" || RC=$?
  else
    OUT="$(bash "$TKT" "$S" 2>"$CDIR/stderr")" || RC=$?
  fi
  [ -n "$OUT" ] || OUT="$(cat "$CDIR/stderr")"
}

expect_line1() {
  first="$(printf '%s\n' "$OUT" | head -n 1)"
  case "$first" in
    "TKT tkt-ship $1"*) ;;
    *) fail "$2: line 1 [$first] wants prefix [TKT tkt-ship $1]" ;;
  esac
}

expect_journal() {
  j="${S%.state}.journal"
  [ -f "$j" ] || fail "$1: no journal"
  grep -q "tkt-ship $2" "$j" || fail "$1: journal misses [$2]"
}

expect_logfile() {
  log="$(printf '%s\n' "$OUT" | head -n 1 | sed -n 's/.* log=//p')"
  [ -n "$log" ] || fail "$1: no log= in line 1"
  [ -f "$log" ] || fail "$1: missing log file [$log]"
}

gate_hash() {
  printf '%s' "${1:+$1 }$2" | shasum -a 256 | awk '{print $1}'
}

# --- a missing state file is not reported as a running ship ---
reset_stub; setup_case missing-state
missing_state="missing/state"
OUT="$(cd "$CDIR" && bash "$TKT" "$missing_state" 2>"$CDIR/stderr")"; RC=$?
[ "$RC" -eq 2 ] || fail "missing state exits 2 (rc=$RC)"
grep -Fq "no state file at $missing_state" "$CDIR/stderr" || fail "missing state names its path: $(cat "$CDIR/stderr")"
! grep -q "already running" "$CDIR/stderr" || fail "missing state is not reported as already running"

# --- merged ---
reset_stub; setup_case merged
printf '0' >"$T/exitcodes"; printf 'cafef00d1234' >"$T/sha"
run_ship
[ "$RC" -eq 0 ] || fail "merged: exit $RC"
expect_line1 "MERGED sha=cafef00d1234 " merged
expect_journal merged MERGED
expect_logfile merged
[ ! -e "$S.lock" ] || fail "merged: lock not released"
[ "$(printf '%s\n' "$OUT" | wc -l)" -le 41 ] || fail "merged: over 40 digest lines"

# --- merged: the lane worktree's target/ goes, the worktree stays (#2485) ---
reset_stub; setup_case target-rm
mkdir -p "$WT/target/debug"; printf 'x' >"$WT/target/debug/f"
printf '0' >"$T/exitcodes"
run_ship
[ "$RC" -eq 0 ] || fail "target-rm: exit $RC"
[ ! -e "$WT/target" ] || fail "target-rm: target/ still there"
[ -d "$WT/.git" ] || [ -f "$WT/.git" ] || fail "target-rm: worktree removed"
grep -Eq "tkt-ship removed target .*/target \(" "${S%.state}.journal" || fail "target-rm: journal line missing"

reset_stub; setup_case target-symlink
mkdir -p "$CDIR/outside"; printf 'x' >"$CDIR/outside/keep"
ln -s "$CDIR/outside" "$WT/target"
printf '0' >"$T/exitcodes"
run_ship
[ "$RC" -eq 0 ] || fail "target-symlink: exit $RC"
[ -L "$WT/target" ] && [ -f "$CDIR/outside/keep" ] || fail "target-symlink: followed or removed"
grep -q "tkt-ship kept target: .* is a symlink" "${S%.state}.journal" || fail "target-symlink: journal"

reset_stub; setup_case target-nomerge
mkdir -p "$WT/target"
printf '1' >"$T/exitcodes"; printf 'ship-pr: gate failed\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "target-nomerge: exit $RC"
[ -d "$WT/target" ] || fail "target-nomerge: target/ removed on a non-merge"

reset_stub; setup_case target-none
printf '0' >"$T/exitcodes"
run_ship
[ "$RC" -eq 0 ] || fail "target-none: exit $RC"
! grep -q "target" "${S%.state}.journal" || fail "target-none: unexpected journal line"

# merge_gate=gate is retired: CI on the exact head and review verdict gate shipping.
reset_stub; setup_case retired-merge-gate
printf 'merge_gate=gate\n' >>"$S"
run_ship
[ "$RC" -eq 2 ] || fail "retired-merge-gate: exit $RC, want 2: $OUT"
expect_line1 "PRECONDITION merge_gate=retired" retired-merge-gate
grep -Fq "Repair command: tkt-state $S set merge_gate ci" <<<"$OUT" \
  || fail "retired-merge-gate: repair command missing: [$OUT]"
[ "$(grep -c '^ship-pr|' "$T/calls.log" || true)" -eq 0 ] || fail "retired-merge-gate: ship-pr was called"

# A P3-only incomplete verify records its head for tkt-ship's ship-pr call.
reset_stub; setup_case incomplete-p3
mkdir -p "$CDIR/origin.git"
git init -q --bare "$CDIR/origin.git"
git -C "$WT" checkout -qb feature
git -C "$WT" remote add origin "$CDIR/origin.git"
git -C "$WT" push -q -u origin feature
OLD="$(git -C "$WT" rev-parse HEAD^)"
git -C "$WT" update-ref refs/remotes/origin/main "$OLD"
grep -v '^reviewed=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf 'reviewed=%s\nbranch=feature\nmodel.verify=verify-model\nround=0\nfixopen=0\n' "$OLD" >>"$S"
printf 'P1 src/a.go:1 — initial finding\n' >"$CDIR/verify-findings.md"
cat >"$T/bin/review-pr" <<'EOF'
#!/usr/bin/env bash
printf 'FIX-INCOMPLETE round=1\nP3 src/a.go:3 — non-blocking finding\n'
EOF
chmod +x "$T/bin/review-pr"
run_rc=0
verify_out="$(bash "$TKT_VERIFY" "$S" --findings "$CDIR/verify-findings.md" 2>"$CDIR/verify-stderr")" || run_rc=$?
[ "$run_rc" -eq 1 ] || fail "P3-only tkt-verify exited $run_rc: $verify_out $(cat "$CDIR/verify-stderr")"
head -n 1 <<<"$verify_out" | grep -q 'TKT tkt-verify FIX-INCOMPLETE' || fail "P3-only tkt-verify verdict changed: $verify_out"
[ "$(bash "$REAL_BIN/tkt-state" "$S" get reviewed)" = "$H" ] \
  || fail "P3-only verify did not record the head needed for ship-pr"
printf '%s' "$H" >"$T/incomplete-p3-expected"
printf '0' >"$T/exitcodes"
run_ship
[ "$RC" -eq 0 ] || fail "P3-only reviewed head ship exited $RC: $OUT"
expect_line1 "MERGED sha=" "P3-only reviewed head"
grep -Fq -- "--reviewed $H" "$T/calls.log" \
  || fail "ship-pr did not receive the P3-only verify head: $(cat "$T/calls.log")"
reviewed_arg="$(grep -A1 -x -F 'arg|--reviewed' "$T/calls.log" | sed -n '2s/^arg|//p')"
[ "$reviewed_arg" = "$H" ] || fail "ship-pr reviewed arg [$reviewed_arg] wants [$H]"
log_file="$(sed -n 's/.* log=//p' <<<"$(head -n 1 <<<"$OUT")")"
grep -Fq 'review-verdict: incomplete-p3' "$log_file" || fail "ship-pr did not reach incomplete-p3"

# MERGED reports a scoped retirement for the caller and prints dependents without invoking lanecheck.
reset_stub; setup_case merged-lane
printf '0' >"$T/exitcodes"; printf 'cafef00d1234' >"$T/sha"
printf 'dependents=ticket-1473\ndependents=run/fiber-1473-lane\n' >>"$S"
: >"$T/lanecheck-forbidden"
run_ship
[ "$RC" -eq 0 ] || fail "merged-lane: exit $RC"
expect_line1 "MERGED sha=cafef00d1234 " merged-lane
[ "$(head -n 1 <<<"$OUT" | cut -d' ' -f1-3)" = 'TKT tkt-ship MERGED' ] || fail "merged-lane: tkt-ship verdict is not first"
[ "$(sed -n '2p' <<<"$OUT")" = 'RETIRE issue=515' ] || fail "merged-lane: RETIRE is not immediately after verdict: [$OUT]"
grep -Fxq 'RETIRE issue=515' <<<"$OUT" || fail "merged-lane: missing lane-scoped RETIRE line: [$OUT]"
! grep -q '^RETIRE .*session=' <<<"$OUT" || fail "merged-lane: emitted session absent from state: [$OUT]"
[ ! -e "$T/lanecheck-called" ] || fail "merged-lane: lanecheck was called"
grep -Fxq 'DEPENDENT ticket-1473' <<<"$OUT" || fail "merged-lane: dependent ticket was not printed"
grep -Fxq 'DEPENDENT run/fiber-1473-lane' <<<"$OUT" || fail "merged-lane: dependent roster name was not printed"

# A part state scopes the RETIRE instruction to that part.
reset_stub; setup_case merged-part2
printf '0' >"$T/exitcodes"; printf 'cafef00d1234' >"$T/sha"
printf 'part=2\n' >>"$S"
: >"$T/lanecheck-forbidden"
run_ship
[ "$RC" -eq 0 ] || fail "merged-part2: exit $RC"
expect_line1 "MERGED sha=cafef00d1234 " merged-part2
[ "$(sed -n '2p' <<<"$OUT")" = 'RETIRE issue=515 part=2' ] || fail "merged-part2: RETIRE is not immediately after verdict: [$OUT]"
grep -Fxq 'RETIRE issue=515 part=2' <<<"$OUT" || fail "merged-part2: missing part-scoped RETIRE line: [$OUT]"
[ ! -e "$T/lanecheck-called" ] || fail "merged-part2: lanecheck was called"

# Held state markers refuse shipping before ship-pr or any state-file write.
for hold_key in owner_held surveyor_sequence; do
  reset_stub; setup_case "held-$hold_key"
  printf '0' >"$T/exitcodes"
  bash "$REAL_BIN/tkt-state" "$S" set "$hold_key" held || fail "$hold_key: could not set hold marker"
  cp "$S" "$CDIR/state-before"
  run_ship
  [ "$RC" -ne 0 ] || fail "$hold_key: tkt-ship did not refuse (rc=$RC)"
  expect_line1 "PRECONDITION" "$hold_key"
  grep -Fq "$hold_key" <<<"$OUT" || fail "$hold_key: refusal does not name the key: [$OUT]"
  [ "$(grep -c '^ship-pr|' "$T/calls.log" || true)" -eq 0 ] || fail "$hold_key: ship-pr was called"
  cmp -s "$CDIR/state-before" "$S" || fail "$hold_key: state file changed on refusal"
done

# --- accepted plan verdicts and a missing verdict key preserve ship behavior ---
for accepted in ok lines; do
  reset_stub; setup_case "verdict-$accepted"
  printf '0' >"$T/exitcodes"
  printf 'Base: %s\n\n## Files\n\n- `src/a.go`\n\n## Gate\n\n`true`\n' "$H" >"$CDIR/plan.md"
  printf 'plan=%s\nplan_verdict=%s\nplan_verdict_hash=%s\n' \
    "$CDIR/plan.md" "$accepted" "$(git hash-object "$CDIR/plan.md")" >>"$S"
  run_ship
  [ "$RC" -eq 0 ] || fail "$accepted verdict permits ship (rc=$RC)"
  expect_line1 "MERGED sha=" "$accepted verdict permits ship"
done

reset_stub; setup_case verdict-absent
printf '0' >"$T/exitcodes"
printf 'Base: %s\n\n## Files\n\n- `src/a.go`\n\n## Gate\n\n`true`\n' "$H" >"$CDIR/plan.md"
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
run_ship
[ "$RC" -eq 0 ] || fail "missing plan verdict key permits ship (rc=$RC)"
expect_line1 "MERGED sha=" "missing plan verdict key permits ship"

# --- a takeover uses its recorded gate without a plan file and names its PR ---
reset_stub; setup_case takeover
printf '0' >"$T/exitcodes"
printf 'Title\n\nImplemented by: m/a\n' >"$T/prbody"
printf 'plan=takeover #123\ngate=bash test/run && bash bin/check-pack\nmerge_gate=ci\n' >>"$S"
run_ship
[ "$RC" -eq 0 ] || fail "takeover: exit $RC: $OUT"
expect_line1 "MERGED sha=" takeover
[ "$(grep -Fc 'Takeover of #123: no plan; review against the ticket.' "$T/prbody")" -eq 1 ] || fail "takeover line missing or duplicated in PR body: $(cat "$T/prbody")"
[ "$(grep -c -x -F 'arg|--gate' "$T/calls.log" || true)" -eq 0 ] || fail "takeover gate is not passed to ship-pr: $(cat "$T/calls.log")"

reset_stub; setup_case takeover-note-fail
printf '0' >"$T/exitcodes"
printf 'plan=takeover #123\ngate=bash test/run\nmerge_gate=ci\n' >>"$S"
printf 'Title\n' >"$T/prbody"
: >"$T/body-write-fail"
run_ship
[ "$RC" -eq 0 ] || fail "takeover body-write failure remains informational: exit $RC"
expect_line1 "MERGED sha=" "takeover body-write failure"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "takeover body-write failure still invokes ship-pr"
grep -q 'warning: cannot update PR 7 body' "$CDIR/stderr" || fail "takeover body-write failure warns: $(cat "$CDIR/stderr")"

# --- ordinary missing plan reaches ship-pr's state fence; takeovers need a gate ---
reset_stub; setup_case no-plan
printf '5' >"$T/exitcodes"
printf 'ship-pr: refused SHIP ticket state has no plan or takeover fence\n' >"$T/shiplog"
printf 'merge_gate=ci\n' >>"$S"
run_ship
[ "$RC" -eq 1 ] || fail "ordinary missing plan: exit $RC: $OUT $(cat "$CDIR/stderr")"
expect_line1 "SHIP" "ordinary missing plan"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "ordinary missing plan did not reach ship-pr"

reset_stub; setup_case bare-takeover
printf 'plan=takeover\ngate=bash test/run\nmerge_gate=ci\n' >>"$S"
run_ship
[ "$RC" -eq 2 ] || fail "bare takeover: exit $RC"
case "$OUT" in *takeover*) ;; *) fail "bare takeover refusal does not name takeover: [$OUT]" ;; esac
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "bare takeover invoked ship-pr"

reset_stub; setup_case takeover-no-gate
printf 'plan=takeover #123\nmerge_gate=ci\n' >>"$S"
run_ship
[ "$RC" -eq 2 ] || fail "takeover without gate: exit $RC"
case "$OUT" in *gate*) ;; *) fail "takeover without gate refusal does not name gate: [$OUT]" ;; esac
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "takeover without gate invoked ship-pr"

# --- flake note on stderr text ---
reset_stub; setup_case flake
printf '0' >"$T/exitcodes"
printf 'CI failure outside the diff (x); rerunning failed jobs once -- file the flake\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 0 ] || fail "flake: exit $RC"
expect_line1 "MERGED sha=" flake
case "$OUT" in *FLAKE-NOTE*) ;; *) fail "flake: no FLAKE-NOTE" ;; esac

# --- 124 rerun loop ends PENDING after three reruns ---
reset_stub; setup_case pending
printf '124' >"$T/exitcodes"
run_ship
[ "$RC" -eq 1 ] || fail "pending: exit $RC"
expect_line1 "PENDING attempts=4" pending
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 4 ] || fail "pending: wants 4 ship-pr calls"

# --- 124 then success merges ---
reset_stub; setup_case retry
printf '124 0' >"$T/exitcodes"
run_ship
[ "$RC" -eq 0 ] || fail "retry: exit $RC"
expect_line1 "MERGED sha=" retry
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 2 ] || fail "retry: wants 2 ship-pr calls"

# --- CI-FAIL with panics, diff flags and mutant lines ---
reset_stub; setup_case cifail
printf '1' >"$T/exitcodes"
printf 'ship-pr: CI failed\n' >"$T/shiplog"
cat >"$T/failures-log" <<'LOGEOF'
=== CI / unit (11): failure
##[error] failing step: run unit tests
thread 'x' panicked at src/a.go:10:5
--- FAIL: TestFoo
=== CI / mutants-shard-2 (12): failure
MISSED mutant src/a.go:12
TIMEOUT mutant src/b.go:3
thread 'y' panicked at vendor/other.go:1:2
LOGEOF
run_ship
[ "$RC" -eq 1 ] || fail "cifail: exit $RC"
expect_line1 "CI-FAIL jobs=2 inside-diff=1 mutants=2" cifail
grep -F -q "gh-ci|LINES=300|cwd=$WT|failures --pr 7 --repo acme/repo" "$T/calls.log" || fail "cifail: gh-ci not called with LINES=300, --repo and worktree cwd"
case "$OUT" in *"job: CI / unit (11)"*) ;; *) fail "cifail: no job name" ;; esac
case "$OUT" in *"panic [in-diff]: thread 'x' panicked at src/a.go"*) ;; *) fail "cifail: no in-diff panic" ;; esac
case "$OUT" in *"panic [outside]: thread 'y' panicked at vendor/other.go"*) ;; *) fail "cifail: no outside panic" ;; esac
case "$OUT" in *"mutant: MISSED mutant src/a.go:12"*) ;; *) fail "cifail: no MISSED line" ;; esac
case "$OUT" in *"mutant: TIMEOUT mutant src/b.go:3"*) ;; *) fail "cifail: no TIMEOUT line" ;; esac
expect_journal cifail CI-FAIL

# --- CI-FAIL on a multi-file diff: the list must reach awk whole (#787) ---
reset_stub; setup_case cifail-multi
printf 'x\n' >"$WT/src/b.go"
git -C "$WT" -c user.email=t@t -c user.name=t add -A
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m two
NH="$(git -C "$WT" rev-parse HEAD)"
grep -v '^head=' "$S" >"$S.n"
printf 'head=%s\n' "$NH" >>"$S.n"
mv "$S.n" "$S"
printf '%s' "$NH" >"$T/prhead"
printf '1' >"$T/exitcodes"
printf 'ship-pr: CI failed\n' >"$T/shiplog"
cat >"$T/failures-log" <<'LOGEOF'
=== CI / unit (11): failure
##[error] failing step: run unit tests
thread 'x' panicked at src/b.go:10:5
LOGEOF
run_ship
[ "$RC" -eq 1 ] || fail "cifail-multi: exit $RC"
expect_line1 "CI-FAIL jobs=1 inside-diff=1 mutants=0" cifail-multi
case "$OUT" in *"panic [in-diff]: thread 'x' panicked at src/b.go"*) ;; *) fail "cifail-multi: no in-diff panic in second file" ;; esac
expect_journal cifail-multi CI-FAIL

# --- gate failure skips gh-ci ---
reset_stub; setup_case gatefail
printf '1' >"$T/exitcodes"
printf 'ship-pr: gate failed\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "gatefail: exit $RC"
expect_line1 "GATE-FAIL" gatefail
grep -q '^gh-ci|' "$T/calls.log" && fail "gatefail: gh-ci must not run"

# --- merge error but GitHub says MERGED ---
reset_stub; setup_case remerged
printf '1' >"$T/exitcodes"
printf 'ship-pr: gh pr merge failed\n' >"$T/shiplog"
printf 'MERGED' >"$T/ghstate"
run_ship
[ "$RC" -eq 0 ] || fail "remerged: exit $RC"
expect_line1 "MERGED" remerged
grep -q '^gh|' "$T/calls.log" || fail "remerged: gh pr view not called"

# --- merge error, still open ---
reset_stub; setup_case mergefail
printf '1' >"$T/exitcodes"
printf 'ship-pr: merge status could not be confirmed after 12 polls\n' >"$T/shiplog"
printf 'OPEN' >"$T/ghstate"
run_ship
[ "$RC" -eq 1 ] || fail "mergefail: exit $RC"
expect_line1 "MERGE-FAIL" mergefail

# --- lost-race merge error, still open ---
reset_stub; setup_case lostrace
printf '1' >"$T/exitcodes"
printf 'ship-pr: gh pr merge failed: lost the race to origin/main (the rebased head lost the race again); rerun: bash /x/ship-pr 7\n' >"$T/shiplog"
printf 'OPEN' >"$T/ghstate"
run_ship
[ "$RC" -eq 1 ] || fail "lostrace: exit $RC"
expect_line1 "MERGE-FAIL" lostrace

# --- lost-race merge error but GitHub says MERGED ---
reset_stub; setup_case lostremerged
printf '1' >"$T/exitcodes"
printf 'ship-pr: gh pr merge failed: lost the race to origin/main (the rebased head lost the race again); rerun: bash /x/ship-pr 7\n' >"$T/shiplog"
printf 'MERGED' >"$T/ghstate"
run_ship
[ "$RC" -eq 0 ] || fail "lostremerged: exit $RC"
expect_line1 "MERGED" lostremerged

# --- conflict ---
reset_stub; setup_case conflict
printf '3' >"$T/exitcodes"
printf 'ship-pr: rebase onto origin/main conflicts\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "conflict: exit $RC"
expect_line1 "CONFLICT" conflict

# --- patch changed ---
reset_stub; setup_case patch
printf '4' >"$T/exitcodes"
run_ship
[ "$RC" -eq 1 ] || fail "patch: exit $RC"
expect_line1 "PATCH-CHANGED head=$H" patch

# A PATCH-CHANGED head already covered by the last verify points to tkt-verify.
reset_stub; setup_case patch-ruling-verify
printf '4' >"$T/exitcodes"
findings_path="$CDIR/findings.md"
printf 'P2 src/a.go:1 — recorded finding\n' >"$findings_path"
old_verify_head="$(git -C "$WT" rev-parse HEAD^)"
printf 'verify.head=%s\nverify.round=1\nfix_round.2.verify_head=%s\nfindings=%s\n' \
  "$old_verify_head" "$H" "$findings_path" >>"$S"
run_ship
[ "$RC" -eq 1 ] || fail "patch-ruling-verify: exit $RC"
expect_line1 "PATCH-CHANGED head=$H" patch-ruling-verify
case "$OUT" in *"Ruling route: tkt-verify $S --ruling <comment> --findings $findings_path"*) ;; *) fail "patch-ruling-verify: missing tkt-verify ruling hint: $OUT" ;; esac
case "$OUT" in *--unverified-fixes*) fail "patch-ruling-verify: retained ship-pr's unusable --unverified-fixes hint" ;; esac

# --- body lines missing ---
reset_stub; setup_case body
printf '5' >"$T/exitcodes"
printf 'missing body line: Resolves #515\nship-pr: BODY text needs a required line\nship-pr: refused BODY\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "body: exit $RC"
expect_line1 "BODY" body
case "$OUT" in *"missing body line: Resolves #515"*) ;; *) fail "body: digest misses the line" ;; esac

# --- a mutants refusal reports the family named by ship-pr ---
reset_stub; setup_case mutants-refusal
printf '5' >"$T/exitcodes"
printf 'ship-pr: refused MUTANTS\nmutants gate needs zero-proof evidence\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "mutants-refusal: exit $RC"
expect_line1 "MUTANTS" mutants-refusal
case "$OUT" in *"mutants gate needs zero-proof evidence"*) ;; *) fail "mutants-refusal: digest misses ship-pr log tail" ;; esac

# --- a review refusal reports the family named by ship-pr ---
reset_stub; setup_case review-refusal
printf '5' >"$T/exitcodes"
printf 'ship-pr: refused REVIEW\nreview state needs a scoped verify\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "review-refusal: exit $RC"
expect_line1 "REVIEW" review-refusal
case "$OUT" in *"review state needs a scoped verify"*) ;; *) fail "review-refusal: digest misses ship-pr log tail" ;; esac

# --- an unclassified exit 5 is an honest SHIP outcome, not a guessed family ---
reset_stub; setup_case unclassified
printf '5' >"$T/exitcodes"
printf 'ship-pr: refusal wording changed\ninspect this ship-pr failure\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "unclassified: exit $RC"
expect_line1 "SHIP" unclassified
case "$OUT" in *"inspect this ship-pr failure"*) ;; *) fail "unclassified: digest misses ship-pr log tail" ;; esac

# --- precondition ---
reset_stub; setup_case precond
printf '2' >"$T/exitcodes"
printf 'ship-pr: no such worktree\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 2 ] || fail "precond: exit $RC"
expect_line1 "PRECONDITION" precond

# --- unknown exit ---
reset_stub; setup_case unknown
printf '7' >"$T/exitcodes"
run_ship
[ "$RC" -eq 3 ] || fail "unknown: exit $RC"
expect_line1 "UNKNOWN rc=7" unknown

# --- missing pr on measurement reports the recoverable branch PR number ---
reset_stub; setup_case measurement-open-pr
setup_missing_pr_plan measurement
printf '[{"number":42}]' >"$T/pr-list"
run_ship
[ "$RC" -eq 2 ] || fail "measurement-open-pr: exit $RC"
expect_line1 "PRECONDITION missing=pr" measurement-open-pr
case "$OUT" in *"Repair command: tkt-state $S set pr 42"*) ;; *) fail "measurement-open-pr: missing exact PR repair: [$OUT]" ;; esac
grep -Fq 'gh|pr list -R acme/repo --head topic-branch --state open --json number' "$T/calls.log" || fail "measurement-open-pr: did not look up the open branch PR"

# --- missing pr on measurement with no open branch PR ends at the gate ---
reset_stub; setup_case measurement-no-pr
setup_missing_pr_plan measurement
printf '[]' >"$T/pr-list"
run_ship
[ "$RC" -eq 2 ] || fail "measurement-no-pr: exit $RC"
expect_line1 "PRECONDITION missing=pr" measurement-no-pr
case "$OUT" in *"Outcome: measurement ends in the gate; no branch PR to ship"*) ;; *) fail "measurement-no-pr: missing no-PR outcome: [$OUT]" ;; esac

# --- other outcomes retain the tkt-build repair without a branch lookup ---
reset_stub; setup_case nonmeasurement-missing-pr
setup_missing_pr_plan pr
run_ship
[ "$RC" -eq 2 ] || fail "nonmeasurement-missing-pr: exit $RC"
expect_line1 "PRECONDITION missing=pr" nonmeasurement-missing-pr
case "$OUT" in *"Repair command: tkt-build $S --from review"*) ;; *) fail "nonmeasurement-missing-pr: missing tkt-build repair: [$OUT]" ;; esac
! grep -q '^gh|pr list ' "$T/calls.log" || fail "nonmeasurement-missing-pr: unexpectedly looked up a branch PR"

# --- missing state key exits 2 naming it on stdout and stderr ---
reset_stub; setup_case missingkey
grep -v '^pr=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
run_ship
[ "$RC" -eq 2 ] || fail "missingkey: exit $RC"
expect_line1 "PRECONDITION missing=pr" missingkey
grep -q 'missing key: pr' "$CDIR/stderr" || fail "missingkey: stderr does not name pr"
case "$OUT" in *pr*) ;; *) fail "missingkey: output does not name pr" ;; esac

# --- missing head key exits 2 naming it on stdout and stderr ---
reset_stub; setup_case nohead
grep -v '^head=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
run_ship
[ "$RC" -eq 2 ] || fail "nohead: exit $RC"
expect_line1 "PRECONDITION missing=head" nohead
grep -q 'missing key: head' "$CDIR/stderr" || fail "nohead: stderr does not name head"

# --- missing reviewed distinguishes a gate-blocked review and names its repair ---
reset_stub; setup_case missingreviewed-gatefailed
grep -v '^reviewed=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf 'review_status=gate-failed\n' >>"$S"
run_ship
[ "$RC" -eq 2 ] || fail "missingreviewed-gatefailed: exit $RC"
expect_line1 "PRECONDITION missing=reviewed" missingreviewed-gatefailed
case "$OUT" in *"tkt-build $S --from gate"*) ;; *) fail "missingreviewed-gatefailed: refusal names the gate repair command: [$OUT]" ;; esac

# A gate that exited 75 (gate-retry) names the same gate repair.
reset_stub; setup_case missingreviewed-gateretry
grep -v '^reviewed=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf 'review_status=gate-retry\n' >>"$S"
run_ship
[ "$RC" -eq 2 ] || fail "missingreviewed-gateretry: exit $RC"
expect_line1 "PRECONDITION missing=reviewed" missingreviewed-gateretry
case "$OUT" in *"review_status=gate-retry"*"tkt-build $S --from gate"*) ;; *) fail "missingreviewed-gateretry: refusal names the gate repair command: [$OUT]" ;; esac

# A deliberately skipped review is distinct from work blocked by the gate.
reset_stub; setup_case missingreviewed-skipped
grep -v '^reviewed=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf 'review_status=skipped\n' >>"$S"
run_ship
[ "$RC" -eq 2 ] || fail "missingreviewed-skipped: exit $RC"
expect_line1 "PRECONDITION missing=reviewed" missingreviewed-skipped
case "$OUT" in *"review_status=skipped"*"tkt-build $S --from review"*) ;; *) fail "missingreviewed-skipped: refusal distinguishes deliberate skip and names review repair: [$OUT]" ;; esac

# --- head drift exits 3 naming all three SHAs on stdout and stderr ---
reset_stub; setup_case drift
grep -v '^head=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf 'head=%s\n' dead00000000000000000000000000000000000000 >>"$S"
run_ship
[ "$RC" -eq 3 ] || fail "drift: exit $RC"
expect_line1 "DRIFT state=dead00000000000000000000000000000000000000" drift
case "$OUT" in *"$H"*) ;; *) fail "drift: worktree/PR HEAD not named" ;; esac
grep -q 'dead00000000000000000000000000000000000000' "$CDIR/stderr" || fail "drift: stderr misses state head"
grep -q "$H" "$CDIR/stderr" || fail "drift: stderr misses worktree HEAD"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "drift: ship-pr must not run"

# --- PR head drift exits 3 naming all three SHAs ---
reset_stub; setup_case prdrift
printf '%s' 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb' >"$T/prhead"
run_ship
[ "$RC" -eq 3 ] || fail "prdrift: exit $RC"
expect_line1 "DRIFT state=$H worktree=$H pr=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" prdrift
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "prdrift: ship-pr must not run"

# --- clean merge of main onto the state head (DECISION-2506-1) ---
# cm_advance_main <file> <content>: new commit on origin/main, worktree HEAD kept.
# Prints the new main sha.
cm_advance_main() {
  local cur m
  cur="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" checkout -q --detach origin/main || fail "cm: checkout main"
  mkdir -p "$(dirname "$WT/$1")"
  printf '%s\n' "$2" >"$WT/$1"
  git -C "$WT" add "$1"
  git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m "main $1" || fail "cm: commit main"
  m="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" update-ref refs/remotes/origin/main "$m"
  git -C "$WT" checkout -q --detach "$cur" || fail "cm: return to head"
  printf '%s\n' "$m"
}
cm_ship() { # name: set PR head to worktree HEAD and ship
  printf '%s' "$(git -C "$WT" rev-parse HEAD)" >"$T/prhead"
  run_ship
}

reset_stub; setup_case cm-clean
printf '0' >"$T/exitcodes"
M1="$(cm_advance_main docs-one.md one)"
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-ff -m m1 "$M1" >/dev/null || fail "cm-clean: merge"
MH1="$(git -C "$WT" rev-parse HEAD)"
cm_ship
[ "$RC" -eq 0 ] || fail "cm-clean: exit $RC: $OUT"
expect_line1 "MERGED sha=" cm-clean
[ "$(bash "$REAL_BIN/tkt-state" "$S" get head)" = "$MH1" ] || fail "cm-clean: head not advanced"
grep -q "merge-of-main head $H -> $MH1" "${S%.state}.journal" || fail "cm-clean: journal lacks merge-of-main"
grep -Fq -- "--reviewed rev123" "$T/calls.log" || fail "cm-clean: ship-pr reviewed arg changed"

# State as tkt-verify's carry-forward leaves it (#2577): reviewed = a clean merge of
# main onto the reviewed head with an unchanged patch-id; head still the pre-merge head.
reset_stub; setup_case cm-carried-reviewed
printf '0' >"$T/exitcodes"
M1="$(cm_advance_main docs-carry.md carry)"
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-ff -m m1 "$M1" >/dev/null || fail "cm-carried: merge"
MH1="$(git -C "$WT" rev-parse HEAD)"
grep -v '^reviewed=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf 'reviewed=%s\n' "$MH1" >>"$S"
printf '2026-12-15T00:00:00Z tkt-verify carry-reviewed %s -> %s merge-of-main patch-id %s\n' \
  "$H" "$MH1" "$(printf '%040d' 1)" >"${S%.state}.journal"
printf '%s' "$MH1" >"$T/incomplete-p3-expected"
cm_ship
[ "$RC" -eq 0 ] || fail "cm-carried: exit $RC: $OUT $(cat "$CDIR/stderr")"
expect_line1 "MERGED sha=" cm-carried
reviewed_arg="$(grep -A1 -x -F 'arg|--reviewed' "$T/calls.log" | sed -n '2s/^arg|//p')"
[ "$reviewed_arg" = "$MH1" ] || fail "cm-carried: ship-pr reviewed arg [$reviewed_arg] wants [$MH1]"

# second clean merge on top of the first
reset_stub; setup_case cm-twice
printf '0' >"$T/exitcodes"
M1="$(cm_advance_main docs-one.md one)"
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-ff -m m1 "$M1" >/dev/null || fail "cm-twice: merge 1"
MH1="$(git -C "$WT" rev-parse HEAD)"
cm_ship
[ "$RC" -eq 0 ] || fail "cm-twice: first exit $RC: $OUT"
M2="$(cm_advance_main docs-two.md two)"
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-ff -m m2 "$M2" >/dev/null || fail "cm-twice: merge 2"
MH2="$(git -C "$WT" rev-parse HEAD)"
cm_ship
[ "$RC" -eq 0 ] || fail "cm-twice: second exit $RC: $OUT"
[ "$(bash "$REAL_BIN/tkt-state" "$S" get head)" = "$MH2" ] || fail "cm-twice: head not advanced twice"
[ "$(grep -c 'merge-of-main' "${S%.state}.journal")" -eq 2 ] || fail "cm-twice: want two merge-of-main lines"

# conflicted merge resolved by hand: refused
reset_stub; setup_case cm-conflict
M1="$(cm_advance_main src/a.go theirs)"
git -C "$WT" -c user.email=t@t -c user.name=t merge --no-ff -m m1 "$M1" >/dev/null 2>&1 && fail "cm-conflict: expected conflict"
printf 'resolved\n' >"$WT/src/a.go"
git -C "$WT" add src/a.go
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m resolved || fail "cm-conflict: commit"
cm_ship
[ "$RC" -eq 3 ] || fail "cm-conflict: exit $RC"
expect_line1 "DRIFT state=$H" cm-conflict
[ "$(bash "$REAL_BIN/tkt-state" "$S" get head)" = "$H" ] || fail "cm-conflict: head moved"

# clean merge plus a hand edit amended in: refused
reset_stub; setup_case cm-edit
M1="$(cm_advance_main docs-one.md one)"
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-ff -m m1 "$M1" >/dev/null || fail "cm-edit: merge"
printf 'extra\n' >"$WT/extra.txt"
git -C "$WT" add extra.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --amend --no-edit || fail "cm-edit: amend"
cm_ship
[ "$RC" -eq 3 ] || fail "cm-edit: exit $RC"
expect_line1 "DRIFT state=$H" cm-edit

# second parent not on origin/main: refused
reset_stub; setup_case cm-offmain
cur="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" checkout -q --detach "$cur^"
printf 'side\n' >"$WT/side.txt"
git -C "$WT" add side.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m side || fail "cm-offmain: side"
SIDE="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" checkout -q --detach "$cur"
git -C "$WT" -c user.email=t@t -c user.name=t merge -q --no-ff -m m1 "$SIDE" >/dev/null || fail "cm-offmain: merge"
cm_ship
[ "$RC" -eq 3 ] || fail "cm-offmain: exit $RC"
expect_line1 "DRIFT state=$H" cm-offmain

# --- held ship lock exits 2 naming the holder's pid ---
reset_stub; setup_case locked
mkdir "$S.lock"
printf '12345\n' >"$S.lock/pid"
run_ship
[ "$RC" -eq 2 ] || fail "locked: exit $RC"
expect_line1 "BUSY holder=12345" locked
grep -q '12345' "$CDIR/stderr" || fail "locked: stderr does not name pid"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "locked: ship-pr must not run"
rm -rf "$S.lock"

# --- live holder pid on <state>.lock exits 2 naming the pid, ship-pr not invoked ---
reset_stub; setup_case livelock
mkdir "$S.lock"
printf '%s\n' "$$" >"$S.lock/pid"
run_ship
[ "$RC" -eq 2 ] || fail "livelock: exit $RC"
expect_line1 "BUSY holder=$$" livelock
grep -q "$$" "$CDIR/stderr" || fail "livelock: stderr does not name pid"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "livelock: ship-pr must not run"
rm -rf "$S.lock"

# --- lock pid file is "<host> <pid>"; a dead same-host holder is cleared; the rest stay BUSY ---
dead_sub() { ( : ) & dead_pid=$!; wait "$dead_pid"; }
this_host="$(hostname)"
reset_stub; setup_case lockfmt
printf "0" >"$T/exitcodes"
rm -f "$T/lockseen"
STUB_LOCKPID="$S.lock/pid" run_ship
[ "$RC" -eq 0 ] || fail "lockfmt: exit $RC"
[ "$(cat "$T/lockseen")" = "$this_host $(cat "$T/lockseen" | awk '{print $2}')" ] || fail "lockfmt: pid file [$(cat "$T/lockseen")]"
case "$(awk '{print $2}' "$T/lockseen")" in ''|*[!0-9]*) fail "lockfmt: pid not numeric" ;; esac

reset_stub; setup_case lockstale
printf "0" >"$T/exitcodes"
dead_sub
mkdir "$S.lock"; printf '%s %s\n' "$this_host" "$dead_pid" >"$S.lock/pid"
run_ship
[ "$RC" -eq 0 ] || fail "lockstale: exit $RC"
expect_journal lockstale "removed stale lock holder=$this_host $dead_pid"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -ge 1 ] || fail "lockstale: ship-pr must run"
[ ! -d "$S.lock" ] || fail "lockstale: lock left behind"

reset_stub; setup_case lockotherhost
dead_sub
mkdir "$S.lock"; printf 'otherhost-not-this-host %s\n' "$dead_pid" >"$S.lock/pid"
run_ship
[ "$RC" -eq 2 ] || fail "lockotherhost: exit $RC"
expect_line1 "BUSY holder=$dead_pid host=otherhost-not-this-host" lockotherhost
[ -d "$S.lock" ] || fail "lockotherhost: lock removed"
rm -rf "$S.lock"

reset_stub; setup_case lockbare
dead_sub
mkdir "$S.lock"; printf '%s\n' "$dead_pid" >"$S.lock/pid"
run_ship
[ "$RC" -eq 2 ] || fail "lockbare: exit $RC"
expect_line1 "BUSY holder=$dead_pid" lockbare
[ -d "$S.lock" ] || fail "lockbare: lock removed"
rm -rf "$S.lock"

reset_stub; setup_case locklivehost
mkdir "$S.lock"; printf '%s %s\n' "$this_host" "$$" >"$S.lock/pid"
run_ship
[ "$RC" -eq 2 ] || fail "locklivehost: exit $RC"
expect_line1 "BUSY holder=$$ host=$this_host" locklivehost
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "locklivehost: ship-pr must not run"
rm -rf "$S.lock"

# --- legacy body keys are ignored; state-backed ship receives the state file ---
reset_stub; setup_case flags
printf '0' >"$T/exitcodes"
printf 'body_has=%s\n' 'Resolves #515' 'Co-authored-by: T' >>"$S"
printf 'outside_plan=%s\n' 'src/outside-a.go' 'src/outside-b.go' >>"$S"
printf 'body_ends=%s\n' 'Co-authored with Claude Code.' >>"$S"
printf 'unverified text\n' >"$CDIR/unverified.md"
printf 'unverified=%s\n' "$CDIR/unverified.md" >>"$S"
printf 'merge_gate=%s\n' ci >>"$S"
printf 'merge_check=%s\n' 'cargo check --all-targets' >>"$S"
printf 'env=%s\n' 'FOO=1 BAR=2' >>"$S"
printf '# Plan\n\n## Gate\n\n`bash test/gate.sh`\n' >"$CDIR/plan.md"
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
run_ship
[ "$RC" -eq 0 ] || fail "flags: exit $RC"
[ "$(grep -c -x -F 'arg|--body-has' "$T/calls.log" || true)" -eq 0 ] || fail "flags: no body-has args: $(cat "$T/calls.log")"
[ "$(grep -c -x -F 'arg|--body-ends' "$T/calls.log" || true)" -eq 0 ] || fail "flags: no body-ends args: $(cat "$T/calls.log")"
[ "$(grep -c -x -F 'arg|--outside-plan' "$T/calls.log" || true)" -eq 0 ] || fail "flags: no body-derived outside-plan args: $(cat "$T/calls.log")"
[ "$(grep -c -x -F 'arg|--ticket-state' "$T/calls.log")" -eq 1 ] || fail "flags: state path reaches ship-pr: $(cat "$T/calls.log")"
got="$(grep -A1 -x -F 'arg|--ticket-state' "$T/calls.log" | sed -n 2p)"
[ "$got" = "arg|$S" ] || fail "flags: ticket-state path is absolute and correct: [$got]"
grep -F -q -- "--unverified-fixes $CDIR/unverified.md" "$T/calls.log" || fail "flags: unverified missing"
grep -F -q -- '--merge-check FOO=1 BAR=2 cargo check --all-targets' "$T/calls.log" || fail "flags: merge-check missing"
[ "$(grep -c -x -F 'arg|--gate' "$T/calls.log" || true)" -eq 0 ] || fail "flags: no local gate passed to ship-pr"
[ "$(grep -c 'ignoring legacy body' "$CDIR/stderr")" -eq 1 ] || fail "flags: one warning for legacy body state: $(cat "$CDIR/stderr")"

# --- a recorded grant and tkt-gate PASS allow an empty PR body to ship ---
reset_stub; setup_case empty-body-state
printf '0' >"$T/exitcodes"
printf 'round=3\ngrant.3=717 https://example.invalid/ruling\nbody_has=Recorded ruling: https://example.invalid/ruling\n' >>"$S"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$H" || fail "empty-body-state: journal the gate pass"
: >"$T/prbody"
run_ship
[ "$RC" -eq 0 ] || fail "empty-body-state: exit $RC: $OUT $(cat "$CDIR/stderr")"
expect_line1 "MERGED sha=" empty-body-state
[ "$(grep -c -x -F 'arg|--ticket-state' "$T/calls.log")" -eq 1 ] || fail "empty-body-state: ticket state passed"
[ "$(grep -c -x -F 'arg|--body-has' "$T/calls.log" || true)" -eq 0 ] || fail "empty-body-state: grant body line not passed"
[ -s "$T/prbody" ] || fail "empty-body-state: state-authoritative ship does not require body content"

# --- merge_check reaches ship-pr for a CI merge gate ---
reset_stub; setup_case mergecheck-ci
printf '0' >"$T/exitcodes"
printf 'merge_gate=%s\n' ci >>"$S"
printf 'merge_check=%s\n' 'cargo check --all-targets' >>"$S"
run_ship
[ "$RC" -eq 0 ] || fail "mergecheck-ci: exit $RC"
[ "$(grep -c -x -F 'arg|--merge-check' "$T/calls.log")" -eq 1 ] || fail "mergecheck-ci: merge-check flag missing: $(cat "$T/calls.log")"
got="$(grep -A1 -x -F 'arg|--merge-check' "$T/calls.log" | sed -n 2p)"
[ "$got" = 'arg|cargo check --all-targets' ] || fail "mergecheck-ci: value not one argument, got [$got]"
[ "$(grep -c -x -F 'arg|--gate' "$T/calls.log")" -eq 0 ] || fail "mergecheck-ci: no local gate"

# --- merge_check applies the env prefix for a CI merge gate ---
reset_stub; setup_case mergecheck-env
printf '0' >"$T/exitcodes"
printf 'merge_gate=%s\n' ci >>"$S"
printf 'merge_check=%s\n' 'cargo check --all-targets' >>"$S"
printf 'env=%s\n' 'FOO=1 BAR=2' >>"$S"
run_ship
[ "$RC" -eq 0 ] || fail "mergecheck-env: exit $RC"
[ "$(grep -c -x -F 'arg|--merge-check' "$T/calls.log")" -eq 1 ] || fail "mergecheck-env: merge-check flag missing: $(cat "$T/calls.log")"
got="$(grep -A1 -x -F 'arg|--merge-check' "$T/calls.log" | sed -n 2p)"
[ "$got" = 'arg|FOO=1 BAR=2 cargo check --all-targets' ] || fail "mergecheck-env: value misses env prefix, got [$got]"

# --- a legacy mutant_job state key no longer opts tkt-ship into a mutants gate
reset_stub; setup_case mutantjob
printf '0' >"$T/exitcodes"
printf 'mutant_job=%s\n' Selection >>"$S"
run_ship
[ "$RC" -eq 0 ] || fail "mutantjob: exit $RC"
[ "$(grep -c -x -F 'arg|--mutants-gate' "$T/calls.log" || true)" -eq 0 ] || fail "mutantjob: legacy key must not enable the mutants gate: $(cat "$T/calls.log")"

# --- gate.script set: a Gate line that hand-expands it stops ship before ship-pr ---
reset_stub; setup_case gate-script-hand
printf '0' >"$T/exitcodes"
printf 'merge_gate=%s\n' ci >>"$S"
printf 'gate.script=%s\n' test/gate.sh >>"$S"
printf '# Plan\n\n## Gate\n\n`cargo test`\n' >"$CDIR/plan.md"
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
run_ship
[ "$RC" -eq 2 ] || fail "gate-script-hand: exit $RC"
expect_line1 "PRECONDITION gate=failed" gate-script-hand
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "gate-script-hand: ship-pr must not run"

# --- the same Gate line stops a CI-gated ship too (no merge_gate key) ---
reset_stub; setup_case gate-script-ci
printf '0' >"$T/exitcodes"
printf 'gate.script=%s\n' test/gate.sh >>"$S"
printf '# Plan\n\n## Gate\n\n`cargo test`\n' >"$CDIR/plan.md"
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
run_ship
[ "$RC" -eq 2 ] || fail "gate-script-ci: exit $RC"
expect_line1 "PRECONDITION gate=failed" gate-script-ci
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "gate-script-ci: ship-pr must not run"

# --- no_mutants_label set: reason reaches ship-pr as one argument ---
reset_stub; setup_case nomutants
printf '0' >"$T/exitcodes"
printf 'no_mutants_label=%s\n' 'test-only PR, nothing to mutate' >>"$S"
run_ship
[ "$RC" -eq 0 ] || fail "nomutants: exit $RC"
[ "$(grep -c -x -F 'arg|--no-mutants-label' "$T/calls.log")" -eq 1 ] || fail "nomutants: flag missing: $(cat "$T/calls.log")"
got="$(grep -A1 -x -F 'arg|--no-mutants-label' "$T/calls.log" | sed -n 2p)"
[ "$got" = 'arg|test-only PR, nothing to mutate' ] || fail "nomutants: reason not one argument, got [$got]"

# --- no_mutants_label unset: ship-pr gets no such flag, and no body_ends
# line means no --body-ends check ---
reset_stub; setup_case nomutantsunset
printf '0' >"$T/exitcodes"
run_ship
[ "$RC" -eq 0 ] || fail "nomutantsunset: exit $RC"
[ "$(grep -c -F 'no-mutants-label' "$T/calls.log")" -eq 0 ] || fail "nomutantsunset: flag present: $(cat "$T/calls.log")"
[ "$(grep -c -F 'mutants-gate' "$T/calls.log")" -eq 0 ] || fail "nomutantsunset: mutants gate without mutant_job: $(cat "$T/calls.log")"
[ "$(grep -c -x -F 'arg|--body-ends' "$T/calls.log")" -eq 0 ] || fail "nomutantsunset: body-ends without a body_ends line: $(cat "$T/calls.log")"

# --- legacy body_ends values are not forwarded to ship-pr ---
reset_stub; setup_case bodyends
printf '0' >"$T/exitcodes"
printf 'body_ends=%s\n' 'X' >>"$S"
run_ship
[ "$RC" -eq 0 ] || fail "bodyends: exit $RC"
[ "$(grep -c -x -F 'arg|--body-ends' "$T/calls.log" || true)" -eq 0 ] || fail "bodyends: legacy body_ends not passed: $(cat "$T/calls.log")"
[ "$(grep -c 'ignoring legacy body' "$CDIR/stderr")" -eq 1 ] || fail "bodyends: one warning: $(cat "$CDIR/stderr")"

# --- ship-pr runs from the run dir even when the caller is in the worktree ---
reset_stub; setup_case shipcwd
printf '0' >"$T/exitcodes"
run_ship "$WT"
[ "$RC" -eq 0 ] || fail "shipcwd: exit $RC"
want="$(cd "$CDIR/run" && pwd -P)"
got="$(sed -n 's/^ship-pr|cwd=\([^|]*\)|.*/\1/p' "$T/calls.log" | head -n 1)"
[ -n "$got" ] || fail "shipcwd: no ship-pr call recorded"
got_p="$(cd "$got" && pwd -P)"
[ "$got_p" = "$want" ] || fail "shipcwd: ship-pr cwd [$got_p] wants [$want]"

# --- a relative worktree in state reaches ship-pr absolute ---
reset_stub; setup_case relwork
printf '0' >"$T/exitcodes"
grep -v '^worktree=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf 'worktree=%s\n' "relwork/wt" >>"$S"
run_ship "$T/cases"
[ "$RC" -eq 0 ] || fail "relwork: exit $RC"
wtabs="$(cd "$WT" && pwd)"
grep -F -q -- "--worktree $wtabs" "$T/calls.log" || fail "relwork: ship-pr misses the absolute worktree: $(cat "$T/calls.log")"

# --- a relative worktree that exists nowhere is rejected ---
reset_stub; setup_case relmissing
grep -v '^worktree=' "$S" >"$S.tmp" && mv "$S.tmp" "$S"
printf 'worktree=%s\n' "relwork/nope" >>"$S"
run_ship "$T/cases"
[ "$RC" -eq 2 ] || fail "relmissing: exit $RC, want 2"
expect_line1 "PRECONDITION relative=" relmissing
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 0 ] || fail "relmissing: ship-pr must not run"

# The ship notice is first on stderr; the verdict remains stdout line 1.
reset_stub; setup_case notice
printf '0' >"$T/exitcodes"
run_ship
[ "$RC" -eq 0 ] || fail "notice: exit $RC"
expect_line1 "MERGED sha=" notice
[ "$(head -n 1 "$CDIR/stderr")" = "tkt-ship: no shell timeout: waits are bounded at 144000 s (40 h), worst case; a clean run takes minutes" ] \
  || fail "notice is stderr line 1: [$(cat "$CDIR/stderr")]"

# Usage errors print guidance but no wait notice.
usage_rc=0
bash "$TKT" >"$T/usage-out" 2>"$T/usage-err" || usage_rc=$?
[ "$usage_rc" -eq 2 ] || fail "usage: exit $usage_rc"
! grep -q '^tkt-ship: no shell timeout' "$T/usage-err" || fail "usage error has no longest-wait notice: [$(cat "$T/usage-err")]"
grep -q 'background' "$T/usage-err" && grep -q 'no shell timeout' "$T/usage-err" \
  || fail "usage mentions background and no shell timeout: [$(cat "$T/usage-err")]"
grep -q 'unverified' "$T/usage-err" \
  || fail "usage names the unverified state key: [$(cat "$T/usage-err")]"
grep -q -F -- '--unverified-fixes' "$T/usage-err" \
  || fail "usage names --unverified-fixes: [$(cat "$T/usage-err")]"
grep -q -F -- 'merge_check' "$T/usage-err" && grep -q -F -- '--merge-check' "$T/usage-err" \
  || fail "usage names the merge_check state key and --merge-check: [$(cat "$T/usage-err")]"

# CI-FAIL carries never-started lines and omits the empty failed-jobs summary.
reset_stub; setup_case neverstarted
printf '1' >"$T/exitcodes"
printf 'gh-ci: check ci has no check run after 10 min; it never started\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "neverstarted: exit $RC"
expect_line1 "CI-FAIL jobs=0 inside-diff=0 mutants=0" neverstarted
case "$OUT" in *"gh-ci: check ci has no check run after 10 min; it never started"*) ;; *) fail "digest carries never-started line: [$OUT]" ;; esac
case "$OUT" in *"gh-ci reported no failed jobs"*) fail "digest drops empty failed-jobs line: [$OUT]" ;; esac

# --- exit 1 with no failed jobs and a real fetch error is not a CI failure ---
reset_stub; setup_case ship-error-fetch
printf '1' >"$T/exitcodes"
printf 'ship-pr: git fetch origin failed\n' >"$T/shiplog"
printf 'gh-ci reported no failed jobs\n' >"$T/failures-log"
run_ship
[ "$RC" -eq 1 ] || fail "ship-error-fetch: exit $RC"
expect_line1 "SHIP-ERROR" ship-error-fetch
case "$OUT" in *"CI-FAIL"*) fail "ship-error-fetch: reported CI-FAIL: [$OUT]" ;; esac
case "$OUT" in *"CI-PENDING"*) fail "ship-error-fetch: reported CI-PENDING: [$OUT]" ;; esac
first_detail="$(printf '%s\n' "$OUT" | sed -n '2p')"
[ "$first_detail" = 'ship-pr: git fetch origin failed' ] || fail "ship-error-fetch: first detail line is [$first_detail]"
expect_journal ship-error-fetch SHIP-ERROR

# --- low disk gets an actionable DISK verdict, not a retry loop ---
reset_stub; setup_case disk
printf '1' >"$T/exitcodes"
printf 'ship-pr: only 1 GB free on /; a gate needs 20 GB. Free space, then rerun.\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "disk: exit $RC"
expect_line1 "DISK" disk
case "$OUT" in *"only 1 GB free on /; a gate needs 20 GB"*) ;; *) fail "disk: verdict omits low-disk cause: [$OUT]" ;; esac

# --- inability to inspect free space gets the DISK verdict ---
reset_stub; setup_case disk-check
printf '1' >"$T/exitcodes"
printf 'ship-pr: cannot check free space on /tmp\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "disk-check: exit $RC"
expect_line1 "DISK" disk-check
case "$OUT" in *"cannot check free space on /tmp"*) ;; *) fail "disk-check: verdict omits free-space cause: [$OUT]" ;; esac

# --- exhausted origin/main retries without failed CI jobs are head movement ---
reset_stub; setup_case head-moved
printf '1' >"$T/exitcodes"
printf 'ship-pr: origin/main moved during CI after 3 retries; rerun ship-pr\n' >"$T/shiplog"
printf 'gh-ci reported no failed jobs\n' >"$T/failures-log"
run_ship
[ "$RC" -eq 1 ] || fail "head-moved: exit $RC"
expect_line1 "HEAD-MOVED" head-moved
case "$OUT" in *"origin/main moved during CI after 3 retries"*) ;; *) fail "head-moved: verdict omits ship-pr log tail: [$OUT]" ;; esac
expect_journal head-moved HEAD-MOVED

# --- CI passed on a different head is head movement ---
reset_stub; setup_case head-moved-other-head
printf '1' >"$T/exitcodes"
printf 'ship-pr: CI passed on a head other than deadbeef\n' >"$T/shiplog"
printf 'gh-ci reported no failed jobs\n' >"$T/failures-log"
run_ship
[ "$RC" -eq 1 ] || fail "head-moved-other-head: exit $RC"
expect_line1 "HEAD-MOVED" head-moved-other-head
case "$OUT" in *"CI passed on a head other than deadbeef"*) ;; *) fail "head-moved-other-head: verdict omits ship-pr message: [$OUT]" ;; esac

# --- origin/main moving during merge check is head movement ---
reset_stub; setup_case head-moved-merge-check
printf '1' >"$T/exitcodes"
printf 'ship-pr: origin/main moved during the merge check; rerun ship-pr\n' >"$T/shiplog"
printf 'gh-ci reported no failed jobs\n' >"$T/failures-log"
run_ship
[ "$RC" -eq 1 ] || fail "head-moved-merge-check: exit $RC"
expect_line1 "HEAD-MOVED" head-moved-merge-check
case "$OUT" in *"origin/main moved during the merge check; rerun ship-pr"*) ;; *) fail "head-moved-merge-check: verdict omits ship-pr message: [$OUT]" ;; esac

# --- gate mutations in the worktree get the GATE-FAIL verdict ---
reset_stub; setup_case gate-worktree-changed
printf '1' >"$T/exitcodes"
printf 'ship-pr: the gate changed the worktree; commit nothing from a gate\n' >"$T/shiplog"
run_ship
[ "$RC" -eq 1 ] || fail "gate-worktree-changed: exit $RC"
expect_line1 "GATE-FAIL" gate-worktree-changed
grep -q '^gh-ci|' "$T/calls.log" && fail "gate-worktree-changed: gh-ci must not run"

# --- a merge-only head with newer origin/main preserves the gated diff ---
reset_stub; setup_case gateship-main-merge-journal
printf '0' >"$T/exitcodes"
GATED="$H"
MERGED_HEAD="$(merge_main_into_gated_head "$GATED")"
bash "$FIXTURE_STATE" "$S" set head "$MERGED_HEAD" || fail "gateship-main-merge-journal: update state head"
printf '%s' "$MERGED_HEAD" >"$T/prhead"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$GATED" || fail "gateship-main-merge-journal: journal the gate PASS"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-main-merge-journal: exit $RC"
expect_line1 "MERGED sha=" gateship-main-merge-journal
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-main-merge-journal: ship-pr was not invoked"

# --- a stale Local gate line also permits a merge-only head with newer main ---
reset_stub; setup_case gateship-main-merge-body
printf '0' >"$T/exitcodes"
GATED="$H"
MERGED_HEAD="$(merge_main_into_gated_head "$GATED")"
bash "$FIXTURE_STATE" "$S" set head "$MERGED_HEAD" || fail "gateship-main-merge-body: update state head"
printf '%s' "$MERGED_HEAD" >"$T/prhead"
printf 'Title\n\nLocal gate: pass at %s (bash test/gate.sh)\nImplemented by: m/a\n' "$GATED" >"$T/prbody"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-main-merge-body: exit $RC"
expect_line1 "MERGED sha=" gateship-main-merge-body
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-main-merge-body: ship-pr was not invoked"

# --- a new commit on top of the gated sha still refuses ship ---
reset_stub; setup_case gateship-new-commit
printf '0' >"$T/exitcodes"
GATED="$H"
printf 'new change\n' >"$WT/src/b.go"
git -C "$WT" -c user.email=t@t -c user.name=t add src/b.go
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m 'new change'
NEW_HEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$FIXTURE_STATE" "$S" set head "$NEW_HEAD" || fail "gateship-new-commit: update state head"
printf '%s' "$NEW_HEAD" >"$T/prhead"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$GATED" || fail "gateship-new-commit: journal the gate PASS"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-new-commit: exit $RC"
expect_line1 "MERGED sha=" gateship-new-commit
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-new-commit: ship-pr was not invoked"
! grep -q 'Local gate: pass at' "$T/prbody" || fail "gateship-new-commit: an older local pass was not added to the body"

# --- an old Local gate line is informational when the journal has no PASS ---
reset_stub; setup_case gateship-stale
printf '0' >"$T/exitcodes"
stale="0000000000000000000000000000000000000000"
printf 'Title\n\nLocal gate: pass at %s (bash test/gate.sh)\nImplemented by: m/a\n' "$stale" >"$T/prbody"
cp "$T/prbody" "$CDIR/body-before"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-stale: body does not refuse ship (rc=$RC): $OUT"
expect_line1 "MERGED sha=" gateship-stale
cmp -s "$CDIR/body-before" "$T/prbody" || fail "gateship-stale: informational body remains unchanged without a journal PASS"
! grep -q '^gh|pr edit ' "$T/calls.log" || fail "gateship-stale: no body edit without a journal PASS"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-stale: ship-pr runs without a journal PASS or matching body line"

# --- a fresh Local gate sha says nothing ---
reset_stub; setup_case gateship-fresh
printf '0' >"$T/exitcodes"
printf 'Title\n\nLocal gate: pass at %s (bash test/gate.sh)\nImplemented by: m/a\n' "$H" >"$T/prbody"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-fresh: exit $RC"
expect_line1 "MERGED sha=" gateship-fresh
grep -q "Local gate" "$CDIR/stderr" && fail "gateship-fresh: unexpected Local gate warning: [$(cat "$CDIR/stderr")]"

# --- no journal PASS and no Local gate body line says nothing and leaves the body alone ---
reset_stub; setup_case gateship-noline
printf '0' >"$T/exitcodes"
printf 'Title\n\nImplemented by: m/a\n' >"$T/prbody"
cp "$T/prbody" "$CDIR/body-before"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-noline: exit $RC"
expect_line1 "MERGED sha=" gateship-noline
grep -q "Local gate" "$CDIR/stderr" && fail "gateship-noline: unexpected Local gate warning: [$(cat "$CDIR/stderr")]"
grep -q "Local gate" <<<"$OUT" && fail "gateship-noline: unexpected Local gate line in output"
cmp -s "$CDIR/body-before" "$T/prbody" || fail "gateship-noline: body changed without a journal PASS"
! grep -q '^gh|pr edit ' "$T/calls.log" || fail "gateship-noline: no body edit without a journal PASS"

# --- a PASS at the PR head restores the missing line in gate placement, silently ---
reset_stub; setup_case gateship-fill
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=1111111111111111111111111111111111111111" || fail "gateship-fill: journal an earlier gate PASS"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$H" || fail "gateship-fill: journal the latest gate PASS"
printf 'Title\n\nSome text.\nImplemented by: m/a\n' >"$T/prbody"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-fill: exit $RC"
expect_line1 "MERGED sha=" gateship-fill
grep -q "Local gate" "$CDIR/stderr" && fail "gateship-fill: unexpected Local gate output: [$(cat "$CDIR/stderr")]"
cat >"$CDIR/body-expected" <<EOF
Title

Some text.
Implemented by: m/a
Local gate: pass at $H (bash test/gate.sh)
EOF
cmp -s "$CDIR/body-expected" "$T/prbody" || fail "gateship-fill: body appends the informational gate line: [$(cat "$T/prbody")]"
grep -q '^gh|pr edit ' "$T/calls.log" || fail "gateship-fill: edited body after a current PASS"

# --- a tkt-ship PR body edit redacts home and lane worktree paths
reset_stub; setup_case gateship-redact
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$H" || fail "gateship-redact: journal the latest gate PASS"
mac_top=Users
mac_home="/$mac_top/fixture"
printf 'Title\n\nHost: %s/project/file and /srv/lanes/sample-worktrees/lane-a/src/file\nImplemented by: m/a\n' \
  "$mac_home" >"$T/prbody"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-redact: exit $RC"
grep -Fq 'Host: ~/project/file and <lane worktree>/src/file' "$T/prbody" \
  || fail "tkt-ship posted body redacts both host path kinds"
! grep -Fq "/$mac_top/" "$T/prbody" || fail "tkt-ship posted body has no home prefix"
! grep -Fq '/srv/lanes' "$T/prbody" || fail "tkt-ship posted body has no lane prefix"

# --- a PASS at an older head refuses with both shas and the gate command ---
reset_stub; setup_case gateship-earlier
printf '0' >"$T/exitcodes"
OLD=1111111111111111111111111111111111111111
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$OLD" || fail "gateship-earlier: journal the gate PASS"
printf 'Title\n' >"$T/prbody"
cp "$T/prbody" "$CDIR/body-before"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-earlier: older local pass blocked ship: $OUT $(cat "$CDIR/stderr")"
expect_line1 "MERGED sha=" gateship-earlier
cmp -s "$CDIR/body-before" "$T/prbody" || fail "gateship-earlier: body changed after an older PASS"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-earlier: ship-pr was not invoked"

# A matching fix-job credit remains the comparison base across a clean main-only merge.
reset_stub; setup_case gateship-fix-credit-main-merge
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\nenv=RUN_CHECKS=1\n' "$CDIR/plan.md" >>"$S"
GATED="$H"
OLD_GATE=1111111111111111111111111111111111111111
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$OLD_GATE" || fail "gateship-fix-credit-main-merge: journal older gate PASS"
CREDIT_HASH="$(gate_hash RUN_CHECKS=1 'bash test/gate.sh')"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-fix gate PASS head=$GATED cmd=$CREDIT_HASH" || fail "gateship-fix-credit-main-merge: journal fix-job credit"
MERGED_HEAD="$(merge_main_into_gated_head "$GATED")"
bash "$FIXTURE_STATE" "$S" set head "$MERGED_HEAD" || fail "gateship-fix-credit-main-merge: update state head"
printf '%s' "$MERGED_HEAD" >"$T/prhead"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-fix-credit-main-merge: exit $RC: $OUT $(cat "$CDIR/stderr")"
expect_line1 "MERGED sha=" gateship-fix-credit-main-merge
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-fix-credit-main-merge: ship-pr was not invoked"

# A valid fix-job credit still refuses a further code commit.
reset_stub; setup_case gateship-fix-credit-new-commit
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
GATED="$H"
OLD_GATE=1111111111111111111111111111111111111111
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$OLD_GATE" || fail "gateship-fix-credit-new-commit: journal older gate PASS"
CREDIT_HASH="$(gate_hash '' 'bash test/gate.sh')"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-fix gate PASS head=$GATED cmd=$CREDIT_HASH" || fail "gateship-fix-credit-new-commit: journal fix-job credit"
printf 'further code change\n' >>"$WT/src/a.go"
git -C "$WT" -c user.email=t@t -c user.name=t add src/a.go
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m 'further code change'
NEW_HEAD="$(git -C "$WT" rev-parse HEAD)"
bash "$FIXTURE_STATE" "$S" set head "$NEW_HEAD" || fail "gateship-fix-credit-new-commit: update state head"
printf '%s' "$NEW_HEAD" >"$T/prhead"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-fix-credit-new-commit: exit $RC"
expect_line1 "MERGED sha=" gateship-fix-credit-new-commit
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-fix-credit-new-commit: ship-pr was not invoked"

# A fix-job credit at the PR head and for the required plan local-check command replaces an
# older tkt-gate PASS and writes the same Local gate body line as a current PASS.
reset_stub; setup_case gateship-fix-credit
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\nenv=RUN_CHECKS=1\n' "$CDIR/plan.md" >>"$S"
OLD_GATE=1111111111111111111111111111111111111111
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$OLD_GATE" || fail "gateship-fix-credit: journal an older gate PASS"
CREDIT_HASH="$(gate_hash RUN_CHECKS=1 'bash test/gate.sh')"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-fix gate PASS head=$H cmd=$CREDIT_HASH" || fail "gateship-fix-credit: journal fix-job credit"
printf 'Title\n\nSome text.\nImplemented by: m/a\n' >"$T/prbody"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-fix-credit: exit $RC: $OUT $(cat "$CDIR/stderr")"
expect_line1 "MERGED sha=" gateship-fix-credit
cat >"$CDIR/body-expected" <<EOF
Title

Some text.
Implemented by: m/a
Local gate: pass at $H (bash test/gate.sh)
EOF
cmp -s "$CDIR/body-expected" "$T/prbody" || fail "gateship-fix-credit: body appends the informational gate line: [$(cat "$T/prbody")]"
grep -q '^gh|pr edit ' "$T/calls.log" || fail "gateship-fix-credit: did not write body after matching credit"

# A credit with a different command hash is ignored for the informational body line.
reset_stub; setup_case gateship-fix-credit-hash
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
OLD_GATE=1111111111111111111111111111111111111111
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$OLD_GATE" || fail "gateship-fix-credit-hash: journal older gate PASS"
GOOD_HASH="$(gate_hash '' 'bash test/gate.sh')"
BAD_HASH="$(printf 'wrong command' | shasum -a 256 | awk '{print $1}')"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-fix gate PASS head=$H cmd=$BAD_HASH" || fail "gateship-fix-credit-hash: journal mismatched credit"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-fix-credit-hash: exit $RC"
expect_line1 "MERGED sha=" gateship-fix-credit-hash
! grep -q 'Local gate: pass at' "$T/prbody" || fail "gateship-fix-credit-hash: mismatched credit was added to body"
[ "$GOOD_HASH" != "$BAD_HASH" ] || fail "gateship-fix-credit-hash fixture hashes unexpectedly match"

# A matching credit at another head does not block shipping or appear in the body.
reset_stub; setup_case gateship-fix-credit-head
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
OLD_GATE=1111111111111111111111111111111111111111
OTHER_HEAD=2222222222222222222222222222222222222222
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$OLD_GATE" || fail "gateship-fix-credit-head: journal older gate PASS"
CREDIT_HASH="$(gate_hash '' 'bash test/gate.sh')"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-fix gate PASS head=$OTHER_HEAD cmd=$CREDIT_HASH" || fail "gateship-fix-credit-head: journal other-head credit"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-fix-credit-head: exit $RC"
expect_line1 "MERGED sha=" gateship-fix-credit-head
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-fix-credit-head: ship-pr was not invoked"

# A newer local PASS does not block shipping when it names another head.
reset_stub; setup_case gateship-fix-credit-newer-gate
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
OLD_CREDIT=2222222222222222222222222222222222222222
NEWER_GATE=3333333333333333333333333333333333333333
CREDIT_HASH="$(gate_hash '' 'bash test/gate.sh')"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-fix gate PASS head=$OLD_CREDIT cmd=$CREDIT_HASH" || fail "gateship-fix-credit-newer-gate: journal valid credit"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$NEWER_GATE" || fail "gateship-fix-credit-newer-gate: journal newer gate PASS"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-fix-credit-newer-gate: exit $RC"
expect_line1 "MERGED sha=" gateship-fix-credit-newer-gate
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-fix-credit-newer-gate: ship-pr was not invoked"

# A valid credit at the PR head still adds the informational line.
# tkt-gate PASS was journaled after it.
reset_stub; setup_case gateship-fix-credit-head-then-gate
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
OLD_GATE=1111111111111111111111111111111111111111
CREDIT_HASH="$(gate_hash '' 'bash test/gate.sh')"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-fix gate PASS head=$H cmd=$CREDIT_HASH" || fail "gateship-fix-credit-head-then-gate: journal head credit"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$OLD_GATE" || fail "gateship-fix-credit-head-then-gate: journal later older-head PASS"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-fix-credit-head-then-gate: exit $RC: $OUT $(cat "$CDIR/stderr")"
expect_line1 "MERGED sha=" gateship-fix-credit-head-then-gate

# A full PASS at B overrides an older Local gate body line without warning.
reset_stub; setup_case gateship-pass-current-stale-body
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
printf 'Title\n\nLocal gate: pass at %s (bash test/gate.sh)\nImplemented by: m/a\n' "$OLD" >"$T/prbody"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$H" || fail "gateship-pass-current-stale-body: journal the current gate PASS"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-pass-current-stale-body: exit $RC"
expect_line1 "MERGED sha=" gateship-pass-current-stale-body
grep -q 'Local gate' "$CDIR/stderr" && fail "gateship-pass-current-stale-body: unexpected Local gate warning: [$(cat "$CDIR/stderr")]"
cat >"$CDIR/body-expected" <<EOF
Title

Implemented by: m/a
Local gate: pass at $H (bash test/gate.sh)
EOF
cmp -s "$CDIR/body-expected" "$T/prbody" || fail "gateship-pass-current-stale-body: stale informational line is rewritten at the end: [$(cat "$T/prbody")]"
grep -q '^gh|pr edit ' "$T/calls.log" || fail "gateship-pass-current-stale-body: edited body after a current PASS"

# A local-check PASS that records its tip case (#2016) still counts as a local gate pass.
reset_stub; setup_case gateship-pass-tip-case
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
printf 'Title\n\nImplemented by: m/a\n' >"$T/prbody"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$H tip=local-ahead" || fail "gateship-pass-tip-case: journal the gate PASS"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-pass-tip-case: exit $RC: $OUT $(cat "$CDIR/stderr")"
expect_line1 "MERGED sha=" gateship-pass-tip-case
grep -Fq "Local gate: pass at $H (bash test/gate.sh)" "$T/prbody" || fail "gateship-pass-tip-case: body misses the Local gate line: [$(cat "$T/prbody")]"

# A checks-only PASS at B cannot replace a full PASS at A for ship coverage.
reset_stub; setup_case gateship-checks-only-at-new-head
printf '0' >"$T/exitcodes"
A="$H"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$A" || fail "gateship-checks-only-at-new-head: journal the earlier full PASS"
printf 'new commit\n' >"$WT/src/b.go"
git -C "$WT" -c user.email=t@t -c user.name=t add src/b.go
git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m second
B="$(git -C "$WT" rev-parse HEAD)"
bash "$FIXTURE_STATE" "$S" set head "$B" || fail "gateship-checks-only-at-new-head: update state head"
printf '%s' "$B" >"$T/prhead"
H="$B"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$B checks-only tip=local-ahead" || fail "gateship-checks-only-at-new-head: journal the checks-only PASS"
printf 'Title\n\nImplemented by: m/a\n' >"$T/prbody"
cp "$T/prbody" "$CDIR/body-before"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-checks-only-at-new-head: exit $RC"
expect_line1 "MERGED sha=" gateship-checks-only-at-new-head
! grep -q 'Local gate: pass at' "$T/prbody" || fail "gateship-checks-only-at-new-head: checks-only PASS inserted a body line"
cmp -s "$CDIR/body-before" "$T/prbody" || fail "gateship-checks-only-at-new-head: body changed after a checks-only PASS"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-checks-only-at-new-head: ship-pr was not invoked"

# A body line cannot hide a stale journal PASS.
reset_stub; setup_case gateship-pass-with-body
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$OLD" || fail "gateship-pass-with-body: journal the old gate PASS"
printf 'Title\n\nLocal gate: pass at %s (bash test/gate.sh)\nImplemented by: m/a\n' "$H" >"$T/prbody"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-pass-with-body: old pass blocked shipping: $OUT $(cat "$CDIR/stderr")"
expect_line1 "MERGED sha=" gateship-pass-with-body
! grep -q '^gh|pr edit ' "$T/calls.log" || fail "gateship-pass-with-body: no body edit for an old PASS"
[ "$(grep -c '^ship-pr|' "$T/calls.log")" -eq 1 ] || fail "gateship-pass-with-body: ship-pr was not invoked"

# --- body read failure only warns, and body write failure only warns ---
reset_stub; setup_case gateship-readfail
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$H" || fail "gateship-readfail: journal the current gate PASS"
: >"$T/body-read-fail"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-readfail: exit $RC"
expect_line1 "MERGED sha=" gateship-readfail
grep -q 'cannot read PR 7 body; skipping informational body updates' "$CDIR/stderr" || fail "gateship-readfail: missing read warning: [$(cat "$CDIR/stderr")]"
! grep -q '^gh|pr edit ' "$T/calls.log" || fail "gateship-readfail: no edit after a failed body read"

reset_stub; setup_case gateship-writefail
printf '0' >"$T/exitcodes"
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `src/a.go`

## Gate

`bash test/gate.sh`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
bash "$REAL_BIN/tkt-state" "$S" journal "tkt-gate PASS head=$H" || fail "gateship-writefail: journal the gate PASS"
printf 'Title\n' >"$T/prbody"
cp "$T/prbody" "$CDIR/body-before"
: >"$T/body-write-fail"
run_ship
[ "$RC" -eq 0 ] || fail "gateship-writefail: exit $RC"
grep -q 'cannot update PR 7 body; leaving it unchanged' "$CDIR/stderr" || fail "gateship-writefail: missing write warning: [$(cat "$CDIR/stderr")]"
cmp -s "$CDIR/body-before" "$T/prbody" || fail "gateship-writefail: body changed despite edit failure"

# --- scratch repository round trip: start, post/read a ruling, then ship ---
reset_stub
E2E="$T/cases/scratch-e2e"
E2E_CHECKOUT="$E2E/checkout"
E2E_ORIGIN="$E2E/origin.git"
E2E_RUN="$E2E/run"
E2E_WORKTREE="$E2E/worktree"
E2E_BRANCH='e2e/7-scratch'
mkdir -p "$E2E_CHECKOUT" "$E2E_RUN"
git init --quiet -b main "$E2E_CHECKOUT" || fail 'scratch e2e: initialize checkout'
git -C "$E2E_CHECKOUT" config user.name 'Switchyard test'
git -C "$E2E_CHECKOUT" config user.email 'test@example.invalid'
printf 'scratch repository fixture\n' >"$E2E_CHECKOUT/README.md"
git -C "$E2E_CHECKOUT" add README.md
git -C "$E2E_CHECKOUT" commit -qm 'scratch base'
git init --quiet --bare "$E2E_ORIGIN" || fail 'scratch e2e: initialize origin'
git -C "$E2E_CHECKOUT" remote add origin "$E2E_ORIGIN"
git -C "$E2E_CHECKOUT" push --quiet -u origin main || fail 'scratch e2e: push base'
git -C "$E2E_CHECKOUT" update-ref refs/remotes/origin/main HEAD
printf 'Scratch-repo integration fixture.\n' >"$E2E/spec.md"
printf 'Test workflow.\n' >"$E2E/workflow.md"
printf 'refutes: P1 src/a.go:1\nThe finding is resolved for the scratch repository.\n' >"$E2E/ruling.md"
rm -f "$T/e2e-comment.json"
: >"$T/scratch-e2e"
start_out="$(cd "$E2E_CHECKOUT" && FW_REPO=scratch/repo FW_RUN="$E2E_RUN" \
  bash "$REAL_BIN/tkt-start" --run "$E2E_RUN" --repo scratch/repo --issue 7 \
  --spec "$E2E/spec.md" --branch "$E2E_BRANCH" --worktree "$E2E_WORKTREE" \
  --workflow-doc "$E2E/workflow.md" --closing 'Part of #7' --env 'E2E=1' 2>"$E2E/start.stderr")" \
  || fail "scratch e2e: tkt-start failed: $start_out $(cat "$E2E/start.stderr")"
E2E_STATE="$(find "$E2E_RUN" -maxdepth 1 -name '*.state' -print -quit)"
[ -n "$E2E_STATE" ] || fail 'scratch e2e: tkt-start did not create ticket state'
E2E_HEAD="$(git -C "$E2E_WORKTREE" rev-parse HEAD)"
git -C "$E2E_WORKTREE" push --quiet origin "$E2E_BRANCH" || fail 'scratch e2e: push branch'
printf '%s\n' "$E2E_HEAD" >"$T/prhead"
printf 'P1 src/a.go:1 — scratch issue finding\n' >"$E2E/findings.md"
for kv in "pr=7" "head=$E2E_HEAD" "reviewed=$E2E_HEAD" "findings=$E2E/findings.md" "fixopen=0" "round=0"; do
  bash "$FIXTURE_STATE" "$E2E_STATE" set "${kv%%=*}" "${kv#*=}" \
    || fail "scratch e2e: set state ${kv%%=*}"
done
post_out="$(FW_REPO=scratch/repo bash "$REAL_BIN/post-ruling" 7 "$E2E/ruling.md" \
  --repo scratch/repo --run "$E2E_RUN" 2>"$E2E/post.stderr")" \
  || fail "scratch e2e: post-ruling failed: $post_out $(cat "$E2E/post.stderr")"
grep -q 'RULING id=RULING-7-1 .*issuecomment-901' <<<"$post_out" \
  || fail "scratch e2e: ruling was not posted and archived: $post_out"
verify_rc=0
verify_out="$(FW_REPO=scratch/repo bash "$TKT_VERIFY" "$E2E_STATE" \
  --findings "$E2E/findings.md" --ruling 901 --verify-model fixture-verify \
  2>"$E2E/verify.stderr")" || verify_rc=$?
[ "$verify_rc" -eq 0 ] || fail "scratch e2e: tkt-verify could not read ruling: $verify_out $(cat "$E2E/verify.stderr")"
grep -q '^TKT tkt-verify RULED ' <<<"$verify_out" || fail "scratch e2e: ruling did not close the finding: $verify_out"
S="$E2E_STATE"; CDIR="$E2E"
FW_REPO=scratch/repo
export FW_REPO
printf '0' >"$T/exitcodes"
run_ship
[ "$RC" -eq 0 ] || fail "scratch e2e: tkt-ship did not merge: $OUT $(cat "$CDIR/stderr")"
expect_line1 'MERGED sha=' 'scratch e2e'
grep -Fq -- '--repo scratch/repo' "$T/calls.log" \
  || fail "scratch e2e: ship-pr did not receive the scratch repo: $(cat "$T/calls.log")"
grep -Fq 'gh|pr merge 7 --repo scratch/repo' "$T/calls.log" \
  || fail "scratch e2e: ship-pr did not merge the scratch PR: $(cat "$T/calls.log")"
[ "$(grep -c '^gh|' "$T/calls.log" || true)" -gt 0 ] \
  || fail 'scratch e2e: GitHub stub did not log any calls'
if grep '^gh|' "$T/calls.log" | grep -v 'scratch/repo' >/dev/null; then
  fail "scratch e2e: a GitHub call omitted the scratch repo: $(grep '^gh|' "$T/calls.log")"
fi
! grep -F 'aakshintala/fiber' "$T/calls.log" >/dev/null \
  || fail "scratch e2e: a GitHub call reached the product repo: $(cat "$T/calls.log")"
echo 'ok scratch-repo-start-ruling-read-and-ship'

# --- job-commits: a fast-forward of this state's own job commits is not drift (#2534) ---
jc_record() { # id sha...
  mkdir -p "$T/jobs"
  jq -n --args '{result:{changeSet:{newCommits:$ARGS.positional[1:]}}}' "$@" >"$T/jobs/$1.json"
}
jc_commit() { # file: one new commit on the worktree HEAD; prints sha
  printf '%s\n' "$1" >"$WT/$1"; git -C "$WT" add "$1"
  git -C "$WT" -c user.email=t@t -c user.name=t commit -q -m "$1" || fail "jc: commit"
  git -C "$WT" rev-parse HEAD
}
rm -f "$T/scratch-e2e"
export DELEGATE_JOBS_DIR="$T/jobs"

reset_stub; setup_case jc-ff
rm -rf "$T/jobs"; printf '0' >"$T/exitcodes"
J1="$(jc_commit j1)"; J2="$(jc_commit j2)"
jc_record jobaaaa1 "$J1" "${J2:0:12}"
bash "$FIXTURE_STATE" "$S" set job.lane jobaaaa1
cm_ship
[ "$RC" -eq 0 ] || fail "jc-ff: exit $RC: $OUT"
[ "$(bash "$REAL_BIN/tkt-state" "$S" get head)" = "$J2" ] || fail "jc-ff: head not advanced"
grep -Fq "job-commits head $H -> $J2 jobs=jobaaaa1 commits=$J1:jobaaaa1,$J2:jobaaaa1" "${S%.state}.journal" || fail "jc-ff: journal"

reset_stub; setup_case jc-hand
rm -rf "$T/jobs"
J1="$(jc_commit j1)"; jc_commit j2 >/dev/null
jc_record jobaaaa1 "$J1"
bash "$FIXTURE_STATE" "$S" set job.lane jobaaaa1
cm_ship
[ "$RC" -eq 3 ] || fail "jc-hand: exit $RC"
expect_line1 "DRIFT state=$H" jc-hand

reset_stub; setup_case jc-nff
rm -rf "$T/jobs"
J1="$(jc_commit j1)"
git -C "$WT" checkout -q --detach "$H"; X="$(jc_commit x)"
jc_record jobaaaa1 "$J1" "$X"
bash "$FIXTURE_STATE" "$S" set head "$J1"
bash "$FIXTURE_STATE" "$S" set job.lane jobaaaa1
cm_ship
[ "$RC" -eq 3 ] || fail "jc-nff: exit $RC"
expect_line1 "DRIFT state=$J1" jc-nff

reset_stub; setup_case jc-missing
rm -rf "$T/jobs"; jc_commit j1 >/dev/null
bash "$FIXTURE_STATE" "$S" set job.lane jobmissing1
cm_ship
[ "$RC" -eq 3 ] || fail "jc-missing: exit $RC"
expect_line1 "DRIFT state=$H" jc-missing
# --- job-merge-of-main: a resolve job's conflicted merge of main is not drift (#2537) ---
# jm_build <mode> builds B, a main commit and a lane commit that both change
# conf.txt, then a conflicted merge. Modes: ok, extra (also edits only.txt,
# which only main changed), offmain (second parent is not on origin/main).
# Sets JB (state head), JL (lane commit), JM (merge), JX (side commit or empty).
jm_git() { git -C "$WT" -c user.email=t@t -c user.name=t "$@"; }
jm_build() {
  local mode="$1" main
  printf 'base\n' >"$WT/conf.txt"; printf 'base\n' >"$WT/only.txt"
  git -C "$WT" add conf.txt only.txt; jm_git commit -q -m base; JB="$(git -C "$WT" rev-parse HEAD)"
  printf 'main\n' >"$WT/conf.txt"; printf 'main\n' >"$WT/only.txt"
  jm_git commit -q -am mainwork; main="$(git -C "$WT" rev-parse HEAD)"
  JX=""
  if [ "$mode" = offmain ]; then JX="$main"; else git -C "$WT" update-ref refs/remotes/origin/main "$main"; fi
  git -C "$WT" checkout -q --detach "$JB"
  printf 'lane\n' >"$WT/conf.txt"; jm_git commit -q -am lanework; JL="$(git -C "$WT" rev-parse HEAD)"
  jm_git merge -q --no-ff -m resolve "$main" >/dev/null 2>&1 && fail "jm-$mode: expected conflict"
  printf 'both\n' >"$WT/conf.txt"; git -C "$WT" add conf.txt
  if [ "$mode" = extra ]; then printf 'sneaky\n' >>"$WT/only.txt"; git -C "$WT" add only.txt; fi
  jm_git commit -q -m resolve || fail "jm-$mode: commit"
  JM="$(git -C "$WT" rev-parse HEAD)"
  bash "$FIXTURE_STATE" "$S" set head "$JB"
  bash "$FIXTURE_STATE" "$S" set job.lane jobaaaa1
}

reset_stub; setup_case jm-ok
rm -rf "$T/jobs"; printf '0' >"$T/exitcodes"
jm_build ok; jc_record jobaaaa1 "$JL" "$JM"
cm_ship
[ "$RC" -eq 0 ] || fail "jm-ok: exit $RC: $OUT"
[ "$(bash "$REAL_BIN/tkt-state" "$S" get head)" = "$JM" ] || fail "jm-ok: head not advanced"
grep -Fq "job-merge-of-main $JM round=head resolved=conf.txt" "${S%.state}.journal" || fail "jm-ok: journal"

reset_stub; setup_case jm-nojob
rm -rf "$T/jobs"
jm_build ok; jc_record jobaaaa1 "$JL"
cm_ship
[ "$RC" -eq 3 ] || fail "jm-nojob: exit $RC"
expect_line1 "DRIFT state=$JB" jm-nojob
grep -Fq "job-merge-of-main refused $JM: not-a-job-commit" "$CDIR/stderr" || fail "jm-nojob: stderr: $(cat "$CDIR/stderr")"

reset_stub; setup_case jm-extra
rm -rf "$T/jobs"
jm_build extra; jc_record jobaaaa1 "$JL" "$JM"
cm_ship
[ "$RC" -eq 3 ] || fail "jm-extra: exit $RC"
expect_line1 "DRIFT state=$JB" jm-extra
grep -Fq "job-merge-of-main refused $JM: non-conflict-edit only.txt" "$CDIR/stderr" || fail "jm-extra: stderr: $(cat "$CDIR/stderr")"

reset_stub; setup_case jm-offmain
rm -rf "$T/jobs"
jm_build offmain; jc_record jobaaaa1 "$JL" "$JX" "$JM"
cm_ship
[ "$RC" -eq 3 ] || fail "jm-offmain: exit $RC"
expect_line1 "DRIFT state=$JB" jm-offmain
grep -Fq "job-merge-of-main refused $JM: parents" "$CDIR/stderr" || fail "jm-offmain: stderr: $(cat "$CDIR/stderr")"

unset DELEGATE_JOBS_DIR

echo "tkt-ship: all cases passed"
