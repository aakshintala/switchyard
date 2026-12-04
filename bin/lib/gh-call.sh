# shellcheck shell=bash
# gh-call.sh: run gh through gh_call so each call is logged and a rate-limited
# call backs off once until the limit resets.
#
# gh_call <gh args...>: runs `gh <args>` (a gh function, as a test stub, wins
# over the binary), appending one line to the call log first:
#   <UTC time>\t<tool>\t<ref or ->\t<subcommand and endpoint>
# The last field is `api <endpoint>` without its query string for gh api, else
# the first two words (`pr checks`, `run view`). Flag values, request bodies
# and tokens never reach the log. The log is ~/.cache/agents/gh-calls.log; at
# 5 MB it moves to gh-calls.log.1 (one old file is kept). Logging never fails
# a call. bin/gh-calls reads the log.
#
# When the call fails on a rate limit (gh's stderr names a primary or
# secondary rate limit), gh_call sleeps and retries the call once:
#   primary: until the reset that `gh api rate_limit` reports (this endpoint
#            costs no quota), at most 3600 s;
#   secondary: the Retry-After seconds when stderr shows them, else 60 s;
# both plus a random 0-120 s jitter, so waiters do not all resume at once.
# It prints one line saying it is waiting for the reset. Stdout and stderr of
# the call are buffered and replayed after it ends. gh runs in a subshell, so a stub
# function that exits ends only the call.
#
# The caller sets:
#   GH_CALL_TOOL     tool name for the log (default gh-call)
#   GH_CALL_REF      ticket or PR, e.g. pr=12 (optional)
#   GH_CALL_BUDGET   seconds the backoff may still sleep (unset: no limit
#                    beyond the 3600 s cap). A backoff cut short by the
#                    budget sleeps what is left and does not retry.
#   GH_CALL_SLEPT    a file holding the seconds the backoff has slept since
#                    the caller last took them with gh_call_slept_take; the
#                    budget counts against it (optional)
#   GH_CALL_FAIL_FAST a pid: on a rate limit, print one line naming the limit
#                    and its reset time in UTC, send SIGUSR1 to that pid (the
#                    caller traps it and exits), and neither sleep nor retry.
#                    For a tool with no timeout, whose caller must not sit
#                    silent for up to an hour.
#   GH_CALL_NOTE_FD  the fd for the waiting line (default 2), so a call site
#                    that drops stderr still shows it
# Test hooks only: GH_CALL_TEST_LOG replaces the log path; GH_CALL_TEST_JITTER
# (0-120, larger values clamp to 120) replaces the random jitter.

# gh_call_ref <ref>: the ticket or PR the next calls are for, e.g. pr=12.
gh_call_ref() { GH_CALL_REF="$1"; }

gh_call_log_path() { printf '%s' "${GH_CALL_TEST_LOG:-$HOME/.cache/agents/gh-calls.log}"; }

# gh_call_what <gh args...>: the subcommand and endpoint, with no flag values.
gh_call_what() {
  local sub="${1:-}" a skip=0 ep=""
  if [ "$sub" = api ]; then
    shift
    for a in "$@"; do
      if [ "$skip" = 1 ]; then skip=0; continue; fi
      case "$a" in
        -H|--header|-f|-F|--field|--raw-field|-X|--method|--input|-q|--jq|-t|--template|--cache|-p|--preview|--hostname) skip=1;;
        -*) ;;
        *) ep="${a%%\?*}"; break;;
      esac
    done
    printf 'api %s' "${ep:-?}"
  else
    a="${2:-}"
    case "$a" in ''|-*) a="";; esac
    printf '%s%s' "$sub" "${a:+ $a}"
  fi
}

# gh_call_log <gh args...>: append one line to the call log. Never fails.
gh_call_log() {
  local f size tool ref what
  f="$(gh_call_log_path)"
  mkdir -p "$(dirname "$f")" 2>/dev/null || return 0
  size=0; [ ! -f "$f" ] || size=$(wc -c <"$f" 2>/dev/null) || size=0
  size="${size//[!0-9]/}"
  if [ "${size:-0}" -ge 5242880 ]; then mv -f "$f" "$f.1" 2>/dev/null || true; fi
  tool="${GH_CALL_TOOL:-gh-call}"; ref="${GH_CALL_REF:--}"; what="$(gh_call_what "$@")"
  tool="${tool//[$'\t\n\r']/ }"; ref="${ref//[$'\t\n\r']/ }"; what="${what//[$'\t\n\r']/ }"
  printf '%s\t%s\t%s\t%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$tool" "${ref:--}" "$what" >>"$f" 2>/dev/null || true
  return 0
}

# gh_call_slept_take: print the seconds in $GH_CALL_SLEPT and reset it to 0.
gh_call_slept_take() {
  local n=0
  if [ -n "${GH_CALL_SLEPT:-}" ]; then
    n=$(cat "$GH_CALL_SLEPT" 2>/dev/null) || n=0
    [[ "$n" =~ ^[0-9]{1,9}$ ]] || n=0
    echo 0 >"$GH_CALL_SLEPT" 2>/dev/null || true
  fi
  echo "$((10#$n))"
}

