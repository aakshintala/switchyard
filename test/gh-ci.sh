#!/usr/bin/env bash
# Tests for bin/gh-ci wait and verdict, using stand-in gh and sleep functions
# (no network). The wait loop reads REST only: the pull request
# (repos/O/N/pulls/n), the head's workflow runs and its check runs. Fake gh
# serves those from state files (last line sticky) and logs its args. Any
# gh pr view or gh pr checks call is refused and recorded, and every wait
# case fails if one happened.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
GHCI="$SCRIPT_DIR/../bin/gh-ci"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-gh-ci.XXXXXX")"
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/home" "$T/tmp" "$T/state"
export HOME="$T/home" TMPDIR="$T/tmp"
export GH_CI_REPO="O/N"
export GH_CI_INTERVAL=7
# CLAUDECODE must not change wait timeouts under test: each case below
# controls it explicitly, so start unset however the suite is invoked.
unset CLAUDECODE

A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
export A B

# --- fake gh. pulls: head sha advances per head read (draft and base reads
# --- do not); merge states (default CLEAN) advance with it, served lower-case
# --- as REST does. check-runs and actions/runs: one state per poll, last line
# --- sticky; the runs list peeks, the check-runs call advances both.
gh() (
  set -euo pipefail
  echo "gh $*" >>"$T/state/gh-args.txt"
  advance() {
    local f="$1"
    head -1 "$f"
    if [ "$(wc -l <"$f")" -gt 1 ]; then
      tail -n +2 "$f" >"$f.tmp"; mv "$f.tmp" "$f"
    fi
  }
  if [ "$1" = "pr" ]; then
    shift
    # snapshot's reads, served from state files when a snapshot case sets them up
    if [ "${1:-}" = "checks" ] && [ -e "$T/state/pr-checks.txt" ]; then
      cat "$T/state/pr-checks.txt"
      rc=0
      if [ -e "$T/state/pr-checks-rc" ]; then rc="$(cat "$T/state/pr-checks-rc")"; fi
      exit "$rc"
    fi
    if [ "${1:-}" = "view" ] && { [ -e "$T/state/pr-view.json" ] || [ -e "$T/state/pr-view-fail" ]; }; then
      if [ -e "$T/state/pr-view-fail" ]; then
        echo "fake gh: cannot read merge status" >&2
        exit 1
      fi
      cat "$T/state/pr-view.json"
      exit 0
    fi
    # the loop must read REST: a pr view or pr checks call is a failure
    echo "gh pr $*" >>"$T/state/banned.txt"
    echo "fake gh: gh pr $1 is refused: gh-ci wait reads REST (repos/O/N/pulls, commits/SHA/check-runs)" >&2
    exit 9
  fi
  # each rate-limited line makes one api call (but rate_limit) fail with that
  # stderr line, consumed as it is served; rate-reset is the epoch rate_limit reports as core.reset
  if [ "$1" = "api" ] && [ "${2:-}" = rate_limit ]; then
    jq -n --argjson r "$(cat "$T/state/rate-reset")" "{resources: {core: {remaining: 0, reset: \$r}, graphql: {remaining: 0, reset: \$r}}}" | jq -r "$4"
    exit 0
  fi
  if [ "$1" = "api" ] && [ -s "$T/state/rate-limited" ]; then
    head -1 "$T/state/rate-limited" >&2
    tail -n +2 "$T/state/rate-limited" >"$T/state/rate-limited.tmp"; mv "$T/state/rate-limited.tmp" "$T/state/rate-limited"
    exit 1
  fi
  if [ "$1" = "api" ]; then
    shift
    path=""; jq=""
    while [ $# -gt 0 ]; do case "$1" in
      --jq) jq="$2"; shift 2;;
      --paginate|--allow-escape-sequences) shift;;
      -H) shift 2;;
      *) [ -n "$path" ] || path="$1"; shift;;
    esac; done
    case "$path" in
      repos/O/N)
        [ ! -e "$T/state/default-branch-fail" ] || { echo "gh: cannot read default branch (HTTP 403)" >&2; exit 1; }
        default_branch="main"
        [ ! -e "$T/state/default-branch" ] || default_branch="$(cat "$T/state/default-branch")"
        jq -n --arg default_branch "$default_branch" '{default_branch: $default_branch}' | jq -r "$jq";;
      repos/O/N/pulls/7)
        [ ! -e "$T/state/view-fail" ] || { echo "gh: API rate limit exceeded (HTTP 403)" >&2; exit 1; }
        h="$(head -1 "$T/state/heads.txt")"; m=CLEAN
        case "$jq" in *head*)
          # a not-found state file makes the head read fail as a wrong PR number does
          [ ! -e "$T/state/not-found" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
          # a FAIL line makes that head read fail once, as a network blip does
          if [ "$(head -1 "$T/state/heads.txt")" = FAIL ]; then
            advance "$T/state/heads.txt" >/dev/null
            echo "gh: error connecting to api.github.com" >&2; exit 1
          fi
          h="$(advance "$T/state/heads.txt")"
          if [ -e "$T/state/merge-state.txt" ]; then m="$(advance "$T/state/merge-state.txt")"; fi;;
        esac
        draft=false
        if [ -e "$T/state/draft" ]; then draft="$(cat "$T/state/draft")"; fi
        m="$(printf '%s' "$m" | tr 'A-Z' 'a-z')"
        jq -n --arg sha "$h" --arg m "$m" --argjson draft "$draft" \
          '{head: {sha: $sha}, mergeable_state: $m, draft: $draft, base: {ref: "main"}}' \
          | jq -r "$jq";;
      repos/O/N/rules/branches/main|repos/O/N/rules/branches/trunk)
        [ ! -e "$T/state/rules-fail" ] || { echo "gh: forbidden (HTTP 403)" >&2; exit 1; }
        json="$(cat "$T/state/rules" 2>/dev/null || echo '[]')"
        jq -r "$jq" <<<"$json";;
      repos/O/N/branches/main/protection/required_status_checks|repos/O/N/branches/trunk/protection/required_status_checks)
        [ ! -e "$T/state/classic-fail" ] || { echo "gh: forbidden (HTTP 403)" >&2; exit 1; }
        [ -e "$T/state/classic" ] || { echo "gh: Branch not protected (HTTP 404)" >&2; exit 1; }
        json="$(cat "$T/state/classic")"
        jq -r "$jq" <<<"$json";;
      repos/O/N/actions/runs/*/jobs*)
        run_id="${path#repos/O/N/actions/runs/}"; run_id="${run_id%%/*}"
        [ -e "$T/state/run-jobs-$run_id.txt" ] || { echo "fake gh: cannot read jobs for run $run_id" >&2; exit 1; }
        count="$(cat "$T/state/run-jobs-$run_id.txt")"
        if [ "$count" = missing ]; then echo '{}'; else jq -n --arg count "$count" '{total_count: ($count | tonumber)}'; fi;;
      repos/O/N/actions/runs/[0-9]*)
        run_id="${path#repos/O/N/actions/runs/}"; run_id="${run_id%%\?*}"
        [ -e "$T/state/run-info-$run_id.json" ] || { echo "fake gh: cannot read run $run_id" >&2; exit 1; }
        jq -r "$jq" <"$T/state/run-info-$run_id.json";;
      repos/O/N/contents/*)
        [ ! -e "$T/state/contents-fail" ] || { echo "fake gh: cannot read workflow file" >&2; exit 1; }
        [ -e "$T/state/contents.txt" ] || { echo "fake gh: no workflow fixture" >&2; exit 1; }
        cat "$T/state/contents.txt";;
      repos/O/N/actions/runs*)
        jq -c '{total_count: length, workflow_runs: .}' <<<"$(head -1 "$T/state/runs.txt")";;
      repos/O/N/commits/*/check-runs*)
        line="$(advance "$T/state/checks.txt")"
        [ "$line" != "FAIL" ] || { echo "gh: HTTP 500 from check-runs" >&2; exit 1; }
        advance "$T/state/runs.txt" >/dev/null
        case "$path" in *filter=latest*)
          if [ ! -e "$T/state/keep-checks-across-runs" ]; then
            line="$(jq -c '[group_by(.name)[] | max_by(.id)]' <<<"$line")"
          fi;;
        esac
        jq -c '{total_count: length, check_runs: .}' <<<"$line";;
      repos/O/N/commits/*)
        ref="${path#repos/O/N/commits/}"
        case "$ref" in
          missing) echo "gh: Not Found (HTTP 404)" >&2; exit 1;;
          nope) echo "gh: No commit found for SHA: nope (HTTP 422)" >&2; exit 1;;
          *)
            [ ! -e "$T/state/ref-fail" ] || { echo "gh: internal server error (HTTP 500)" >&2; exit 1; }
            sha="$A"
            [ ! -e "$T/state/resolved-sha" ] || sha="$(cat "$T/state/resolved-sha")"
            [[ "$ref" =~ ^[0-9a-fA-F]{40}$ ]] && sha="$ref"
            jq -n --arg sha "$sha" '{sha: $sha}' | jq -r "$jq";;
        esac;;
      *) echo "fake gh: unknown api $path" >&2; exit 2;;
    esac
    exit 0
  fi
  if [ "$1" = "run" ]; then
    shift
    case "${1:-}" in
      list)
        [ ! -e "$T/state/runs-fail" ] || { echo "fake gh: cannot list runs" >&2; exit 1; }
        cat "$T/state/runs.json"
        exit 0;;
      view)
        shift
        _rv_run="${1:-}"; shift || true
        _rv_job=""; _prev=""
        for _a in "$@"; do
          if [ "$_prev" = "--job" ]; then _rv_job="$_a"; fi
          _prev="$_a"
        done
        case " $* " in
          *" --log-failed "*)
            cat "$T/state/log-$_rv_job.txt"
            exit 0;;
          *" --log "*)
            cat "$T/state/runlog-$_rv_run.txt" 2>/dev/null || exit 1
            exit 0;;
          *" --json jobs "*)
            [ ! -e "$T/state/jobs-fail" ] || { echo "fake gh: cannot read jobs" >&2; exit 1; }
            cat "$T/state/jobs-$_rv_run.json"
            exit 0;;
          *" --json headSha "*)
            cat "$T/state/run-$_rv_run-head.txt"
            exit 0;;
          *" --json status"*)
            [ ! -e "$T/state/run-$_rv_run-poll-fail" ] || { echo "fake gh: cannot read run" >&2; exit 1; }
            advance "$T/state/run-$_rv_run-poll.txt"
            exit 0;;
          *" --json name "*)
            cat "$T/state/run-name-$_rv_run.txt" 2>/dev/null || printf '%s\n' "wf-$_rv_run"
            exit 0;;
          *)
            echo "fake gh: unknown run view args: $*" >&2; exit 2;;
        esac;;
      *)
        echo "fake gh: unknown run $1" >&2; exit 2;;
    esac
  fi
  if [ "$1" = "issue" ]; then
    shift
    [ "${1:-}" = "view" ] || { echo "fake gh: unknown issue ${1:-}" >&2; exit 2; }
    shift; num="$1"; shift
    jq_f=""
    while [ $# -gt 0 ]; do case "$1" in -q) jq_f="$2"; shift 2;; *) shift;; esac; done
    [ -e "$T/state/issue-$num-labels.txt" ] || { echo "gh: could not resolve issue $num" >&2; exit 1; }
    jq -Rn '{labels: [inputs | select(length > 0) | {name: .}]}' "$T/state/issue-$num-labels.txt" | jq -r "$jq_f"
    exit 0
  fi
  echo "fake gh: only pr, run, issue and api supported" >&2; exit 2
)
sleep() ( echo "$*" >>"$T/state/sleeps.txt" )
export T
export -f gh sleep

reset_state() {
  rm -f "$T/state/sleeps.txt" "$T/state/gh-args.txt" "$T/state/banned.txt" "$T/state/merge-state.txt" "$T/state/view-fail" "$T/state/keep-checks-across-runs"
  rm -f "$T/state/heads.txt" "$T/state/checks.txt" "$T/state/runs.txt" "$T/state/rules" "$T/state/rules-fail" "$T/state/classic" "$T/state/classic-fail" "$T/state/draft"
  rm -f "$T/state/default-branch" "$T/state/default-branch-fail" "$T/state/resolved-sha" "$T/state/ref-fail"
  rm -f "$T/state/runs.json" "$T/state/runs-fail" "$T/state/jobs-fail" "$T/state/not-found"
  rm -f "$T/state"/jobs-*.json "$T/state"/run-name-*.txt "$T/state"/log-*.txt
  rm -f "$T/state"/run-jobs-*.txt "$T/state"/run-*-head.txt "$T/state"/run-*-poll.txt "$T/state"/run-*-poll-fail
  rm -f "$T/state"/issue-*-labels.txt "$T/state"/runlog-*.txt
  rm -f "$T/state"/run-info-*.json "$T/state/contents.txt" "$T/state/contents-fail"
  rm -f "$T/state/pr-checks.txt" "$T/state/pr-checks-rc" "$T/state/pr-view.json" "$T/state/pr-view-fail"
  rm -f "$T/state/rate-limited" "$T/state/rate-reset" "$HOME/.cache/agents/gh-calls.log" "$HOME/.cache/agents/gh-calls.log.1"
  : >"$T/state/gh-args.txt"
}

set_heads() { printf '%s\n' "$@" >"$T/state/heads.txt"; }
set_merge() { printf '%s\n' "$@" >"$T/state/merge-state.txt"; }

# set_run <id> <head-sha> <poll-json>...: the run's head plus one
# status/conclusion JSON object per poll, last line sticky.
set_run() {
  local id="$1" sha="$2"; shift 2
  printf '%s\n' "$sha" >"$T/state/run-$id-head.txt"
  printf '%s\n' "$@" >"$T/state/run-$id-poll.txt"
}

# set_checks <gh-shaped check list>...: one state per poll. Each list (name,
# bucket, and for Actions runs the link and workflow/event) becomes REST check
# runs with the matching conclusion, and the run list the loop reads for the
# head. FAIL makes the check-runs call fail for that poll.
set_checks() {
  : >"$T/state/checks.txt"; : >"$T/state/runs.txt"
  local s
  for s in "$@"; do
    if [ "$s" = FAIL ]; then echo FAIL >>"$T/state/checks.txt"; echo '[]' >>"$T/state/runs.txt"; continue; fi
    printf '%s' "$s" | jq -c '[.[] | {
        name: .name,
        status: (if .bucket == "pending" then "in_progress" else "completed" end),
        conclusion: ({pass: "success", fail: "failure", cancel: "cancelled", skipping: "skipped"}[.bucket] // null),
        details_url: (.link // null),
        app: (if (.app | type) == "object" then .app
              elif (.app | type) == "string" then {slug: .app}
              elif ((.link // "") | test("/actions/runs/[0-9]+/")) then {slug: "github-actions"}
              else null end)}] | to_entries | map(.value + {id: .key})' >>"$T/state/checks.txt"
    printf '%s' "$s" | jq -c '[.[] | select((.link // "") | test("/actions/runs/[0-9]+/"))
        | {id: (.link | capture("/actions/runs/(?<r>[0-9]+)/").r | tonumber), name: .workflow, event: .event}] | unique_by(.id)' \
      >>"$T/state/runs.txt"
  done
}

# set_rest <REST check-run list>: one raw state per poll, no runs list
set_rest() {
  printf '%s\n' "$@" >"$T/state/checks.txt"
  : >"$T/state/runs.txt"
  local i
  for i in $(seq 1 "$#"); do echo '[]' >>"$T/state/runs.txt"; done
}

OUT=""; CODE=0
run_wait() {
  OUT="$(bash "$GHCI" wait "$@" 2>"$T/stderr.txt")"; CODE=$?
  [ ! -s "$T/state/banned.txt" ] || fail "wait called gh pr view or gh pr checks: [$(cat "$T/state/banned.txt")]"
}
run_verdict() {
  OUT="$(bash "$GHCI" verdict "$@" --repo "$GH_CI_REPO" 2>"$T/stderr.txt")"; CODE=$?
}

RULES_CI='[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci"}]}}]'
RULES_CI_LINT='[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci"},{"context":"lint"}]}}]'

# --- cases: verdict judges check runs against the base's required names
# required failure is red; passing non-required checks do not affect it
reset_state
set_checks '[{"bucket":"fail","name":"ci"},{"bucket":"pass","name":"setup"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "required failure exits 1 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
[ "$OUT" = "$(printf 'RED\nREQUIRED: ci')" ] || fail "required failure output and tag: [$OUT]"

# required and non-blocking failures are both listed, required first
reset_state
set_checks '[{"bucket":"fail","name":"ci"},{"bucket":"fail","name":"Journey suite"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "two failures exits 1 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'RED\nREQUIRED: ci\nNON-BLOCKING: Journey suite')" ] || fail "both failure tags in order: [$OUT]"

# multiple failing names sort within their tag groups
reset_state
set_checks '[{"bucket":"fail","name":"setup"},{"bucket":"fail","name":"lint"},{"bucket":"fail","name":"ci"},{"bucket":"fail","name":"Journey suite"}]'
echo "$RULES_CI_LINT" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "multiple tagged failures exit 1 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'RED\nREQUIRED: ci\nREQUIRED: lint\nNON-BLOCKING: Journey suite\nNON-BLOCKING: setup')" ] || fail "failure tags are sorted by group: [$OUT]"

# RED takes precedence over a pending required check
reset_state
set_checks '[{"bucket":"fail","name":"ci"},{"bucket":"pending","name":"lint"}]'
echo "$RULES_CI_LINT" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "RED beats NOT YET exits 1 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'RED\nREQUIRED: ci')" ] || fail "RED beats NOT YET: [$OUT]"

# a required pending check is NOT YET
reset_state
set_checks '[{"bucket":"pending","name":"ci"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "124" ] || fail "required pending exits 124 (got $CODE): [$OUT]"
[ "$OUT" = "NOT YET" ] || fail "required pending output: [$OUT]"

# a required name missing from the commit is pending, not green
reset_state
set_checks '[{"bucket":"pass","name":"setup"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "124" ] || fail "absent required name exits 124 (got $CODE): [$OUT]"
[ "$OUT" = "NOT YET" ] || fail "absent required name is pending: [$OUT]"

# NOT YET beats a non-blocking failure, which remains tagged
reset_state
set_checks '[{"bucket":"pending","name":"ci"},{"bucket":"fail","name":"Journey suite"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "124" ] || fail "NOT YET with non-blocking failure exits 124 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'NOT YET\nNON-BLOCKING: Journey suite')" ] || fail "NOT YET beats NOT RED and keeps tag: [$OUT]"

# a non-required failure beside green required checks is NOT RED
reset_state
set_checks '[{"bucket":"pass","name":"ci"},{"bucket":"fail","name":"Journey suite"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "0" ] || fail "non-required failure exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'NOT RED\nNON-BLOCKING: Journey suite')" ] || fail "non-required failure output: [$OUT]"

# a non-required cancelled check is also NOT RED
reset_state
set_checks '[{"bucket":"pass","name":"ci"},{"bucket":"cancel","name":"Journey suite"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "0" ] || fail "non-required cancelled check exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'NOT RED\nNON-BLOCKING: Journey suite')" ] || fail "non-required cancellation output: [$OUT]"

# a pending non-required check is ignored
reset_state
set_checks '[{"bucket":"pass","name":"ci"},{"bucket":"pending","name":"setup"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "0" ] || fail "non-required pending check exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "GREEN" ] || fail "non-required pending is ignored: [$OUT]"

# a non-required failure still makes the result NOT RED when another check is pending
reset_state
set_checks '[{"bucket":"pass","name":"ci"},{"bucket":"pending","name":"setup"},{"bucket":"fail","name":"Journey suite"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "0" ] || fail "non-required failure with pending check exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'NOT RED\nNON-BLOCKING: Journey suite')" ] || fail "non-required pending ignored beside failure: [$OUT]"

# all checks green gives GREEN, and a skipped required check counts as passing
reset_state
set_checks '[{"bucket":"pass","name":"ci"},{"bucket":"pass","name":"setup"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "0" ] || fail "all green exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "GREEN" ] || fail "all green output: [$OUT]"
reset_state
set_checks '[{"bucket":"skipping","name":"ci"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "0" ] || fail "skipped required check exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "GREEN" ] || fail "skipped required check passes: [$OUT]"

# a cancelled required check is a required failure
reset_state
set_checks '[{"bucket":"cancel","name":"ci"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "required cancellation exits 1 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'RED\nREQUIRED: ci')" ] || fail "required cancellation output: [$OUT]"

# with no required names, failures are NOT RED and passes are GREEN
reset_state
set_checks '[{"bucket":"fail","name":"Journey suite"}]'
echo '[]' >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "0" ] || fail "empty required set failure exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'NOT RED\nNON-BLOCKING: Journey suite')" ] || fail "empty set failure is non-blocking: [$OUT]"
reset_state
set_checks '[{"bucket":"pass","name":"setup"}]'
echo '[]' >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "0" ] || fail "empty required set pass exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "GREEN" ] || fail "empty set pass output: [$OUT]"

# no check runs with an empty required set is GREEN, with a stderr diagnostic
reset_state
echo '[]' >"$T/state/rules"
set_checks '[]'
run_verdict feature/x
[ "$CODE" = "0" ] || fail "zero checks exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "GREEN" ] || fail "zero checks output: [$OUT]"
grep -q "gh-ci: no checks on $A" "$T/stderr.txt" || fail "zero checks diagnostic: [$(cat "$T/stderr.txt")]"

# failed reads print no verdict and exit 1
reset_state
set_checks '[]'; touch "$T/state/rules-fail"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "unreadable rules exit 1 (got $CODE): [$OUT]"
[ -z "$OUT" ] || fail "unreadable rules print no verdict: [$OUT]"
grep -q 'cannot read required checks' "$T/stderr.txt" || fail "rules error names required checks: [$(cat "$T/stderr.txt")]"
reset_state
set_checks '[]'; echo "$RULES_CI" >"$T/state/rules"; touch "$T/state/classic-fail"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "unreadable classic protection exits 1 (got $CODE): [$OUT]"
[ -z "$OUT" ] || fail "unreadable classic protection prints no verdict: [$OUT]"
grep -q 'cannot read required checks' "$T/stderr.txt" || fail "classic error names required checks: [$(cat "$T/stderr.txt")]"
reset_state
touch "$T/state/default-branch-fail"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "unreadable default branch exits 1 (got $CODE): [$OUT]"
[ -z "$OUT" ] || fail "unreadable default branch prints no verdict: [$OUT]"
grep -q 'default branch' "$T/stderr.txt" || fail "default branch error is named: [$(cat "$T/stderr.txt")]"
reset_state
: >"$T/state/default-branch"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "empty default branch exits 1 (got $CODE): [$OUT]"
[ -z "$OUT" ] || fail "empty default branch prints no verdict: [$OUT]"
grep -q 'default branch' "$T/stderr.txt" || fail "empty default branch error is named: [$(cat "$T/stderr.txt")]"
reset_state
echo "$RULES_CI" >"$T/state/rules"; set_checks FAIL
run_verdict feature/x
[ "$CODE" = "1" ] || fail "unreadable check runs exit 1 (got $CODE): [$OUT]"
[ -z "$OUT" ] || fail "unreadable check runs print no verdict: [$OUT]"
grep -q 'checks' "$T/stderr.txt" || fail "check-runs error is named: [$(cat "$T/stderr.txt")]"

# unknown refs exit 2 before the checks API is called
for missing_ref in missing nope; do
  reset_state
  run_verdict "$missing_ref"
  [ "$CODE" = "2" ] || fail "missing ref $missing_ref exits 2 (got $CODE): [$OUT]"
  [ -z "$OUT" ] || fail "missing ref $missing_ref prints no verdict: [$OUT]"
  grep -q "ref $missing_ref not found" "$T/stderr.txt" || fail "missing ref $missing_ref message: [$(cat "$T/stderr.txt")]"
  ! grep -q 'check-runs' "$T/state/gh-args.txt" || fail "missing ref $missing_ref does not call checks API"
done
reset_state
touch "$T/state/ref-fail"
run_verdict feature/x
[ "$CODE" = "1" ] || fail "other ref read errors exit 1 (got $CODE): [$OUT]"
[ -z "$OUT" ] || fail "other ref read errors print no verdict: [$OUT]"
grep -q '^gh-ci: cannot resolve ref feature/x in O/N$' "$T/stderr.txt" || fail "other ref error is named: [$(cat "$T/stderr.txt")]"

# branch names resolve once to their SHA; a full SHA is also a valid ref
reset_state
echo "$RULES_CI" >"$T/state/rules"; set_checks '[{"bucket":"pass","name":"ci"}]'
run_verdict feature/x
[ "$CODE" = "0" ] || fail "branch ref resolves (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
grep -q "commits/$A/check-runs" "$T/state/gh-args.txt" || fail "checks use the resolved commit SHA"
! grep -q 'commits/feature/x/check-runs' "$T/state/gh-args.txt" || fail "check runs never use branch text"
reset_state
echo "$RULES_CI" >"$T/state/rules"; set_checks '[{"bucket":"pass","name":"ci"}]'
run_verdict "$A"
[ "$CODE" = "0" ] || fail "40-hex ref resolves (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
grep -q "commits/$A/check-runs" "$T/state/gh-args.txt" || fail "full SHA used for check runs"
for bad_sha in "${A:1}" "${A}a"; do
  reset_state
  echo "$bad_sha" >"$T/state/resolved-sha"
  run_verdict feature/x
  [ "$CODE" = "1" ] || fail "resolved SHA length ${#bad_sha} is rejected (got $CODE): [$OUT]"
  [ -z "$OUT" ] || fail "invalid resolved SHA prints no verdict: [$OUT]"
  grep -q 'commit SHA' "$T/stderr.txt" || fail "invalid resolved SHA is diagnosed: [$(cat "$T/stderr.txt")]"
done
reset_state
echo "$RULES_CI" >"$T/state/rules"; set_checks '[{"bucket":"pass","name":"ci"}]'
run_verdict v1.0
[ "$CODE" = "0" ] || fail "single-period tag ref is valid (got $CODE): [$OUT]"
reset_state
echo "$RULES_CI" >"$T/state/rules"; set_checks '[{"bucket":"pass","name":"ci"}]'
run_verdict abc123
[ "$CODE" = "0" ] || fail "short hexadecimal ref is resolved, not rejected by syntax (got $CODE): [$OUT]"

# the default branch, not a hard-coded main, supplies required names
reset_state
echo trunk >"$T/state/default-branch"
echo "$RULES_CI" >"$T/state/rules"; set_checks '[{"bucket":"pass","name":"ci"}]'
run_verdict feature/x
[ "$CODE" = "0" ] || fail "trunk default branch verdict exits 0 (got $CODE): [$OUT]"
grep -q 'repos/O/N/rules/branches/trunk' "$T/state/gh-args.txt" || fail "rules read from trunk"
grep -q 'repos/O/N/branches/trunk/protection/required_status_checks' "$T/state/gh-args.txt" || fail "classic protection read from trunk"
! grep -q 'branches/main' "$T/state/gh-args.txt" || fail "no required names read from main"

# verdict reads check runs, never workflow run lists or PR commands
! grep -q 'gh run list' "$T/state/gh-args.txt" || fail "verdict never selects newest workflow run"
[ ! -s "$T/state/banned.txt" ] || fail "verdict never calls gh pr: [$(cat "$T/state/banned.txt")]"

# ref usage errors make no GitHub calls and usage advertises verdict
for bad_args in no-args two-refs dash-ref; do
  reset_state
  case "$bad_args" in
    no-args) OUT="$(bash "$GHCI" verdict --repo "$GH_CI_REPO" 2>"$T/stderr.txt")"; CODE=$?;;
    two-refs) OUT="$(bash "$GHCI" verdict one two --repo "$GH_CI_REPO" 2>"$T/stderr.txt")"; CODE=$?;;
    dash-ref) OUT="$(bash "$GHCI" verdict -x --repo "$GH_CI_REPO" 2>"$T/stderr.txt")"; CODE=$?;;
  esac
  [ "$CODE" = "2" ] || fail "verdict $bad_args usage exits 2 (got $CODE): [$OUT]"
  [ -z "$OUT" ] || fail "verdict $bad_args usage prints no stdout: [$OUT]"
  grep -q '^usage: gh-ci' "$T/stderr.txt" || fail "verdict $bad_args prints usage: [$(cat "$T/stderr.txt")]"
  ! grep -q '^gh api ' "$T/state/gh-args.txt" || fail "verdict $bad_args makes no gh API call"
done
grep -q 'verdict <branch-or-sha>' "$T/stderr.txt" || fail "usage names verdict"

# unsafe refs are usage errors; whitespace and URL metacharacters never reach gh
for bad_ref in '' 'feature with space' 'a?b' 'a#b' 'a%b' 'a..b' '/leading' 'trailing/'; do
  reset_state
  run_verdict "$bad_ref"
  [ "$CODE" = "2" ] || fail "unsafe ref [$bad_ref] exits 2 (got $CODE): [$OUT]"
  [ ! -s "$T/state/gh-args.txt" ] || fail "unsafe ref [$bad_ref] makes no gh call"
done

# newlines in failing check names cannot forge additional output tags
reset_state
set_checks '[{"bucket":"pass","name":"ci"},{"bucket":"fail","name":"Journey\nNON-BLOCKING: forged"}]'
echo "$RULES_CI" >"$T/state/rules"
run_verdict feature/x
[ "$CODE" = "0" ] || fail "newline name verdict exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'NOT RED\nNON-BLOCKING: Journey NON-BLOCKING: forged')" ] || fail "newline name is sanitized: [$OUT]"

# existing wait behaviour remains covered after the required-name split

# --- test: wait_non_required_failure_does_not_fail
# A failed Flywheel job has conclusion failure, but required ci passes.
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pass","name":"ci","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/700/job/1"},{"bucket":"fail","name":"flywheel","workflow":"Flywheel","event":"pull_request","link":"https://github.com/O/N/actions/runs/701/job/2"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "non-required failure exits 0 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
[ "$OUT" = "head: ${A:0:8} CI: pass" ] || fail "non-required failure stdout is green: [$OUT]"
[ "$(cat "$T/stderr.txt")" = "gh-ci: ${A:0:8} pending=0 passed=1 failing=0" ] || fail "non-required failure stderr only counts required checks: [$(cat "$T/stderr.txt")]"
[ ! -s "$T/state/banned.txt" ] || fail "non-required failure test makes no gh pr call: [$(cat "$T/state/banned.txt")]"

# --- test: wait_required_failure_fails_and_names_check
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"fail","name":"ci","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/702/job/3"}]'
run_wait 7
[ "$CODE" = "1" ] || fail "required failure exits 1 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
[ "$OUT" = "$(printf 'head: %s CI: fail\nfailing: ci' "${A:0:8}")" ] || fail "required failure stdout names ci: [$OUT]"
[ "$(cat "$T/stderr.txt")" = "gh-ci: ${A:0:8} pending=0 passed=0 failing=1" ] || fail "required failure stderr counts ci: [$(cat "$T/stderr.txt")]"
[ ! -s "$T/state/banned.txt" ] || fail "required failure test makes no gh pr call: [$(cat "$T/state/banned.txt")]"

# --- case: pending then green, with a passing name containing
# --- "failing: 0 pending: 0" (proves no substring matching)
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks \
  '[{"bucket":"pending","name":"ci"},{"bucket":"pass","name":"setup"}]' \
  '[{"bucket":"pass","name":"failing: 0 pending: 0 lint-fail"},{"bucket":"pass","name":"ci"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "pending-then-green exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "pending-then-green pass line: [$OUT]"
grep -q "failing:" <<<"$OUT" && fail "passing names never listed as failing: [$OUT]"
[ -s "$T/state/sleeps.txt" ] || fail "pending-then-green sleeps at least once"
grep -q "^7$" "$T/state/sleeps.txt" || fail "sleep uses GH_CI_INTERVAL: [$(cat "$T/state/sleeps.txt")]"
grep -q "repos/O/N/commits/$A/check-runs?per_page=100&filter=latest" "$T/state/gh-args.txt" \
  || fail "checks read over REST check runs of the head"
grep -q "repos/O/N/actions/runs?head_sha=$A" "$T/state/gh-args.txt" \
  || fail "run list read over REST for the newest-run map"

# --- case: pending then one failure (plus one pass)
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks \
  '[{"bucket":"pending","name":"ci"}]' \
  '[{"bucket":"fail","name":"ci"},{"bucket":"pass","name":"lint"}]'
run_wait 7
[ "$CODE" = "1" ] || fail "one failure exits 1 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: fail" <<<"$OUT" || fail "fail header: [$OUT]"
grep -q "^failing: ci$" <<<"$OUT" || fail "failing job named: [$OUT]"
grep -q "failing: lint" <<<"$OUT" && fail "passing job not listed: [$OUT]"

# --- case: progress goes to stderr when the counts change, once per change;
# --- stdout stays the two lines the callers parse.
reset_state
set_heads "$A"; echo '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci"},{"context":"lint"}]}}]' >"$T/state/rules"
set_checks \
  '[{"bucket":"pending","name":"ci"},{"bucket":"pass","name":"lint"}]' \
  '[{"bucket":"pending","name":"ci"},{"bucket":"pass","name":"lint"}]' \
  '[{"bucket":"pass","name":"ci"},{"bucket":"pass","name":"lint"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "progress case exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "head: ${A:0:8} CI: pass" ] || fail "progress case stdout unchanged: [$OUT]"
[ "$(cat "$T/stderr.txt")" = "gh-ci: ${A:0:8} pending=1 passed=1 failing=0
gh-ci: ${A:0:8} pending=0 passed=2 failing=0" ] || fail "progress lines on change only, on stderr: [$(cat "$T/stderr.txt")]"

# --- case: progress counts failing checks, and stdout keeps its failing lines
reset_state
set_heads "$A"; echo '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci"},{"context":"lint"}]}}]' >"$T/state/rules"
set_checks \
  '[{"bucket":"pending","name":"ci"},{"bucket":"pass","name":"lint"}]' \
  '[{"bucket":"fail","name":"ci"},{"bucket":"pass","name":"lint"}]'
run_wait 7
[ "$CODE" = "1" ] || fail "failing progress case exits 1 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'head: %s CI: fail\nfailing: ci' "${A:0:8}")" ] || fail "failing progress case stdout unchanged: [$OUT]"
[ "$(cat "$T/stderr.txt")" = "gh-ci: ${A:0:8} pending=1 passed=1 failing=0
gh-ci: ${A:0:8} pending=0 passed=1 failing=1" ] || fail "failing progress lines: [$(cat "$T/stderr.txt")]"

# --- cases: --fail-fast. A failed required check returns at once while another
# --- required check is still pending; without the flag the wait keeps polling.
FF_RULES='[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ci"},{"context":"lint"}]}}]'
reset_state
set_heads "$A"; echo "$FF_RULES" >"$T/state/rules"
set_checks '[{"bucket":"fail","name":"ci"},{"bucket":"pending","name":"lint"}]'
run_wait 7 --timeout 7 --fail-fast
[ "$CODE" = "1" ] || fail "--fail-fast returns 1 on a failure with a check pending (got $CODE): [$OUT]"
grep -q "^failing: ci$" <<<"$OUT" || fail "--fail-fast names the failing check: [$OUT]"
[ ! -e "$T/state/sleeps.txt" ] || fail "--fail-fast does not wait for the pending check: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"

reset_state
set_heads "$A"; echo "$FF_RULES" >"$T/state/rules"
set_checks '[{"bucket":"fail","name":"ci"},{"bucket":"pending","name":"lint"}]'
run_wait 7 --timeout 7
[ "$CODE" = "124" ] || fail "without --fail-fast a pending check keeps the wait going (got $CODE): [$OUT]"

# --- case: cancel counts as failing
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"cancel","name":"ci"}]'
run_wait 7
[ "$CODE" = "1" ] || fail "cancel exits 1 (got $CODE): [$OUT]"
grep -q "^failing: ci$" <<<"$OUT" || fail "cancel named as failing: [$OUT]"

# --- case: failing name with an embedded newline still fails (not timeout)
reset_state
set_heads "$A"; echo true >"$T/state/draft"
set_checks '[{"bucket":"fail","name":"ci\nextra"},{"bucket":"pass","name":"ci"}]'
run_wait 7 --timeout 0
[ "$CODE" = "1" ] || fail "newline failing name exits 1 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: fail" <<<"$OUT" || fail "newline failing name header: [$OUT]"

# --- case: passing name with an embedded newline plus a fake record still passes
reset_state
set_heads "$A"; echo true >"$T/state/draft"
set_checks '[{"bucket":"pass","name":"ok\nfail\u001fphantom"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "injection passing name exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "injection passing name line: [$OUT]"
grep -q "failing:" <<<"$OUT" && fail "injection names never listed as failing: [$OUT]"

# --- case: always pending hits the timeout
reset_state
export GH_CI_INTERVAL=30
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pending","name":"ci"}]'
run_wait 7 --timeout 60
[ "$CODE" = "124" ] || fail "timeout exits 124 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 60s" <<<"$OUT" || fail "timeout header: [$OUT]"
grep -q "^pending: ci$" <<<"$OUT" || fail "pending job named: [$OUT]"
[ "$(cat "$T/state/sleeps.txt")" = "30
30" ] || fail "timeout sleeps exactly twice with 30: [$(cat "$T/state/sleeps.txt")]"

# --- case: --timeout 0 polls exactly once
reset_state
export GH_CI_INTERVAL=30
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pending","name":"ci"}]'
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "timeout 0 exits 124 (got $CODE): [$OUT]"
[ ! -e "$T/state/sleeps.txt" ] || fail "timeout 0 never sleeps"

# --- case: the default wait timeout is 7200 s
reset_state
export GH_CI_INTERVAL=3600
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pending","name":"ci"}]'
run_wait 7
[ "$CODE" = "124" ] || fail "default timeout exits 124 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 7200s" <<<"$OUT" || fail "default timeout header: [$OUT]"
[ "$(cat "$T/state/sleeps.txt")" = "3600
3600" ] || fail "default timeout sleeps twice with 3600: [$(cat "$T/state/sleeps.txt")]"
export GH_CI_INTERVAL=7

# --- case: empty list and a failed check-runs call never exit 0 early while a check is required
reset_state
export GH_CI_INTERVAL=7
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[]' FAIL '[{"bucket":"pass","name":"ci"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "empty-then-green exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "empty-then-green pass line: [$OUT]"
[ "$(grep -c 'check-runs' "$T/state/gh-args.txt")" -ge 3 ] \
  || fail "empty and failed polls keep polling"

# --- case: head changes mid-wait waits on the new head
reset_state
set_heads "$A" "$B"; echo "$RULES_CI" >"$T/state/rules"
set_checks \
  '[{"bucket":"pending","name":"ci"}]' \
  '[{"bucket":"pass","name":"ci"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "head change exits 0 (got $CODE): [$OUT]"
grep -q "head: ${B:0:8} CI: pass" <<<"$OUT" || fail "head change names new head: [$OUT]"

# --- case: head moves during a verdict discards it
reset_state
set_heads "$A" "$B"; echo "$RULES_CI" >"$T/state/rules"
set_checks \
  '[{"bucket":"fail","name":"ci"}]' \
  '[{"bucket":"pass","name":"ci"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "verdict race exits 0 (got $CODE): [$OUT]"
grep -q "head: ${B:0:8} CI: pass" <<<"$OUT" || fail "verdict race names new head: [$OUT]"

# --- cases: conflicts. Grace polls sleep 5 s (not GH_CI_INTERVAL) and count
# --- toward --timeout; only a head that stays DIRTY is reported.
CONFLICT_MSG="PR 7 has merge conflicts: GitHub runs no CI on it. Update the branch first: merge origin/main into it."
sleeps_are() { # sleeps_are <n> <secs>: sleeps.txt is exactly n lines of secs
  local want="" i
  for i in $(seq 1 "$1"); do want="${want}${2}"$'\n'; done
  [ "$(cat "$T/state/sleeps.txt" 2>/dev/null)" = "${want%$'\n'}" ]
}
PASS='[{"bucket":"pass","name":"ci"}]'
PEND='[{"bucket":"pending","name":"ci"}]'

# persistent DIRTY: exit 3 after six 5 s sleeps
reset_state
export GH_CI_INTERVAL=30
set_heads "$A"; set_checks "$PASS"; set_merge DIRTY
run_wait 7
[ "$CODE" = "3" ] || fail "persistent conflict exits 3 (got $CODE): [$OUT]"
grep -qF "$CONFLICT_MSG" "$T/stderr.txt" || fail "conflict message: [$(cat "$T/stderr.txt")]"
sleeps_are 6 5 || fail "conflict grace is six 5s sleeps: [$(cat "$T/state/sleeps.txt")]"

# DIRTY then CLEAN within the grace: normal verdict
reset_state
set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"; set_merge DIRTY DIRTY CLEAN
run_wait 7
[ "$CODE" = "0" ] || fail "recovered conflict exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "recovered conflict pass line: [$OUT]"
sleeps_are 2 5 || fail "recovered conflict sleeps twice: [$(cat "$T/state/sleeps.txt")]"

# UNKNOWN resets the clock: three DIRTY, UNKNOWN (pending checks), then six DIRTY sleeps
reset_state
set_heads "$A"; set_checks "$PEND"; echo "$RULES_CI" >"$T/state/rules"
set_merge DIRTY DIRTY DIRTY UNKNOWN DIRTY
run_wait 7
[ "$CODE" = "3" ] || fail "reset clock still ends in 3 (got $CODE): [$OUT]"
[ "$(grep -c '^5$' "$T/state/sleeps.txt")" = "9" ] || fail "3 + 6 grace sleeps: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"
[ "$(grep -c -v '^5$' "$T/state/sleeps.txt")" = "1" ] || fail "UNKNOWN polls checks at the interval: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"

# UNKNOWN with pending checks never reports a conflict
reset_state
set_heads "$A"; set_checks "$PEND"; echo "$RULES_CI" >"$T/state/rules"; set_merge UNKNOWN
run_wait 7 --timeout 60
[ "$CODE" = "124" ] || fail "UNKNOWN is not a conflict (got $CODE): [$OUT]"

# a new head restarts the clock
reset_state
set_heads "$A" "$A" "$A" "$B"; set_checks "$PASS"; set_merge DIRTY
run_wait 7
[ "$CODE" = "3" ] || fail "head change conflict exits 3 (got $CODE): [$OUT]"
sleeps_are 9 5 || fail "clock restarts on the new head (3 + 6 sleeps): [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"

# --timeout bounds the grace; budget spent while DIRTY reports the conflict
reset_state
set_heads "$A"; set_checks "$PASS"; set_merge DIRTY
run_wait 7 --timeout 0
[ "$CODE" = "3" ] || fail "timeout 0 on conflict exits 3 (got $CODE): [$OUT]"
[ ! -e "$T/state/sleeps.txt" ] || fail "timeout 0 on conflict never sleeps"
reset_state
set_heads "$A"; set_checks "$PASS"; set_merge DIRTY
run_wait 7 --timeout 10
[ "$CODE" = "3" ] || fail "timeout 10 on conflict exits 3 (got $CODE): [$OUT]"
sleeps_are 2 5 || fail "timeout 10 sleeps two 5s: [$(cat "$T/state/sleeps.txt")]"

# a conflict that appears after the checks call discards the verdict
reset_state
set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"; set_merge CLEAN DIRTY
run_wait 7 --timeout 0
[ "$CODE" = "3" ] || fail "conflict after checks exits 3 (got $CODE): [$OUT]"

# snapshot and watch-verified exit 3 at once
reset_state
set_heads "$A"; set_checks "$PASS"; set_merge DIRTY
OUT="$(bash "$GHCI" snapshot 7 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "3" ] || fail "snapshot conflict exits 3 (got $CODE): [$OUT]"
grep -qF "$CONFLICT_MSG" "$T/stderr.txt" || fail "snapshot conflict message: [$(cat "$T/stderr.txt")]"
[ ! -e "$T/state/sleeps.txt" ] || fail "snapshot conflict never sleeps"
OUT="$(bash "$GHCI" watch-verified 99 --pr 7 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "3" ] || fail "watch-verified conflict exits 3 (got $CODE): [$OUT]"

# --- cases: snapshot with no checks on the head prints a merge line (#438).
# --- "no checks" is gh pr checks output with no tab-separated check line.
# no checks: pr checks reports none and exits 1, so snapshot reads
# mergeable and mergeStateStatus and prints them with the hint
reset_state
set_heads "$A"
printf "%s\n" "no checks reported on the 'b' branch" >"$T/state/pr-checks.txt"
echo 1 >"$T/state/pr-checks-rc"
printf '%s' '{"mergeable":"CONFLICTING","mergeStateStatus":"DIRTY"}' >"$T/state/pr-view.json"
OUT="$(bash "$GHCI" snapshot 7 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] || fail "snapshot no-checks exits 0 (got $CODE): [$OUT]"
[ "$OUT" = "$(printf 'head: %s\nCI: unknown\nFlake: unknown\npending: 0 failing: 0\nmerge: mergeable=CONFLICTING state=DIRTY; no checks on this head; a conflicting PR gets none: check mergeable or rebase' "${A:0:8}")" ] \
  || fail "snapshot no-checks merge line: [$OUT]"
grep -q 'pr view' "$T/state/gh-args.txt" || fail "snapshot no-checks reads pr view: [$(cat "$T/state/gh-args.txt")]"

# pr view fails: the merge values are unknown but the hint stays, still exit 0
reset_state
set_heads "$A"
printf "%s\n" "no checks reported on the 'b' branch" >"$T/state/pr-checks.txt"
echo 1 >"$T/state/pr-checks-rc"
touch "$T/state/pr-view-fail"
printf '%s' '{"mergeable":"CONFLICTING","mergeStateStatus":"DIRTY"}' >"$T/state/pr-view.json"
OUT="$(bash "$GHCI" snapshot 7 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] || fail "snapshot pr-view-fail exits 0 (got $CODE): [$OUT]"
grep -q '^merge: unknown; no checks on this head; a conflicting PR gets none: check mergeable or rebase$' <<<"$OUT" \
  || fail "snapshot unknown merge line: [$OUT]"

# a gh failure other than "no checks" prints no merge line, still exit 0
reset_state
set_heads "$A"
printf "%s\n" "fake gh: HTTP 502" >"$T/state/pr-checks.txt"
echo 1 >"$T/state/pr-checks-rc"
printf '%s' '{"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN"}' >"$T/state/pr-view.json"
OUT="$(bash "$GHCI" snapshot 7 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] || fail "snapshot gh-failure exits 0 (got $CODE): [$OUT]"
grep -q '^CI: unknown$' <<<"$OUT" || fail "snapshot gh-failure keeps CI unknown: [$OUT]"
grep -q '^merge: ' <<<"$OUT" && fail "snapshot gh-failure prints no merge line: [$OUT]"
grep -q 'pr view' "$T/state/gh-args.txt" && fail "snapshot gh-failure makes no pr view call: [$(cat "$T/state/gh-args.txt")]"

# one check: no merge line and no pr view call
reset_state
set_heads "$A"
printf 'ci\tpass\n' >"$T/state/pr-checks.txt"
printf '%s' '{"mergeable":"CONFLICTING","mergeStateStatus":"DIRTY"}' >"$T/state/pr-view.json"
OUT="$(bash "$GHCI" snapshot 7 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] || fail "snapshot with a check exits 0 (got $CODE): [$OUT]"
grep -q '^merge: ' <<<"$OUT" && fail "snapshot with a check prints no merge line: [$OUT]"
grep -q 'pr view' "$T/state/gh-args.txt" && fail "snapshot with a check makes no pr view call: [$(cat "$T/state/gh-args.txt")]"

# --- case: an unreadable head is pending: the first read fails, the next succeeds
export GH_CI_INTERVAL=7
reset_state
set_heads FAIL "$A"
set_checks '[{"bucket":"pass","name":"ci"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "one failed head read then green exits 0 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "failed head read names the head read after it: [$OUT]"
grep -q "could not read the head of PR 7" "$T/stderr.txt" || fail "failed head read is reported: [$(cat "$T/stderr.txt")]"
sleeps_are 1 7 || fail "failed head read sleeps once: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"

# --- case: a head that is never readable times out with 124, not 1
reset_state
set_heads FAIL FAIL FAIL FAIL FAIL FAIL FAIL FAIL
set_checks '[{"bucket":"pass","name":"ci"}]'
run_wait 7 --timeout 7
[ "$CODE" = "124" ] || fail "unreadable head times out with 124 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
grep -qx "head: unreadable timeout after 7s" <<<"$OUT" || fail "unreadable timeout line: [$OUT]"
! grep -q "CI: " <<<"$OUT" || fail "unreadable head prints no verdict: [$OUT]"

# --- case: a PR not found (HTTP 404 on the head read) fails at once with 1, no sleep
reset_state
touch "$T/state/not-found"
set_heads "$A"
run_wait 7 --timeout 7
[ "$CODE" = "1" ] || fail "not-found PR exits 1 at once (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
[ ! -e "$T/state/sleeps.txt" ] || fail "not-found PR never sleeps: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"
[ -z "$OUT" ] || fail "not-found PR prints no verdict: [$OUT]"
grep -qx "PR 7 not found in O/N" "$T/stderr.txt" || fail "not-found line: [$(cat "$T/stderr.txt")]"

# --- case: a failed recheck retries from the top; no pass before a readable recheck
reset_state
set_heads "$A" FAIL "$A"
set_checks '[{"bucket":"pass","name":"ci"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "failed recheck then readable exits 0 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
[ "$(grep -c "CI: pass" <<<"$OUT")" = "1" ] || fail "one pass line after a readable recheck: [$OUT]"
grep -q "could not read the head of PR 7" "$T/stderr.txt" || fail "failed recheck is reported: [$(cat "$T/stderr.txt")]"

# --- cases: a required check green on the head passes whenever it ran;
# --- a required name of the base branch with no check on the head is pending
# a green required check passes at once, and startedAt is never requested
reset_state
export GH_CI_INTERVAL=7
set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"
run_wait 7
[ "$CODE" = "0" ] || fail "green required check exits 0 (got $CODE): [$OUT]"
[ ! -e "$T/state/sleeps.txt" ] || fail "green required check never sleeps"
! grep -q startedAt "$T/state/gh-args.txt" || fail "startedAt is never requested"

# only a differently named (draft) check ran: ci is absent, so it is pending
reset_state
set_heads "$A"; set_checks '[]'; echo "$RULES_CI" >"$T/state/rules"
run_wait 7 --timeout 7
[ "$CODE" = "124" ] || fail "draft-only check times out (got $CODE): [$OUT]"
grep -q "^pending: ci$" <<<"$OUT" || fail "draft-only names ci pending: [$OUT]"

# a required name with no check stays pending, while the others pass
reset_state
set_heads "$A"
set_checks '[{"bucket":"pass","name":"lint"}]'
echo '{"contexts":["lint","ci"]}' >"$T/state/classic"
run_wait 7 --timeout 7
[ "$CODE" = "124" ] || fail "absent required check times out (got $CODE): [$OUT]"
grep -q "^pending: ci$" <<<"$OUT" || fail "absent check named pending: [$OUT]"

# no required names (classic 404, no rules): gh's "no checks" text passes at once (#155)
reset_state
set_heads "$A"; set_checks '[]'
run_wait 7 --timeout 0
[ "$CODE" = "0" ] || fail "no required names passes (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "no required names pass line: [$OUT]"
[ ! -e "$T/state/sleeps.txt" ] || fail "no required names never sleeps"
! grep -q 'check-runs' "$T/state/gh-args.txt" || fail "no required names never reads check runs"

# no required names while a non-required check is pending: still passes at once (#155)
reset_state
set_heads "$A"; set_checks '[{"bucket":"pending","name":"lint"}]'
run_wait 7 --timeout 0
[ "$CODE" = "0" ] || fail "no required names, pending non-required passes (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "non-required pending pass line: [$OUT]"
[ ! -e "$T/state/sleeps.txt" ] || fail "non-required pending never sleeps"

# rules lookup fails: warning, empty list stays pending
reset_state
set_heads "$A"; set_checks '[]'; touch "$T/state/rules-fail"
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "unreadable names, empty list is pending (got $CODE): [$OUT]"
grep -q "gh-ci: cannot read required checks; judging every check on the head" "$T/stderr.txt" \
  || fail "lookup warning: [$(cat "$T/stderr.txt")]"
grep -q 'check-runs' "$T/state/gh-args.txt" \
  || fail "unreadable names still read the head's check runs: [$(cat "$T/state/gh-args.txt")]"

# --- cases: draft PRs settle on the head's checks (no required names, no padding)
# a draft whose only check is `CI (draft)` passes at once, though `CI` is required
reset_state
export GH_CI_INTERVAL=7
set_heads "$A"; echo true >"$T/state/draft"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pass","name":"CI (draft)"}]'
run_wait 7 --timeout 7
[ "$CODE" = "0" ] || fail "draft green exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass (draft: required checks run once ready)" <<<"$OUT" \
  || fail "draft pass note: [$OUT]"
[ ! -e "$T/state/sleeps.txt" ] || fail "draft green never sleeps"
! grep -q 'rules/branches' "$T/state/gh-args.txt" || fail "draft: required names never read"

# a draft with a failing check fails
reset_state
set_heads "$A"; echo true >"$T/state/draft"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"fail","name":"CI (draft)"}]'
run_wait 7
[ "$CODE" = "1" ] || fail "draft failure exits 1 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: fail" <<<"$OUT" || fail "draft fail header: [$OUT]"
grep -q '^failing: CI (draft)$' <<<"$OUT" || fail "draft failing job named: [$OUT]"

# --- cases: wait ignores checks from a superseded workflow run
# a stale fail from run 1 next to passes from run 2 of the same workflow passes
reset_state
set_heads "$A"; echo true >"$T/state/draft"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"name":"CI (draft)","bucket":"fail","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"},{"name":"lint","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/22"}]'
run_wait 7 --timeout 7
[ "$CODE" = "0" ] || fail "superseded draft fail exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass (draft: required checks run once ready)" <<<"$OUT" \
  || fail "superseded draft pass line: [$OUT]"
grep -q 'actions/runs?head_sha=' "$T/state/gh-args.txt" \
  || fail "draft run list read for workflow and event"

# a failing check from the current run still fails
reset_state
set_heads "$A"; echo true >"$T/state/draft"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"name":"CI (draft)","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"CI","bucket":"fail","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
run_wait 7
[ "$CODE" = "1" ] || fail "current-run failure exits 1 (got $CODE): [$OUT]"
grep -q "^failing: CI$" <<<"$OUT" || fail "current failing job named: [$OUT]"

# a failing check run with a non-Actions link is kept
reset_state
set_heads "$A"; echo true >"$T/state/draft"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"name":"third-party","bucket":"fail","link":"https://example.com/status/1"},{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
run_wait 7
[ "$CODE" = "1" ] || fail "status-context failure exits 1 (got $CODE): [$OUT]"
grep -q "^failing: third-party$" <<<"$OUT" || fail "status context named: [$OUT]"

# a cancelled required check from an old run is pending while the new run's
# required job has not appeared yet (a non-required job proves the new run)
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
printf 'ci\n' >"$T/state/required-filter"
set_checks '[{"name":"ci","bucket":"cancel","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"setup","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "superseded required cancel is pending (got $CODE): [$OUT]"
grep -q "^pending: ci$" <<<"$OUT" || fail "superseded required check named pending: [$OUT]"

# a cancelled required check replaced by a passing one in the new run passes
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"name":"ci","bucket":"cancel","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"ci","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
run_wait 7
[ "$CODE" = "0" ] || fail "replaced required cancel passes (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "replaced required pass line: [$OUT]"

# a newer in-progress attempt-1 run keeps a check not present in the completed run
reset_state
set_heads "$A"; echo true >"$T/state/draft"; echo "$RULES_CI" >"$T/state/rules"
set_checks \
  '[{"name":"CI (draft)","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"Tests (ubuntu-24.04)","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]' \
  '[{"name":"CI (draft)","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"Tests (ubuntu-24.04)","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
printf '%s\n' \
  '[{"id":1,"name":"CI","event":"pull_request","status":"completed","attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"in_progress","attempt":1}]' \
  '[{"id":1,"name":"CI","event":"pull_request","status":"completed","attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"completed","attempt":1}]' \
  >"$T/state/runs.txt"
run_wait 7
[ "$CODE" = "0" ] || fail "new attempt-1 check eventually passes (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "new attempt-1 pass line: [$OUT]"
# the newer run replaces the draft run: the draft's CI (draft) no longer counts
grep -Fxq "gh-ci: ${A:0:8} pending=1 passed=0 failing=0" "$T/stderr.txt" \
  && grep -Fxq "gh-ci: ${A:0:8} pending=0 passed=1 failing=0" "$T/stderr.txt" \
  || fail "new attempt-1 check was reported pending before it passed: [$(cat "$T/stderr.txt")]"
grep -q '^7$' "$T/state/sleeps.txt" || fail "new attempt-1 pending check was polled again"

# --- cases: a draft run's completed result does not settle over the ready run
# --- on the same head (#992). The draft run is attempt 1 and completed; marking
# --- the PR ready starts attempt 1 of the same workflow, still in progress.
RULES_CI_UPPER='[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"CI"}]}}]'
# draft run completed with CI passing; ready run in progress with CI pending
reset_state
set_heads "$A"; echo "$RULES_CI_UPPER" >"$T/state/rules"
touch "$T/state/keep-checks-across-runs"
set_checks '[{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"CI","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
printf '%s\n' '[{"id":1,"name":"CI","event":"pull_request","status":"completed","attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"in_progress","attempt":1}]' >"$T/state/runs.txt"
run_wait 7 --timeout 7
[ "$CODE" = "124" ] || fail "draft completed, ready in progress stays pending (got $CODE): [$OUT]"
grep -q '^pending: CI$' <<<"$OUT" || fail "ready run's CI named pending: [$OUT]"

# same, then the ready run completes with CI failing: the wait names that job
reset_state
set_heads "$A"; echo "$RULES_CI_UPPER" >"$T/state/rules"
touch "$T/state/keep-checks-across-runs"
set_checks \
  '[{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"CI","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]' \
  '[{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"CI","bucket":"fail","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
printf '%s\n' \
  '[{"id":1,"name":"CI","event":"pull_request","status":"completed","attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"in_progress","attempt":1}]' \
  '[{"id":1,"name":"CI","event":"pull_request","status":"completed","attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"completed","attempt":1}]' \
  >"$T/state/runs.txt"
run_wait 7
[ "$CODE" = "1" ] || fail "ready run's failed CI fails the wait (got $CODE): [$OUT]"
grep -q '^failing: CI$' <<<"$OUT" || fail "ready run's failing job named: [$OUT]"

# Fiber's shape: the draft run's aggregate is CI (draft); the ready run has CI.
# Shared non-required names (Selection) take the ready run's result, not the
# draft run's: the ready run's failing Selection is what verdict reports.
reset_state
echo "$RULES_CI_UPPER" >"$T/state/rules"
touch "$T/state/keep-checks-across-runs"
set_checks '[{"name":"CI (draft)","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"Selection","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/12"},{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"},{"name":"Selection","bucket":"fail","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/22"}]'
printf '%s\n' '[{"id":1,"name":"CI","event":"pull_request","status":"completed","attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"in_progress","attempt":1}]' >"$T/state/runs.txt"
run_verdict feature/x
[ "$OUT" = "$(printf 'NOT RED\nNON-BLOCKING: Selection')" ] || fail "shared Selection takes the ready run's failure: [$OUT] [$(cat "$T/stderr.txt")]"

# required names unreadable: the newest-run map still uses every check, so a
# cancelled required check from a superseded run is pending, not failing
reset_state
set_heads "$A"; touch "$T/state/rules-fail"
printf 'ci\n' >"$T/state/required-filter"
set_checks '[{"name":"ci","bucket":"cancel","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"setup","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "superseded required cancel with unreadable names is pending (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 0s" <<<"$OUT" || fail "superseded unreadable-names timeout header: [$OUT]"

# a draft with no checks yet stays pending to timeout
reset_state
set_heads "$A"; echo true >"$T/state/draft"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[]'
run_wait 7 --timeout 7
[ "$CODE" = "124" ] || fail "draft empty stays pending (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 7s" <<<"$OUT" || fail "draft empty timeout header: [$OUT]"

# --- case: a rerun under the same run ID replaces its failed first attempt
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
printf '%s\n' '[{"id":1,"name":"ci","status":"completed","conclusion":"failure","details_url":"https://github.com/O/N/actions/runs/5/job/11"},{"id":2,"name":"ci","status":"completed","conclusion":"success","details_url":"https://github.com/O/N/actions/runs/5/job/12"}]' >"$T/state/checks.txt"
echo '[{"id":5,"name":"CI","event":"pull_request"}]' >"$T/state/runs.txt"
run_wait 7 --timeout 0
[ "$CODE" = "0" ] || fail "rerun of a failed check passes (got $CODE): [$OUT]"
grep -q 'filter=latest' "$T/state/gh-args.txt" || fail "check runs read with filter=latest: [$(cat "$T/state/gh-args.txt")]"

# --- case: a rerun in flight keeps the wait pending: the old failure's
# --- check-run is completed but its run is not completed (#282)
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
printf '%s\n' '[{"id":1,"name":"ci","status":"completed","conclusion":"failure","details_url":"https://github.com/O/N/actions/runs/5/job/11"}]' >"$T/state/checks.txt"
echo '[{"id":5,"name":"CI","event":"pull_request","status":"in_progress","run_attempt":2}]' >"$T/state/runs.txt"
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "rerun in flight stays pending (got $CODE): [$OUT]"
grep -q "^pending: ci$" <<<"$OUT" || fail "rerun in flight names ci pending: [$OUT]"

# Pass counts describe only required checks, not every check on the head:
# two required passes, two non-required passes and a dropped duplicate run.
reset_state
set_heads "$A"; echo "$RULES_CI_LINT" >"$T/state/rules"
touch "$T/state/keep-checks-across-runs"
set_checks '[{"name":"ci","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/51"},{"name":"lint","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/52"},{"name":"unit","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/53"},{"name":"package","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/54"},{"name":"ci","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/6/job/61"},{"name":"lint","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/6/job/62"},{"name":"unit","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/6/job/63"},{"name":"package","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/6/job/64"}]'
printf '%s\n' '[{"id":5,"name":"CI","event":"pull_request","status":"completed","run_attempt":1},{"id":6,"name":"CI","event":"pull_request","status":"completed","run_attempt":1}]' >"$T/state/runs.txt"
run_wait 7
[ "$CODE" = "0" ] || fail "required pass-count reproduction settles (got $CODE): [$OUT]"
grep -Fxq "gh-ci: ${A:0:8} pending=0 passed=2 failing=0" "$T/stderr.txt" \
  || fail "required passes count only ci and lint: [$(cat "$T/stderr.txt")]"
! grep -q '/actions/runs/[0-9]*/jobs?' "$T/state/gh-args.txt" || fail "normal pass does not inspect workflow jobs"

