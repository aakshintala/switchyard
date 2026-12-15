# Shared definition of "a clean merge of origin/main" (DECISION-2506-1, #2523).
# Sourced by tkt-ship, tkt-build, tkt-fix, tkt-plan and tkt-start.

# tkt_merge_of_main <worktree> <commit> [<base>]
# True when <commit> has exactly two parents and its second parent is an
# ancestor of origin/main; a conflict resolution is allowed. With <base>, the
# first parent must also be <base>. Sets TKT_MOM_P1 and TKT_MOM_P2 to the parents.
tkt_merge_of_main() {
  local wt="$1" commit="$2" base="${3:-}" parents _c p1 p2 extra
  TKT_MOM_P1=""; TKT_MOM_P2=""
  parents="$(git -C "$wt" rev-list --parents -n 1 "$commit" 2>/dev/null)" || return 1
  read -r _c p1 p2 extra <<<"$parents"
  [ -n "$p1" ] && [ -n "$p2" ] && [ -z "$extra" ] || return 1
  [ -z "$base" ] || [ "$p1" = "$base" ] || return 1
  git -C "$wt" merge-base --is-ancestor "$p2" origin/main 2>/dev/null || return 1
  TKT_MOM_P1="$p1"; TKT_MOM_P2="$p2"
}

# tkt_conflicted_merge_of_main <worktree> <commit> [<base>]
# #2562. tkt_merge_of_main, and its parents really conflict: git merge-tree
# --write-tree exits 1 exactly then. A hand edit to a conflict-free merge fails.
tkt_conflicted_merge_of_main() {
  local rc=0
  tkt_merge_of_main "$@" || return 1
  git -C "$1" merge-tree --write-tree "$TKT_MOM_P1" "$TKT_MOM_P2" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ]
}

# tkt_clean_merge_of_main <worktree> <commit> [<base>]
# True when <commit> has exactly two parents, its second parent is an ancestor
# of origin/main, and its tree equals a conflict-free git merge-tree of the two
# parents (merge-tree --write-tree needs Git 2.38+ and fails on conflicts).
# With <base>, the first parent must also be <base>; without it any first parent
# qualifies (the tkt-fix round-coverage scan).
tkt_clean_merge_of_main() {
  local wt="$1" commit="$2" base="${3:-}" auto_tree commit_tree
  tkt_merge_of_main "$wt" "$commit" "$base" || return 1
  auto_tree="$(git -C "$wt" merge-tree --write-tree "$TKT_MOM_P1" "$TKT_MOM_P2" 2>/dev/null)" || return 1
  commit_tree="$(git -C "$wt" rev-parse --verify "${commit}^{tree}" 2>/dev/null)" || return 1
  [ "$auto_tree" = "$commit_tree" ]
}

# tkt_accept_merge_of_main <worktree> <stored head> <pr head> <state fn>
# For the drift path. Applies only when the worktree HEAD is the PR head and the
# state head differs. Fetches origin main best-effort; on a clean merge of main
# onto the state head it sets head through <state fn> (the tool's own state
# wrapper), journals the move and returns 0. Otherwise returns 1 and changes nothing.
tkt_accept_merge_of_main() {
  local wt="$1" stored="$2" prhead="$3" fn="$4" actual
  [ -n "$stored" ] && [ -n "$prhead" ] && [ "$stored" != "$prhead" ] || return 1
  actual="$(git -C "$wt" rev-parse HEAD 2>/dev/null)" || return 1
  [ "$actual" = "$prhead" ] || return 1
  git -C "$wt" fetch -q origin main >/dev/null 2>&1 || true
  tkt_clean_merge_of_main "$wt" "$prhead" "$stored" || return 1
  "$fn" set head "$prhead"
  "$fn" journal "merge-of-main head $stored -> $prhead"
}

