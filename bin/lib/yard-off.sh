# yard-off: the off marker for a repo. The marker is a label named `yard-off`
# in the repo; one GitHub read answers it. Source it from beside the caller.
#
# yard_off_state REPO: print `off` when the label exists (HTTP 200) or `on`
# when it does not (HTTP 404), and return 0. Any other read result, an empty
# REPO included, prints one reason line to stderr and returns 1: the caller
# refuses, because a launch during the switch does more harm than a refusal.
yard_off_state() {
  local repo="$1" out rc=0 reason
  if [ -z "$repo" ]; then
    echo "no repo given" >&2
    return 1
  fi
  out="$(gh api "repos/$repo/labels/yard-off" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo off
    return 0
  fi
  case "$out" in
    *"HTTP 404"*) echo on; return 0 ;;
  esac
  reason="$(printf '%s\n' "$out" | head -n 1)"
  [ -n "$reason" ] || reason="gh api exited $rc"
  printf '%s\n' "$reason" >&2
  return 1
}
