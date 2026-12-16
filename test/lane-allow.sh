#!/usr/bin/env bash
# Tests for lane-allow, its hook, lane-push, lane-do and the idempotent installer.
# All external Git/GitHub effects are stubbed; no network or sleeps.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ALLOW="$ROOT/bin/lane-allow"
HOOK="$ROOT/claude-code/hooks/lane-allow-hook"
INSTALL="$ROOT/bin/lane-allow-install"
LANE_PUSH="$ROOT/bin/lane-push"
LANE_DO="$ROOT/bin/lane-do"
T="$(mktemp -d "${TMPDIR:-/tmp}/test-lane-allow.XXXXXX")"

cleanup() {
  local status=$?
  trap - EXIT
  chmod -R u+rwx "$T" 2>/dev/null
  rm -rf "$T"
  exit "$status"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

REAL_GIT="$(command -v git)" || fail 'git not on PATH'
mkdir -p "$T/allowed/repo" "$T/outside" "$T/fakebin" "$T/home"
REPO="$T/allowed/repo"

cat >"$T/fakebin/git" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = push ]; then
  {
    printf 'push\n'
    for arg in "$@"; do printf '<%s>\n' "$arg"; done
  } >>"$GIT_CALLS"
  exit "${GIT_PUSH_EXIT:-0}"
fi
exec "$REAL_GIT" "$@"
STUB
cat >"$T/fakebin/gh" <<'STUB'
#!/usr/bin/env bash
{
  for arg in "$@"; do printf '<%s>\n' "$arg"; done
} >>"$GH_CALLS"
if [ "$1" = pr ] && [ "$2" = view ] && [ "${GH_NO_PR:-0}" = 1 ]; then exit 1; fi
if [ "${GH_FAIL:-0}" = 1 ]; then exit 1; fi
if [ "$#" -eq 5 ] && [ "$1" = pr ] && [ "$2" = view ] && [ "$4" = --json ]; then
  closing_issues="${GH_CLOSING_ISSUES:-}"
  if [ -z "$closing_issues" ]; then closing_issues='[{"number":42}]'; fi
  printf '{"number":%s,"state":"%s","headRefName":"%s","headRefOid":"%s","closingIssuesReferences":%s,"url":"https://github.com/owner/repo/pull/%s"}' \
    "${GH_PR_NUMBER:-17}" "${GH_STATE:-OPEN}" "${GH_HEAD:-feature-2125}" "${GH_HEAD_OID:-}" "$closing_issues" "${GH_PR_NUMBER:-17}"
  exit 0
fi
if [ "$1" = pr ] && [ "$2" = comment ]; then exit 0; fi
exit 1
STUB
cat >"$T/fakebin/tkt-ship" <<'STUB'
#!/usr/bin/env bash
echo ran >>"$TKT_SHIP_CALLS"
STUB
chmod 755 "$T/fakebin/git" "$T/fakebin/gh" "$T/fakebin/tkt-ship"
export REAL_GIT
export GIT_CALLS="$T/git-calls"
export GH_CALLS="$T/gh-calls"
export TKT_SHIP_CALLS="$T/tkt-ship-calls"
export INBOX_CALLS="$T/inbox-calls" INBOX_STDIN="$T/inbox-stdin"
# A temporary HOME holds the installed commands that lane-allow trusts.
export HOME="$T/home"
# lane-do's refusal log goes here, never to the real cache.
export XDG_CACHE_HOME="$T/cache"
REFUSAL_LOG="$XDG_CACHE_HOME/agents/lane-do-refusals.jsonl"
mkdir -p "$HOME/.agents/bin" "$HOME/flywheel-inbox" "$HOME/.cache/agents/inbox/role" "$T/decoy"
printf '#!/bin/sh\nexit 0\n' >"$HOME/.agents/bin/ship-pr"
printf '#!/usr/bin/env bash\necho ran >>"$TKT_SHIP_CALLS"\n' >"$HOME/.agents/bin/tkt-ship"
for tool in tkt-start tkt-plan tkt-build tkt-gate tkt-fix tkt-job tkt-state; do
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.agents/bin/$tool"
  cp "$HOME/.agents/bin/$tool" "$T/decoy/$tool"
done
cat >"$HOME/.agents/bin/inbox-send" <<'STUB'
#!/usr/bin/env bash
printf '<%s>\n' "$@" >>"$INBOX_CALLS"
cat >"$INBOX_STDIN"
STUB
cp "$HOME/.agents/bin/ship-pr" "$T/decoy/ship-pr"
cp "$HOME/.agents/bin/tkt-ship" "$T/decoy/tkt-ship"
cp "$HOME/.agents/bin/inbox-send" "$T/decoy/inbox-send"
chmod 755 "$HOME/.agents/bin/ship-pr" "$HOME/.agents/bin/tkt-ship" \
  "$HOME/.agents/bin/inbox-send" "$T/decoy/ship-pr" "$T/decoy/tkt-ship" \
  "$HOME/.agents/bin/tkt-start" "$HOME/.agents/bin/tkt-plan" \
  "$HOME/.agents/bin/tkt-build" "$HOME/.agents/bin/tkt-gate" \
  "$HOME/.agents/bin/tkt-fix" "$HOME/.agents/bin/tkt-job" "$HOME/.agents/bin/tkt-state" "$T/decoy/tkt-start" \
  "$T/decoy/tkt-plan" "$T/decoy/tkt-build" "$T/decoy/tkt-gate" \
  "$T/decoy/tkt-fix" "$T/decoy/tkt-job" "$T/decoy/tkt-state" \
  "$T/decoy/inbox-send"
BASE_PATH="$T/fakebin:$PATH"
export PATH="$T/fakebin:$HOME/.agents/bin:$PATH"
export LANE_ALLOW_ROOTS="$T/allowed"

git -C "$REPO" init -q || fail 'git init failed'
git -C "$REPO" config user.name 'Lane Allow Test'
git -C "$REPO" config user.email 'lane-allow@example.invalid'
git -C "$REPO" checkout -qb feature-2125 || fail 'cannot create feature branch'
printf 'fixture\n' >"$REPO/file"
git -C "$REPO" add file
git -C "$REPO" commit -qm 'fixture commit' || fail 'cannot create fixture commit'
git -C "$T/outside" init -q || fail 'outside git init failed'

no_opinion() {
  local command="$1" cwd="${2:-$REPO}" expected="${3:-}" rc
  if "$ALLOW" "$command" "$cwd" >"$T/out" 2>"$T/err"; then
    rc=0
  else
    rc=$?
  fi
  [ "$rc" -ne 0 ] || fail "allowed unexpectedly: [$command]"
  [ ! -s "$T/out" ] || fail "no-opinion printed stdout for [$command]"
  [ "$(cat "$T/err")" = "$expected" ] || fail "no-opinion stderr differed for [$command]: [$(cat "$T/err")]"
}

allow() {
  local command="$1" cwd="${2:-$REPO}" rc
  if "$ALLOW" "$command" "$cwd" >"$T/out" 2>"$T/err"; then
    rc=0
  else
    rc=$?
  fi
  [ "$rc" -eq 0 ] || fail "not allowed: [$command], exit $rc, stderr [$(cat "$T/err")]"
  [ ! -s "$T/out" ] || fail "allow printed stdout for [$command]"
  [ ! -s "$T/err" ] || fail "allow printed stderr for [$command]"
}

# Argv mode, as lane-do calls it: lane-allow --argv <cwd> -- <arg>...
argv_allow() {
  local cwd="$1" rc
  shift
  if "$ALLOW" --argv "$cwd" -- "$@" >"$T/out" 2>"$T/err"; then rc=0; else rc=$?; fi
  [ "$rc" -eq 0 ] || fail "argv mode refused: [$*], stderr [$(cat "$T/err")]"
  [ ! -s "$T/out" ] && [ ! -s "$T/err" ] || fail "argv mode printed output for [$*]"
}

argv_refuse() {
  local cwd="$1" expected="$2" rc
  shift 2
  if "$ALLOW" --argv "$cwd" -- "$@" >"$T/out" 2>"$T/err"; then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] || fail "argv mode allowed unexpectedly: [$*]"
  [ ! -s "$T/out" ] || fail "argv mode printed stdout for [$*]"
  [ "$(cat "$T/err")" = "$expected" ] || fail "argv mode stderr differed for [$*]: [$(cat "$T/err")]"
}

write_ship_state() {
  local path="$1" worktree="$2" branch="$3" pr="$4"
  {
    printf 'repo=%s\n' owner/repo
    printf 'issue=%s\n' 2137
    printf 'spec=%s\n' fixture-spec.md
    printf 'branch=%s\n' "$branch"
    printf 'worktree=%s\n' "$worktree"
    printf 'run=%s\n' "$T/run"
    printf 'workflow_doc=%s\n' docs/workflow.md
    printf 'closing=%s\n' 'Part of #2137'
    printf 'pr=%s\n' "$pr"
    printf 'reviewed=%s\n' 0123456789abcdef0123456789abcdef01234567
    printf 'head=%s\n' 0123456789abcdef0123456789abcdef01234567
  } >"$path"
}