# --- case: a newer queued run replaces the completed run (#476, flipped by #992):
# --- two runs of the same workflow and event on the head: the older completed
# --- green (run_attempt 1), the newer queued (run_attempt 1). The newest run is
# --- authoritative whatever its status, so the older green is ignored and the
# --- wait stays pending on the queued run's required check.
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
touch "$T/state/keep-checks-across-runs"
printf '%s\n' '[{"id":1,"name":"ci","status":"completed","conclusion":"success","details_url":"https://github.com/O/N/actions/runs/5/job/11"},{"id":2,"name":"ci","status":"in_progress","conclusion":null,"details_url":"https://github.com/O/N/actions/runs/6/job/21"},{"id":3,"name":"lint","status":"in_progress","conclusion":null,"details_url":"https://github.com/O/N/actions/runs/6/job/22"}]' >"$T/state/checks.txt"
echo '[{"id":5,"name":"CI","event":"pull_request","status":"completed","run_attempt":1},{"id":6,"name":"CI","event":"pull_request","status":"queued","run_attempt":1}]' >"$T/state/runs.txt"
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "newer queued run keeps the wait pending (got $CODE): [$OUT]"
grep -q "^pending: ci$" <<<"$OUT" || fail "queued run's required check named pending: [$OUT]"
[ "$(grep -Fxc "gh-ci: ignoring run 5: a newer run on this head supersedes it" "$T/stderr.txt")" = "1" ] || fail "superseded run id reported once on stderr: [$(cat "$T/stderr.txt")]"
dropped_line="$(grep -F "gh-ci: ignoring run 5:" "$T/stderr.txt")"
if printf '%s' "$dropped_line" | tr '[:upper:]' '[:lower:]' | grep -Eq 'fail|error'; then
  fail "dropped-run line has no failure wording: [$dropped_line]"