# tkt_accept_conflicted_merge_of_main <worktree> <stored head> <pr head> <state fn>
# #2562. For the drift path before any review is recorded (the caller checks
# that): the same preconditions as tkt_accept_merge_of_main, but the merge of
# main onto the state head must conflict, and carries the lane's resolution. The first full
# review covers the resolution. On accept it sets head through <state fn>,
# journals "conflicted-merge-of-main head S -> H" and returns 0; otherwise 1.
tkt_accept_conflicted_merge_of_main() {
  local wt="$1" stored="$2" prhead="$3" fn="$4" actual
  [ -n "$stored" ] && [ -n "$prhead" ] && [ "$stored" != "$prhead" ] || return 1
  actual="$(git -C "$wt" rev-parse HEAD 2>/dev/null)" || return 1
  [ "$actual" = "$prhead" ] || return 1
  git -C "$wt" fetch -q origin main >/dev/null 2>&1 || true
  tkt_conflicted_merge_of_main "$wt" "$prhead" "$stored" || return 1
  "$fn" set head "$prhead"
  "$fn" journal "conflicted-merge-of-main head $stored -> $prhead"
}

# tkt_job_commit_lines <worktree> <state file>
# Prints "<full sha> <job id>" for the commits of each delegate job record named
# by a job.* key of <state file> (supersededBy chains followed; records come
# from job-record only). When the record's headBefore is an ancestor of its
# headAfter, those are every commit in headBefore..headAfter, so a gate-failed
# round's record still names its commits (#2575), and a newCommits entry
# outside that range names nothing. Otherwise they are .result.changeSet.newCommits.
# Needs $script_dir.
tkt_job_commit_lines() {
  local wt="$1" sf="$2" key val id rec next seen c hb ha range
  while IFS= read -r key; do
    val="${key#*=}"
    case "$val" in ''|*[!0-9a-zA-Z._-]*) continue ;; esac
    id="$val"; seen='|'
    while [ -n "$id" ]; do
      case "$seen" in *"|$id|"*) break ;; esac
      seen="$seen$id|"
      # shellcheck disable=SC2154  # set by the sourcing tool
      rec="$(bash "$script_dir/job-record" "$id" 2>/dev/null || true)"
      [ -f "$rec" ] || break
      hb="$(jq -r '.result.changeSet.headBefore // empty' "$rec" 2>/dev/null || true)"
      ha="$(jq -r '.result.changeSet.headAfter // empty' "$rec" 2>/dev/null || true)"
      # This range is the only per-commit ownership delegate records. Its git_delta
      # (delegate/src/git.rs) sets headAfter to the job cwd's HEAD at job end and
      # newCommits to `git rev-list <headBefore>..HEAD`, so every commit in
      # headBefore..headAfter, intermediates included, is one the job's record lists
      # as its own. A commit made outside any job falls outside every recorded range
      # and still ends in DRIFT (tkt-fix owned-unowned, tkt-gate pr-main-merge-unowned).
      if [ -n "$hb" ] && [ -n "$ha" ] && git -C "$wt" merge-base --is-ancestor "$hb" "$ha" 2>/dev/null; then
        range="$(git -C "$wt" rev-list "$hb..$ha" 2>/dev/null || true)"
        while IFS= read -r c; do
          [ -n "$c" ] && printf '%s %s\n' "$c" "$id"
        done <<<"$range"
      else
        while IFS= read -r c; do
          [ -n "$c" ] || continue
          c="$(git -C "$wt" rev-parse --verify -q "$c^{commit}" 2>/dev/null)" || continue
          printf '%s %s\n' "$c" "$id"
        done < <(jq -r '.result.changeSet.newCommits[]? | if type=="object" then (.sha // .oid // .id // .commit // empty) else . end' "$rec" 2>/dev/null)
      fi
      next="$(jq -r '.supersededBy // empty' "$rec" 2>/dev/null || true)"
      case "$next" in ''|*/*|.|..) break ;; esac
      id="$next"
    done
  done < <(grep -E '^job\.[^=]+=' "$sf" 2>/dev/null)
}

# tkt_job_merge_of_main <worktree> <merge> <prev> <state file> [<owned shas>]
# #2537, DECISION-2537-1. True when <merge> is a resolve job's merge of main:
# 1. two parents, the first is <prev>, the second is an ancestor of origin/main;
# 2. <merge> is a recorded job's commit (tkt_job_commit_lines);
# 3. every path of its remerge-diff changed on both sides since their merge
#    base, so the resolution touched only conflicted files (needs git 2.36+;
#    without it the predicate fails closed).
# Sets TKT_JMM_WHY (parents | not-a-job-commit | non-conflict-edit <paths>) on
# failure and TKT_JMM_PATHS (comma list of resolved paths) on success.
tkt_job_merge_of_main() {
  local wt="$1" merge="$2" prev="$3" sf="$4" owned="${5:-}" p1 p2 base d1 d2 p bad="" paths
  TKT_JMM_WHY="parents"; TKT_JMM_PATHS=""
  git -C "$wt" fetch -q origin main >/dev/null 2>&1 || true
  [ -n "$prev" ] && tkt_merge_of_main "$wt" "$merge" "$prev" || return 1
  p1="$TKT_MOM_P1"; p2="$TKT_MOM_P2"
  [ -n "$owned" ] || owned="$(tkt_job_commit_lines "$wt" "$sf" | awk '{print $1}')"
  TKT_JMM_WHY="not-a-job-commit"
  case " $(printf '%s' "$owned" | tr '\n' ' ') " in *" $merge "*) ;; *) return 1 ;; esac
  TKT_JMM_WHY="non-conflict-edit (remerge-diff unavailable)"
  base="$(git -C "$wt" merge-base "$p1" "$p2" 2>/dev/null)" || return 1
  paths="$(git -C "$wt" show --remerge-diff --format= --name-only "$merge" 2>/dev/null)" || return 1
  d1="$(git -C "$wt" diff --name-only "$base" "$p1" 2>/dev/null)" || return 1
  d2="$(git -C "$wt" diff --name-only "$base" "$p2" 2>/dev/null)" || return 1
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if printf '%s\n' "$d1" | grep -Fxq -- "$p" && printf '%s\n' "$d2" | grep -Fxq -- "$p"; then :
    else bad="${bad:+$bad,}$p"; fi
  done <<<"$paths"
  if [ -n "$bad" ]; then TKT_JMM_WHY="non-conflict-edit $bad"; return 1; fi
  TKT_JMM_WHY=""
  TKT_JMM_PATHS="$(printf '%s\n' "$paths" | grep -v '^$' | paste -sd, -)"
}

# tkt_job_merge_refusal <merge>: the stderr line naming the failed condition.
tkt_job_merge_refusal() {
  echo "job-merge-of-main refused $1: ${TKT_JMM_WHY:-parents}" >&2
}

# tkt_accept_job_commits <worktree> <stored head> <target> <state fn> <state file> [<branch>]
# For the drift path (#2534, DECISION-2534-1). Accepts the worktree HEAD when it
# equals <target> (the PR head, or with <branch> the fetched origin/<branch>),
# the state head is an ancestor of it, and every commit in stored..HEAD is a
# recorded job's commit (tkt_job_commit_lines).
# On accept it sets head through <state fn> (the tool's own state wrapper),
# journals "job-commits head S -> H jobs=<ids> commits=<sha>:<owner>,..." (owner:
# the job id, or merge-of-main for a clean merge of origin/main) and returns 0.
# Commits already on origin/main are skipped and not listed, and a merge in the range must be
# a clean merge of origin/main (#2575), journaled as "merge-of-main <merge>",
# or a job's merge of main (tkt_job_merge_of_main, #2537), journaled as
# "job-merge-of-main <merge> round=head resolved=<paths>".
# Otherwise returns 1 and changes nothing. Needs $script_dir (job-record's dir).
tkt_accept_job_commits() {
  local wt="$1" stored="$2" target="$3" fn="$4" sf="$5" branch="${6:-}"
  local actual range c owned lines jobs="" id parents _c p1 p2 extra mj="" cm="" owners=""
  [ -n "$stored" ] && [ -n "$target" ] && [ "$stored" != "$target" ] && [ -r "$sf" ] || return 1
  actual="$(git -C "$wt" rev-parse HEAD 2>/dev/null)" || return 1
  [ "$actual" = "$target" ] || return 1
  if [ -n "$branch" ]; then
    git -C "$wt" fetch -q origin "$branch" >/dev/null 2>&1 || true
    [ "$(git -C "$wt" rev-parse --verify "refs/remotes/origin/$branch" 2>/dev/null)" = "$actual" ] || return 1
  fi
  git -C "$wt" merge-base --is-ancestor "$stored" "$actual" 2>/dev/null || return 1
  git -C "$wt" fetch -q origin main >/dev/null 2>&1 || true
  range="$(git -C "$wt" rev-list --reverse "$stored..$actual" 2>/dev/null)" || return 1
  [ -n "$range" ] || return 1
  # Commits already on origin/main (the main side of a merge) are not job work.
  if git -C "$wt" rev-parse --verify -q origin/main >/dev/null 2>&1; then
    range="$(git -C "$wt" rev-list --reverse "$stored..$actual" ^origin/main 2>/dev/null)" || return 1
    [ -n "$range" ] || return 1
  fi
  lines="$(tkt_job_commit_lines "$wt" "$sf")"
  owned="$(printf '%s\n' "$lines" | awk '{print $1}')"
  while IFS= read -r c; do
    parents="$(git -C "$wt" rev-list --parents -n 1 "$c" 2>/dev/null)" || return 1
    read -r _c p1 p2 extra <<<"$parents"
    if [ -z "$p2" ]; then
      case " $(printf '%s' "$owned" | tr '\n' ' ') " in *" $c "*) continue ;; *) return 1 ;; esac
    fi
    if [ "$p1" != "$stored" ] && ! printf '%s\n' "$range" | grep -qx "$p1"; then
      TKT_JMM_WHY=parents; tkt_job_merge_refusal "$c"; return 1
    fi
    if tkt_clean_merge_of_main "$wt" "$c" "$p1"; then cm="$cm$c"$'\n'; continue; fi
    tkt_job_merge_of_main "$wt" "$c" "$p1" "$sf" "$owned" || { tkt_job_merge_refusal "$c"; return 1; }
    mj="$mj$c $TKT_JMM_PATHS"$'\n'
  done <<<"$range"
  # Each branch commit with its owner: the first recorded job that names it,
  # else merge-of-main for a clean merge of origin/main.
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    id="$(awk -v c="$c" '$1 == c { print $2; exit }' <<<"$lines")"
    [ -n "$id" ] || id=merge-of-main
    owners="${owners:+$owners,}$c:$id"
    [ "$id" = merge-of-main ] && continue
    case "|$jobs|" in *"|$id|"*) ;; *) jobs="${jobs:+$jobs|}$id" ;; esac
  done <<<"$range"
  "$fn" set head "$actual"
  "$fn" journal "job-commits head $stored -> $actual jobs=${jobs//|/,} commits=$owners"
  while read -r c p; do
    [ -n "$c" ] && "$fn" journal "job-merge-of-main $c round=head resolved=$p"
  done <<<"$mj"
  while read -r c; do
    [ -n "$c" ] && "$fn" journal "merge-of-main $c"
  done <<<"$cm"
  return 0
}

# tkt_accept_owned_worktree <worktree> <stored head> <pr head> <state fn> <state file>
# DECISION-2575-1, the last check before a DRIFT refusal. Accepts a clean
# worktree HEAD whose commits since the state head (or since the PR head, when
# the state head already is HEAD) are each a recorded job's commit or a clean
# merge of origin/main, pushed or not: a gate-failed round's commit, or a main
# merge on top of it. The PR head, when given, must be that base, behind it, or
# on the first-parent path from it to HEAD (pushed rounds; every commit from the
# base to HEAD is still proven owned). Sets head through <state fn> and
# journals through tkt_accept_merge_of_main or tkt_accept_job_commits; never
# touches round, fixslot or round records. Otherwise returns 1 and changes nothing.
tkt_accept_owned_worktree() {
  local wt="$1" stored="$2" prhead="$3" fn="$4" sf="$5" actual base st
  actual="$(git -C "$wt" rev-parse HEAD 2>/dev/null)" || return 1
  base="$stored"
  [ "$stored" != "$actual" ] || base="$prhead"
  [ -n "$base" ] && [ "$base" != "$actual" ] || return 1
  if [ -n "$prhead" ] && [ "$prhead" != "$base" ]; then
    git -C "$wt" merge-base --is-ancestor "$prhead" "$base" 2>/dev/null \
      || grep -qx -- "$prhead" <<<"$(git -C "$wt" rev-list --first-parent "$base..$actual" 2>/dev/null)" \
      || return 1
  fi
  st="$(git -C "$wt" status --porcelain 2>/dev/null)" || return 1
  [ -z "$st" ] || return 1
  tkt_accept_merge_of_main "$wt" "$base" "$actual" "$fn" \
    || tkt_accept_job_commits "$wt" "$base" "$actual" "$fn" "$sf"
}
