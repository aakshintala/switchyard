#!/usr/bin/env bash
# Regression coverage for the independent FW_REPO and FW_CHECKOUT settings.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
bin=$root/bin
# lanecheck chooses BSD or GNU date flags from uname; keep that test platform-native.
native_uname=$(uname -s)
T=$(mktemp -d "${TMPDIR:-/tmp}/fw-repo.XXXXXX")
trap 'rm -rf "${T:?}"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$T/stub" "$T/home" "$T/run" "$T/home/work/fiber" "$T/home/work/fiber-worktrees"
export GH_ARGS_LOG="$T/gh.log" FW_RUN="$T/run" PLAN_BODY="$T/plan.md"
: >"$GH_ARGS_LOG"
cat >"$T/stub/gh" <<'GH'
#!/usr/bin/env bash
{
  printf 'CALL'
  for arg in "$@"; do printf ' <%s>' "$arg"; done
  printf '\n'
} >>"$GH_ARGS_LOG"
case " $* " in
  *"issues/2313/comments"*) cat "$PLAN_BODY" ;;
  *"--state open"*)
    if [ -n "${GH_PR_FIXTURE:-}" ]; then cat "$GH_PR_FIXTURE"; else printf '[]\n'; fi
    ;;
  *) printf '[]\n' ;;
esac
GH
cat >"$T/stub/uname" <<'UNAME'
#!/bin/sh
printf '%s\n' "${FW_TEST_UNAME:-Darwin}"
UNAME
cat >"$T/stub/fence-grant" <<'FG'
#!/usr/bin/env bash
printf 'CALL <%s>\n' "$*" >>"$FG_ARGS_LOG"
ticket=$1
case " $* " in
  *" --dry "*) exit 0 ;;
esac
mkdir -p "$FW_RUN"
printf 'Grant fixture\n' >"$FW_RUN/fiber-$ticket-fence-grant-1.md"
FG
cat >"$T/stub/claude" <<'CLAUDE'
#!/usr/bin/env bash
[ "${1:-}" = agents ] && [ "${2:-}" = --json ] || exit 2
printf '[]\n'
CLAUDE
cat >"$T/stub/delegate" <<'DELEGATE'
#!/usr/bin/env bash
[ "${1:-}" = session ] && [ "${2:-}" = list ] || exit 2
printf '{"ok":true,"sessions":[]}\n'
DELEGATE
cat >"$T/stub/ssh" <<'SSH'
#!/usr/bin/env bash
case " $* " in
  *"claude agents --json"*) printf '[]\n' ;;
  *"delegate session list --json"*) printf '{"ok":true,"sessions":[]}\n' ;;
  *"python3 -I -"*) cat >/dev/null ;;
  *) : ;;
esac
SSH
for stub in file-claim inbox-watchers boxstale; do
  printf '#!/bin/sh\nexit 0\n' >"$T/stub/$stub"
