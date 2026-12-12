# Shared definition of "a clean merge of origin/main" (DECISION-2506-1, #2523).
# Sourced by tkt-ship, tkt-build and tkt-fix.

# tkt_clean_merge_of_main <worktree> <commit> [<base>]
# True when <commit> has exactly two parents, its second parent is an ancestor
# of origin/main, and its tree equals a conflict-free git merge-tree of the two
# parents (merge-tree --write-tree needs Git 2.38+ and fails on conflicts).
# With <base>, the first parent must also be <base>; without it any first parent
# qualifies (the tkt-fix round-coverage scan).
tkt_clean_merge_of_main() {
  local wt="$1" commit="$2" base="${3:-}" parents _c p1 p2 extra auto_tree commit_tree
  parents="$(git -C "$wt" rev-list --parents -n 1 "$commit" 2>/dev/null)" || return 1
  read -r _c p1 p2 extra <<<"$parents"
  [ -n "$p1" ] && [ -n "$p2" ] && [ -z "$extra" ] || return 1
  [ -z "$base" ] || [ "$p1" = "$base" ] || return 1
  git -C "$wt" merge-base --is-ancestor "$p2" origin/main 2>/dev/null || return 1
  auto_tree="$(git -C "$wt" merge-tree --write-tree "$p1" "$p2" 2>/dev/null)" || return 1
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

# tkt_accept_job_commits <worktree> <stored head> <target> <state fn> <state file> [<branch>]
# For the drift path (#2534, DECISION-2534-1). Accepts the worktree HEAD when it
# equals <target> (the PR head, or with <branch> the fetched origin/<branch>),
# the state head is an ancestor of it, and every commit in stored..HEAD is in
# .result.changeSet.newCommits of a delegate job record named by a job.* key of
# <state file> (supersededBy chains followed; records come from job-record only).
# On accept it sets head through <state fn> (the tool's own state wrapper),
# journals "job-commits head S -> H jobs=<ids> commits=<shas>" and returns 0.
# Otherwise returns 1 and changes nothing. Needs $script_dir (job-record's dir).
tkt_accept_job_commits() {
  local wt="$1" stored="$2" target="$3" fn="$4" sf="$5" branch="${6:-}"
  local actual range key val id rec next seen c jobs="" owned="" in_range
  [ -n "$stored" ] && [ -n "$target" ] && [ "$stored" != "$target" ] && [ -r "$sf" ] || return 1
  actual="$(git -C "$wt" rev-parse HEAD 2>/dev/null)" || return 1
  [ "$actual" = "$target" ] || return 1
  if [ -n "$branch" ]; then
    git -C "$wt" fetch -q origin "$branch" >/dev/null 2>&1 || true
    [ "$(git -C "$wt" rev-parse --verify "refs/remotes/origin/$branch" 2>/dev/null)" = "$actual" ] || return 1
  fi
  git -C "$wt" merge-base --is-ancestor "$stored" "$actual" 2>/dev/null || return 1
  range="$(git -C "$wt" rev-list "$stored..$actual" 2>/dev/null)" || return 1
  [ -n "$range" ] || return 1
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
      while IFS= read -r c; do
        [ -n "$c" ] || continue
        c="$(git -C "$wt" rev-parse --verify -q "$c^{commit}" 2>/dev/null)" || continue
        owned="$owned $c"
        case "|$jobs|" in *"|$id|"*) ;; *) in_range=$(printf '%s\n' "$range" | grep -cx "$c" || true); [ "$in_range" -eq 0 ] || jobs="${jobs:+$jobs|}$id" ;; esac
      done < <(jq -r '.result.changeSet.newCommits[]? | if type=="object" then (.sha // .oid // .id // .commit // empty) else . end' "$rec" 2>/dev/null)
      next="$(jq -r '.supersededBy // empty' "$rec" 2>/dev/null || true)"
      case "$next" in ''|*/*|.|..) break ;; esac
      id="$next"
    done
  done < <(grep -E '^job\.[^=]+=' "$sf" 2>/dev/null)
  while IFS= read -r c; do
    case " $owned " in *" $c "*) ;; *) return 1 ;; esac
  done <<<"$range"
  "$fn" set head "$actual"
  "$fn" journal "job-commits head $stored -> $actual jobs=${jobs//|/,} commits=$(git -C "$wt" rev-list --reverse "$stored..$actual" | paste -sd, -)"
}
