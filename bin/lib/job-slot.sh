# Stale job-slot clear for tkt-* tools (#2155). Source job-walk.sh first.
# job_status_terminal STATUS: a job status that no longer changes.
job_status_terminal() {
  case "$1" in
    DONE|DONE_WITH_CONCERNS|BLOCKED|NEEDS_CONTEXT|ERROR|STALLED|CANCELLED) return 0 ;;
  esac
  return 1
}

# job_slot_running ID: the newest readable record in ID's supersededBy chain
# holds a status that is not terminal. A missing or unreadable record, or a
# broken chain, is not running: there is no job to watch.
job_slot_running() {
  local walk chain_id record newest=""
  [ -n "$1" ] || return 1
  walk="$(job_walk_superseded "$1")" || return 1
  while IFS=$'\t' read -r chain_id record; do
    [ -n "$chain_id" ] || continue
    [ -r "$record" ] || return 1
    newest="$record"
  done <<<"$walk"
  [ -n "$newest" ] || return 1
  ! job_status_terminal "$(jq -r '.status // ""' "$newest" 2>/dev/null)"
}

# job_slot_clear_if_collected STATE_TOOL STATE SLOT ID WORKTREE CALLER clears
# job.SLOT only when all hold, and journals the clear:
# - the state journal records tkt-job's dispatch of ID into SLOT (a hand-set
#   slot has none and is never cleared);
# - the newest record in ID's supersededBy chain has a terminal status;
# - the journal records a tkt-job verdict for that newest job (collected);
# - every changeSet.headAfter in the chain is on the state's PR head, so no
#   unpushed commits depend on the slot (#2190).
job_slot_clear_if_collected() {
  local state_tool="$1" state="$2" slot="$3" id="$4" worktree="$5" caller="$6"
  local journal walk chain_id record newest_id="" newest_record="" pr_head head_after
  journal="${state%.state}.journal"
  [ -r "$journal" ] || return 1
  awk -v s="slot=$slot" -v i="id=$id" '$2 == "tkt-job" && $3 == "dispatch" {
      a = b = 0; for (k = 4; k <= NF; k++) { if ($k == s) a = 1; if ($k == i) b = 1 }
      if (a && b) found = 1 }
    END { exit !found }' "$journal" || return 1
  walk="$(job_walk_superseded "$id")" || return 1
  while IFS=$'\t' read -r chain_id record; do
    [ -n "$chain_id" ] || continue
    [ -r "$record" ] || return 1
    newest_id="$chain_id"; newest_record="$record"
  done <<<"$walk"
  [ -n "$newest_record" ] || return 1
  job_status_terminal "$(jq -r '.status // ""' "$newest_record" 2>/dev/null)" || return 1
  awk -v i="id=$newest_id" '$2 == "tkt-job" && $3 != "dispatch" && $3 != "gate" {
      for (k = 4; k <= NF; k++) if ($k == i) found = 1 }
    END { exit !found }' "$journal" || return 1
  pr_head="$("$state_tool" "$state" get head 2>/dev/null || true)"
  [ -n "$pr_head" ] || return 1
  while IFS=$'\t' read -r chain_id record; do
    [ -n "$chain_id" ] || continue
    head_after="$(jq -r '.result.changeSet.headAfter // ""' "$record" 2>/dev/null || true)"
    [ -z "$head_after" ] || git -C "$worktree" merge-base --is-ancestor "$head_after" "$pr_head" 2>/dev/null || return 1
  done <<<"$walk"
  "$state_tool" "$state" set "job.$slot" "" || return 1
  "$state_tool" "$state" set "job.$slot.prompt" "" || return 1
  "$state_tool" "$state" journal "$caller slot $slot cleared job=$id: collected result on PR head"
}