fi

# a cancelled older run does not settle the wait while a newer run is in progress
# (#992): the newer run's required check is pending, not the older cancel
reset_state
set_heads "$A"; echo "$RULES_CI_UPPER" >"$T/state/rules"
touch "$T/state/keep-checks-across-runs"
set_checks '[{"name":"CI","bucket":"cancel","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"CI","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
printf '%s\n' '[{"id":1,"name":"CI","event":"pull_request","status":"completed","attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"in_progress","attempt":1}]' >"$T/state/runs.txt"
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "cancelled older run does not settle over the newer in-progress run (got $CODE): [$OUT]"
grep -q '^pending: CI$' <<<"$OUT" || fail "newer run's CI named pending: [$OUT]"

# a newer run with no checks yet supersedes the completed run (#1044): the older
# run's passing ci is ignored, so the required ci has no check and stays pending
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"name":"ci","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"}]'
printf '%s\n' '[{"id":1,"name":"CI","event":"pull_request","status":"completed","run_attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"queued","run_attempt":1}]' >"$T/state/runs.txt"
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "checkless newer run keeps the wait pending (got $CODE): [$OUT]"
grep -q '^pending: ci$' <<<"$OUT" || fail "checkless newer run names ci pending: [$OUT]"

# a superseded run is named on stderr once per wait, not once per poll (#1044):
# three polls, the newer run in progress for two of them, then completed
reset_state
set_heads "$A"; echo "$RULES_CI_UPPER" >"$T/state/rules"
touch "$T/state/keep-checks-across-runs"
set_checks \
  '[{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"CI","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]' \
  '[{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"CI","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]' \
  '[{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"}]'