done
chmod +x "$T/stub"/*
export PATH="$T/stub:$PATH" STUBD="$T" FG_ARGS_LOG="$T/fence-grant.log"

# fw_self_grant must read the plan and send the selected repo into both the
# dry probe and the actual grant call.
cat >"$PLAN_BODY" <<'PLAN'
## Files

- `src/main.c`
PLAN
: >"$FG_ARGS_LOG"
(
  export FW_REPO=scratch/repo FW_GH="$T/stub/gh" FW_FENCE_GRANT="$T/stub/fence-grant"
  . "$bin/lib/fw-lib.sh"
  fw_self_grant test 2313 "$FW_RUN" 2>/dev/null
)
grep -F 'CALL <api> <repos/scratch/repo/issues/2313/comments?per_page=100>' "$GH_ARGS_LOG" >/dev/null \
  || fail 'fw-lib reads the plan from FW_REPO'
grep -F -- '--repo scratch/repo' "$FG_ARGS_LOG" >/dev/null \
  || fail 'fw-lib passes FW_REPO to fence-grant'
! grep -F 'aakshintala/fiber' "$GH_ARGS_LOG" "$FG_ARGS_LOG" >/dev/null \
  || fail 'fw-lib probes do not mention the default repository when FW_REPO is set'

# file-claim's implicit repo must reach its PR-list probe. A local claims remote
# keeps the test independent of GitHub while exercising the real CLI path.
git init -q --bare "$T/claims.git"
git -C "$T/claims.git" symbolic-ref HEAD refs/heads/main
git -c init.defaultBranch=main init -q "$T/seed"
git -C "$T/seed" config user.name 'Switchyard test'
git -C "$T/seed" config user.email 'test@example.invalid'
printf 'fixture\n' >"$T/seed/README.md"
: >"$T/seed/claims"
git -C "$T/seed" add README.md claims
git -C "$T/seed" commit -qm fixture
git -C "$T/seed" remote add origin "$T/claims.git"
git -C "$T/seed" push -q origin main
git -C "$T/seed" push -q origin HEAD:refs/claims/live
: >"$GH_ARGS_LOG"
FW_REPO=scratch/repo FILE_CLAIM_REMOTE="$T/claims.git" bash "$bin/file-claim" list >"$T/file-claim.out"
grep -F ' <scratch/repo>' "$GH_ARGS_LOG" >/dev/null \
  || fail 'file-claim defaults its repo from FW_REPO'
! grep -F 'aakshintala/fiber' "$GH_ARGS_LOG" >/dev/null \
  || fail 'file-claim does not probe the default repository when FW_REPO is set'

# lanecheck's done guard exercises the open-PR repo identity and its state-repo
# comparison (:681 and :740); the ordinary roster pass exercises the wake probe
# (:1266). The first case must retain the scratch-repo PR match and refuse done.
mkdir -p "$T/lane-run/done" "$T/home/.local/bin" "$T/jobs"
printf '2020-01-01T00:00:00Z\t2313\tmac\tfiber-2313-build\t?\n' >"$T/lane-run/roster"
: >"$T/lane-run/roster-done"
cat >"$T/lane-run/fiber-2313.state" <<'STATE'
repo=scratch/repo
pr=81
branch=unrelated-branch
STATE
printf '81 unrelated-branch\n' >"$T/openprs"
: >"$GH_ARGS_LOG"
set +e
HOME="$T/home" FW_RUN="$T/lane-run" FW_REPO=scratch/repo FW_DONE_MIN=0 \
  FW_TEST_UNAME="$native_uname" FW_SKIP_SAMPLER_CHECK=1 FW_LOCAL_BOX=0 BOX_SSH="$T/stub/ssh" \
  FW_DELEGATE="$T/stub/delegate" FW_FILE_CLAIM="$T/stub/file-claim" \
  FW_INBOX_WATCHERS="$T/stub/inbox-watchers" FW_BOXSTALE="$T/stub/boxstale" \
  DELEGATE_JOBS_DIR="$T/jobs" GH_PR_FIXTURE="$T/openprs" \
  bash "$bin/lanecheck" done 2313 >"$T/lanecheck-done.out" 2>&1
lanecheck_rc=$?
set -e
[ "$lanecheck_rc" -eq 2 ] || fail "lanecheck done guard refused the scratch-repo PR (exit $lanecheck_rc)"
grep -F 'PR(s) 81 still open' "$T/lanecheck-done.out" >/dev/null \
  || fail 'lanecheck matches the open PR recorded by the scratch-repo state'
grep -F '<--repo> <scratch/repo>' "$GH_ARGS_LOG" >/dev/null \
  || fail 'lanecheck done PR probe uses FW_REPO'
! grep -F 'aakshintala/fiber' "$GH_ARGS_LOG" "$T/lanecheck-done.out" >/dev/null \
  || fail 'lanecheck done probe does not mention the default repository when FW_REPO is set'

: >"$T/lane-run/roster"
: >"$T/lane-run/roster-done"
: >"$GH_ARGS_LOG"
HOME="$T/home" FW_RUN="$T/lane-run" FW_REPO=scratch/repo \
  FW_TEST_UNAME="$native_uname" FW_SKIP_SAMPLER_CHECK=1 FW_LOCAL_BOX=0 BOX_SSH="$T/stub/ssh" \
  FW_DELEGATE="$T/stub/delegate" FW_FILE_CLAIM="$T/stub/file-claim" \
  FW_INBOX_WATCHERS="$T/stub/inbox-watchers" FW_BOXSTALE="$T/stub/boxstale" \
  DELEGATE_JOBS_DIR="$T/jobs" \
  bash "$bin/lanecheck" >"$T/lanecheck.out" 2>&1
[ "$(grep -c '<--repo> <scratch/repo>' "$GH_ARGS_LOG")" -ge 1 ] \
  || fail 'lanecheck wake probe uses FW_REPO'
! grep -F 'aakshintala/fiber' "$GH_ARGS_LOG" "$T/lanecheck-done.out" "$T/lanecheck.out" >/dev/null \
  || fail 'lanecheck probes do not mention the default repository when FW_REPO is set'

# Create the checkout that the default path names. Compare both templates to
# origin/main's generator and templates when Git metadata is available. The
# Linux gate also runs an exported source tree without .git; in that case, use
# checksums pinned from those origin/main-generated fixture briefs below.
git -c init.defaultBranch=main init -q "$T/home/work/fiber"
git -C "$T/home/work/fiber" config user.name 'Switchyard test'
git -C "$T/home/work/fiber" config user.email 'test@example.invalid'
printf 'checkout fixture\n' >"$T/home/work/fiber/README.md"
git -C "$T/home/work/fiber" add README.md
git -C "$T/home/work/fiber" commit -qm fixture
git -C "$T/home/work/fiber" update-ref refs/remotes/origin/main HEAD
has_origin_main=0
if git -C "$root" rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
  mkdir -p "$T/origin"
  git -C "$root" archive origin/main bin | tar -x -C "$T/origin"
  has_origin_main=1
fi
printf 'FW_REPO substitution regression.\n' >"$T/notes.md"

build_current_brief() {
  local pi=$1
  rm -rf "$T/run"
  mkdir -p "$T/run"
  (
    unset FW_REPO FW_CHECKOUT
    HOME="$T/home" FW_RUN="$T/run" FW_WORKTREE_ROOT="$T/home/work/fiber-worktrees" \
      TPL_DIR="$bin" POOL_FILE="$bin/lib/pool.md" TKT=1 PI="$pi" SKIP_PATHS=1 \
      CLOSING='Part of #2313' bash "$bin/mkbrief.sh" 2313 feat/2313-fw-repo "$T/notes.md" \
      >/dev/null
  )
  cp "$T/run/fiber-2313-orchestrator-brief.md" "$T/default-current-$pi.md"
}
build_origin_brief() {
  local pi=$1
  if [ "$has_origin_main" = 1 ]; then
    rm -rf "$T/run"
    mkdir -p "$T/run"
    HOME="$T/home" FW_RUN="$T/run" FW_REPO="$T/home/work/fiber" \
      FW_WORKTREE_ROOT="$T/home/work/fiber-worktrees" TPL_DIR="$T/origin/bin" \
      POOL_FILE="$T/origin/bin/lib/pool.md" TKT=1 PI="$pi" SKIP_PATHS=1 \
      CLOSING='Part of #2313' bash "$T/origin/bin/mkbrief.sh" 2313 feat/2313-fw-repo "$T/notes.md" \
      >/dev/null
    cmp -s "$T/default-current-$pi.md" "$T/run/fiber-2313-orchestrator-brief.md" \
      || fail "default brief (PI=$pi) differs from origin/main's generator and templates"
  else
    # cksum and byte length of the normalized brief generated from origin/main
    # at a1084bc313dc23fd098f00e53c3222220aa76238 with this fixed fixture.
    local expected actual
    case "$pi" in
      0) expected='3628286569 33071' ;;
      1) expected='1717696324 31307' ;;
    esac
    actual=$(sed "s|$T|@TEMP@|g" "$T/default-current-$pi.md" | cksum | awk '{print $1, $2}')
    [ "$actual" = "$expected" ] \
      || fail "default brief (PI=$pi) differs from the origin/main fixture checksum (got $actual)"
  fi
}
build_current_brief 0
build_origin_brief 0
build_current_brief 1
build_origin_brief 1

# The two settings stay independent: a custom repo fills repo placeholders,
# while an explicit checkout path fills checkout placeholders.
rm -rf "$T/run"
mkdir -p "$T/run" "$T/custom-checkout"
git -c init.defaultBranch=main init -q "$T/custom-checkout"
git -C "$T/custom-checkout" config user.name 'Switchyard test'
git -C "$T/custom-checkout" config user.email 'test@example.invalid'
printf 'custom checkout\n' >"$T/custom-checkout/README.md"
git -C "$T/custom-checkout" add README.md
git -C "$T/custom-checkout" commit -qm fixture
git -C "$T/custom-checkout" update-ref refs/remotes/origin/main HEAD
HOME="$T/home" FW_RUN="$T/run" FW_REPO=scratch/repo FW_CHECKOUT="$T/custom-checkout" \
  FW_WORKTREE_ROOT="$T/home/work/fiber-worktrees" TPL_DIR="$bin" POOL_FILE="$bin/lib/pool.md" \
  TKT=1 SKIP_PATHS=1 CLOSING='Part of #2313' \
  bash "$bin/mkbrief.sh" 2313 feat/2313-fw-repo "$T/notes.md" >/dev/null
brief="$T/run/fiber-2313-orchestrator-brief.md"
grep -F 'scratch/repo' "$brief" >/dev/null || fail 'brief fills __REPO__'
grep -F "$T/custom-checkout" "$brief" >/dev/null || fail 'brief fills __CHECKOUT__'
! grep -F 'aakshintala/fiber' "$brief" >/dev/null \
  || fail 'custom-repo brief does not mention the default repository'

printf 'ok fw-repo-separates-repository-and-checkout\n'