write_lane_state() {
  local path="$1" worktree="$2" branch="$3" pr="${4:-}"
  {
    printf 'repo=%s\n' owner/repo
    printf 'issue=%s\n' 2137
    printf 'branch=%s\n' "$branch"
    printf 'worktree=%s\n' "$worktree"
    [ -z "$pr" ] || printf 'pr=%s\n' "$pr"
  } >"$path"
}

# Record the argv after tkt-start, keyed by its --worktree, as bin/boxlaunch.sh does.
write_launch_record() {
  python3 - "$1" <<'PY'
import hashlib
import json
import os
import shlex
import sys
argv = shlex.split(sys.argv[1])[1:]
worktree = argv[argv.index("--worktree") + 1]
name = hashlib.sha256(worktree.encode("utf-8")).hexdigest() + ".json"
directory = os.path.join(os.environ["HOME"], ".cache", "agents", "lane-launch")
os.makedirs(directory, exist_ok=True)
with open(os.path.join(directory, name), "w", encoding="utf-8") as record:
    json.dump({"argv": argv}, record)
PY
}

# A lane comment's first line is an AI header naming the lane's ticket
# (#2392). String mode refuses ( and >, so its cases post from a body file.
HDR=$'> *Generated by AI (lane #42).*'
HDR_2125=$'> *Generated by AI (lane #2125).*'
printf '%s\n\ncomment\n' "$HDR_2125" >"$T/hdr-2125.md"
HDR_5094=$'> *Generated by AI (lane #5094).*'
printf '%s\n\ncomment\n' "$HDR" >"$T/hdr.md"
printf '%s\n\ncomment\n' "$HDR_5094" >"$T/hdr-5094.md"
# On a branch with no ticket number, the own ticket is the PR's closing issue, #42.
REASON_ANY='lane-allow: reason: add this first line to the comment body and retry through lane-do; don'"'"'t run it directly: > *Generated by AI (lane #42).*'
REASON_5094='lane-allow: reason: add this first line to the comment body and retry through lane-do; don'"'"'t run it directly: > *Generated by AI (lane #5094).*'

# Allowed push spellings, including both upstream flags and both refspecs.
allow 'git push origin'
allow 'git push -u origin'
allow 'git push --set-upstream origin'
allow 'git push origin feature-2125'
allow 'git push origin HEAD:feature-2125'

# Pull-request commands are scoped to the checked-out branch and its open PR.
allow 'gh pr create'
allow 'gh pr create --draft --title title'
allow 'gh pr create --head feature-2125'
allow 'gh pr create -H owner:feature-2125'
allow 'gh pr create --label mutants'
allow 'gh pr create -l mutants'
allow 'gh pr create --label=mutants'
allow 'gh pr create --label mutants,mutants'
allow 'gh pr edit --title title'
allow 'gh pr edit 17 --body body'
allow 'gh pr edit --body-file body.txt'
allow 'gh pr edit -t title'
allow 'gh pr edit 17 -b body'
allow 'gh pr edit -F body.txt'
allow 'gh pr edit --add-label mutants'
allow 'gh pr edit --add-label=mutants'
# An own-PR comment needs a checkable body; grant and ruling markers go to
# the reviewer (#2225).
no_opinion 'gh pr comment'
argv_allow "$REPO" gh pr comment 17 --body "$HDR"$'\n\ncomment'
printf '%s\n\nplain progress note\n' "$HDR" >"$T/pr-plain.md"
allow "gh pr comment 17 --body-file $T/pr-plain.md"
pr_marker=0
for marker in 'grants: round 3' 'RULING-4954-51 text' 'DECISION-2225-1 text' \
    'RATIFIED DECISION-2225-1' 'refutes: P1 src/a.go:1' 'ACK RULING-4954-51' \
    'note
  grants: round 4' 'note
refutes: P2 x'; do
  pr_marker=$((pr_marker + 1))
  argv_refuse "$REPO" 'lane-allow: rule-refused' gh pr comment 17 --body "$HDR"$'\n'"$marker"
  printf '%s\n%s\n' "$HDR" "$marker" >"$T/pr-marker-$pr_marker.md"
  no_opinion "gh pr comment 17 --body-file $T/pr-marker-$pr_marker.md"
  no_opinion "gh pr comment 17 -F $T/pr-marker-$pr_marker.md"
done
argv_refuse "$REPO" 'lane-allow: rule-refused' gh pr comment 17 -b "$HDR"$'\nACK RULING-4954-51'
argv_refuse "$REPO" 'lane-allow: rule-refused' gh pr comment 17 --body="$HDR"$'\nDECISION-2225-1'
no_opinion "gh pr comment 17 --body-file $T/missing-body.md"
no_opinion 'gh pr comment 17 --body-file -'
no_opinion "gh pr comment 17 --body-file $T/hdr.md -F -"
# The AI header (#2392): on a branch with no ticket number, the number is the
# own PR's closing issue; another lane number is refused.
printf '%s  \ncomment\n' "$HDR" >"$T/hdr-trailing.md"
allow "gh pr comment 17 --body-file $T/hdr-trailing.md"
no_opinion "gh pr comment 17 -F $T/hdr-5094.md"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh pr comment 17 --body '> *Generated by AI (lane #7).*'
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh pr comment 17 --body comment
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh pr comment 17 --body $'comment\n'"$HDR"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh pr comment 17 --body ' '"$HDR"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh pr comment 17 --body '> *Generated by AI (surveyor).*'
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh pr comment 17 --body '> *Generated by AI (lane #).*'
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh pr comment 17 --body "$HDR" --body comment
printf 'plain progress note\n' >"$T/no-header.md"
no_opinion "gh pr comment 17 --body-file $T/no-header.md"
allow 'gh pr ready'
allow 'gh pr ready 17'
allow "gh issue comment 42 --body-file $T/hdr.md"
argv_allow "$REPO" gh issue comment 42 --body "$HDR"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh issue comment 42 --body comment
no_opinion "gh issue comment 42 --body-file $T/no-header.md"
# The branch ticket is commentable before a PR exists.
git -C "$REPO" checkout -qb fix/5094-x || fail 'cannot create numbered lane branch'
GH_HEAD=fix/5094-x
export GH_HEAD GH_NO_PR=1
argv_allow "$REPO" gh issue comment 5094 --body "$HDR_5094"$'\nruling-reply'
for body in 'refutes: P1 src/a.go:1' 'RULING-5169-3 ruling text' 'RULING-5169-3 (surveyor)' \
    'grants: round 3' '  grants: round 3' \
    'ruling answer (flywheel)' 'Approved (surveyor): proceed' '(flywheel) approves the merge'; do
  argv_refuse "$REPO" 'lane-allow: rule-refused' gh issue comment 5094 --body "$HDR_5094"$'\n'"$body"
done
printf '%s\n*Generated by AI (surveyor).*\n' "$HDR_5094" >"$T/surveyor-signature.md"
no_opinion "gh issue comment 5094 --body-file $T/surveyor-signature.md"
printf '%s\nask the steward (surveyor) about it\n' "$HDR_5094" >"$T/surveyor-prose.md"
allow "gh issue comment 5094 --body-file $T/surveyor-prose.md"
printf '%s\ncontext\nRULING-5169-3 archived\n' "$HDR_5094" >"$T/ruling-body.md"
no_opinion "gh issue comment 5094 --body-file $T/ruling-body.md"
argv_allow "$REPO" gh issue comment 5094 --body "$HDR_5094"$'\nper RULING-5169-3, the existing route still applies'
no_opinion "gh issue comment 5094 --repo owner/repo --body-file $T/hdr-5094.md"
no_opinion "gh issue comment 5095 --body-file $T/hdr-5094.md"
# The AI header (#2392) names the branch's own ticket number.
allow "gh issue comment 5094 --body-file $T/hdr-5094.md"
allow "gh issue comment 5094 -F $T/hdr-5094.md"
argv_allow "$REPO" gh issue comment 5094 --body-file "$T/hdr-5094.md"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_5094" gh issue comment 5094 --body comment
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_5094" gh issue comment 5094 --body "$HDR"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_5094" gh issue comment 5094 --body '> *Generated by AI (lane #50940).*'
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_5094" gh issue comment 5094 --body-file "$T/hdr.md"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_5094" gh issue comment 5094 --body-file "$T/no-header.md"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_5094" gh issue comment 5094
no_opinion "gh issue comment 5094 --body-file $T/hdr.md"
unset GH_NO_PR
# A Part of reference does not appear in closingIssuesReferences; the branch
# number still identifies the lane's own ticket.
GH_CLOSING_ISSUES='[]'
export GH_CLOSING_ISSUES
allow "gh issue comment 5094 --body-file $T/hdr-5094.md"
allow "gh pr comment 17 --body-file $T/hdr-5094.md"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_5094" gh pr comment 17 --body-file "$T/hdr.md"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_5094" gh pr comment 17 --body comment
# A branch without a ticket number retains the closing-reference fallback.
git -C "$REPO" checkout -qb fix/thing || fail 'cannot create unnumbered lane branch'
GH_HEAD=fix/thing
GH_CLOSING_ISSUES='[{"number":42}]'
export GH_HEAD GH_CLOSING_ISSUES
allow "gh issue comment 42 --body-file $T/hdr.md"
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh issue comment 42 --body comment
argv_refuse "$REPO" $'lane-allow: rule-refused\n'"$REASON_ANY" gh issue comment 42 --body-file "$T/hdr-2125.md"
no_opinion "gh issue comment 43 --body-file $T/hdr.md"
no_opinion "gh issue comment 42 -R owner/repo --body-file $T/hdr.md"
unset GH_CLOSING_ISSUES GH_HEAD
git -C "$REPO" checkout -q feature-2125 || fail 'cannot restore original lane branch'
allow 'gh issue create --label needs-triage --repo aakshintala/fiber'
allow 'gh issue create -l bug,needs-triage -R aakshintala/switchyard'
allow 'ship-pr 17'
allow "$HOME/.agents/bin/ship-pr 17"
allow '~/.agents/bin/ship-pr 17'
SHA=0123456789abcdef0123456789abcdef01234567
allow "ship-pr 17 --repo owner/repo --reviewed $SHA --worktree $REPO --ticket-state state.json --timeout 600"