printf '%s\n' \
  '[{"id":1,"name":"CI","event":"pull_request","status":"completed","run_attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"in_progress","run_attempt":1}]' \
  '[{"id":1,"name":"CI","event":"pull_request","status":"completed","run_attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"in_progress","run_attempt":1}]' \
  '[{"id":1,"name":"CI","event":"pull_request","status":"completed","run_attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"completed","run_attempt":1}]' \
  >"$T/state/runs.txt"
run_wait 7
[ "$CODE" = "0" ] || fail "superseded run named once across polls settles (got $CODE): [$OUT]"
[ "$(grep -c 'ignoring run 1:' "$T/stderr.txt")" = "1" ] || fail "superseded run named once per wait: [$(cat "$T/stderr.txt")]"

# Fiber's sequence on a ready PR (#1044): the draft run is completed with CI (draft)
# and shared non-required checks; the ready run goes in progress, then completes
# with CI passing. The wait stays pending, then settles on the ready run's CI.
reset_state
set_heads "$A"; echo "$RULES_CI_UPPER" >"$T/state/rules"
touch "$T/state/keep-checks-across-runs"
set_checks \
  '[{"name":"CI (draft)","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"Selection","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/12"},{"name":"CI","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"},{"name":"Selection","bucket":"pending","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/22"}]' \
  '[{"name":"CI (draft)","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/11"},{"name":"Selection","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/1/job/12"},{"name":"CI","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/21"},{"name":"Selection","bucket":"pass","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/2/job/22"}]'
printf '%s\n' \
  '[{"id":1,"name":"CI","event":"pull_request","status":"completed","run_attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"in_progress","run_attempt":1}]' \
  '[{"id":1,"name":"CI","event":"pull_request","status":"completed","run_attempt":1},{"id":2,"name":"CI","event":"pull_request","status":"completed","run_attempt":1}]' \
  >"$T/state/runs.txt"
run_wait 7
[ "$CODE" = "0" ] || fail "Fiber sequence settles on the ready run's CI (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} CI: pass" <<<"$OUT" || fail "Fiber sequence pass line: [$OUT]"
grep -Fxq "gh-ci: ${A:0:8} pending=1 passed=0 failing=0" "$T/stderr.txt" || fail "Fiber sequence pending while the ready run runs: [$(cat "$T/stderr.txt")]"
grep -Fxq "gh-ci: ${A:0:8} pending=0 passed=1 failing=0" "$T/stderr.txt" || fail "Fiber sequence passes on the ready run: [$(cat "$T/stderr.txt")]"

# --- cases: REST check-run conclusions map onto the buckets the verdict reads
# the loop never calls gh pr view or gh pr checks (refused by the stand-in)
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_rest '[{"name":"ci","status":"completed","conclusion":"neutral"},{"name":"lint","status":"completed","conclusion":"skipped"},{"name":"stale","status":"completed","conclusion":"stale"}]'
run_wait 7 --timeout 0
[ "$CODE" = "0" ] || fail "neutral, skipped and stale pass (got $CODE): [$OUT]"
[ ! -s "$T/state/banned.txt" ] || fail "loop reads no gh pr view or gh pr checks"
for c in timed_out startup_failure action_required cancelled; do
  reset_state
  set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
  set_rest "[{\"name\":\"ci\",\"status\":\"completed\",\"conclusion\":\"$c\"}]"
  run_wait 7 --timeout 0
  [ "$CODE" = "1" ] || fail "conclusion $c fails (got $CODE): [$OUT]"
  grep -q "^failing: ci$" <<<"$OUT" || fail "conclusion $c names ci: [$OUT]"
done
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_rest '[{"name":"ci","status":"queued","conclusion":null}]'
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "queued check is pending (got $CODE): [$OUT]"
grep -q "^pending: ci$" <<<"$OUT" || fail "queued check named pending: [$OUT]"

# a failed check-runs call polls again and never reports a verdict
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks FAIL
run_wait 7 --timeout 0
[ "$CODE" = "124" ] || fail "failed check-runs call stays pending (got $CODE): [$OUT]"

# a check run that is green on the head, and a loop that polls twice, never reads
# gh pr view or gh pr checks
reset_state
set_heads "$A" "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks "$PEND" "$PASS"
run_wait 7
[ "$CODE" = "0" ] || fail "pending then green over REST (got $CODE): [$OUT]"
[ ! -e "$T/state/banned.txt" ] || fail "no banned gh pr call in the loop"
grep -q 'gh api repos/O/N/pulls/7 --jq' "$T/state/gh-args.txt" || fail "head read over REST pulls"

