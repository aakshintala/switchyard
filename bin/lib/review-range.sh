# Shared review ranges for review-pr and tkt-verify.

# range_merge_clean CLONE MERGE: succeed when MERGE carries no unreviewed
# conflict resolution, i.e. its --remerge-diff is the header line alone
# (review-pr adds remerge context only past that line). Fail 1 when the merge
# carries a resolution, 2 when git cannot show it.
range_merge_clean() {
  local clone="$1" merge="$2" lines
  lines="$(git -C "$clone" show --remerge-diff --no-ext-diff --no-textconv \
    --format='merge %H%n' "$merge" | grep -c .)" || return 2
  [ "$lines" -le 1 ]
}

# replay_onto CLONE NEW_MB OLD_MB COMMIT: replay COMMIT's changes since OLD_MB
# onto NEW_MB and print the replayed commit (parents NEW_MB and COMMIT).
# Returns 0 for a clean replay, 1 when the replay holds conflict markers (the
# commit is still printed), 2 when git merge-tree fails, 3 when it returns no tree.
replay_onto() {
  local clone="$1" new_mb="$2" old_mb="$3" commit="$4" merge_output merge_status=0 replay_tree replayed
  merge_output="$(git -C "$clone" merge-tree --write-tree --no-messages \
    --merge-base="$old_mb" "$new_mb" "$commit")" || merge_status=$?
  [ "$merge_status" -le 1 ] || return 2
  replay_tree="${merge_output%%$'\n'*}"
  git -C "$clone" cat-file -e "$replay_tree^{tree}" 2>/dev/null || return 3
  replayed="$(printf '%s\n' 'review-pr repair base' | \
    GIT_AUTHOR_NAME=review-pr GIT_AUTHOR_EMAIL=review-pr@localhost \
    GIT_COMMITTER_NAME=review-pr GIT_COMMITTER_EMAIL=review-pr@localhost \
    git -C "$clone" commit-tree "$replay_tree" -p "$new_mb" -p "$commit")" || return 2
  printf '%s\n' "$replayed"
  return "$merge_status"
}

# review_range_diff CLONE BASE HEAD BASE_TIP: print a part's own diff, BASE..HEAD.
# When main was merged inside the range (BASE and HEAD have different merge-bases
# with BASE_TIP), BASE is first replayed onto HEAD's merge-base, so main's changes
# stay out of the diff. Diff drivers and rename detection are pinned as in the
# whole-PR diff. Returns non-zero when a merge-base or the replay fails.
review_range_diff() {
  local clone="$1" base="$2" head="$3" base_tip="$4" old_mb new_mb from replay_rc=0
  old_mb="$(git -C "$clone" merge-base "$base" "$base_tip")" || return 1
  new_mb="$(git -C "$clone" merge-base "$head" "$base_tip")" || return 1
  from="$base"
  if [ "$old_mb" != "$new_mb" ]; then
    from="$(replay_onto "$clone" "$new_mb" "$old_mb" "$base")" || replay_rc=$?
    [ "$replay_rc" -le 1 ] || return 1
    if [ "$replay_rc" -eq 1 ]; then
      echo "review-range: $base does not replay cleanly onto $new_mb; the range diff includes the conflict resolution" >&2
    fi
  fi
  git -C "$clone" diff --no-ext-diff --no-textconv --find-renames "$from" "$head"
}