# tkt-ship is allowed only for the state naming this checked-out lane and its
# own open branch PR. These fields mirror tkt-start's state and tkt-build's PR.
SHIP_STATE="$T/tkt-ship.state"
write_ship_state "$SHIP_STATE" "$REPO" feature-2125 17
allow "$HOME/.agents/bin/tkt-ship $SHIP_STATE"
allow "~/.agents/bin/tkt-ship $SHIP_STATE"
PATH="$HOME/.agents/bin:$PATH" allow "tkt-ship $SHIP_STATE"

# inbox-send is limited to the flywheel inbox itself or a role inbox below its
# inbox root. lane-allow never sees a stdin redirect: lane-do gets argv after
# the shell consumed it, and the hook's raw string with one gets no opinion.
mkdir -p "$HOME/.cache/agents/inbox/box-role"
printf 'report body\n' >"$T/report.md"
allow 'inbox-send ~/flywheel-inbox box-2137'
allow "$HOME/.agents/bin/inbox-send $HOME/flywheel-inbox box-2137"
allow "inbox-send $HOME/.cache/agents/inbox/box-role box-2137"
no_opinion "inbox-send ~/flywheel-inbox box-2137 < $T/report.md"
no_opinion 'inbox-send ~/flywheel-inbox box-1 < /etc/passwd'

# Pushes outside the exact allow-list have no opinion.
no_opinion 'git push origin main'
no_opinion 'git push origin HEAD:main'
no_opinion 'git push -f origin'
no_opinion 'git push --force-with-lease origin'
no_opinion 'git push --force-if-includes origin'
no_opinion 'git push origin +feature-2125'
no_opinion 'git push origin --delete feature-2125'
no_opinion 'git push -d origin feature-2125'
no_opinion 'git push --all origin'
no_opinion 'git push --mirror origin'
no_opinion 'git push --tags origin'
no_opinion 'git push --prune origin'
no_opinion 'git push -o option origin'
no_opinion 'git push upstream'
no_opinion 'git push origin other-branch'
no_opinion 'git push origin HEAD:other-branch'
no_opinion 'git push --dry-run origin'
no_opinion 'git push origin' "$T/outside" 'lane-allow: not-lane-worktree'

# Push config that can redirect the push to another ref gets no opinion.
git -C "$REPO" config push.default matching
no_opinion 'git push origin'
git -C "$REPO" config push.default upstream
no_opinion 'git push origin feature-2125'
git -C "$REPO" config push.default current
allow 'git push origin'
git -C "$REPO" config --unset push.default
git -C "$REPO" config remote.origin.push 'refs/heads/*:refs/heads/main'
no_opinion 'git push origin'
no_opinion 'git push origin feature-2125'
git -C "$REPO" config --unset remote.origin.push

# A protected branch and detached HEAD are not a lane branch.
git -C "$REPO" branch -M main || fail 'cannot rename branch to main'
no_opinion 'git push origin' "$REPO" 'lane-allow: not-lane-worktree'
no_opinion 'gh issue comment 5094 --body comment' "$REPO" 'lane-allow: not-lane-worktree'
git -C "$REPO" branch -M feature-2125 || fail 'cannot restore feature branch'
git -C "$REPO" checkout --detach -q || fail 'cannot detach HEAD'
no_opinion 'git push origin' "$REPO" 'lane-allow: not-lane-worktree'
no_opinion 'gh issue comment 5094 --body comment' "$REPO" 'lane-allow: not-lane-worktree'
git -C "$REPO" checkout -q feature-2125 || fail 'cannot restore branch checkout'

# Disallowed or unscoped GitHub operations.
no_opinion 'gh pr merge 17'
no_opinion 'gh repo view'
no_opinion 'gh api repos/aakshintala/switchyard'
no_opinion 'gh pr create --head another-branch'
no_opinion 'gh pr create -H owner:another-branch'
no_opinion 'gh pr create --label bug'
no_opinion 'gh pr create --label mutants,bug'
no_opinion 'gh pr create --label ""'
no_opinion "gh pr create --label '\"mutants'"
no_opinion 'gh pr create --repo aakshintala/switchyard'
no_opinion 'gh pr create -R aakshintala/switchyard'
no_opinion 'gh pr edit 17 --add-label needs-triage'
no_opinion 'gh pr edit --add-label bug'
no_opinion 'gh pr edit --add-label mutants,bug'
no_opinion 'gh pr edit --add-label mutants,mutants'
no_opinion 'gh pr edit --remove-label mutants'
no_opinion 'gh pr edit 18 --add-label mutants'
no_opinion 'gh pr edit --repo aakshintala/switchyard --title title'
no_opinion "gh pr comment 17 --repo aakshintala/switchyard --body-file $T/hdr.md"
no_opinion 'gh pr ready 18'

# gh pr view reads the lane's own PR with read-only flags.
allow 'gh pr view'
allow 'gh pr view feature-2125'
allow 'gh pr view 17'
allow 'gh pr view --json number,state'
allow 'gh pr view --json=number -q .number'
allow 'gh pr view 17 --json reviews --jq .reviews'
allow 'gh pr view --jq=.number --json number'
allow 'gh pr view -q.number --json number'
allow 'gh pr view --comments'
no_opinion 'gh pr view 18'
no_opinion 'gh pr view other-branch'
no_opinion 'gh pr view https://github.com/owner/repo/pull/17'
no_opinion 'gh pr view 17 17'
no_opinion 'gh pr view --web'
no_opinion 'gh pr view -w'
no_opinion 'gh pr view 17 --json number --web'
no_opinion 'gh pr view --comments=true'
no_opinion 'gh pr view --json'
no_opinion 'gh pr view -q'
no_opinion 'gh pr view -- 17'
no_opinion 'gh pr view --template x'
no_opinion 'gh pr view --repo owner/repo'
no_opinion 'gh pr view -R owner/repo'
GH_NO_PR=1 no_opinion 'gh pr view 17'
GH_HEAD=other-branch no_opinion 'gh pr view 17'
PATH="$BASE_PATH" no_opinion 'gh pr view' "$T/outside" 'lane-allow: not-lane-worktree'

# A repo flag is allowed on gh pr view, create, edit, comment and ready and
# gh issue comment only when it names the origin remote's GitHub repo, in
# https or ssh form.
for origin in https://github.com/owner/repo.git https://github.com/owner/repo \
  git@github.com:owner/repo.git ssh://git@github.com/owner/repo.git; do
  git -C "$REPO" remote add origin "$origin" || fail "cannot add origin $origin"
  allow 'gh pr view --repo owner/repo'
  allow 'gh pr view 17 -R owner/repo --json number'
  allow 'gh pr view -Rowner/repo'
  allow 'gh pr create --repo owner/repo --title title'
  allow 'gh pr create -R owner/repo'
  allow 'gh pr create --repo=owner/repo --head feature-2125'
  no_opinion 'gh pr view --repo other/repo'
  no_opinion 'gh pr view --repo owner/repo --repo owner/repo'
  no_opinion 'gh pr view --repo owner/repo --web'
  no_opinion 'gh pr create --repo other/repo'
  no_opinion 'gh pr create -R owner/repo-fork'
  no_opinion 'gh pr create --repo owner/repo -R owner/repo'
  no_opinion 'gh pr create --repo owner/repo --head another-branch'
  no_opinion 'gh pr create --repo owner/repo --label bug'
  no_opinion 'gh pr create --repo'
  allow 'gh pr edit --repo owner/repo --title title'
  allow 'gh pr edit 17 -R owner/repo -b body'
  allow 'gh pr edit -Rowner/repo --title title'
  allow "gh pr comment 17 --repo owner/repo --body-file $T/hdr.md"
  allow "gh pr comment -R owner/repo -F $T/hdr.md"
  allow 'gh pr ready --repo=owner/repo'
  allow 'gh pr ready -R owner/repo 17'
  allow "gh issue comment 42 --repo owner/repo --body-file $T/hdr.md"
  allow "gh issue comment -R owner/repo 42 -F $T/hdr.md"
  no_opinion 'gh pr edit --repo other/repo --title title'
  no_opinion 'gh pr edit -R owner/repo -R owner/repo --title title'
  no_opinion 'gh pr edit --title title --repo'
  no_opinion 'gh pr edit -t -R owner/repo -b body'
  no_opinion "gh pr comment 17 --repo other/repo --body-file $T/hdr.md"
  no_opinion "gh pr comment 17 --repo owner/repo --repo owner/repo --body-file $T/hdr.md"
  no_opinion "gh pr comment 17 --body-file $T/hdr.md -R"
  no_opinion 'gh pr ready -R other/repo'
  no_opinion 'gh pr ready --repo owner/repo --repo=owner/repo'
  no_opinion 'gh pr ready --repo'
  no_opinion 'gh pr ready --undo -R owner/repo'
  no_opinion "gh issue comment 42 --repo other/repo --body-file $T/hdr.md"
  no_opinion "gh issue comment 42 -R owner/repo -R owner/repo --body-file $T/hdr.md"
  no_opinion "gh issue comment 42 --body-file $T/hdr.md --repo"
  git -C "$REPO" remote remove origin || fail 'cannot remove origin'