# --- cases: --job waits on the newest run's job of exactly that name (#439)
# the job is absent, then pending, then passes while another check stays
# pending: the wait returns on the job, not the run
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks \
  '[]' \
  '[{"bucket":"pending","name":"e2e","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/51","app":{"slug":"github-actions"}}]' \
  '[{"bucket":"pass","name":"e2e","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/51","app":{"slug":"github-actions"}},{"bucket":"pending","name":"lint","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/52","app":{"slug":"github-actions"}}]'
run_wait 7 --job e2e
[ "$CODE" = "0" ] || fail "job pass exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} job: e2e pass" <<<"$OUT" || fail "job pass line: [$OUT]"
grep -q "CI: " <<<"$OUT" && fail "job pass prints no CI line: [$OUT]"
! grep -q 'rules/branches' "$T/state/gh-args.txt" || fail "job: required names never read: [$(cat "$T/state/gh-args.txt")]"
! grep -q -- '--jq .draft' "$T/state/gh-args.txt" || fail "job: draft never read: [$(cat "$T/state/gh-args.txt")]"

# the job fails while other checks are pending: exit 1 with failing: <name>
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"fail","name":"e2e","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/51","app":{"slug":"github-actions"}},{"bucket":"pending","name":"lint","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/52","app":{"slug":"github-actions"}}]'
run_wait 7 --job e2e
[ "$CODE" = "1" ] || fail "job fail exits 1 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} job: e2e fail" <<<"$OUT" || fail "job fail line: [$OUT]"
grep -q "^failing: e2e$" <<<"$OUT" || fail "failing job named: [$OUT]"
grep -q "failing: lint" <<<"$OUT" && fail "other checks not listed: [$OUT]"

# a skipped named job is no answer, not a pass or failure
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"skipping","name":"e2e","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/51","app":{"slug":"github-actions"}}]'
run_wait 7 --job e2e
[ "$CODE" = "5" ] || fail "skipped named job exits 5 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} job: e2e skipped" <<<"$OUT" || fail "skipped named job line: [$OUT]"

# the job never appears: 124 at the timeout
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pass","name":"lint"}]'
run_wait 7 --job e2e --timeout 7
[ "$CODE" = "124" ] || fail "absent job times out (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 7s" <<<"$OUT" || fail "absent job timeout header: [$OUT]"

# the name match is exact: "<name> extra" does not count
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pass","name":"e2e extra"}]'
run_wait 7 --job e2e --timeout 0
[ "$CODE" = "124" ] || fail "inexact name stays pending (got $CODE): [$OUT]"
grep -q "job: e2e pass" <<<"$OUT" && fail "inexact name never passes: [$OUT]"

# a non-Actions check-run named e2e with no Actions job e2e stays pending
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pass","name":"e2e","link":"https://example.com/status/1"}]'
run_wait 7 --job e2e --timeout 0
[ "$CODE" = "124" ] || fail "non-Actions e2e stays pending (got $CODE): [$OUT]"
grep -q "job: e2e pass" <<<"$OUT" && fail "non-Actions e2e never passes: [$OUT]"

# an external check-run named e2e with an Actions-shaped link but a
# non-Actions app stays pending: only the head's own Actions jobs count
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pass","name":"e2e","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/51","app":{"slug":"some-app"}}]'
run_wait 7 --job e2e --timeout 0
[ "$CODE" = "124" ] || fail "external-app e2e stays pending (got $CODE): [$OUT]"
grep -q "job: e2e pass" <<<"$OUT" && fail "external-app e2e never passes: [$OUT]"

# --job with no value or an empty value is usage
reset_state
run_wait 7 --job; [ "$CODE" = "2" ] || fail "--job with no value exits 2 (got $CODE)"
run_wait 7 --job ""; [ "$CODE" = "2" ] || fail "--job with an empty value exits 2 (got $CODE)"

# a draft PR with --job still waits on the named job: an empty list stays
# pending instead of passing at once with the draft note
reset_state
set_heads "$A"; echo true >"$T/state/draft"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[]' '[{"bucket":"pass","name":"e2e","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/5/job/51","app":{"slug":"github-actions"}}]'
run_wait 7 --job e2e
[ "$CODE" = "0" ] || fail "draft job pass exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} job: e2e pass" <<<"$OUT" || fail "draft job pass line: [$OUT]"
grep -q "draft" <<<"$OUT" && fail "draft note never printed with --job: [$OUT]"
[ -s "$T/state/sleeps.txt" ] || fail "draft empty list stays pending: never passes at once"

# --- cases: --run waits on ONE workflow run by id and returns its own conclusion (#309)
export GH_CI_INTERVAL=7
# a failing dispatch run fails even though the PR's required checks pass (a plain wait would pass)
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pass","name":"ci"}]'
set_run 555 "$A" '{"status":"in_progress","conclusion":null}' '{"status":"completed","conclusion":"failure"}'
printf '%s' '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}' >"$T/state/jobs-555.json"
run_wait 7 --run 555
[ "$CODE" = "1" ] || fail "run fail exits 1 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} run: 555 fail" <<<"$OUT" || fail "run fail line: [$OUT]"
grep -q "^failing: build$" <<<"$OUT" || fail "run failing job named: [$OUT]"
! grep -q 'check-runs' "$T/state/gh-args.txt" || fail "run: the head checks are never read: [$(cat "$T/state/gh-args.txt")]"
! grep -q 'rules/branches' "$T/state/gh-args.txt" || fail "run: required names never read: [$(cat "$T/state/gh-args.txt")]"

# the run passes: exit 0 with the run pass line
reset_state
set_heads "$A"
set_run 556 "$A" '{"status":"in_progress","conclusion":null}' '{"status":"completed","conclusion":"success"}'
run_wait 7 --run 556
[ "$CODE" = "0" ] || fail "run pass exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} run: 556 pass" <<<"$OUT" || fail "run pass line: [$OUT]"

# the run's own skipped conclusion stays a pass when the caller names the run, not a job
reset_state
set_heads "$A"
set_run 566 "$A" '{"status":"completed","conclusion":"skipped"}'
run_wait 7 --run 566
[ "$CODE" = "0" ] || fail "skipped run remains a pass (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} run: 566 pass" <<<"$OUT" || fail "skipped run pass line: [$OUT]"

# the run is on another sha: stale, exit 1 with no waiting
reset_state
set_heads "$A"
set_run 557 "$B" '{"status":"completed","conclusion":"success"}'
run_wait 7 --run 557
[ "$CODE" = "1" ] || fail "stale run exits 1 (got $CODE): [$OUT]"
grep -qF "run 557 is on ${B:0:8}, PR head is ${A:0:8}: stale run" "$T/stderr.txt" || fail "stale line: [$(cat "$T/stderr.txt")]"
[ ! -e "$T/state/sleeps.txt" ] || fail "stale run never sleeps: [$(cat "$T/state/sleeps.txt")]"

# a run that never completes times out with 124
reset_state
set_heads "$A"
set_run 558 "$A" '{"status":"in_progress","conclusion":null}'
run_wait 7 --run 558 --timeout 7
[ "$CODE" = "124" ] || fail "run timeout exits 124 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 7s" <<<"$OUT" || fail "run timeout header: [$OUT]"

# --run with --job, or with a non-numeric id, is usage
reset_state
set_heads "$A"
set_run 555 "$A" '{"status":"completed","conclusion":"success"}'
run_wait 7 --job e2e --run 555; [ "$CODE" = "2" ] || fail "--run with --job exits 2 (got $CODE)"
run_wait 7 --run abc; [ "$CODE" = "2" ] || fail "--run abc exits 2 (got $CODE)"

# --- cases: --run without a PR waits on the run alone with no head check (#309)
# no PR, pass: exit 0 with "run: <id> pass" and no head read
reset_state
set_run 559 "$A" '{"status":"in_progress","conclusion":null}' '{"status":"completed","conclusion":"success"}'
run_wait --run 559
[ "$CODE" = "0" ] || fail "run-alone pass exits 0 (got $CODE): [$OUT]"
grep -q "^run: 559 pass$" <<<"$OUT" || fail "run-alone pass line: [$OUT]"
grep -q "head:" <<<"$OUT" && fail "run-alone pass prints no head: [$OUT]"
! grep -q 'pulls' "$T/state/gh-args.txt" || fail "run-alone pass makes no head read: [$(cat "$T/state/gh-args.txt")]"
[ -s "$T/state/sleeps.txt" ] || fail "run-alone pass waits at least once"

# no PR, fail: exit 1 with "run: <id> fail" and the failing job
reset_state
set_run 560 "$A" '{"status":"completed","conclusion":"failure"}'
printf '%s' '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}' >"$T/state/jobs-560.json"
run_wait --run 560
[ "$CODE" = "1" ] || fail "run-alone fail exits 1 (got $CODE): [$OUT]"
grep -q "^run: 560 fail$" <<<"$OUT" || fail "run-alone fail line: [$OUT]"
grep -q "^failing: build$" <<<"$OUT" || fail "run-alone failing job named: [$OUT]"
! grep -q 'pulls' "$T/state/gh-args.txt" || fail "run-alone fail makes no head read: [$(cat "$T/state/gh-args.txt")]"

# no PR, timeout: exit 124 with "run <id> timeout after <n>s"
reset_state
set_run 561 "$A" '{"status":"in_progress","conclusion":null}'
run_wait --run 561 --timeout 7
[ "$CODE" = "124" ] || fail "run-alone timeout exits 124 (got $CODE): [$OUT]"
grep -q "^run 561 timeout after 7s$" <<<"$OUT" || fail "run-alone timeout line: [$OUT]"

# --run with --pr: a run on the head passes, a run on another sha is stale
reset_state
set_heads "$A"
set_run 562 "$A" '{"status":"completed","conclusion":"success"}'
run_wait --run 562 --pr 7
[ "$CODE" = "0" ] || fail "run --pr pass exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} run: 562 pass" <<<"$OUT" || fail "run --pr pass line: [$OUT]"
reset_state
set_heads "$A"
set_run 563 "$B" '{"status":"completed","conclusion":"success"}'
run_wait --run 563 --pr 7
[ "$CODE" = "1" ] || fail "run --pr stale exits 1 (got $CODE): [$OUT]"
grep -qF "run 563 is on ${B:0:8}, PR head is ${A:0:8}: stale run" "$T/stderr.txt" || fail "run --pr stale line: [$(cat "$T/stderr.txt")]"
[ ! -e "$T/state/sleeps.txt" ] || fail "run --pr stale never sleeps"

# the positional PR form still works: pass and fail
reset_state
set_heads "$A"
set_run 564 "$A" '{"status":"completed","conclusion":"success"}'
run_wait 7 --run 564
[ "$CODE" = "0" ] || fail "positional run pass exits 0 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} run: 564 pass" <<<"$OUT" || fail "positional run pass line: [$OUT]"
reset_state
set_heads "$A"
set_run 565 "$A" '{"status":"completed","conclusion":"failure"}'
printf '%s' '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}' >"$T/state/jobs-565.json"
run_wait 7 --run 565
[ "$CODE" = "1" ] || fail "positional run fail exits 1 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} run: 565 fail" <<<"$OUT" || fail "positional run fail line: [$OUT]"
grep -q "^failing: build$" <<<"$OUT" || fail "positional run failing job named: [$OUT]"

# --pr without --run is usage
reset_state
run_wait --pr 7; [ "$CODE" = "2" ] || fail "wait --pr without --run exits 2 (got $CODE)"

# --- case: usage errors exit 2
reset_state
run_wait; [ "$CODE" = "2" ] || fail "missing pr exits 2 (got $CODE)"
run_wait --pr 7; [ "$CODE" = "2" ] || fail "--pr misuse exits 2 (got $CODE)"
run_wait 7 --bogus; [ "$CODE" = "2" ] || fail "unknown flag exits 2 (got $CODE)"
run_wait 7 --timeout abc; [ "$CODE" = "2" ] || fail "non-numeric timeout exits 2 (got $CODE)"
run_wait 7 --timeout; [ "$CODE" = "2" ] || fail "missing timeout value exits 2 (got $CODE)"
run_wait 7 --since 2026-10-06T12:00:00Z; [ "$CODE" = "2" ] || fail "--since is an unknown flag, exits 2 (got $CODE)"

# --- case: no subcommand and unknown subcommand print usage, exit 2
OUT="$(bash "$GHCI" 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "2" ] || fail "no args exits 2 (got $CODE)"
grep -q '^usage: gh-ci' "$T/stderr.txt" || fail "no args prints usage on stderr: [$(cat "$T/stderr.txt")]"
OUT="$(bash "$GHCI" bogus 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "2" ] || fail "unknown subcommand exits 2 (got $CODE)"
grep -q '^usage: gh-ci' "$T/stderr.txt" || fail "unknown subcommand prints usage on stderr"

# usage comes before the repo lookup: with no override and a failing gh
(
  gh() ( exit 1 )
  export -f gh
  for a in "" bogus; do
    OUT="$(env -u GH_CI_REPO bash "$GHCI" $a 2>"$T/stderr.txt")"; CODE=$?
    [ "$CODE" = "2" ] || fail "usage without repo lookup exits 2 for [$a] (got $CODE)"
    grep -q '^usage: gh-ci' "$T/stderr.txt" || fail "usage without repo lookup for [$a]"
  done
) || exit 1

# --- cases: failures prints a cleaned digest of the failed and cancelled jobs ---
run_failures() {
  local ids id
  if [ "${1:-}" = "--pr" ]; then
    ids=$(jq -r '.[].databaseId // empty' "$T/state/runs.json" 2>/dev/null || true)
  else
    ids="${1:-}"
  fi
  while IFS= read -r id; do
    case "$id" in ''|*[!0-9]*) continue;; esac
    [ -e "$T/state/run-$id-poll.txt" ] || printf '{"status":"completed"}\n' >"$T/state/run-$id-poll.txt"
  done <<<"$ids"
  OUT="$(bash "$GHCI" failures "$@" 2>"$T/stderr.txt")"; CODE=$?
}
set_runs() { printf '%s' "$1" >"$T/state/runs.json"; }
set_jobs() { printf '%s' "$2" >"$T/state/jobs-$1.json"; }
make_rust_log() { # 100 ANSI/timestamp/prefixed lines with Rust failures inside
  local jid="$1" i msg
  {
    for i in $(seq 1 100); do
      case "$i" in
        90) msg="test foo::bar ... FAILED";;
        95) msg="error[E0308]: mismatched types";;
        *) msg="line $i content";;
      esac
      printf 'myjob\tmystep\t2026-10-07T12:00:%02dZ \033[31m%s\033[0m\n' "$((i % 60))" "$msg"
    done
  } >"$T/state/log-$jid.txt"
}
ESC_BYTES="$(printf '\033')"

# An in-progress run reports the failures collected so far and exits non-zero.
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}'
set_run 123 "$A" '{"status":"in_progress"}'
run_failures 123
[ "$CODE" = "1" ] || fail "in-progress run exits 1 (got $CODE): [$OUT]"
[ "$OUT" = 'run 123 still in progress; failures so far: 1' ] || fail "in-progress run reports failure count: [$OUT]"

# --pr reaches the same in-progress guard, even when the run has no conclusion.
reset_state
set_heads "$A"
set_runs '[{"databaseId":111,"name":"ci","workflowName":"ci","event":"pull_request","status":"in_progress","conclusion":null}]'
set_jobs 111 '{"jobs":[{"databaseId":222,"name":"build","conclusion":"failure"}]}'
set_run 111 "$A" '{"status":"in_progress"}'
run_failures --pr 7
[ "$CODE" = "1" ] || fail "--pr in-progress run exits 1 (got $CODE): [$OUT]"
[ "$OUT" = 'run 111 still in progress; failures so far: 1' ] || fail "--pr in-progress reports failure count: [$OUT]"

# a 100-line coloured, timestamped, prefixed log digests to its last 60
# cleaned lines, Rust failure lines included
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}'
make_rust_log 111
run_failures 123
[ "$CODE" = "0" ] || fail "failures digest exits 0 (got $CODE): [$OUT]"
grep -q "=== wf-123 / build (111): failure" <<<"$OUT" || fail "failure header: [$OUT]"
grep -q "test foo::bar ... FAILED" <<<"$OUT" || fail "Rust FAILED line in digest"
grep -q "error\[E0308\]: mismatched types" <<<"$OUT" || fail "Rust error line in digest"
LINES="$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')"
[ "$LINES" = "61" ] || fail "header plus exactly 60 lines (got $LINES)"
grep -q "$ESC_BYTES" <<<"$OUT" && fail "no escape bytes in digest"
grep -q "2026-10-07" <<<"$OUT" && fail "no timestamps in digest"
grep -q "myjob" <<<"$OUT" && fail "no job/step prefix in digest"
grep -q "line 41 content" <<<"$OUT" || fail "keeps the last 60 (line 41 present)"
grep -q "line 40 content" <<<"$OUT" && fail "drops lines before the last 60"

# --pr with one failed and one passed run on the head: only the failed run
reset_state
set_heads "$A"
set_runs '[{"databaseId":11,"name":"ci","conclusion":"failure"},{"databaseId":22,"name":"lint","conclusion":"success"}]'
set_jobs 11 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}'
set_jobs 22 '{"jobs":[{"databaseId":222,"name":"ok-job","conclusion":"success"}]}'
make_rust_log 111
run_failures --pr 7
[ "$CODE" = "0" ] || fail "--pr digest exits 0 (got $CODE): [$OUT]"
grep -q "=== ci / build (111): failure" <<<"$OUT" || fail "--pr failed run header: [$OUT]"
grep -q "ok-job" <<<"$OUT" && fail "passed run jobs never appear: [$OUT]"
grep -q "lint" <<<"$OUT" && fail "passed run name never appears: [$OUT]"
grep -q "superseded" <<<"$OUT" && fail "nothing superseded, no note line: [$OUT]"
grep -q -- "run list .*--limit 100" "$T/state/gh-args.txt" || fail "--pr lists runs with --limit 100: [$(cat "$T/state/gh-args.txt")]"

