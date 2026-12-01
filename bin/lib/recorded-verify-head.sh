#!/usr/bin/env bash
# Select the newest recorded verify head from tkt-verify metadata or tkt-fix's
# per-round metadata. verify.round and fix_round.<n> order the records.
recorded_verify_head() {
  local state="$1" line key value direct_head="" direct_round=-1
  local latest_fix_round=-1 latest_fix_head="" round
  [ -r "$state" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *=*) key="${line%%=*}"; value="${line#*=}" ;; *) continue ;; esac
    case "$key" in
      verify.head) direct_head="$value" ;;
      verify.round)
        case "$value" in ''|*[!0-9]*) direct_round=-1 ;; *) direct_round=$((10#$value)) ;; esac ;;
      fix_round.*.verify_head)
        round="${key#fix_round.}"; round="${round%.verify_head}"
        case "$round" in ''|*[!0-9]*) continue ;; esac
        round=$((10#$round))
        if [ "$round" -gt "$latest_fix_round" ]; then
          latest_fix_round="$round"
          latest_fix_head="$value"
        fi
        ;;
    esac
  done <"$state"
  if [ "$latest_fix_round" -gt "$direct_round" ]; then
    printf '%s\n' "$latest_fix_head"
  else
    printf '%s\n' "$direct_head"
  fi
}