done
for origin in https://gitlab.com/owner/repo.git /srv/git/owner/repo.git; do
  git -C "$REPO" remote add origin "$origin" || fail "cannot add origin $origin"
  no_opinion 'gh pr create --repo owner/repo'
  no_opinion 'gh pr view --repo owner/repo'
  no_opinion 'gh pr edit --repo owner/repo --title title'
  no_opinion "gh issue comment 42 --repo owner/repo --body-file $T/hdr.md"
  git -C "$REPO" remote remove origin || fail 'cannot remove origin'
done

no_opinion "gh issue comment 43 --body-file $T/hdr.md"
no_opinion "gh issue comment 42 --repo aakshintala/fiber --body-file $T/hdr.md"
no_opinion 'gh issue create --title missing-label --repo aakshintala/fiber'
no_opinion 'gh issue create --label needs-triage'
no_opinion 'gh issue create --label needs-triage --repo other/repo'
no_opinion 'gh issue create --label needs-triage,needs-owner --repo aakshintala/fiber'
no_opinion 'ship-pr 18'
# ship-pr flags outside the allow-list, or with a value that isn't the lane's.
no_opinion 'ship-pr 17 --no-merge'
no_opinion 'ship-pr 17 --by flywheel'
no_opinion 'ship-pr 17 --allow-commit-closes'
no_opinion 'ship-pr 17 --unverified-fixes findings.md'
no_opinion 'ship-pr 17 --no-mutants-label reason'
no_opinion 'ship-pr 17 --mutants-gate'
no_opinion "ship-pr 17 --gate true"
no_opinion 'ship-pr 17 --repo other/repo'
no_opinion 'ship-pr 17 --reviewed abc123'
no_opinion "ship-pr 17 --worktree $T/outside"
no_opinion 'ship-pr 17 --timeout soon'
no_opinion 'ship-pr 17 --repo=owner/repo'
no_opinion 'ship-pr 17 --timeout'

# tkt-ship refuses another worktree's state, a main state, branch/PR drift,
# extra flags, and non-installed command paths.
git -C "$REPO" worktree add -qb other-lane "$T/allowed/other-lane" || fail 'cannot create second lane worktree'
OTHER_STATE="$T/other-lane.state"
write_ship_state "$OTHER_STATE" "$T/allowed/other-lane" other-lane 17
no_opinion "$HOME/.agents/bin/tkt-ship $OTHER_STATE"
git -C "$REPO" branch -M main || fail 'cannot rename branch to main for tkt-ship test'
write_ship_state "$T/main.state" "$REPO" main 17
no_opinion "$HOME/.agents/bin/tkt-ship $T/main.state" "$REPO" 'lane-allow: not-lane-worktree'
git -C "$REPO" branch -M feature-2125 || fail 'cannot restore branch after tkt-ship main test'
write_ship_state "$T/wrong-branch.state" "$REPO" other-lane 17
no_opinion "$HOME/.agents/bin/tkt-ship $T/wrong-branch.state"
write_ship_state "$T/wrong-pr.state" "$REPO" feature-2125 18
no_opinion "$HOME/.agents/bin/tkt-ship $T/wrong-pr.state"
no_opinion "$HOME/.agents/bin/tkt-ship $SHIP_STATE --force"
PATH="$BASE_PATH" no_opinion "tkt-ship $SHIP_STATE"
PATH="$T/decoy:$PATH" no_opinion "$T/decoy/tkt-ship $SHIP_STATE"

# The five lane tools are limited to this worktree's branch/state and listed forms.
LANE_STATE="$T/lane.state"
write_lane_state "$LANE_STATE" "$REPO" feature-2125
allow "$HOME/.agents/bin/tkt-plan $LANE_STATE verify"
allow "$HOME/.agents/bin/tkt-plan $LANE_STATE set $T/plan.md"
allow "$HOME/.agents/bin/tkt-plan $LANE_STATE post"
allow "$HOME/.agents/bin/tkt-build $LANE_STATE"
allow "$HOME/.agents/bin/tkt-build $LANE_STATE --from gate"
allow "$HOME/.agents/bin/tkt-build $LANE_STATE --from review"
allow "$HOME/.agents/bin/tkt-gate $LANE_STATE"
allow "$HOME/.agents/bin/tkt-gate $LANE_STATE --expect-head $SHA --from-job job-1"
allow "$HOME/.agents/bin/tkt-gate $LANE_STATE --expect-head $SHA"
allow "$HOME/.agents/bin/tkt-fix $LANE_STATE --verify"
allow "$HOME/.agents/bin/tkt-fix $LANE_STATE --verify --collect-fix job-1"

LANE_OTHER_STATE="$T/lane-other.state"
write_lane_state "$LANE_OTHER_STATE" "$T/allowed/other-lane" other-lane
no_opinion "$HOME/.agents/bin/tkt-build $LANE_OTHER_STATE"
git -C "$REPO" branch -M main || fail 'cannot rename branch to main for lane-state test'
write_lane_state "$T/lane-main.state" "$REPO" main
no_opinion "$HOME/.agents/bin/tkt-plan $T/lane-main.state verify" "$REPO" 'lane-allow: not-lane-worktree'
git -C "$REPO" branch -M feature-2125 || fail 'cannot restore branch after lane-state main test'

PR_STATE="$T/lane-pr.state"
write_lane_state "$PR_STATE" "$REPO" feature-2125 17
allow "$HOME/.agents/bin/tkt-gate $PR_STATE --expect-head $SHA"
GH_HEAD=other-lane
export GH_HEAD
no_opinion "$HOME/.agents/bin/tkt-build $PR_STATE"
unset GH_HEAD
allow "$HOME/.agents/bin/tkt-build $PR_STATE"
write_lane_state "$T/lane-empty-pr.state" "$REPO" feature-2125
printf 'pr=\n' >>"$T/lane-empty-pr.state"
no_opinion "$HOME/.agents/bin/tkt-build $T/lane-empty-pr.state"

# Authority and review-skipping flags stay unavailable on either side of positionals.
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE --by flywheel verify"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE verify --by flywheel"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE --ruling 123 verify"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE verify --ruling 123"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE --no-verifier verify"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE verify --no-verifier"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE rule-ok --by flywheel --ruling 123 --comment 1"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE verify rule-ok"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE grant-round --by flywheel --comment 1"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE verify grant-round"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE waiver"
# park-ok records a role's ruling on a parked question; a lane gets no form of it (#2385).
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE park-ok 1 https://github.com/o/r/issues/1#issuecomment-2"
no_opinion "$HOME/.agents/bin/tkt-plan $LANE_STATE verify park-ok"
no_opinion "$HOME/.agents/bin/tkt-build --ruling=123 $LANE_STATE"
no_opinion "$HOME/.agents/bin/tkt-build $LANE_STATE --ruling=123"
no_opinion "$HOME/.agents/bin/tkt-build $LANE_STATE --lane-model model"
no_opinion "$HOME/.agents/bin/tkt-gate $LANE_STATE --force"
no_opinion "$HOME/.agents/bin/tkt-gate $LANE_STATE --checks-only --expect-head $SHA"
# stop-ok records a role's ruling; a lane gets no form of it.
no_opinion "$HOME/.agents/bin/tkt-gate $LANE_STATE stop-ok Cargo.toml https://github.com/o/r/issues/1#issuecomment-2"
no_opinion "$HOME/.agents/bin/tkt-gate $LANE_STATE --expect-head $SHA stop-ok docs/x.md https://github.com/o/r/issues/1#issuecomment-2"
PATH="$BASE_PATH" no_opinion "tkt-build $LANE_STATE"
PATH="$T/decoy:$PATH" no_opinion "$T/decoy/tkt-build $LANE_STATE"