# gh prints ESC as the literal text ^[ ; those colour codes are stripped too
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}'
{
  printf 'myjob\tmystep\t2026-10-07T12:00:01Z ^[[32;1m        PASS^[[0m ok\n'
  printf 'myjob\tmystep\t2026-10-07T12:00:02Z ^[[31;1m        FAIL^[[0m [   8.5s] jobs a_test\n'
} >"$T/state/log-111.txt"
run_failures 123
[ "$CODE" = "0" ] || fail "literal-escape digest exits 0 (got $CODE): [$OUT]"
grep -qF '^[[' <<<"$OUT" && fail "no literal ^[[ codes in digest: [$OUT]"
grep -q "$ESC_BYTES" <<<"$OUT" && fail "no escape bytes in literal-escape digest"
grep -q "FAIL" <<<"$OUT" || fail "literal-escape digest keeps FAIL: [$OUT]"
grep -q "a_test" <<<"$OUT" || fail "literal-escape digest keeps a_test: [$OUT]"

# --pr ignores a superseded run: cancelled run 1 replaced by a successful
# run 2 of the same workflow reports no failed jobs
reset_state
set_heads "$A"
set_runs '[{"databaseId":1,"name":"CI","workflowName":"CI","event":"pull_request","conclusion":"cancelled"},{"databaseId":2,"name":"CI","workflowName":"CI","event":"pull_request","conclusion":"success"}]'
set_jobs 2 '{"jobs":[{"databaseId":222,"name":"ok-job","conclusion":"success"}]}'
run_failures --pr 7
[ "$CODE" = "0" ] || fail "superseded cancel exits 0 (got $CODE): [$OUT]"
grep -q "no failed jobs on ${A:0:8}" <<<"$OUT" || fail "superseded cancel line: [$OUT]"
grep -qx "skipped 1 superseded runs: 1" <<<"$OUT" || fail "superseded cancel names run 1: [$OUT]"
grep -q -- "run list .*databaseId,name,event,conclusion,workflowName,status" "$T/state/gh-args.txt" \
  || fail "run list asks for event,workflowName: [$(cat "$T/state/gh-args.txt")]"

# --pr names every superseded failed or cancelled run, after the digest; a
# superseded success is not named
reset_state
set_heads "$A"
set_runs '[{"databaseId":37925057416,"name":"CI","workflowName":"CI","event":"pull_request","conclusion":"cancelled"},{"databaseId":37925058210,"name":"CI","workflowName":"CI","event":"pull_request","conclusion":"failure"},{"databaseId":37925059000,"name":"CI","workflowName":"CI","event":"pull_request","conclusion":"success"},{"databaseId":40000000001,"name":"Lint","workflowName":"Lint","event":"pull_request","conclusion":"success"},{"databaseId":40000000002,"name":"Lint","workflowName":"Lint","event":"pull_request","conclusion":"failure"}]'
set_jobs 37925059000 '{"jobs":[{"databaseId":222,"name":"ok-job","conclusion":"success"}]}'
set_jobs 40000000002 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}'
make_rust_log 111
run_failures --pr 7
[ "$CODE" = "0" ] || fail "two superseded exits 0 (got $CODE): [$OUT]"
grep -q "=== Lint / build (111): failure" <<<"$OUT" || fail "kept failed run digest: [$OUT]"
grep -q "superseded runs: " <<<"$OUT" || fail "note after the digest: [$OUT]"
[ "$(tail -n 1 <<<"$OUT")" = "skipped 2 superseded runs: 37925057416 37925058210" ] \
  || fail "note names the cancelled and failed superseded runs in order: [$OUT]"
grep -q "40000000001" <<<"$OUT" && fail "superseded success is not named: [$OUT]"
grep -q "37925059000" <<<"$OUT" && fail "kept run is not named as superseded: [$OUT]"

# superseded runs that all succeeded name nothing
reset_state
set_heads "$A"
set_runs '[{"databaseId":1,"name":"CI","workflowName":"CI","event":"pull_request","conclusion":"success"},{"databaseId":2,"name":"CI","workflowName":"CI","event":"pull_request","conclusion":"success"}]'
set_jobs 2 '{"jobs":[{"databaseId":222,"name":"ok-job","conclusion":"success"}]}'
run_failures --pr 7
[ "$CODE" = "0" ] || fail "superseded successes exit 0 (got $CODE): [$OUT]"
grep -q "superseded" <<<"$OUT" && fail "superseded successes name no run: [$OUT]"

# --pr still reports a cancelled run of another workflow
reset_state
set_heads "$A"
set_runs '[{"databaseId":1,"name":"A","workflowName":"A","event":"pull_request","conclusion":"cancelled"},{"databaseId":2,"name":"B","workflowName":"B","event":"pull_request","conclusion":"success"}]'
set_jobs 1 '{"jobs":[{"databaseId":111,"name":"old-job","conclusion":"cancelled"}]}'
set_jobs 2 '{"jobs":[{"databaseId":222,"name":"ok-job","conclusion":"success"}]}'
run_failures --pr 7
[ "$CODE" = "0" ] || fail "other-workflow cancel exits 0 (got $CODE): [$OUT]"
grep -q "=== A / old-job: cancelled" <<<"$OUT" || fail "other-workflow cancelled line: [$OUT]"

# a cancelled job prints one line and triggers no log call
reset_state
set_jobs 123 '{"jobs":[{"databaseId":222,"name":"flaky","conclusion":"cancelled"},{"databaseId":111,"name":"build","conclusion":"failure"}]}'
make_rust_log 111
run_failures 123
[ "$CODE" = "0" ] || fail "cancelled digest exits 0 (got $CODE): [$OUT]"
grep -q "=== wf-123 / flaky: cancelled" <<<"$OUT" || fail "cancelled line: [$OUT]"
grep -q -- "--job 222" "$T/state/gh-args.txt" && fail "no log call for cancelled jobs"
grep -q -- "--job 111" "$T/state/gh-args.txt" || fail "log call for failed jobs"

# nothing failed: names the run, or the PR head short SHA, and exits 0
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"success"}]}'
run_failures 123
[ "$CODE" = "0" ] || fail "no failures exits 0 (got $CODE): [$OUT]"
grep -q "no failed jobs" <<<"$OUT" || fail "no-failures line: [$OUT]"
grep -q "123" <<<"$OUT" || fail "no-failures names the run: [$OUT]"
reset_state
set_heads "$A"
set_runs '[]'
run_failures --pr 7
[ "$CODE" = "0" ] || fail "--pr no failures exits 0 (got $CODE): [$OUT]"
grep -q "no failed jobs" <<<"$OUT" || fail "--pr no-failures line: [$OUT]"
grep -q "${A:0:8}" <<<"$OUT" || fail "--pr no-failures names the short SHA: [$OUT]"

# GH_CI_LOG_LINES=5 keeps 5 lines
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}'
set_run 123 "$A" '{"status":"completed"}'
make_rust_log 111
OUT="$(GH_CI_LOG_LINES=5 bash "$GHCI" failures 123 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] || fail "log-lines=5 exits 0 (got $CODE): [$OUT]"
LINES="$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')"
[ "$LINES" = "6" ] || fail "5 lines kept (got $LINES)"

# A panic above the tail keeps its assertion context alongside the same tail.
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}'
set_run 123 "$A" '{"status":"completed"}'
{
  echo "thread 'prune::young_fork' panicked at src/prune.rs:42:5:"
  echo 'assertion `left == right` failed'
  echo '  left: 1'
  echo ' right: 2'
  for i in $(seq 1 10); do echo "retry summary $i"; done
} >"$T/state/log-111.txt"
OUT="$(GH_CI_LOG_LINES=5 bash "$GHCI" failures 123 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] || fail "panic context exits 0 (got $CODE): [$OUT]"
grep -q '^panic context (outside the last 5 lines):$' <<<"$OUT" || fail "panic context heading: [$OUT]"
grep -q "thread 'prune::young_fork' panicked at" <<<"$OUT" || fail "panic line outside the tail: [$OUT]"
grep -q '^assertion `left == right` failed$' <<<"$OUT" || fail "assertion outside the tail: [$OUT]"
grep -q '^  left: 1$' <<<"$OUT" || fail "left value outside the tail: [$OUT]"
grep -q '^ right: 2$' <<<"$OUT" || fail "right value outside the tail: [$OUT]"
grep -q '^retry summary 6$' <<<"$OUT" || fail "keeps the last five lines: [$OUT]"
grep -q '^retry summary 5$' <<<"$OUT" && fail "drops lines before the last five: [$OUT]"

# panics reads stdin and emits only excerpts missing from the supplied tail.
PANIC_OUT="$(printf '%s\n' \
  'thread prune::young_fork panicked at src/prune.rs:42:5:' \
  'assertion failed' '  left: 1' ' right: 2' \
  'retry summary 1' 'retry summary 2' 'retry summary 3' 'retry summary 4' 'retry summary 5' \
  | env -u GH_CI_REPO GH_CI_LOG_LINES=5 bash "$GHCI" panics 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] || fail "panics stdin command exits 0 (got $CODE): [$PANIC_OUT]"
grep -q '^panic context (outside the last 5 lines):$' <<<"$PANIC_OUT" || fail "panics heading: [$PANIC_OUT]"
grep -q '^thread prune::young_fork panicked at src/prune.rs:42:5:$' <<<"$PANIC_OUT" || fail "panics prints its marker: [$PANIC_OUT]"
grep -q '^  left: 1$' <<<"$PANIC_OUT" && grep -q '^ right: 2$' <<<"$PANIC_OUT" || fail "panics prints assertion values: [$PANIC_OUT]"
PANIC_OUT="$(printf '%s\n' 'thread prune::young_fork panicked at src/prune.rs:42:5:' 'assertion failed' '  left: 1' ' right: 2' 'retry summary' \
  | bash "$GHCI" panics 5 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] && [ -z "$PANIC_OUT" ] || fail "panics omits excerpts already in the tail: [$PANIC_OUT] (exit $CODE)"
PANIC_OUT="$(printf '%s\n' \
  'thread prune::young_fork panicked at src/prune.rs:42:5:' 'assertion failed' '  left: 1' ' right: 2' \
  'separator' \
  'thread prune::young_fork panicked at src/prune.rs:42:5:' 'assertion failed' '  left: 1' ' right: 2' 'tail' \
  | bash "$GHCI" panics 5 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] || fail "duplicate panic text exits 0 (got $CODE): [$PANIC_OUT]"
grep -q '^panic context (outside the last 5 lines):$' <<<"$PANIC_OUT" || fail "panic line index controls tail suppression: [$PANIC_OUT]"
grep -q '^thread prune::young_fork panicked at src/prune.rs:42:5:$' <<<"$PANIC_OUT" \
  || fail "identical text in the tail does not suppress the earlier panic: [$PANIC_OUT]"

# a failed "red commit" job whose ticket has lost its bug label: the hint
# names the ticket and the run, and says to rerun the whole run
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"Bug fix fails at the red commit","conclusion":"failure"}]}'
printf 'myjob\tmystep\t2026-10-07T12:00:01Z FAIL red\n' >"$T/state/log-111.txt"
printf 'select\tcheck\t2026-10-07T12:00:00Z ticket: 77; bug: true\n' >"$T/state/runlog-123.txt"
printf '%s\n' test-only >"$T/state/issue-77-labels.txt"
run_failures 123
[ "$CODE" = "0" ] || fail "red-commit hint exits 0 (got $CODE): [$OUT]"
grep -qx "ticket #77 no longer has the bug label: rerun the whole run (gh run rerun 123, not --failed) or push <branch> to origin" <<<"$OUT" \
  || fail "red-commit hint names #77 and run 123: [$OUT]"

# the same failure with the bug label still on the ticket: no hint
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"Bug fix fails at the red commit","conclusion":"failure"}]}'
printf 'myjob\tmystep\t2026-10-07T12:00:01Z FAIL red\n' >"$T/state/log-111.txt"
printf 'select\tcheck\t2026-10-07T12:00:00Z ticket: 77; bug: true\n' >"$T/state/runlog-123.txt"
printf '%s\n' bug test-only >"$T/state/issue-77-labels.txt"
run_failures 123
[ "$CODE" = "0" ] || fail "red-commit with bug exits 0 (got $CODE): [$OUT]"
grep -q "no longer has the bug label" <<<"$OUT" && fail "bug still labelled: no hint: [$OUT]"

# a failed job with another name never looks the ticket up
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}'
printf 'myjob\tmystep\t2026-10-07T12:00:01Z FAIL build\n' >"$T/state/log-111.txt"
printf 'select\tcheck\t2026-10-07T12:00:00Z ticket: 77; bug: true\n' >"$T/state/runlog-123.txt"
printf '%s\n' test-only >"$T/state/issue-77-labels.txt"
run_failures 123
[ "$CODE" = "0" ] || fail "other job exits 0 (got $CODE): [$OUT]"
grep -q "no longer has the bug label" <<<"$OUT" && fail "other job name: no hint: [$OUT]"
grep -q "gh issue" "$T/state/gh-args.txt" && fail "other job name: issue never looked up: [$(cat "$T/state/gh-args.txt")]"

# failures usage errors exit 2
reset_state
run_failures; [ "$CODE" = "2" ] || fail "failures with no argument exits 2 (got $CODE)"
run_failures --pr; [ "$CODE" = "2" ] || fail "failures --pr with no number exits 2 (got $CODE)"
run_failures --pr abc; [ "$CODE" = "2" ] || fail "failures --pr abc exits 2 (got $CODE)"
reset_state
run_failures abc; [ "$CODE" = "2" ] || fail "failures abc exits 2 (got $CODE)"
[ ! -s "$T/state/gh-args.txt" ] || fail "failures abc makes no gh call: [$(cat "$T/state/gh-args.txt")]"

# a run id whose jobs cannot be read hints at --pr, exit 1
reset_state
: >"$T/state/jobs-fail"
run_failures 2136; [ "$CODE" = "1" ] || fail "failures 2136 with unreadable jobs exits 1 (got $CODE)"
grep -q 'gh-ci failures --pr 2136' "$T/stderr.txt" || fail "unreadable run hints at --pr: [$(cat "$T/stderr.txt")]"

# --- cases: --repo. From a non-git cwd with no GH_CI_REPO, the flag alone
# --- names the repo (leading position here), and it never asks gh for the
# --- checkout's origin
reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pass","name":"ci"}]'
OUT="$(cd "$(mktemp -d)" && env -u GH_CI_REPO bash "$GHCI" --repo O/N wait 7 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "0" ] || fail "--repo from a non-git cwd waits to pass (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
grep -q 'gh api repos/O/N/pulls/7 --jq' "$T/state/gh-args.txt" || fail "--repo names the repo for the REST reads"
! grep -q 'repo view' "$T/state/gh-args.txt" || fail "--repo skips gh repo view"

# --- case: --repo overrides GH_CI_REPO and the origin (trailing position)
(
  gh() { echo "gh $*" >>"$T/state/repo-args.txt"; exit 1; }
  export -f gh
  rm -f "$T/state/repo-args.txt"
  GH_CI_REPO=O/N bash "$GHCI" snapshot 7 --repo P/Q >/dev/null 2>&1 || true
  grep -q 'repos/P/Q/pulls/7' "$T/state/repo-args.txt" || fail "--repo beats GH_CI_REPO: [$(cat "$T/state/repo-args.txt")]"
  ! grep -q 'O/N' "$T/state/repo-args.txt" || fail "GH_CI_REPO unused when --repo is set"
  ! grep -q 'repo view' "$T/state/repo-args.txt" || fail "--repo skips the origin lookup"
) || exit 1

# --- case: no --repo, no GH_CI_REPO, no checkout: exit 2 with one line naming --repo
(
  gh() ( exit 1 )
  export -f gh
  cd "$(mktemp -d)" || exit 1
  OUT="$(env -u GH_CI_REPO bash "$GHCI" snapshot 7 2>"$T/stderr.txt")"; CODE=$?
  [ "$CODE" = "2" ] || fail "no repo from anywhere exits 2 (got $CODE)"
  [ "$(wc -l <"$T/stderr.txt" | tr -d ' ')" = "1" ] || fail "no repo prints one line: [$(cat "$T/stderr.txt")]"
  grep -q -- '--repo' "$T/stderr.txt" || fail "no repo message names --repo: [$(cat "$T/stderr.txt")]"
) || exit 1

# --- case: --repo without a value, or not OWNER/NAME, is a usage error
reset_state
OUT="$(bash "$GHCI" snapshot 7 --repo 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "2" ] || fail "--repo with no value exits 2 (got $CODE)"
OUT="$(bash "$GHCI" snapshot 7 --repo nameonly 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "2" ] || fail "--repo not OWNER/NAME exits 2 (got $CODE)"
[ ! -s "$T/state/gh-args.txt" ] || fail "bad --repo makes no gh call"

# --- cases: origin's GitHub URL names the repo with no gh repo view call.
# --- Each form reaches the REST read for O/N, and gh is never asked to view.
for url in git@github.com:O/N.git git@github.com:O/N ssh://git@github.com/O/N.git \
  ssh://git@github.com/O/N https://github.com/O/N.git https://github.com/O/N; do
  (
    gh() { echo "gh $*" >>"$T/state/origin-args.txt"; exit 1; }
    export -f gh
    cd "$(mktemp -d)" || exit 1
    git init -q . && git remote add origin "$url"
    rm -f "$T/state/origin-args.txt"
    env -u GH_CI_REPO bash "$GHCI" snapshot 7 >/dev/null 2>&1 || true
    grep -q 'repos/O/N/pulls/7' "$T/state/origin-args.txt" || fail "origin $url names O/N: [$(cat "$T/state/origin-args.txt" 2>/dev/null)]"
    ! grep -q 'repo view' "$T/state/origin-args.txt" || fail "origin $url skips gh repo view"
  ) || exit 1
done

# --- case: no origin, gh repo view fails: exit 2 with its last stderr line appended
(
  gh() { if [ "$1" = repo ]; then echo boom >&2; exit 1; fi; exit 1; }
  export -f gh
  cd "$(mktemp -d)" || exit 1
  git init -q .
  env -u GH_CI_REPO bash "$GHCI" snapshot 7 >/dev/null 2>"$T/stderr.txt"; CODE=$?
  [ "$CODE" = "2" ] || fail "no origin and failing gh repo view exits 2 (got $CODE)"
  grep -q 'no repo' "$T/stderr.txt" || fail "no origin names the no repo error: [$(cat "$T/stderr.txt")]"
  grep -q 'boom' "$T/stderr.txt" || fail "no origin keeps gh's stderr: [$(cat "$T/stderr.txt")]"
) || exit 1

# --- case: under Claude Code a short --timeout is ignored, not raised
reset_state
export GH_CI_INTERVAL=3600
export CLAUDECODE=1
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pending","name":"ci"}]'
run_wait 7 --timeout 300
unset CLAUDECODE
export GH_CI_INTERVAL=7
[ "$CODE" = "124" ] || fail "Claude Code short timeout exits 124 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 7200s" <<<"$OUT" || fail "Claude Code short timeout uses 7200: [$OUT]"
grep -q "gh-ci: --timeout 300 ignored under Claude Code (waits run in the background); using 7200" "$T/stderr.txt" \
  || fail "Claude Code ignore line: [$(cat "$T/stderr.txt")]"
[ "$(cat "$T/state/sleeps.txt")" = "3600
3600" ] || fail "ignored timeout sleeps twice with 3600: [$(cat "$T/state/sleeps.txt")]"

# --- case: under Claude Code --timeout 600 passes through unchanged
reset_state
export GH_CI_INTERVAL=600
export CLAUDECODE=1
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pending","name":"ci"}]'
run_wait 7 --timeout 600
unset CLAUDECODE
export GH_CI_INTERVAL=7
[ "$CODE" = "124" ] || fail "Claude Code 600 timeout exits 124 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 600s" <<<"$OUT" || fail "600 timeout header unchanged: [$OUT]"
! grep -q "ignored under Claude Code" "$T/stderr.txt" || fail "no ignore line at 600: [$(cat "$T/stderr.txt")]"
[ "$(cat "$T/state/sleeps.txt")" = "600" ] || fail "600 timeout sleeps once: [$(cat "$T/state/sleeps.txt")]"

# --- case: under Claude Code --timeout above 600 passes through unchanged
reset_state
export GH_CI_INTERVAL=900
export CLAUDECODE=1
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pending","name":"ci"}]'
run_wait 7 --timeout 900
unset CLAUDECODE
export GH_CI_INTERVAL=7
[ "$CODE" = "124" ] || fail "Claude Code 900 timeout exits 124 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 900s" <<<"$OUT" || fail "900 timeout header unchanged: [$OUT]"
! grep -q "ignored under Claude Code" "$T/stderr.txt" || fail "no ignore line at 900: [$(cat "$T/stderr.txt")]"

# --- case: without CLAUDECODE a short --timeout is unchanged
reset_state
export GH_CI_INTERVAL=300
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"bucket":"pending","name":"ci"}]'
run_wait 7 --timeout 300
export GH_CI_INTERVAL=7
[ "$CODE" = "124" ] || fail "plain short timeout exits 124 (got $CODE): [$OUT]"
grep -q "head: ${A:0:8} timeout after 300s" <<<"$OUT" || fail "plain short timeout header unchanged: [$OUT]"
! grep -q "ignored under Claude Code" "$T/stderr.txt" || fail "no ignore line without CLAUDECODE: [$(cat "$T/stderr.txt")]"
[ "$(cat "$T/state/sleeps.txt")" = "300" ] || fail "plain short timeout sleeps once: [$(cat "$T/state/sleeps.txt")]"

