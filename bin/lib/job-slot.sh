# Shared stale job-slot checks for tkt-* tools.
# Callers source job-walk.sh first and pass their state/tool paths explicitly.

job_status_is_finished() {
  case "$1" in
    DONE|DONE_WITH_CONCERNS|BLOCKED|NEEDS_CONTEXT|ERROR|STALLED|CANCELLED) return 0 ;;
    *) return 1 ;;
  esac
}

job_slot_dispatch_recorded() {
  local journal="$1" slot="$2" id="$3"
  [ -r "$journal" ] || return 1
  awk -v want_slot="slot=$slot" -v want_id="id=$id" '
    $2 == "tkt-job" && $3 == "dispatch" {
      slot = id = ""
      for (i = 4; i <= NF; i++) {
        if ($i ~ /^slot=/) slot = $i
        if ($i ~ /^id=/) id = $i
      }
      if (slot == want_slot && id == want_id) found = 1
    }
    END { exit !found }
  ' "$journal"
}

job_slot_result_recorded() {
  local journal="$1" id="$2"
  [ -r "$journal" ] || return 1
  awk -v want_id="id=$id" -v want_job="job=$id" '
    $2 == "tkt-job" && $3 != "dispatch" && $3 != "gate" {
      for (i = 4; i <= NF; i++) {
        if ($i == want_id || $i == want_job) found = 1
      }
    }
    END { exit !found }
  ' "$journal"
}

job_slot_pr_head() {
  local state_tool="$1" state="$2" worktree="$3" branch
  job_slot_pr_head="$("$state_tool" "$state" get head 2>/dev/null || true)"
  [ -n "$job_slot_pr_head" ] && return 0
  branch="$("$state_tool" "$state" get branch 2>/dev/null || true)"
  if [ -n "$branch" ]; then
    job_slot_pr_head="$(git -C "$worktree" rev-parse --verify "refs/remotes/origin/$branch^{commit}" 2>/dev/null || true)"
  fi
  if [ -z "$job_slot_pr_head" ]; then
    # Before a PR exists, origin/main is the branch's starting head.
    job_slot_pr_head="$(git -C "$worktree" rev-parse --verify 'refs/remotes/origin/main^{commit}' 2>/dev/null || true)"
  fi
  [ -n "$job_slot_pr_head" ]
}

# Clear only a dispatched, collected job with a terminal newest record and no
# changeSet head outside the PR head. The tkt-job verdict journal row records
# collection, including a job= field when its verdict has no id= field.
job_slot_clear_if_collected() {
  local state_tool="$1" state="$2" slot="$3" id="$4" worktree="$5" caller="$6" message="${7:-}"
  local journal walk chain_id record newest_id newest_record status head_after pr_head
  journal="${state%.state}.journal"
  job_slot_dispatch_recorded "$journal" "$slot" "$id" || return 1
  walk="$(job_walk_superseded "$id")" || return 1
  newest_id=""
  newest_record=""
  while IFS=$'\t' read -r chain_id record; do
    [ -n "$chain_id" ] || continue
    [ -r "$record" ] || return 1
    newest_id="$chain_id"
    newest_record="$record"
  done <<<"$walk"
  [ -n "$newest_record" ] || return 1
  status="$(jq -r '.status // ""' "$newest_record" 2>/dev/null || true)"
  job_status_is_finished "$status" || return 1
  job_slot_result_recorded "$journal" "$newest_id" || return 1
  job_slot_pr_head "$state_tool" "$state" "$worktree" || return 1
  pr_head="$job_slot_pr_head"
  while IFS=$'\t' read -r chain_id record; do
    [ -n "$chain_id" ] || continue
    head_after="$(jq -r '.result.changeSet.headAfter // ""' "$record" 2>/dev/null || true)"
    [ -n "$head_after" ] \
      && git -C "$worktree" merge-base --is-ancestor "$head_after" "$pr_head" 2>/dev/null \
      || return 1
  done <<<"$walk"
  [ -n "$message" ] || message="$caller slot $slot cleared job=$id: collected result on PR head"
  "$state_tool" "$state" set "job.$slot" "" || return 1
  "$state_tool" "$state" set "job.$slot.prompt" "" || return 1
  "$state_tool" "$state" journal "$message" || return 1
}