# tkt-job: this lane's own state, a non-fix, non-Verifier slot, tkt-job's
# listed flags, and paths inside the worktree or the state's run directory.
JOB_RUN="$T/job-run"
mkdir -p "$JOB_RUN" "$T/job-other-run"
JOB_STATE="$JOB_RUN/lane.state"
write_lane_state "$JOB_STATE" "$REPO" feature-2125
printf 'run=%s\n' "$JOB_RUN" >>"$JOB_STATE"
printf 'brief\n' >"$JOB_RUN/brief.md"
printf 'brief\n' >"$REPO/brief.md"
printf 'outside\n' >"$T/outside-brief.md"
JOB="$HOME/.agents/bin/tkt-job"
# The run directory must be the --run of the lane's launch record, keyed by
# the state's worktree=; with no record, tkt-job is refused.
no_opinion "$JOB $JOB_STATE --slot lane --brief brief.md"
write_launch_record "tkt-start --run $JOB_RUN --branch feature-2125 --worktree $REPO"
allow "$JOB $JOB_STATE --slot lane --brief $JOB_RUN/brief.md --gate-from-plan --model openai/gpt-5.5:medium"
allow "$JOB $JOB_STATE --slot rebase1 --template $REPO/brief.md KEY=value FILE=@brief.md --expect-commits --out-file $JOB_RUN/out.md"
allow "$JOB $JOB_STATE --slot lane --resume job-1 --prompt brief.md --gate-from-plan"
argv_allow "$REPO" "$JOB" "$JOB_STATE" --slot lane --brief brief.md --gate-from-plan
# Fix slots go through tkt-fix; Verifier slots and a missing slot are refused.
argv_refuse "$REPO" 'lane-allow: rule-refused' "$JOB" "$JOB_STATE" --slot fix1 --brief brief.md
no_opinion "$JOB $JOB_STATE --slot verifier-r1 --brief brief.md"
no_opinion "$JOB $JOB_STATE --brief brief.md"
# --gate takes a shell command, so it is the reviewer's, as is any other flag.
argv_refuse "$REPO" 'lane-allow: rule-refused' "$JOB" "$JOB_STATE" --slot lane --brief brief.md --gate 'true'
no_opinion "$JOB $JOB_STATE --slot lane --brief brief.md --gate=true"
no_opinion "$JOB $JOB_STATE --slot lane --brief brief.md --no-verifier"
no_opinion "$JOB $JOB_STATE --slot lane --brief brief.md KEY=value"
no_opinion "$JOB $JOB_STATE --slot lane --model 'a b' --brief brief.md"
# Paths outside the worktree and run directory are refused, @FILE fills too.
for path_args in "--brief $T/outside-brief.md" "--brief ../../outside-brief.md" \
    "--template brief.md KEY=@$T/outside-brief.md" "--out-file $T/out.md" \
    "--resume job-1 --prompt $T/outside-brief.md"; do
  no_opinion "$JOB $JOB_STATE --slot lane $path_args"
done
# tkt-fix --findings: only a file inside the launch run directory.
FIX="$HOME/.agents/bin/tkt-fix"
printf 'findings\n' >"$JOB_RUN/findings.md"
printf 'findings\n' >"$REPO/findings.md"
printf 'findings\n' >"$T/findings.md"
ln -s "$T/findings.md" "$JOB_RUN/link.md"
allow "$FIX $JOB_STATE --verify --findings $JOB_RUN/findings.md"
no_opinion "$FIX $JOB_STATE --verify --findings $REPO/findings.md"
no_opinion "$FIX $JOB_STATE --verify --findings $T/findings.md"
no_opinion "$FIX $JOB_STATE --verify --findings $JOB_RUN/../findings.md"
no_opinion "$FIX $JOB_STATE --verify --findings $JOB_RUN/link.md"
no_opinion "$FIX $JOB_STATE --findings $JOB_RUN/findings.md"
# tkt-fix --resume --prompt (#2607): together, a job id, the prompt in the run directory.
printf 'answer\n' >"$JOB_RUN/answer.md"
allow "$FIX $JOB_STATE --verify --resume job-1 --prompt $JOB_RUN/answer.md"
no_opinion "$FIX $JOB_STATE --verify --resume job-1 --prompt $REPO/findings.md"
no_opinion "$FIX $JOB_STATE --verify --resume job-1 --prompt $T/findings.md"
no_opinion "$FIX $JOB_STATE --verify --resume job-1 --prompt $JOB_RUN/link.md"
no_opinion "$FIX $JOB_STATE --verify --resume job-1"
no_opinion "$FIX $JOB_STATE --verify --prompt $JOB_RUN/answer.md"
no_opinion "$FIX $JOB_STATE --verify --resume -x --prompt $JOB_RUN/answer.md"
no_opinion "$FIX $JOB_STATE --verify --resume job-1 --prompt $JOB_RUN/answer.md --findings $T/findings.md"
# Another lane's state, and a state naming a run directory it does not live in.
JOB_OTHER_STATE="$JOB_RUN/other.state"
write_lane_state "$JOB_OTHER_STATE" "$T/allowed/other-lane" other-lane
printf 'run=%s\n' "$JOB_RUN" >>"$JOB_OTHER_STATE"
no_opinion "$JOB $JOB_OTHER_STATE --slot lane --brief brief.md"
JOB_MOVED_STATE="$JOB_RUN/moved.state"
write_lane_state "$JOB_MOVED_STATE" "$REPO" feature-2125
printf 'run=%s\n' "$T/job-other-run" >>"$JOB_MOVED_STATE"
no_opinion "$JOB $JOB_MOVED_STATE --slot lane --out-file $T/job-other-run/out.md"
# A state the lane wrote in a directory of its choosing, naming that
# directory as its run, does not make it a path root.
mkdir -p "$T/self-run"
write_lane_state "$T/self-run/x.state" "$REPO" feature-2125
printf 'run=%s\n' "$T/self-run" >>"$T/self-run/x.state"
no_opinion "$JOB $T/self-run/x.state --slot lane --out-file $T/self-run/out.md"
PATH="$T/decoy:$PATH" no_opinion "$T/decoy/tkt-job $JOB_STATE --slot lane --brief brief.md"
# A record whose --run differs from the state's run is refused too.
write_launch_record "tkt-start --run $T/job-other-run --branch feature-2125 --worktree $REPO"
no_opinion "$JOB $JOB_STATE --slot lane --brief brief.md"
write_launch_record "tkt-start --branch feature-2125 --worktree $REPO"
no_opinion "$JOB $JOB_STATE --slot lane --brief brief.md"
rm -rf "$HOME/.cache/agents/lane-launch"
no_opinion "$FIX $JOB_STATE --verify --findings $JOB_RUN/findings.md"

# Provenance is tool-owned. Lanes cannot directly reconcile their own head;
# they report the refusal and a role cites a ruling URL to repair it.
REALIGN="$T/allowed/realign"
REALIGN_RUN="$T/realign-run"
mkdir -p "$REALIGN" "$REALIGN_RUN"
git -C "$REALIGN" init -q || fail 'realign git init failed'
git -C "$REALIGN" config user.name 'Lane Allow Test'
git -C "$REALIGN" config user.email 'lane-allow@example.invalid'
git -C "$REALIGN" checkout -qb feature-2125 || fail 'cannot create realign branch'
git -C "$REALIGN" commit -q --allow-empty -m old || fail 'cannot create realign old commit'
REALIGN_OLD="$(git -C "$REALIGN" rev-parse HEAD)"
git -C "$REALIGN" checkout -qb side || fail 'cannot create realign side branch'
git -C "$REALIGN" commit -q --allow-empty -m side || fail 'cannot create realign side commit'
REALIGN_SIDE="$(git -C "$REALIGN" rev-parse HEAD)"
git -C "$REALIGN" checkout -q feature-2125 || fail 'cannot return to realign branch'
git -C "$REALIGN" commit -q --allow-empty -m new || fail 'cannot create realign new commit'
REALIGN_NEW="$(git -C "$REALIGN" rev-parse HEAD)"
STATE_CMD="$HOME/.agents/bin/tkt-state"
write_realign_state() {
  local path="$1" head="${2-$REALIGN_OLD}" pr="${3-17}"
  write_lane_state "$path" "$REALIGN" feature-2125 "$pr"
  printf 'run=%s\n' "$REALIGN_RUN" >>"$path"
  [ -z "$head" ] || printf 'head=%s\n' "$head" >>"$path"
}
REALIGN_STATE="$REALIGN_RUN/lane.state"
write_realign_state "$REALIGN_STATE"
write_launch_record "tkt-start --run $REALIGN_RUN --branch feature-2125 --worktree $REALIGN"
GH_HEAD_OID="$REALIGN_NEW"
export GH_HEAD_OID
realign_refuse() {
  argv_refuse "$REALIGN" 'lane-allow: rule-refused' "$STATE_CMD" "$@"
}
realign_refuse "$REALIGN_STATE" set head "$REALIGN_NEW"
if (cd "$REALIGN" && "$LANE_DO" "$STATE_CMD" "$REALIGN_STATE" set head "$REALIGN_NEW"); then
  fail 'lane-do ran a direct tkt-state provenance write'