# --- #490: failures names the failed budget rows under the job ---
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"Benchmarks","conclusion":"failure"}]}'
{
  printf 'job\tstep\t2026-10-07T12:00:01Z bench-report: paging_open_ms median 15.2 ms over 12 ms budget (base 10 ms)\n'
  printf 'job\tstep\t2026-10-07T12:00:02Z bench-report: paging_width_ms median 9.1 ms over 8 ms budget (base 7 ms)\n'
  printf 'job\tstep\t2026-10-07T12:00:03Z some other failure line\n'
} >"$T/state/log-111.txt"
run_failures 123
[ "$CODE" = "0" ] || fail "budget rows exits 0 (got $CODE): [$OUT]"
grep -qx "budget: paging_open_ms 15.2 ms > 12 ms" <<<"$OUT" || fail "paging_open_ms named: [$OUT]"
grep -qx "budget: paging_width_ms 9.1 ms > 8 ms" <<<"$OUT" || fail "paging_width_ms named: [$OUT]"
# a failed log with no budget lines prints no budget block
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"build","conclusion":"failure"}]}'
make_rust_log 111
run_failures 123
[ "$CODE" = "0" ] || fail "no-budget digest exits 0 (got $CODE): [$OUT]"
grep -q "^budget:" <<<"$OUT" && fail "no budget block without budget lines: [$OUT]"

# Never-started checks: bound, API failures, heads, and wait modes.
export GH_CI_INTERVAL=30
unset GH_CI_NO_JOBS_AFTER

setup_missing_ci() {
  reset_state
  set_heads "$A"
  echo "$RULES_CI" >"$T/state/rules"
  set_checks '[]'
}

# Two minutes is exactly four sleeps at 30 s; a head with no workflow run
# reports the missing required check but no jobless run.
setup_missing_ci
run_wait 7 --no-jobs-after 2
[ "$CODE" = "4" ] || fail "missing required check exits 4 at two minutes (got $CODE): [$OUT]"
[ "$(grep -c '^30$' "$T/state/sleeps.txt")" = "4" ] || fail "two-minute bound sleeps four times: [$(cat "$T/state/sleeps.txt")]"
grep -Fxq 'gh-ci: check ci has no check run after 2 min; it never started' <<<"$OUT" || fail "missing check output: [$OUT]"
! grep -q '^gh-ci: run ' <<<"$OUT" || fail "no workflow run is named when there are none: [$OUT]"

# Zero is off: missing required checks stay pending through a zero timeout.
setup_missing_ci
run_wait 7 --no-jobs-after 0 --timeout 0
[ "$CODE" = "124" ] || fail "zero-minute bound is off (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "zero-minute bound has no no-start output: [$OUT]"
[ ! -e "$T/state/sleeps.txt" ] || fail "zero timeout does not sleep: [$(cat "$T/state/sleeps.txt")]"

# Only a run with total_count exactly zero is named; a missing jobs response
# does not name a run.
setup_missing_ci
echo '[{"id":9,"name":"CI"},{"id":8,"name":"CI"},{"id":7,"name":"CI"}]' >"$T/state/runs.txt"
echo 0 >"$T/state/run-jobs-9.txt"
echo 2 >"$T/state/run-jobs-8.txt"
echo missing >"$T/state/run-jobs-7.txt"
run_wait 7 --no-jobs-after 2
[ "$CODE" = "4" ] || fail "jobless run exits 4 (got $CODE): [$OUT]"
grep -Fxq 'gh-ci: run 9 has no jobs after 2 min; it never started' <<<"$OUT" || fail "zero-job run named: [$OUT]"
! grep -q '^gh-ci: run 8 ' <<<"$OUT" || fail "run with jobs is not named: [$OUT]"
! grep -q '^gh-ci: run 7 ' <<<"$OUT" || fail "run with missing total_count is not named: [$OUT]"

setup_missing_ci
echo '[{"id":9,"name":"CI"}]' >"$T/state/runs.txt"
run_wait 7 --no-jobs-after 2
[ "$CODE" = "4" ] || fail "jobs lookup failure does not block no-start exit (got $CODE): [$OUT]"
[ "$(grep -c '^gh-ci: check ci ' <<<"$OUT")" = "1" ] || fail "jobs lookup failure leaves only the missing-check line: [$OUT]"
! grep -q '^gh-ci: run ' <<<"$OUT" || fail "failed jobs lookup names no run: [$OUT]"

# The environment sets the bound; 0 disables it, and the flag overrides it.
setup_missing_ci
GH_CI_NO_JOBS_AFTER=0 run_wait 7 --timeout 60
[ "$CODE" = "124" ] || fail "zero environment bound is off (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "zero environment bound has no no-start output: [$OUT]"
[ "$(grep -c '^30$' "$T/state/sleeps.txt")" = "2" ] || fail "zero environment bound reaches timeout after two sleeps: [$(cat "$T/state/sleeps.txt")]"
setup_missing_ci
GH_CI_NO_JOBS_AFTER=2 run_wait 7 --no-jobs-after 0 --timeout 60
[ "$CODE" = "124" ] || fail "explicit zero flag overrides environment bound (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "explicit zero flag has no no-start output: [$OUT]"
setup_missing_ci
GH_CI_NO_JOBS_AFTER=2 run_wait 7
[ "$CODE" = "4" ] || fail "environment bound exits 4 (got $CODE): [$OUT]"
grep -Fq 'after 2 min' <<<"$OUT" || fail "environment bound is reported: [$OUT]"
setup_missing_ci
GH_CI_NO_JOBS_AFTER=2 run_wait 7 --no-jobs-after 1
[ "$CODE" = "4" ] || fail "flag overrides environment bound (got $CODE): [$OUT]"
[ "$(grep -c '^30$' "$T/state/sleeps.txt")" = "2" ] || fail "one-minute flag sleeps twice: [$(cat "$T/state/sleeps.txt")]"
grep -Fq 'after 1 min' <<<"$OUT" || fail "flag override is reported: [$OUT]"
setup_missing_ci
GH_CI_NO_JOBS_AFTER=invalid run_wait 7 --no-jobs-after 1
[ "$CODE" = "4" ] || fail "flag overrides invalid environment bound (got $CODE): [$OUT]"

# The default is off, tested with a fake 30 s poll interval.
setup_missing_ci
run_wait 7 --timeout 60
[ "$CODE" = "124" ] || fail "default-off bound times out (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "default-off bound has no no-start output: [$OUT]"
! grep -q 'after 10 min' <<<"$OUT" || fail "default does not report a ten-minute bound: [$OUT]"
grep -Fq 'pending: ci' <<<"$OUT" || fail "default-off missing check remains pending at timeout: [$OUT]"
[ "$(grep -c '^30$' "$T/state/sleeps.txt")" = "2" ] || fail "60-second timeout sleeps twice: [$(wc -l <"$T/state/sleeps.txt")]"
# A timeout at the old ten-minute default distinguishes off from the former default bound.
setup_missing_ci
run_wait 7 --timeout 600
[ "$CODE" = "124" ] || fail "default-off bound reaches the ten-minute timeout (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "default-off bound has no no-start output at ten minutes: [$OUT]"
[ "$(grep -c '^30$' "$T/state/sleeps.txt")" = "20" ] || fail "ten-minute timeout sleeps twenty times: [$(wc -l <"$T/state/sleeps.txt")]"

# Polls just below the bound still time out; a poll just above it fires.
setup_missing_ci
export GH_CI_INTERVAL=59
run_wait 7 --no-jobs-after 1 --timeout 59
[ "$CODE" = "124" ] || fail "59 seconds is below a one-minute bound (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "below-bound poll does not report no-start: [$OUT]"
setup_missing_ci
export GH_CI_INTERVAL=7
run_wait 7 --no-jobs-after 1
[ "$CODE" = "4" ] || fail "63 seconds crosses a one-minute bound (got $CODE): [$OUT]"
[ "$(grep -c '^7$' "$T/state/sleeps.txt")" = "9" ] || fail "one-minute bound fires on the ninth 7 s poll: [$(cat "$T/state/sleeps.txt")]"
export GH_CI_INTERVAL=30

for bad_bound in abc '' -1; do
  setup_missing_ci
  run_wait 7 --no-jobs-after "$bad_bound"
  [ "$CODE" = "2" ] || fail "invalid no-jobs bound [$bad_bound] exits 2 (got $CODE): [$OUT]"
  grep -q '^usage: gh-ci' "$T/stderr.txt" || fail "invalid no-jobs bound prints usage: [$(cat "$T/stderr.txt")]"
done
setup_missing_ci
GH_CI_NO_JOBS_AFTER='' run_wait 7
[ "$CODE" = "2" ] || fail "empty environment bound exits 2 (got $CODE): [$OUT]"
grep -q '^usage: gh-ci' "$T/stderr.txt" || fail "empty environment bound prints usage: [$(cat "$T/stderr.txt")]"

# Missing lint exits 4, while a required ci check that exists and stays pending
# remains pending and reaches the ordinary timeout.
reset_state
set_heads "$A"; echo "$RULES_CI_LINT" >"$T/state/rules"
set_checks '[{"name":"ci","bucket":"pending"}]'
run_wait 7 --no-jobs-after 2
[ "$CODE" = "4" ] || fail "one missing required name exits 4 (got $CODE): [$OUT]"
grep -Fxq 'gh-ci: check lint has no check run after 2 min; it never started' <<<"$OUT" || fail "only missing lint named: [$OUT]"
! grep -q 'check ci has no check run' <<<"$OUT" || fail "present pending ci is not missing: [$OUT]"

reset_state
set_heads "$A"; echo "$RULES_CI" >"$T/state/rules"
set_checks '[{"name":"ci","bucket":"pending"}]'
run_wait 7 --no-jobs-after 2 --timeout 60
[ "$CODE" = "124" ] || fail "present pending check reaches timeout, not no-start (got $CODE): [$OUT]"
grep -q 'pending: ci' <<<"$OUT" || fail "present pending check stays named pending: [$OUT]"
[ "$(grep -c '^30$' "$T/state/sleeps.txt")" = "2" ] || fail "short timeout sleeps twice: [$(cat "$T/state/sleeps.txt")]"

setup_missing_ci
run_wait 7 --no-jobs-after 2 --timeout 60
[ "$CODE" = "124" ] || fail "short timeout wins before no-start bound (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "unreached bound does not report no-start: [$OUT]"

# DIRTY grace sleeps count toward the bound even though checks are not polled.
setup_missing_ci
set_merge DIRTY DIRTY DIRTY CLEAN
run_wait 7 --no-jobs-after 1
[ "$CODE" = "4" ] || fail "DIRTY grace time counts toward no-start (got $CODE): [$OUT]"
[ "$(grep -c '^5$' "$T/state/sleeps.txt")" = "3" ] || fail "three DIRTY grace polls sleep five seconds: [$(cat "$T/state/sleeps.txt")]"
[ "$(grep -c '^30$' "$T/state/sleeps.txt")" = "2" ] || fail "DIRTY grace time leaves two 30-second polls: [$(cat "$T/state/sleeps.txt")]"

# A new head restarts the bound at its first poll, after one prior interval.
setup_missing_ci
set_heads "$A" "$B"
run_wait 7 --no-jobs-after 2
[ "$CODE" = "4" ] || fail "head change eventually reaches no-start bound (got $CODE): [$OUT]"
[ "$(grep -c '^30$' "$T/state/sleeps.txt")" = "5" ] || fail "head change restarts the bound after one prior sleep: [$(cat "$T/state/sleeps.txt")]"

# A failed required check remains visible beside the missing check.
reset_state
set_heads "$A"; echo "$RULES_CI_LINT" >"$T/state/rules"
set_checks '[{"name":"lint","bucket":"fail"}]'
run_wait 7 --no-jobs-after 2
[ "$CODE" = "4" ] || fail "missing check with another failure exits 4 (got $CODE): [$OUT]"
grep -Fxq 'gh-ci: check ci has no check run after 2 min; it never started' <<<"$OUT" || fail "missing ci named beside failure: [$OUT]"
grep -Fxq 'failing: lint' <<<"$OUT" || fail "failed lint remains visible: [$OUT]"

# A failed check-runs call at the bound cannot make every required name look missing.
setup_missing_ci
set_checks '[]' '[]' '[]' '[]' FAIL
run_wait 7 --no-jobs-after 2 --timeout 180
[ "$CODE" = "124" ] || fail "failed check-runs call cannot trigger no-start (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "failed check-runs call has no missing-name output: [$OUT]"

# Drafts, --job and --run waits do not use the no-start bound.
setup_missing_ci
touch "$T/state/draft"
echo true >"$T/state/draft"
run_wait 7 --no-jobs-after 1 --timeout 90
[ "$CODE" = "124" ] || fail "draft empty checks do not trigger no-start (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "draft has no no-start output: [$OUT]"
setup_missing_ci
run_wait 7 --no-jobs-after 1 --job ci --timeout 90
[ "$CODE" = "124" ] || fail "job wait does not trigger no-start (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "job wait has no no-start output: [$OUT]"
setup_missing_ci
set_run 9 "$A" '{"status":"in_progress"}'
run_wait 7 --no-jobs-after 1 --run 9 --timeout 90
[ "$CODE" = "124" ] || fail "run wait does not trigger no-start (got $CODE): [$OUT]"
! grep -q 'never started' <<<"$OUT" || fail "run wait has no no-start output: [$OUT]"

# A required check that appears before the bound passes normally.
setup_missing_ci
set_checks '[]' '[]' '[{"name":"ci","bucket":"pass"}]'
run_wait 7 --no-jobs-after 2
[ "$CODE" = "0" ] || fail "check appearing before bound passes (got $CODE): [$OUT]"
grep -q 'CI: pass' <<<"$OUT" || fail "appearing check settles normally: [$OUT]"
[ "$(grep -c '^30$' "$T/state/sleeps.txt")" = "2" ] || fail "appearing check is read after two sleeps: [$(cat "$T/state/sleeps.txt")]"

