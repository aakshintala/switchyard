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