fi
# That refusal is logged; clear it so the log check below sees only its own.
rm -f "$REFUSAL_LOG"
# The SHA must be a full 40-hex commit id.
realign_refuse "$REALIGN_STATE" set head "${REALIGN_NEW:0:12}"
realign_refuse "$REALIGN_STATE" set head "$(printf '%s' "$REALIGN_NEW" | tr 'a-f' 'A-F')"
# Own-lane binding: worktree and branch, the open PR, and the launch run.
REALIGN_OTHER="$REALIGN_RUN/other.state"
write_lane_state "$REALIGN_OTHER" "$T/allowed/other-lane" other-lane 17
printf 'run=%s\nhead=%s\n' "$REALIGN_RUN" "$REALIGN_OLD" >>"$REALIGN_OTHER"
realign_refuse "$REALIGN_OTHER" set head "$REALIGN_NEW"
REALIGN_NO_PR="$REALIGN_RUN/no-pr.state"
write_realign_state "$REALIGN_NO_PR" "$REALIGN_OLD" ''
realign_refuse "$REALIGN_NO_PR" set head "$REALIGN_NEW"
GH_PR_NUMBER=18 realign_refuse "$REALIGN_STATE" set head "$REALIGN_NEW"
GH_STATE=CLOSED realign_refuse "$REALIGN_STATE" set head "$REALIGN_NEW"
GH_HEAD=other-branch realign_refuse "$REALIGN_STATE" set head "$REALIGN_NEW"
mkdir -p "$T/realign-self"
write_lane_state "$T/realign-self/x.state" "$REALIGN" feature-2125 17
printf 'run=%s\nhead=%s\n' "$T/realign-self" "$REALIGN_OLD" >>"$T/realign-self/x.state"
realign_refuse "$T/realign-self/x.state" set head "$REALIGN_NEW"
write_launch_record "tkt-start --run $T/job-other-run --branch feature-2125 --worktree $REALIGN"
realign_refuse "$REALIGN_STATE" set head "$REALIGN_NEW"
write_launch_record "tkt-start --run $REALIGN_RUN --branch feature-2125 --worktree $REALIGN"
# The SHA must be both the worktree HEAD and the PR head.
GH_HEAD_OID="$REALIGN_OLD" realign_refuse "$REALIGN_STATE" set head "$REALIGN_OLD"
GH_HEAD_OID="$REALIGN_OLD" realign_refuse "$REALIGN_STATE" set head "$REALIGN_NEW"
# The worktree must be clean: an untracked file is enough to refuse.
printf 'dirty\n' >"$REALIGN/untracked"
realign_refuse "$REALIGN_STATE" set head "$REALIGN_NEW"
rm -f "$REALIGN/untracked"
# The state needs a stored head that is an ancestor of the SHA.
REALIGN_NO_HEAD="$REALIGN_RUN/no-head.state"
write_realign_state "$REALIGN_NO_HEAD" ''
realign_refuse "$REALIGN_NO_HEAD" set head "$REALIGN_NEW"
REALIGN_SIDE_STATE="$REALIGN_RUN/side.state"
write_realign_state "$REALIGN_SIDE_STATE" "$REALIGN_SIDE"
realign_refuse "$REALIGN_SIDE_STATE" set head "$REALIGN_NEW"
REALIGN_BAD_HEAD="$REALIGN_RUN/bad-head.state"
write_realign_state "$REALIGN_BAD_HEAD" '--all'
realign_refuse "$REALIGN_BAD_HEAD" set head "$REALIGN_NEW"
write_realign_state "$REALIGN_BAD_HEAD" "${REALIGN_OLD:0:12}"
realign_refuse "$REALIGN_BAD_HEAD" set head "$REALIGN_NEW"
# No rule covers any other tkt-state form, nor a tkt-state that is not installed.
argv_refuse "$REALIGN" '' "$STATE_CMD" "$REALIGN_STATE" unset head
argv_refuse "$REALIGN" '' "$STATE_CMD" "$REALIGN_STATE" add head "$REALIGN_NEW"
argv_refuse "$REALIGN" '' "$STATE_CMD" "$REALIGN_STATE" set review_head "$REALIGN_NEW"
argv_refuse "$REALIGN" '' "$STATE_CMD" "$REALIGN_STATE" set head "$REALIGN_NEW" --force
argv_refuse "$REALIGN" '' "$STATE_CMD" "$REALIGN_STATE" get head
PATH="$T/decoy:$PATH" no_opinion "$T/decoy/tkt-state $REALIGN_STATE set head $REALIGN_NEW" "$REALIGN"
unset GH_HEAD_OID
rm -rf "$HOME/.cache/agents/lane-launch"

# tkt-start runs before the worktree exists, so its check uses the host launch record.
START_TARGET="$T/allowed/start-2137"
START_CALL="$HOME/.agents/bin/tkt-start --run $T/run --repo owner/repo --issue 2137 --spec $T/spec.md --branch start-2137 --worktree $START_TARGET --workflow-doc $T/workflow.md --closing 'Resolves #2137' --env CARGO_BUILD_JOBS=3 --extra $T/extra.md --merge-gate ci --merge-check scripts/check --model lane=test --model fix=test --files src/a src/b"
no_opinion "$START_CALL" "$T/outside"
write_launch_record "$START_CALL"
allow "$START_CALL" "$T/outside"
# Only the exact recorded argv runs: one changed value, an added flag or a
# dropped flag is refused.
for changed in \
  "${START_CALL/--merge-check scripts\/check/--merge-check 'rm -rf .'}" \
  "${START_CALL/--env CARGO_BUILD_JOBS=3/--env CARGO_BUILD_JOBS=64}" \
  "${START_CALL/--model fix=test/--model fix=other}" \
  "${START_CALL/--spec $T\/spec.md/--spec $T/other-spec.md}" \
  "${START_CALL/ --merge-gate ci/}" \
  "${START_CALL/--model lane=test --model fix=test/--model fix=test --model lane=test}"; do
  [ "$changed" != "$START_CALL" ] || fail "start variant did not change: [$changed]"
  no_opinion "$changed" "$T/outside"
done
# The lane template appends one --model ROLE=ID pair per role after the Start
# line; only such pairs, only at the end, are accepted.
MODELS=' --model lane=anthropic/claude-opus:high --model fix=openai/gpt-5.5:medium --model review=test --model overbuild=test --model verify=test --model verifier=test --model preflight=test --model planner=fiber/codex/x'
allow "$START_CALL$MODELS" "$T/outside"
for changed in \
  "$START_CALL --model reviewer=test" \
  "$START_CALL --model review='a b'" \
  "$START_CALL --model 'review=a;b'" \
  "$START_CALL --model 'review=\$x'" \
  "$START_CALL --model=review=test" \
  "$START_CALL --model review=-x" \
  "$START_CALL --model review" \
  "$START_CALL --model" \
  "$START_CALL$MODELS --merge-gate ci" \
  "$START_CALL --env X=1" \
  "${START_CALL/ --files/ --model review=test --files}"; do
  no_opinion "$changed" "$T/outside"
done
RECORDED_START_CALL="${START_CALL/--repo owner\/repo/--repo wrong/repo}"
write_launch_record "$RECORDED_START_CALL"
no_opinion "$START_CALL" "$T/outside"
allow "$RECORDED_START_CALL" "$T/outside"
# A forbidden flag is refused even when the launch record holds it.
for flag in --by --ruling --no-verifier --no-verify --grant --grant-round --waiver --waive; do
  write_launch_record "$START_CALL $flag x"
  no_opinion "$START_CALL $flag x" "$T/outside"
done
write_launch_record "$START_CALL"
EXISTING_START_CALL="${START_CALL/$START_TARGET/$REPO}"
EXISTING_START_CALL="${EXISTING_START_CALL/start-2137/feature-2125}"
write_launch_record "$EXISTING_START_CALL"
allow "$EXISTING_START_CALL" "$T/outside"
# An existing worktree on a branch other than the record's is refused.
OTHER_BRANCH_START_CALL="${START_CALL/$START_TARGET/$REPO}"
write_launch_record "$OTHER_BRANCH_START_CALL"
no_opinion "$OTHER_BRANCH_START_CALL" "$T/outside"
OUTSIDE_TARGET="$T/outside/start-2137"
OUTSIDE_START_CALL="${START_CALL/$START_TARGET/$OUTSIDE_TARGET}"
write_launch_record "$OUTSIDE_START_CALL"
no_opinion "$OUTSIDE_START_CALL" "$T/outside"
ln -s "$T/outside" "$T/allowed/escape"
SYMLINK_TARGET="$T/allowed/escape/start-2137"
SYMLINK_START_CALL="${START_CALL/$START_TARGET/$SYMLINK_TARGET}"
write_launch_record "$SYMLINK_START_CALL"
no_opinion "$SYMLINK_START_CALL" "$T/outside"