gh_call_note() {
  { printf '%s: %s\n' "${GH_CALL_TOOL:-gh-call}" "$1" >&"${GH_CALL_NOTE_FD:-2}"; } 2>/dev/null || true
}

# gh_call_utc <epoch>: HH:MM:SSZ.
gh_call_utc() { date -u -r "$1" "+%H:%M:%SZ" 2>/dev/null || date -u -d "@$1" "+%H:%M:%SZ" 2>/dev/null || echo "epoch $1"; }

gh_call_jitter() {
  local j="${GH_CALL_TEST_JITTER:-}"
  if [[ "$j" =~ ^[0-9]{1,9}$ ]]; then
    j=$((10#$j)); [ "$j" -le 120 ] || j=120
  else
    j=$((RANDOM % 121))
  fi
  echo "$j"
}

# gh_call_backoff <stderr-file>: when the failed call hit a rate limit, sleep
# for the reset plus jitter within the budget. Returns 0 when the full wait was
# slept (retry the call), 1 when it was no rate limit or the budget cut it short.
gh_call_backoff() {
  local text base reset now jit want used=0 budget left short=0 why kind=core utc
  text=$(cat "$1" 2>/dev/null) || text=""
  now=$(date +%s)
  if grep -qiE 'secondary rate limit' <<<"$text"; then
    base=60
    if [[ "$text" =~ [Rr]etry-[Aa]fter:[[:space:]]*([0-9]{1,6}) ]]; then base=$((10#${BASH_REMATCH[1]})); fi
    utc=$(gh_call_utc $((now + base)))
    why="secondary rate limit, retry at $utc"
  elif grep -qiE 'API rate limit exceeded|x-ratelimit-remaining:[[:space:]]*0([^0-9]|$)' <<<"$text"; then
    case "$text" in *GraphQL*) kind=graphql;; esac
    gh_call_log api rate_limit
    reset=$(gh api rate_limit --jq ".resources.$kind.reset" 2>/dev/null) || reset=""
    if [[ "$reset" =~ ^[0-9]{1,12}$ ]]; then
      base=$((10#$reset - now)); [ "$base" -ge 0 ] || base=0
      utc=$(gh_call_utc "$reset")
      why="$kind limit resets at $utc"
    else
      base=60; why="$kind limit, reset time unreadable; retry after $(gh_call_utc $((now + base)))"
    fi
  else
    return 1
  fi
  if [ -n "${GH_CALL_FAIL_FAST:-}" ]; then
    gh_call_note "GitHub API rate limit ($why); not waiting: rerun after the reset"
    kill -USR1 "$GH_CALL_FAIL_FAST" 2>/dev/null || true
    return 1
  fi
  [ "$base" -le 3600 ] || base=3600
  jit=$(gh_call_jitter)
  want=$((base + jit))
  if [ -n "${GH_CALL_SLEPT:-}" ]; then
    used=$(cat "$GH_CALL_SLEPT" 2>/dev/null) || used=0
    [[ "$used" =~ ^[0-9]{1,9}$ ]] || used=0
    used=$((10#$used))
  fi
  budget="${GH_CALL_BUDGET:-}"
  if [[ "$budget" =~ ^[0-9]{1,9}$ ]]; then
    left=$((10#$budget - used)); [ "$left" -ge 0 ] || left=0
    if [ "$want" -gt "$left" ]; then want="$left"; short=1; fi
  fi
  if [ "$want" -le 0 ] && [ "$short" = 1 ]; then
    gh_call_note "GitHub API rate limit ($why); no wait time left for the reset"
    return 1
  fi
  gh_call_note "GitHub API rate limit ($why); waiting ${want}s for the reset (jitter ${jit}s)$([ "$short" = 0 ] || echo ', cut short by the timeout')"
  sleep "$want" || true
  if [ -n "${GH_CALL_SLEPT:-}" ]; then echo "$((used + want))" >"$GH_CALL_SLEPT" 2>/dev/null || true; fi
  [ "$short" = 0 ]
}

gh_call() {
  local out err rc=0
  if ! out=$(mktemp "${TMPDIR:-/tmp}/gh-call-out.XXXXXX") \
     || ! err=$(mktemp "${TMPDIR:-/tmp}/gh-call-err.XXXXXX"); then
    [ -z "${out:-}" ] || rm -f "$out"
    gh_call_log "$@"
    gh "$@"
    return
  fi
  gh_call_log "$@"
  (gh "$@") >"$out" 2>"$err" || rc=$?
  if [ "$rc" -ne 0 ] && gh_call_backoff "$err"; then
    gh_call_log "$@"
    rc=0
    (gh "$@") >"$out" 2>"$err" || rc=$?
  fi
  cat "$out" || true
  cat "$err" >&2 || true
  rm -f "$out" "$err"
  return "$rc"
}
