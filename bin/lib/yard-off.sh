# yard-off: the off marker for a repo. The marker is a label named `yard-off`
# in the repo; one GitHub read answers it. Source it from beside the caller.
#
# yard_off_state REPO: print `off` when the label exists (HTTP 200) or `on`
# when it does not (HTTP 404), and return 0. Any other read result, an empty
# REPO included, prints one reason line to stderr and returns 1: the caller
# refuses, because a launch during the switch does more harm than a refusal.
# The reason is gh's `gh: ...` stderr line, not the JSON body gh prints on
# stdout. A rate limit says when it resets, so the caller knows to rerun.
yard_off_state() {
  local repo="$1" err rc=0 reason reset at
  if [ -z "$repo" ]; then
    echo "no repo given" >&2
    return 1
  fi
  err="$(gh api "repos/$repo/labels/yard-off" 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo off
    return 0
  fi
  case "$err" in
    *"HTTP 404"*) echo on; return 0 ;;
  esac
  reason="$(printf '%s\n' "$err" | grep -m1 '^gh: ')" \
    || reason="$(printf '%s\n' "$err" | grep -m1 .)" || reason=""
  [ -n "$reason" ] || reason="gh api exited $rc"
  case "$err" in
    *"rate limit"*)
      reset="$(gh api rate_limit --jq .resources.core.reset 2>/dev/null)" || reset=""
      at=""
      if [[ "$reset" =~ ^[0-9]{1,12}$ ]]; then
        at="$(date -u -r "$reset" +%H:%MZ 2>/dev/null || date -u -d "@$reset" +%H:%MZ 2>/dev/null)" || at=""
      fi
      reason="GitHub API rate limited${at:+ until $at}: rerun after the reset ($reason)"
      ;;
  esac
  printf '%s\n' "$reason" >&2
  return 1
}