# --- cases: cancelled jobs print elapsed time beside timeout-minutes (#1224)
# A cancelled job whose elapsed time reaches its timeout-minutes is labelled
# TIMEOUT with both numbers; one well under its bound is CANCELLED
# (external); when no bound matches, the elapsed time prints with no label.
set_timeout_fixtures() { # <run>: run info plus a 35-minute matrix workflow
  printf '%s' '{"head_sha":"abc123","path":".github/workflows/ci.yml"}' >"$T/state/run-info-$1.json"
  printf '%s\n' 'jobs:' '  test_linux:' '    name: Tests (${{ matrix.os }})' '    timeout-minutes: 35' >"$T/state/contents.txt"
}

# elapsed 40:00 against a 35-minute bound: TIMEOUT with both numbers
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"Tests (ubuntu-24.04)","conclusion":"cancelled","startedAt":"2026-11-05T12:40:00Z","completedAt":"2026-11-05T13:20:00Z"}]}'
set_timeout_fixtures 123
run_failures 123
[ "$CODE" = "0" ] || fail "cancel timeout digest exits 0 (got $CODE): [$OUT]"
grep -Fq "=== wf-123 / Tests (ubuntu-24.04): cancelled (elapsed 40:00, timeout-minutes 35: TIMEOUT)" <<<"$OUT" \
  || fail "timeout label with both numbers: [$OUT]"

# elapsed 3:00 against the same bound: CANCELLED (external)
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"Tests (ubuntu-24.04)","conclusion":"cancelled","startedAt":"2026-11-05T12:40:00Z","completedAt":"2026-11-05T12:43:00Z"}]}'
set_timeout_fixtures 123
run_failures 123
[ "$CODE" = "0" ] || fail "cancel external digest exits 0 (got $CODE): [$OUT]"
grep -Fq "=== wf-123 / Tests (ubuntu-24.04): cancelled (elapsed 3:00, timeout-minutes 35: CANCELLED (external))" <<<"$OUT" \
  || fail "external-cancel label with both numbers: [$OUT]"

# no bound matches the job: the elapsed time prints with no label
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"Tests (ubuntu-24.04)","conclusion":"cancelled","startedAt":"2026-11-05T12:40:00Z","completedAt":"2026-11-05T12:43:00Z"}]}'
printf '%s' '{"head_sha":"abc123","path":".github/workflows/ci.yml"}' >"$T/state/run-info-123.json"
printf '%s\n' 'jobs:' '  other_job:' '    timeout-minutes: 10' >"$T/state/contents.txt"
run_failures 123
[ "$CODE" = "0" ] || fail "cancel unknown-bound digest exits 0 (got $CODE): [$OUT]"
grep -Fq "=== wf-123 / Tests (ubuntu-24.04): cancelled (elapsed 3:00)" <<<"$OUT" \
  || fail "elapsed time with no bound: [$OUT]"
grep -q "TIMEOUT\|CANCELLED" <<<"$OUT" && fail "no label without a bound: [$OUT]"

# wait --run annotates its cancelled job the same way
reset_state
set_heads "$A"
set_run 570 "$A" '{"status":"completed","conclusion":"cancelled"}'
set_jobs 570 '{"jobs":[{"databaseId":111,"name":"Tests (ubuntu-24.04)","conclusion":"cancelled","startedAt":"2026-11-05T12:40:00Z","completedAt":"2026-11-05T13:20:00Z"}]}'
set_timeout_fixtures 570
run_wait 7 --run 570
[ "$CODE" = "1" ] || fail "run cancelled exits 1 (got $CODE): [$OUT]"
grep -Fq "failing: Tests (ubuntu-24.04) (elapsed 40:00, timeout-minutes 35: TIMEOUT)" <<<"$OUT" \
  || fail "run wait timeout label: [$OUT]"

# wait on the head annotates a cancelled required check from its run's jobs
reset_state
set_heads "$A"
echo '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"Tests (ubuntu-24.04)"}]}}]' >"$T/state/rules"
set_checks '[{"bucket":"cancel","name":"Tests (ubuntu-24.04)","workflow":"CI","event":"pull_request","link":"https://github.com/O/N/actions/runs/571/job/11"}]'
set_jobs 571 '{"jobs":[{"databaseId":11,"name":"Tests (ubuntu-24.04)","conclusion":"cancelled","startedAt":"2026-11-05T12:40:00Z","completedAt":"2026-11-05T13:20:00Z"}]}'
set_timeout_fixtures 571
run_wait 7
[ "$CODE" = "1" ] || fail "wait cancelled exits 1 (got $CODE): [$OUT]"
grep -Fq "failing: Tests (ubuntu-24.04) (elapsed 40:00, timeout-minutes 35: TIMEOUT)" <<<"$OUT" \
  || fail "wait timeout label: [$OUT]"

# --- fix round 1 (#1224, PR #1238): unknown and ambiguous bounds print the elapsed time only
# An expression timeout-minutes is an unknown bound: a cancel past 35 minutes
# prints the elapsed time with no label, not CANCELLED (external) off the 360 default.
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"Tests (ubuntu-24.04)","conclusion":"cancelled","startedAt":"2026-11-05T12:40:00Z","completedAt":"2026-11-05T13:20:00Z"}]}'
printf '%s' '{"head_sha":"abc123","path":".github/workflows/ci.yml"}' >"$T/state/run-info-123.json"
printf '%s\n' 'jobs:' '  test_linux:' '    name: Tests (${{ matrix.runner }})' "    timeout-minutes: \${{ matrix.runner == 'macos-26' && 62 || 30 }}" >"$T/state/contents.txt"
run_failures 123
[ "$CODE" = "0" ] || fail "expression timeout digest exits 0 (got $CODE): [$OUT]"
grep -Fq "=== wf-123 / Tests (ubuntu-24.04): cancelled (elapsed 40:00)" <<<"$OUT" \
  || fail "expression timeout prints the elapsed time: [$OUT]"
grep -q "TIMEOUT\|CANCELLED" <<<"$OUT" && fail "expression timeout prints no label: [$OUT]"

# Two jobs sharing one name template with different bounds disagree: the
# cancelled job prints the elapsed time with no label.
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"Tests (ubuntu-24.04)","conclusion":"cancelled","startedAt":"2026-11-05T12:40:00Z","completedAt":"2026-11-05T13:20:00Z"}]}'
printf '%s' '{"head_sha":"abc123","path":".github/workflows/ci.yml"}' >"$T/state/run-info-123.json"
printf '%s\n' 'jobs:' '  test_linux:' '    name: Tests (${{ matrix.runner }})' '    timeout-minutes: 35' '  test:' '    name: Tests (${{ matrix.runner }})' '    timeout-minutes: 30' >"$T/state/contents.txt"
run_failures 123
[ "$CODE" = "0" ] || fail "disagreeing bounds digest exits 0 (got $CODE): [$OUT]"
grep -Fq "=== wf-123 / Tests (ubuntu-24.04): cancelled (elapsed 40:00)" <<<"$OUT" \
  || fail "disagreeing bounds print the elapsed time: [$OUT]"
grep -q "TIMEOUT\|CANCELLED" <<<"$OUT" && fail "disagreeing bounds print no label: [$OUT]"

# Two jobs sharing one name template with the same bound still print the label.
reset_state
set_jobs 123 '{"jobs":[{"databaseId":111,"name":"Tests (ubuntu-24.04)","conclusion":"cancelled","startedAt":"2026-11-05T12:40:00Z","completedAt":"2026-11-05T13:20:00Z"}]}'
printf '%s' '{"head_sha":"abc123","path":".github/workflows/ci.yml"}' >"$T/state/run-info-123.json"
printf '%s\n' 'jobs:' '  test_linux:' '    name: Tests (${{ matrix.runner }})' '    timeout-minutes: 35' '  test_macos:' '    name: Tests (${{ matrix.runner }})' '    timeout-minutes: 35' >"$T/state/contents.txt"
run_failures 123
[ "$CODE" = "0" ] || fail "agreeing bounds digest exits 0 (got $CODE): [$OUT]"
grep -Fq "=== wf-123 / Tests (ubuntu-24.04): cancelled (elapsed 40:00, timeout-minutes 35: TIMEOUT)" <<<"$OUT" \
  || fail "agreeing bounds keep the timeout label: [$OUT]"

# --- cases: rate limits. A call that fails on a rate limit sleeps until the
# --- reset (read from the free rate_limit endpoint) plus 0-120 s of jitter,
# --- then retries once; the wait never reads that as red.
export GH_CI_INTERVAL=7
unset GH_CALL_TEST_JITTER
RL_PRIMARY="gh: API rate limit exceeded for user ID 1. (HTTP 403)"
for i in 1 2 3; do
  reset_state
  set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"
  reset_at=$(( $(date +%s) + 300 ))
  echo "$reset_at" >"$T/state/rate-reset"
  echo "$RL_PRIMARY" >"$T/state/rate-limited"
  t0=$(date +%s); run_wait 7; t1=$(date +%s)
  [ "$CODE" = "0" ] || fail "rate-limited read then green exits 0, not red (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
  [ "$(wc -l <"$T/state/sleeps.txt" | tr -d ' ')" = 1 ] || fail "primary limit sleeps once: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"
  d=$(cat "$T/state/sleeps.txt")
  if [ "$((t1 + d))" -lt "$reset_at" ] || [ "$((t0 + d))" -gt "$((reset_at + 120))" ]; then
    fail "primary backoff ends in [reset, reset+120]: slept $d, reset in $((reset_at - t0))s"
  fi
  grep -q '^gh api rate_limit' "$T/state/gh-args.txt" || fail "primary backoff reads rate_limit: [$(cat "$T/state/gh-args.txt")]"
  grep -q 'gh-ci: GitHub API rate limit (core limit resets at [0-9:]*Z); waiting [0-9]*s for the reset' "$T/stderr.txt" \
    || fail "primary backoff says it waits for the reset: [$(cat "$T/stderr.txt")]"
done

# the jitter hook: 0 sleeps to the reset exactly, a large value clamps to 120
for j in 0 999; do
  reset_state
  set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"
  reset_at=$(( $(date +%s) + 300 ))
  echo "$reset_at" >"$T/state/rate-reset"
  echo "$RL_PRIMARY" >"$T/state/rate-limited"
  export GH_CALL_TEST_JITTER=$j
  t0=$(date +%s); run_wait 7; t1=$(date +%s)
  unset GH_CALL_TEST_JITTER
  [ "$CODE" = "0" ] || fail "jitter $j: exits 0 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
  d=$(cat "$T/state/sleeps.txt")
  add=$j; [ "$add" -le 120 ] || add=120
  if [ "$((t1 + d))" -lt "$((reset_at + add))" ] || [ "$((t0 + d))" -gt "$((reset_at + add))" ]; then
    fail "jitter $j: sleeps to reset+$add: slept $d, reset in $((reset_at - t0))s"
  fi
done

# a secondary limit honours Retry-After, else waits 60 s; both plus the jitter
reset_state
set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"
echo "gh: You have exceeded a secondary rate limit. Retry-After: 45 (HTTP 403)" >"$T/state/rate-limited"
export GH_CALL_TEST_JITTER=7; run_wait 7; unset GH_CALL_TEST_JITTER
[ "$CODE" = "0" ] || fail "secondary limit then green exits 0 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
[ "$(cat "$T/state/sleeps.txt")" = 52 ] || fail "secondary limit sleeps Retry-After plus jitter: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"
! grep -q '^gh api rate_limit' "$T/state/gh-args.txt" || fail "secondary limit reads no rate_limit"
reset_state
set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"
echo "gh: You have exceeded a secondary rate limit. (HTTP 403)" >"$T/state/rate-limited"
export GH_CALL_TEST_JITTER=0; run_wait 7; unset GH_CALL_TEST_JITTER
[ "$(cat "$T/state/sleeps.txt")" = 60 ] || fail "secondary limit without Retry-After sleeps 60: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"

# the backoff counts against --timeout: a reset an hour away with a 100 s
# timeout sleeps 100 s in all, then times out with 124 (never red)
reset_state
set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"
echo "$(( $(date +%s) + 3600 ))" >"$T/state/rate-reset"
for i in $(seq 1 20); do echo "$RL_PRIMARY"; done >"$T/state/rate-limited"
run_wait 7 --timeout 100
[ "$CODE" = "124" ] || fail "backoff past the timeout exits 124 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
total=$(awk '{s += $1} END {print s + 0}' "$T/state/sleeps.txt")
[ "$total" = 100 ] || fail "backoff and polls sleep the 100 s timeout in all: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"
grep -q 'cut short by the timeout' "$T/stderr.txt" || fail "a cut-short backoff says so: [$(cat "$T/stderr.txt")]"

# the same in a --run wait
reset_state
set_run 55 "$A" '{"status":"in_progress","conclusion":""}'
echo "$(( $(date +%s) + 3600 ))" >"$T/state/rate-reset"
rm -f "$T/state/rate-limited"
gh_rl_run() { # a run view that is rate-limited every time
  if [ "$1" = run ] && [ "${2:-}" = view ]; then echo "$RL_PRIMARY" >&2; exit 1; fi
  if [ "$1" = api ] && [ "${2:-}" = rate_limit ]; then cat "$T/state/rate-reset"; exit 0; fi
  exit 2
}
# shellcheck disable=SC2329 # gh is exported to gh-ci
OUT="$(gh() { gh_rl_run "$@"; }; export -f gh gh_rl_run; export RL_PRIMARY; bash "$GHCI" wait --run 55 --timeout 50 2>"$T/stderr.txt")"; CODE=$?
[ "$CODE" = "124" ] || fail "--run backoff past the timeout exits 124 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
[ "$(cat "$T/state/sleeps.txt")" = 50 ] || fail "--run backoff sleeps the 50 s timeout: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"

# one-shot subcommands have no timeout: on a rate limit they fail fast with 6,
# one stderr line naming the limit and its reset time in UTC, and no sleep
for sub in snapshot verdict failures; do
  reset_state
  set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"
  reset_at=$(( $(date +%s) + 1800 ))
  echo "$reset_at" >"$T/state/rate-reset"
  utc=$(date -u -r "$reset_at" '+%H:%M:%SZ' 2>/dev/null || date -u -d "@$reset_at" '+%H:%M:%SZ')
  for i in $(seq 1 5); do echo "$RL_PRIMARY"; done >"$T/state/rate-limited"
  case "$sub" in
    snapshot) args=(snapshot 7);;
    verdict) args=(verdict main);;
    failures) args=(failures --pr 7);;
  esac
  OUT="$(bash "$GHCI" "${args[@]}" 2>"$T/stderr.txt")"; CODE=$?
  [ "$CODE" = 6 ] || fail "$sub: a rate limit exits 6 (got $CODE): [$OUT] [$(cat "$T/stderr.txt")]"
  [ ! -e "$T/state/sleeps.txt" ] || fail "$sub: a rate limit never sleeps: [$(tr '\n' ' ' <"$T/state/sleeps.txt")]"
  [ "$(grep -c '^gh-ci: GitHub API rate limit' "$T/stderr.txt")" = 1 ] || fail "$sub: one rate-limit line: [$(cat "$T/stderr.txt")]"
  grep -q "^gh-ci: GitHub API rate limit (core limit resets at $utc); not waiting" "$T/stderr.txt" \
    || fail "$sub: the line names the limit and its reset in UTC: [$(cat "$T/stderr.txt")]"
  [ "$(grep -c '^gh api repos/' "$T/state/gh-args.txt")" = 1 ] || fail "$sub: stops after the rate-limited call: [$(cat "$T/state/gh-args.txt")]"
  ! grep -q '^head: \|^CI: \|^RED\|^GREEN\|^NOT' <<<"$OUT" || fail "$sub: prints no verdict on a rate limit: [$OUT]"
done


# an error that is no rate limit never backs off (covered too by the failed
# head read case above: it sleeps the interval once)
reset_state
set_heads FAIL "$A"; set_checks '[{"bucket":"pass","name":"ci"}]'
run_wait 7
! grep -q 'rate limit' "$T/stderr.txt" || fail "a network error is no rate limit: [$(cat "$T/stderr.txt")]"
! grep -q 'rate_limit' "$T/state/gh-args.txt" || fail "a network error reads no rate_limit"

# --- cases: the gh call log. One line per call: UTC time, tool, PR, and the
# --- subcommand with its endpoint (no query string, no flag values).
reset_state
set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"
run_wait 7
LOG="$HOME/.cache/agents/gh-calls.log"
[ -s "$LOG" ] || fail "wait writes the call log"
[ "$(wc -l <"$LOG" | tr -d ' ')" = "$(grep -c '^gh ' "$T/state/gh-args.txt")" ] \
  || fail "one log line per gh call: [$(cat "$LOG")] [$(cat "$T/state/gh-args.txt")]"
grep -qxE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z	gh-ci	pr=7	api repos/O/N/pulls/7' "$LOG" \
  || fail "log line format: [$(cat "$LOG")]"
grep -qxE '.*	gh-ci	pr=7	api repos/O/N/commits/'"$A"'/check-runs' "$LOG" || fail "log drops the query string: [$(cat "$LOG")]"
! grep -qE 'jq|head\.sha|per_page|\?' "$LOG" || fail "log holds no flag values: [$(cat "$LOG")]"
awk -F'\t' 'NF != 4 {exit 1}' "$LOG" || fail "every log line has four tab fields: [$(cat "$LOG")]"

# the log rotates at 5 MB to one .1 file
reset_state
set_heads "$A"; set_checks "$PASS"; echo "$RULES_CI" >"$T/state/rules"
mkdir -p "$HOME/.cache/agents"
head -c 5242880 /dev/zero | tr '\0' 'x' >"$LOG"
echo old >"$LOG.1"
run_wait 7
[ "$(wc -c <"$LOG.1" | tr -d ' ')" = 5242880 ] || fail "a full log moves to .1, replacing the old one"
[ "$(wc -c <"$LOG" | tr -d ' ')" -lt 4096 ] || fail "the log starts over after rotating"
[ ! -e "$LOG.2" ] || fail "only one rotated file is kept"
rm -f "$LOG" "$LOG.1"


export GH_CI_INTERVAL=7
unset GH_CI_NO_JOBS_AFTER
echo "gh-ci: all cases passed"