# inbox-send refuses directories outside the two orchestrator inbox roots,
# traversal, symlinked inboxes, parent roots, extra args and non-installed tools.
no_opinion 'inbox-send ~/flywheel-inbox box-2137 extra'
no_opinion 'inbox-send ~/flywheel-inbox --force'
no_opinion "inbox-send $T/outside box-2137"
no_opinion "inbox-send $HOME/flywheel-inbox/../../outside box-2137"
no_opinion "inbox-send $HOME/.cache/agents/inbox box-2137"
ln -s "$HOME/flywheel-inbox" "$HOME/.cache/agents/inbox/linked"
no_opinion "inbox-send $HOME/.cache/agents/inbox/linked box-2137"
PATH="$T/decoy:$PATH" no_opinion 'inbox-send ~/flywheel-inbox box-2137'
PATH="$BASE_PATH" no_opinion 'inbox-send ~/flywheel-inbox box-2137'
no_opinion "$T/decoy/inbox-send $HOME/flywheel-inbox box-2137"
no_opinion "gh pr ready < $T/report.md"
no_opinion "inbox-send ~/flywheel-inbox box-2137 < $T/report.md | cat"

# A bare ship-pr that PATH resolves anywhere but the installed copy.
PATH="$BASE_PATH" no_opinion 'ship-pr 17'
PATH="$T/decoy:$PATH" no_opinion 'ship-pr 17'
no_opinion "$T/tools/ship-pr 17"
no_opinion './ship-pr 17'

# Shell syntax is never split into an allowlisted component.
no_opinion 'git push origin && true'
no_opinion 'git push origin; true'
no_opinion 'git push origin | cat'
no_opinion 'gh pr create $(true)'
no_opinion 'gh pr create `true`'
no_opinion 'git push origin >output'
no_opinion $'git push origin\ntrue'
no_opinion 'X=1 git push origin'
no_opinion 'git push origin main'

# Argv mode (lane-do): the exact argv, no shell-syntax string check.
ARGV_BODY=$'Summary (first line)\n\nDetails; a | b & c `d` <e>\n'
argv_allow "$REPO" gh pr create --title t --body "$ARGV_BODY"
argv_allow "$REPO" git push origin feature-2125
# String mode keeps its shell-syntax refusal for the hook.
no_opinion "gh pr create --title t --body $(python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$ARGV_BODY")"
no_opinion 'gh pr create --title t --body "one (two)"'
argv_refuse "$REPO" 'lane-allow: rule-refused' git push origin main
argv_refuse "$REPO" 'lane-allow: rule-refused' gh pr create --repo other/repo
argv_refuse "$REPO" '' gh pr merge 1
argv_refuse "$REPO" '' X=1 git push origin
argv_refuse "$REPO" ''
argv_refuse "$T/outside" 'lane-allow: not-lane-worktree' git push origin

GH_FAIL=1
export GH_FAIL
no_opinion 'gh pr ready'
no_opinion "gh issue comment 42 --body-file $T/hdr.md"
unset GH_FAIL
GH_STATE=CLOSED
export GH_STATE
no_opinion 'gh pr ready'
unset GH_STATE
GH_HEAD=other-branch
export GH_HEAD
no_opinion 'gh pr ready'
unset GH_HEAD

# Hook allows only an affirmative lane-allow result and always exits zero.
printf '{"cwd":"%s","tool_input":{"command":"git push origin"}}' "$REPO" |
  "$HOOK" >"$T/hook-out" 2>"$T/hook-err" || fail 'hook returned nonzero for allowed input'
expected='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","permissionDecisionReason":"lane-allow: own-branch lane work (switchyard #2125)"}}'
[ "$(cat "$T/hook-out")" = "$expected" ] || fail 'hook allowed JSON did not match exactly'
[ ! -s "$T/hook-err" ] || fail 'hook wrote stderr for allowed input'
printf '{"cwd":"%s","tool_input":{"command":"git push origin main"}}' "$REPO" |
  "$HOOK" >"$T/hook-out" 2>"$T/hook-err" || fail 'hook returned nonzero for denied input'
[ ! -s "$T/hook-out" ] && [ ! -s "$T/hook-err" ] || fail 'hook emitted output for no-opinion input'
printf '{' | "$HOOK" >"$T/hook-out" 2>"$T/hook-err" || fail 'hook returned nonzero for malformed JSON'
[ ! -s "$T/hook-out" ] && [ ! -s "$T/hook-err" ] || fail 'hook emitted output for malformed JSON'

# lane-do authorizes the complete argv, then runs it exactly once.
rm -f "$GH_CALLS"
(cd "$REPO" && "$LANE_DO" gh pr comment 17 --body-file "$T/hdr.md") || fail 'lane-do did not run allowed own-PR comment'
[ "$(grep -F -x '<comment>' "$GH_CALLS" | wc -l | tr -d ' ')" = 1 ] || fail 'lane-do did not execute the allowed comment exactly once'
[ "$(grep -F -x "<$T/hdr.md>" "$GH_CALLS" | wc -l | tr -d ' ')" = 1 ] || fail 'lane-do changed the allowed comment arguments'

# The shell applies the stdin redirect before lane-do checks argv; the
# installed inbox-send receives the original bytes through stdin.
rm -f "$INBOX_CALLS" "$INBOX_STDIN"
(cd "$REPO" && "$LANE_DO" inbox-send '~/flywheel-inbox' box-2137 <"$T/report.md") || fail 'lane-do did not allow installed inbox-send with redirected stdin'
[ "$(cat "$INBOX_CALLS")" = $'<~/flywheel-inbox>\n<box-2137>' ] || fail 'lane-do changed inbox-send arguments'
cmp -s "$T/report.md" "$INBOX_STDIN" || fail 'lane-do did not pass report bytes on stdin'

lane_do_refuse() {
  local rc expected='lane-do: lane-allow has no rule for this command (not a denial); run the command directly and the normal permission reviewer decides'
  rm -f "$GH_CALLS" "$GIT_CALLS" "$TKT_SHIP_CALLS"
  if [ "${1:-}" = git ] && [ "${2:-}" = worktree ] && [ "${3:-}" = add ]; then
    expected='lane-do: lane-allow has no rule for this command (not a denial); run lane-do tkt-start to create a ticket worktree, or run the command directly and the normal permission reviewer decides'
  fi
  if (cd "$REPO" && "$LANE_DO" "$@") >"$T/push-out" 2>"$T/push-err"; then
    fail "lane-do allowed unexpectedly: [$*]"
  else
    rc=$?
  fi
  [ "$rc" -eq 1 ] || fail "lane-do refusal did not exit 1: [$*]"
  [ "$(cat "$T/push-err")" = "$expected" ] || fail "lane-do refusal message differed: [$*]"
  [ ! -e "$GH_CALLS" ] && [ ! -e "$GIT_CALLS" ] && [ ! -e "$TKT_SHIP_CALLS" ] || fail "lane-do ran a refused command: [$*]"
}
lane_do_refuse git worktree add --no-track -b other-lane "$T/allowed/other-lane"
lane_do_refuse gh pr merge 1
lane_do_refuse tkt-ship x
lane_do_refuse 'gh pr comment 17 --body x && git push origin main'

# A rule that covers the command and refuses its arguments gets its own
# wording: running the command directly would bypass that rule.
lane_do_rule_refuse() {
  local rc expected="lane-do: lane-allow refused this command's arguments (a rule covers this command). Do not run it directly: fix the arguments or report the refusal."
  rm -f "$GH_CALLS" "$GIT_CALLS" "$TKT_SHIP_CALLS"
  if (cd "$REPO" && "$LANE_DO" "$@") >"$T/push-out" 2>"$T/push-err"; then
    fail "lane-do allowed unexpectedly: [$*]"
  else
    rc=$?
  fi
  [ "$rc" -eq 1 ] || fail "lane-do rule refusal did not exit 1: [$*]"
  [ "$(cat "$T/push-err")" = "$expected" ] || fail "lane-do rule refusal message differed: [$*]: [$(cat "$T/push-err")]"
  [ ! -e "$GH_CALLS" ] && [ ! -e "$GIT_CALLS" ] && [ ! -e "$TKT_SHIP_CALLS" ] || fail "lane-do ran a refused command: [$*]"
}
lane_do_rule_refuse git push origin main
lane_do_rule_refuse gh pr create --repo other/repo --title t
lane_do_rule_refuse gh pr create --head other-branch

# lane-do checks the exact argv, so a multi-line, parenthesised --body is data.
MULTI_BODY=$'Summary (first line)\n\n- item; with | shell & chars\n'
rm -f "$GH_CALLS"
(cd "$REPO" && "$LANE_DO" gh pr create --title t --body "$MULTI_BODY") >/dev/null 2>"$T/push-err"
grep -F -x '<create>' "$GH_CALLS" >/dev/null || fail 'lane-do did not run gh pr create with a multi-line body'
grep -F 'lane-do:' "$T/push-err" >/dev/null && fail 'lane-do refused gh pr create with a multi-line body'

