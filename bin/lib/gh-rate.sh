# gh_rate_wait <tool>: when GitHub's core REST quota is nearly spent, sleep
# until it resets (capped at 1 h) instead of failing mid-run. The rate_limit
# endpoint costs no quota. Any failure here returns 0: the preflight never fails.
gh_rate_wait() {
  local tool="$1" rate remaining reset wait utc
  rate=$("${FW_GH:-gh}" api rate_limit --jq '.resources.core | "\(.remaining) \(.reset)"' 2>/dev/null) || return 0
  [[ "$rate" =~ ^([0-9]{1,9})\ ([0-9]{1,12})$ ]] || return 0
  remaining=$((10#${BASH_REMATCH[1]})); reset=$((10#${BASH_REMATCH[2]}))
  [ "$remaining" -lt 50 ] || return 0
  wait=$((reset + 5 - $(date +%s)))
  [ "$wait" -ge 0 ] || wait=0
  [ "$wait" -le 3600 ] || wait=3600
  utc=$(date -u -r "$reset" '+%H:%M:%S' 2>/dev/null || date -u -d "@$reset" '+%H:%M:%S' 2>/dev/null) || utc="+${wait}s"
  printf '%s: GitHub core API limit exhausted; waiting until %s for the reset\n' "$tool" "$utc" >&2
  sleep "$wait" || true
  return 0
}