lane_do_not_worktree_refuse() {
  local cwd="$1" expected rc
  expected="lane-do: not in a lane worktree: $(cd "$1" && pwd)"
  shift
  rm -f "$GH_CALLS" "$GIT_CALLS" "$TKT_SHIP_CALLS"
  if (cd "$cwd" && "$LANE_DO" "$@") >"$T/push-out" 2>"$T/push-err"; then
    fail "lane-do allowed unexpectedly outside a lane worktree: [$*]"
  else
    rc=$?
  fi
  [ "$rc" -eq 1 ] || fail "lane-do not-worktree refusal did not exit 1: [$*]"
  [ ! -s "$T/push-out" ] || fail "lane-do not-worktree refusal printed stdout: [$*]"
  [ "$(cat "$T/push-err")" = "$expected" ] || fail "lane-do not-worktree message differed: [$*]"
  [ ! -e "$GH_CALLS" ] && [ ! -e "$GIT_CALLS" ] && [ ! -e "$TKT_SHIP_CALLS" ] || fail "lane-do ran a command outside a lane worktree: [$*]"
}
mkdir -p "$REPO/subdir"
lane_do_not_worktree_refuse "$T/outside" "$HOME/.agents/bin/tkt-ship" "$SHIP_STATE"
lane_do_not_worktree_refuse "$REPO/subdir" "$HOME/.agents/bin/tkt-build" "$LANE_STATE"

# Each refusal appended one JSON line: time, cwd, kind and argv as a list.
python3 -I - "$REFUSAL_LOG" "$(cd "$REPO" && pwd)" "$(cd "$REPO/subdir" && pwd)" \
  "$HOME/.agents/bin/tkt-build" "$LANE_STATE" <<'PY' || fail 'lane-do refusal log differed'
import json, os, stat, sys
path, repo, subdir, build, state = sys.argv[1:]
assert stat.S_IMODE(os.stat(path).st_mode) == 0o600, oct(os.stat(path).st_mode)
rows = [json.loads(line) for line in open(path)]
assert [r["kind"] for r in rows] == ["rule-refused"] * 3 + ["not-lane-worktree"] * 2, rows
assert rows[0]["argv"] == ["git", "push", "origin", "main"], rows[0]
assert rows[0]["cwd"] == repo, rows[0]
assert rows[-1] == {"time": rows[-1]["time"], "cwd": subdir, "kind": "not-lane-worktree", "argv": [build, state]}, rows[-1]
assert all(len(r["time"]) == 20 and r["time"].endswith("Z") for r in rows), rows
PY

# Past the 1 MiB cap the log rolls over to .1 and starts again.
head -c 1048576 /dev/zero >"$REFUSAL_LOG"
(cd "$REPO" && "$LANE_DO" git push origin main) >/dev/null 2>&1
[ "$(wc -c <"$REFUSAL_LOG.1" | tr -d ' ')" = 1048576 ] || fail 'lane-do refusal log did not roll over at the cap'
[ "$(wc -l <"$REFUSAL_LOG" | tr -d ' ')" = 1 ] || fail 'lane-do refusal log did not restart after rollover'

# A logging failure leaves the exit status and message unchanged.
REAL_XDG_CACHE_HOME="$XDG_CACHE_HOME"
export XDG_CACHE_HOME="$T/cache-blocked"
printf 'not a directory\n' >"$XDG_CACHE_HOME"
lane_do_rule_refuse git push origin main
lane_do_not_worktree_refuse "$T/outside" "$HOME/.agents/bin/tkt-ship" "$SHIP_STATE"
# A comment without the AI header (#2392): lane-do passes on the header to use.
rm -f "$GH_CALLS"
if (cd "$REPO" && "$LANE_DO" gh issue comment 42 --body x) >"$T/push-out" 2>"$T/push-err"; then
  fail 'lane-do allowed a comment without an AI header'
fi
[ "$(cat "$T/push-err")" = "lane-do: lane-allow refused this command's arguments (a rule covers this command). Do not run it directly: fix the arguments or report the refusal."$'\n'"$REASON_ANY" ] ||
  fail "lane-do header refusal message differed: [$(cat "$T/push-err")]"
[ ! -e "$GH_CALLS" ] || fail 'lane-do ran a comment without an AI header'
[ -f "$XDG_CACHE_HOME" ] || fail 'lane-do refusal log replaced a blocking file'
export XDG_CACHE_HOME="$REAL_XDG_CACHE_HOME"

if "$LANE_DO" >"$T/push-out" 2>"$T/push-err"; then
  fail 'lane-do accepted no arguments'
else
  [ "$?" -eq 2 ] || fail 'lane-do usage error did not exit 2'
fi
[ "$(cat "$T/push-err")" = 'usage: lane-do <command> [args...]' ] || fail 'lane-do usage message differed'

# lane-push checks first, then executes the exact allowed push once.
rm -f "$GIT_CALLS"
(cd "$REPO" && "$LANE_PUSH") || fail 'lane-push did not push allowed branch'
grep -F -x '<push>' "$GIT_CALLS" >/dev/null || fail 'lane-push did not exec git push'
grep -F -x '<origin>' "$GIT_CALLS" >/dev/null || fail 'lane-push omitted origin'
grep -F -x '<HEAD:feature-2125>' "$GIT_CALLS" >/dev/null || fail 'lane-push used wrong refspec'
[ "$(grep -F -x '<push>' "$GIT_CALLS" | wc -l | tr -d ' ')" = 1 ] || fail 'lane-push executed more than one push'
rm -f "$GIT_CALLS"
mkdir -p "$T/symlink-dir"
ln -s "$LANE_PUSH" "$T/symlink-dir/lane-push"
(cd "$REPO" && "$T/symlink-dir/lane-push") || fail 'symlinked lane-push did not push allowed branch'
grep -F -x '<HEAD:feature-2125>' "$GIT_CALLS" >/dev/null || fail 'symlinked lane-push used wrong refspec'
[ "$(grep -F -x '<push>' "$GIT_CALLS" | wc -l | tr -d ' ')" = 1 ] || fail 'symlinked lane-push executed more than one push'
rm -f "$GIT_CALLS"
(cd "$REPO" && "$LANE_PUSH" -u) || fail 'lane-push -u did not push allowed branch'
grep -F -x '<-u>' "$GIT_CALLS" >/dev/null || fail 'lane-push -u omitted upstream flag'
rm -f "$GIT_CALLS"
git -C "$REPO" branch -M main || fail 'cannot rename branch for lane-push refusal'
if (cd "$REPO" && "$LANE_PUSH") >"$T/push-out" 2>"$T/push-err"; then
  fail 'lane-push pushed protected main branch'
fi
[ "$(cat "$T/push-err")" = "lane-do: not in a lane worktree: $(cd "$REPO" && pwd)" ] || fail 'lane-push refusal message differed'
[ ! -e "$GIT_CALLS" ] || fail 'lane-push execed git after no opinion'
git -C "$REPO" branch -M feature-2125 || fail 'cannot restore branch after lane-push refusal'
if (cd "$REPO" && "$LANE_PUSH" bad) >"$T/push-out" 2>"$T/push-err"; then
  fail 'lane-push accepted an invalid argument'
else
  [ "$?" -eq 2 ] || fail 'lane-push usage error did not exit 2'
fi
[ ! -e "$GIT_CALLS" ] || fail 'lane-push usage error executed git push'

# Installer is run only against this temporary HOME and remains idempotent.
mkdir -p "$T/temporary-home/.claude" "$T/temporary-home/.fiber"
printf 'existing-rule' >"$T/temporary-home/.fiber/rules"
printf '{"other":{"keep":true},"hooks":{"Notification":[{"matcher":"*","hooks":[{"type":"command","command":"keep-command"}]}]}}\n' >"$T/temporary-home/.claude/settings.json"
HOME="$T/temporary-home" "$INSTALL" || fail 'first lane-allow-install failed'
HOME="$T/temporary-home" "$INSTALL" || fail 'second lane-allow-install failed'
rule='{"decision":"allow","tool":"shell","prefix":"lane-push"}'
[ "$(grep -F -x "$rule" "$T/temporary-home/.fiber/rules" | wc -l | tr -d ' ')" = 1 ] || fail 'installer duplicated or omitted the lane-push Fiber rule'
lane_do_rule='{"decision":"allow","tool":"shell","prefix":"lane-do"}'
[ "$(grep -F -x "$lane_do_rule" "$T/temporary-home/.fiber/rules" | wc -l | tr -d ' ')" = 1 ] || fail 'installer duplicated or omitted the lane-do Fiber rule'
grep -F -x 'existing-rule' "$T/temporary-home/.fiber/rules" >/dev/null || fail 'installer changed an existing Fiber rule'
python3 - "$T/temporary-home/.claude/settings.json" "$HOOK" <<'PY' || fail 'installer did not preserve settings or install one hook'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    settings = json.load(source)
assert settings["other"] == {"keep": True}
assert settings["hooks"]["Notification"][0]["hooks"][0]["command"] == "keep-command"
entries = settings["hooks"]["PreToolUse"]
commands = []
for entry in entries:
    assert entry["matcher"] == "Bash"
    commands.extend(hook["command"] for hook in entry["hooks"] if "command" in hook)
assert commands.count(sys.argv[2]) == 1
PY

echo 'lane-allow: all cases passed'
