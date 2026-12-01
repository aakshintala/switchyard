#!/usr/bin/env bash
# Tests for bin/fence-grant. Exits non-zero on the first failed case.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FG="${FG:-$SCRIPT_DIR/../bin/fence-grant}"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-fence-grant.XXXXXX")"
# fence-grant names the running host from `uname -s`; its grant calls pin it to
# the Mac so the suite reads the same on CI's Linux runner. A case sets
# TEST_UNAME to differ. The pin stays off the file-wide PATH: lanecheck and the
# other tools here pick their date/stat and local-box branches from uname.
mkdir -p "$T/uname-pin"
cat >"$T/uname-pin/uname" <<'UNAME_PIN_STUB'
#!/usr/bin/env bash
[ "${1:-}" != -s ] || { printf '%s\n' "${TEST_UNAME:-Darwin}"; exit 0; }
exec /usr/bin/uname "$@"
UNAME_PIN_STUB
chmod +x "$T/uname-pin/uname"
UNAME_PIN="$T/uname-pin"
ORIGINAL_PATH=$PATH
export T
PI_PID=""
cleanup() {
  if [ -n "$PI_PID" ]; then kill "$PI_PID" 2>/dev/null || true; fi
  rm -rf "$T"
}
trap cleanup EXIT
mkdir -p "$T/home" "$T/tmp" "$T/run" "$T/stubs" "$T/blobs" "$T/pr"
export HOME="$T/home" TMPDIR="$T/tmp" FW_RUN="$T/run" FW_GH="$T/stubs/gh" FW_CLAUDE="$T/stubs/claude" FW_SSH="$T/stubs/ssh" FW_DELEGATE="$T/stubs/delegate" FW_BOX_HOST=stub-box
unset FW_OWNER_ASK
mkdir -p "$HOME/.local/bin/cards"
export FW_TREE_CACHE="$T/tree-cache"
# The Mac delegate probe reads the writer dir under the cache root; keep it
# off the real user cache and any inherited override.
export XDG_CACHE_HOME="$T/cache"
export FENCE_GRANT_CACHE_DIR="$T/fence-grant-cache"
unset DELEGATE_JOBS_DIR
export GH_TREE="$T/tree.json" GH_PRLIST='[]' CLAUDE_JSON='[]' SSH_OUT

cat >"$FW_GH" <<'GH_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$T/gh.log"
case "$1" in
  api)
    case "$2" in
      rate_limit)
        [ "${GH_RATE_LIMIT_FAIL:-0}" != 1 ] || { echo 'rate limit stub failure' >&2; exit 1; }
        [ "${GH_RATE_LIMIT_BAD:-0}" != 1 ] || { printf 'not two integers\n'; exit 0; }
        printf '%s %s\n' "${GH_RATE_REMAINING:-4000}" "${GH_RATE_RESET:-0}"
        ;;
      --paginate)
        case "${3:-}" in
          repos/*/pulls/*/files\?per_page=100)
            api_pr="${3#*/pulls/}"
            api_pr="${api_pr%%/*}"
            [ -f "$T/pr/$api_pr.files.json" ] || { echo "missing PR files fixture for $api_pr" >&2; exit 1; }
            has_query=0
            for arg in "$@"; do [ "$arg" != "-q" ] || has_query=1; done
            if [ "$has_query" = 1 ]; then jq -r '.[].filename' "$T/pr/$api_pr.files.json"; else cat "$T/pr/$api_pr.files.json"; fi
            ;;
          *) echo "stub gh: unexpected: $*" >&2; exit 99;;
        esac
        ;;
      graphql)
        [ "${GH_TICKET_FAIL:-0}" != 1 ] || { echo 'ticket state stub failure' >&2; exit 1; }
        [ "${GH_TICKET_BAD:-0}" != 1 ] || { printf 'not graphql json'; exit 0; }
        [ "${GH_TICKET_MISSING:-0}" != 1 ] || { printf '{"data":{"repository":{}}}'; exit 0; }
        query=""
        while [ "$#" -gt 0 ]; do
          case "$1" in
            -f|-F) case "${2:-}" in query=*) query="${2#query=}";; esac; shift 2;;
            *) shift;;
          esac
        done
        python3 -c 'import json,re,sys
query, configured, omitted = sys.argv[1:]
states = {}
for item in configured.split(","):
  if ":" in item:
    number, state = item.split(":", 1)
    states[number] = state
omit = set(omitted.split(","))
result = {}
for alias, number in re.findall(r"(\w+):\s*issueOrPullRequest\(number:\s*(\d+)\)", query):
  if number not in omit:
    result[alias] = {"state": states.get(number, "OPEN")}
print(json.dumps({"data": {"repository": result}}))' "$query" "${GH_TICKET_STATES:-}" "${GH_TICKET_OMIT:-}"
        ;;
      repos/*/issues/*/comments\?per_page=100)
        cat "$T/self-grant-plan.md"
        ;;
      repos/*/compare/*)
        compare_ref="${2##*/compare/}"
        compare_sha="${compare_ref##*...}"
        pr_list=${GH_PRLIST_JSON:-$GH_PRLIST}
        compare_pr=$(printf '%s' "$pr_list" | jq -r --arg sha "$compare_sha" '.[] | select(.headRefOid == $sha) | .number' | head -n 1)
        [ -n "$compare_pr" ] && [ -f "$T/pr/$compare_pr.diff" ] || { echo "missing compare fixture for $compare_sha" >&2; exit 1; }
        [ "${GH_COMPARE_FAIL_SHA:-}" != "$compare_sha" ] || { echo 'compare unavailable' >&2; exit 1; }
        [ "${GH_DIFF_406_PR:-}" != "$compare_pr" ] || { echo 'HTTP 406: compare diff exceeds the maximum size' >&2; exit 1; }
        [ "${GH_COMPARE_MISMATCH_SHA:-}" != "$compare_sha" ] || exit 0
        case " $* " in *' application/vnd.github.diff '*) cat "$T/pr/$compare_pr.diff";; *) echo "stub gh: compare requires diff media type: $*" >&2; exit 99;; esac
        ;;
      repos/*/commits/main)
        [ "${GH_SHA_FAIL:-0}" = 1 ] && { echo "${GH_SHA_ERROR:-sha stub failure}" >&2; exit 1; }
        printf '%s\n' "$GH_TREE_SHA"
        ;;
      repos/*/git/trees/*\?recursive=1)
        [ "${GH_TREE_FAIL:-0}" = 1 ] && { printf 'partial tree'; echo "${GH_TREE_ERROR:-tree stub failure}" >&2; exit 1; }
        [ -n "${GH_TREE_JSON:-}" ] && { printf '%s' "$GH_TREE_JSON"; exit 0; }
        cat "$GH_TREE"
        ;;
      repos/*/contents/*\?ref=main)
        [ "${GH_BLOB_FAIL:-0}" = 1 ] && { echo 'blob stub failure' >&2; exit 1; }
        path="${2#*/contents/}"
        path="${path%\?ref=main}"
        [ -f "$T/blobs/$path" ] || { echo "missing blob: $path" >&2; exit 1; }
        cat "$T/blobs/$path"
        ;;
      *) echo "stub gh: unexpected: $*" >&2; exit 99;;
    esac
    ;;
  pr)
    case "$2" in
      list)
        [ "${GH_PRLIST_FAIL:-0}" != 1 ] || { echo 'pr list stub failure' >&2; exit 1; }
        pr_state=open pr_filter=""
        shift 2
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --state) pr_state="$2"; shift 2;;
            --jq) pr_filter="$2"; shift 2;;
            *) shift;;
          esac
        done
        if [ "$pr_state" = merged ]; then pr_list=${GH_MERGED_PRLIST:-[]}
        elif [ -n "${GH_PRLIST_JSON:-}" ]; then pr_list=$GH_PRLIST_JSON
        else pr_list=$GH_PRLIST; fi
        if [ -n "$pr_filter" ]; then printf '%s' "$pr_list" | jq -r "$pr_filter"; else printf '%s' "$pr_list"; fi
        ;;
      diff)
        pr="$3"
        [ "${GH_DIFF_406_PR:-}" != "$pr" ] || { echo 'HTTP 406: the diff exceeded the maximum number of files (300)' >&2; exit 1; }
        case " $* " in
          *' --name-only '*)
            [ "${GH_DIFFN_FAIL:-}" != "$pr" ] || { echo 'pr names stub failure' >&2; exit 1; }
            [ -f "$T/pr/$pr.names" ] && cat "$T/pr/$pr.names"
            ;;
          *' --allow-escape-sequences '*)
            [ "${GH_DIFF_FAIL:-}" != "$pr" ] || { echo 'pr diff stub failure' >&2; exit 1; }
            [ -f "$T/pr/$pr.diff" ] && cat "$T/pr/$pr.diff"
            ;;
          *) echo "stub gh: unexpected: $*" >&2; exit 99;;
        esac
        ;;
      *) echo "stub gh: unexpected: $*" >&2; exit 99;;
    esac
    ;;
  issue) printf '%s\n' '{"labels":[]}' ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 99;;
esac
GH_STUB

cat >"$FW_CLAUDE" <<'CLAUDE_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$T/claude.log"
if [ "${CLAUDE_FAIL:-0}" = 1 ]; then
  [ "${CLAUDE_FAIL_WITH_OUTPUT:-0}" != 1 ] || printf '%s' "${CLAUDE_JSON:-[]}"
  echo 'claude stub failure' >&2
  exit 1
fi
if [ "${CLAUDE_NONBLOCKING:-0}" = 1 ]; then
  python3 -c 'import fcntl,os
flags = fcntl.fcntl(1, fcntl.F_GETFL)
fcntl.fcntl(1, fcntl.F_SETFL, flags | os.O_NONBLOCK)
os.write(1, b"[]")'
  exit $?
fi
printf '%s' "${CLAUDE_JSON:-[]}"
CLAUDE_STUB

cat >"$FW_DELEGATE" <<'DELEGATE_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$T/delegate.log"
[ "$*" = 'session list --json' ] || { echo "stub delegate: unexpected: $*" >&2; exit 99; }
[ "${MAC_DELEGATE_FAIL:-0}" != 1 ] || { echo 'delegate stub failure' >&2; exit 1; }
printf '%s' "${MAC_DSESS_JSON:-}"
DELEGATE_STUB
cat >"$FW_SSH" <<'SSH_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$T/ssh.log"
case "${2:-}" in
  'cat > '*)
    dest=${2#cat > }
    case "$dest" in *' && mv '*) dest=${dest%%' && mv '*};; esac
    mkdir -p "$(dirname "$dest")"
    sh -c "$2"
    exit $?
    ;;
esac
[ "${SSH_FAIL:-0}" != 1 ] || { echo 'ssh stub failure' >&2; exit 255; }
[ -z "${SSH_STDERR:-}" ] || printf '%s\n' "$SSH_STDERR" >&2
if [ "${SSH_BLOCK_STDIN:-0}" = 1 ]; then
  cat >/dev/null
  printf '%s\n' "$BOX_PROBE_OUTPUT"
elif [ "${SSH_EXEC:-0}" = 1 ]; then
  sh -c "$2" | python3 "$T/slow-box-reader.py"
elif [ -n "${SSH_OUT:-}" ]; then printf '%s\n' "$SSH_OUT"; elif [[ "${2:-}" == *FWSEC=UPTIME* ]]; then
  printf '%s\n' '' 'FWSEC=UPTIME' '' 'FWSEC=AGENTS' '[]' '' 'FWSEC=DELEGATE' DELEGATEOK '' 'FWSEC=DSESS'
  if [ "${DSESS_NO_NEWLINE:-0}" = 1 ]; then printf '%s' "$DSESS_JSON"; else printf '%s\n' "$DSESS_JSON"; fi
  case "${2:-}" in
    *'&& echo DSESSJSONOK'*) [ "${DSESS_FULL_FAIL:-0}" != 1 ] && printf '%s\n' DSESSJSONOK;;
    *) printf '%s\n' DSESSJSONOK;;
  esac
  printf '%s\n' '' 'FWSEC=PILANES' PILANESOK '' 'FWSEC=END'
else
  printf '%s\n' "${DSESS_RETRY_JSON:-$DSESS_JSON}"
  [ "${DSESS_RETRY_FAIL:-0}" != 1 ] || exit 1
  printf '%s\n' DSESSJSONOK
fi
SSH_STUB
cat >"$T/slow-box-reader.py" <<'SLOW_BOX_READER'
import os
import time

time.sleep(0.25)
while True:
    block = os.read(0, 4096)
    if not block:
        break
    written = 0
    while written < len(block):
        written += os.write(1, block[written:])
    time.sleep(0.01)
SLOW_BOX_READER
cat >"$HOME/.local/bin/owner-ask" <<'OWNER_ASK_STUB'
#!/usr/bin/env bash
[ "${1:-}" = list ] || exit 2
printf 'handoff-77 flywheel Review PR #4170\n'
OWNER_ASK_STUB
printf '{"id":"handoff-77","title":"Review PR #4170","context":"Please merge PR #4170 after review."}\n' >"$HOME/.local/bin/cards/handoff-77.json"
chmod +x "$HOME/.local/bin/owner-ask"

cat >"$T/stubs/file-claim" <<'FC_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$T/file-claim.log"
case "$1" in
  reap)
    [ "${FILE_CLAIM_REAP_FAIL:-0}" != 1 ] || { echo 'stub file-claim reap: boom' >&2; exit 2; }
    exit 0
    ;;
  list)
    lane=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --lane) lane="$2"; shift 2;;
        *) shift;;
      esac
    done
    [ "${FILE_CLAIM_LIST_FAIL:-0}" != 1 ] || { echo 'stub file-claim list: boom' >&2; exit 2; }
    [ "${FILE_CLAIM_LIST_BAD:-0}" != 1 ] || { echo 'not a claims row'; exit 0; }
    if [ -f "$T/file-claim-claims" ]; then rows=$(cat "$T/file-claim-claims"); else rows=${FILE_CLAIM_LIST:-}; fi
    if [ -n "$lane" ]; then printf '%s' "$rows" | awk -F '\t' -v lane="$lane" '$2 == lane'; else printf '%s' "$rows"; fi
    exit 0
    ;;
  claim)
    original=("$@"); lane=""; kind="plan"; after=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --lane) lane="$2"; shift 2;;
        --grant) kind="grant"; shift;;
        --plan) kind="plan"; shift;;
        --ranges) echo 'usage: file-claim claim' >&2; exit 2;;
        --) after=1; shift; break;;
        *) shift;;
      esac
    done
    if [ "$after" = 1 ] && { [ "${FILE_CLAIM_MODE:-ok}" = ok ] || [ "${FILE_CLAIM_MODE:-ok}" = overlap ]; }; then
      for p in "$@"; do
        printf '%s\t%s\t%s\t0\tt:stub\t\n' "$p" "$lane" "$kind" >>"$T/file-claim-claims"
      done
    fi
    ;;
esac
case "${FILE_CLAIM_MODE:-ok}" in
  ok) exit 0;;
  overlap)
    after=0
    for a in "${original[@]}"; do
      case "$a" in --) after=1; continue;; esac
      if [ "$after" = 1 ]; then
        echo "OVERLAP $a lane:fiber-66"
        echo "GRANT $a new"
      fi
    done
    echo 'file-claim: 1 granted, 0 refused'
    exit 0;;
  cap)
    [ "${#original[@]}" -gt 0 ] || exit 0
    after=0
    for a in "${original[@]}"; do
      case "$a" in --) after=1; continue;; esac
      if [ "$after" = 1 ]; then echo "REFUSE $a cap"; fi
    done
    echo 'file-claim: no claims recorded; 1 refused, 0 unclaimed because the batch was refused'
    exit 1;;
  overlap-cap)
    after=0
    for a in "${original[@]}"; do
      case "$a" in --) after=1; continue;; esac
      if [ "$after" = 1 ]; then
        echo "OVERLAP $a lane:fiber-66"
        echo "REFUSE $a cap"
      fi
    done
    echo 'file-claim: no claims recorded; 1 refused, 0 unclaimed because the batch was refused'
    exit 1;;
  refuse)
    n=0; u=0; after=0
    for a in "${original[@]}"; do
      if [ "$after" = "1" ]; then
        if [ "$n" = 0 ]; then echo "REFUSE $a lane:fiber-77"; n=$((n + 1))
        else echo "UNCLAIMED $a batch-refused"; u=$((u + 1)); fi
      fi
      case "$a" in --) after=1;; esac
    done
    echo "file-claim: no claims recorded; $n refused, $u unclaimed because the batch was refused"
    exit 1;;
  error)
    echo 'stub file-claim: boom' >&2
    exit 2;;
esac
FC_STUB
chmod +x "$FW_GH" "$FW_CLAUDE" "$FW_SSH" "$FW_DELEGATE" "$T/stubs/file-claim"

reset_case() {
  rm -rf "$FW_RUN" "$T/blobs" "$T/pr" "$T/delegate-jobs" "$TMPDIR/delegate-jobs" "$XDG_CACHE_HOME" "$FENCE_GRANT_CACHE_DIR"
  mkdir -p "$FW_RUN" "$T/blobs" "$T/pr" "$T/delegate-jobs" "$TMPDIR/delegate-jobs" "$FW_TREE_CACHE" "$FENCE_GRANT_CACHE_DIR"
  : >"$FW_RUN/roster"
  DSESS_JSON='{"ok":true,"sessions":[]}'
  DSESS_RETRY_JSON='' DSESS_RETRY_FAIL=0 DSESS_FULL_FAIL=0 DSESS_NO_NEWLINE=0 SSH_BLOCK_STDIN=0 SSH_EXEC=0 CLAUDE_NONBLOCKING=0
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}' MAC_DELEGATE_FAIL=0
  export DSESS_JSON DSESS_RETRY_JSON DSESS_RETRY_FAIL DSESS_FULL_FAIL DSESS_NO_NEWLINE SSH_BLOCK_STDIN SSH_EXEC CLAUDE_NONBLOCKING MAC_DSESS_JSON MAC_DELEGATE_FAIL
  PATH=$ORIGINAL_PATH
  export PATH
  : >"$T/gh.log"
  : >"$T/claude.log"
  : >"$T/ssh.log"
  : >"$T/delegate.log"
  rm -f "$T/file-claim-claims"
  cat >"$GH_TREE" <<'TREE'
{"truncated":false,"tree":[
{"type":"blob","path":"docs/tui.md"},
{"type":"blob","path":"docs/events.md"},
{"type":"blob","path":"main_journeys.rs"},
{"type":"blob","path":"crates/tui/src/turn/group.rs"},
{"type":"blob","path":"crates/tui/src/turn/group_tests.rs"},
{"type":"blob","path":"crates/extensions/src/process/tests.rs"},
{"type":"blob","path":"crates/extensions/src/process_tests.rs"},
{"type":"blob","path":"crates/a/tests.rs"},
{"type":"blob","path":"crates/b/tests.rs"},
{"type":"blob","path":"crates/c/tests.rs"},
{"type":"blob","path":"crates/d/tests.rs"},
{"type":"blob","path":"crates/e/tests.rs"},
{"type":"blob","path":"crates/f/tests.rs"},
{"type":"blob","path":"bin/job-record"},
{"type":"blob","path":"src/new_dir/keep.rs"}
]}
TREE
  GH_TREE_SHA=aaaaaaaa GH_SHA_FAIL=0 GH_SHA_ERROR= GH_TREE_ERROR=
  export GH_TREE_SHA GH_SHA_FAIL GH_SHA_ERROR GH_TREE_ERROR
  GH_TREE_FAIL=0 GH_BLOB_FAIL=0 GH_PRLIST_FAIL=0 GH_DIFFN_FAIL= GH_DIFF_FAIL= GH_DIFF_406_PR=
  GH_COMPARE_FAIL_SHA= GH_COMPARE_MISMATCH_SHA= GH_TREE_JSON= GH_PRLIST_JSON= GH_PRLIST='[]' CLAUDE_FAIL=0 CLAUDE_FAIL_WITH_OUTPUT=0 CLAUDE_JSON='[]' SSH_FAIL=0 SSH_OUT= SSH_STDERR=
  export GH_TREE_FAIL GH_BLOB_FAIL GH_PRLIST_FAIL GH_DIFFN_FAIL GH_DIFF_FAIL GH_DIFF_406_PR GH_COMPARE_FAIL_SHA GH_COMPARE_MISMATCH_SHA GH_TREE_JSON GH_PRLIST_JSON GH_PRLIST CLAUDE_FAIL CLAUDE_FAIL_WITH_OUTPUT CLAUDE_JSON SSH_FAIL SSH_OUT SSH_STDERR
  GH_TICKET_STATES= GH_TICKET_FAIL=0 GH_TICKET_BAD=0 GH_TICKET_MISSING=0 GH_TICKET_OMIT=
  export GH_TICKET_STATES GH_TICKET_FAIL GH_TICKET_BAD GH_TICKET_MISSING GH_TICKET_OMIT
  FW_DELEGATE_DIR="$T/delegate-jobs"
  export FW_DELEGATE_DIR
  FILE_CLAIM_MODE=ok FILE_CLAIM_LIST_FAIL=0 FILE_CLAIM_LIST_BAD=0 FILE_CLAIM_LIST=
  export FILE_CLAIM_MODE FILE_CLAIM_LIST_FAIL FILE_CLAIM_LIST_BAD FILE_CLAIM_LIST
  FW_FILE_CLAIM="$T/stubs/file-claim"
  export FW_FILE_CLAIM
  : >"$T/file-claim.log"
}

# Writes one delegate registry record: name, status, supervisor pid, worktree.
# The real registry writes one line of JSON whose first key is the status.
write_delegate_job() {
  _delegate_dir=${FW_DELEGATE_DIR:-${TMPDIR:-/tmp}/delegate-jobs}
  mkdir -p "$_delegate_dir"
  printf '{"status":"%s","result":null,"supervisorPid":%s,"resume":{"cwd":"%s"}}\n' \
    "$2" "$3" "$4" >"$_delegate_dir/$1.json"
}

run_fg() {
  local add_host=1 arg
  [ "$#" -gt 0 ] || add_host=0
  [ "${1:-}" != --require ] || add_host=0
  for arg in "$@"; do
    case "$arg" in --host|--host=*) add_host=0;; esac
  done
  if [ "$add_host" -eq 1 ]; then
    PATH="$UNAME_PIN:$PATH" bash "$FG" "$@" --host mac >"$T/out" 2>"$T/err"
  else
    PATH="$UNAME_PIN:$PATH" bash "$FG" "$@" >"$T/out" 2>"$T/err"
  fi
  RC=$?
}

assert_rc() {
  [ "$RC" = "$1" ] || fail "$2: exit $RC, want $1; stdout=$(cat "$T/out"); stderr=$(cat "$T/err")"
}

assert_out() {
  [ "$(cat "$T/out")" = "$1" ] || fail "$2: stdout=$(cat "$T/out")"
}

assert_stderr() {
  [ "$(cat "$T/err")" = "$1" ] || fail "$2: stderr=$(cat "$T/err")"
}

assert_line() {
  grep -qxF "$1" "$T/out" || fail "$2: missing exact line [$1] in $(cat "$T/out")"
}

assert_contains() {
  grep -qF "$1" "$T/out" || fail "$2: missing [$1] in $(cat "$T/out")"
}

assert_not_contains() {
  ! grep -qF "$1" "$T/out" || fail "$2: unexpected [$1] in $(cat "$T/out")"
}

assert_no_grant() {
  [ ! -d "$FW_RUN" ] || [ -z "$(find "$FW_RUN" -name 'fiber-*-fence-grant*.md' -print)" ] || fail "$1: wrote grant file"
}

assert_no_probes() {
  [ ! -s "$T/gh.log" ] || fail "$1: called gh: $(cat "$T/gh.log")"
}

assert_no_ticket_state_probe() {
  ! grep -q '^api graphql ' "$T/gh.log" || fail "$1: made ticket-state lookup: $(grep '^api graphql ' "$T/gh.log")"
}

RATE_BIN="$T/rate-bin"
mkdir -p "$RATE_BIN"
cat >"$RATE_BIN/sleep" <<'SLEEP_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$RATE_SLEEP_LOG"
SLEEP_STUB
chmod +x "$RATE_BIN/sleep"

assert_usage() {
  assert_rc 2 "$1"
  assert_out '' "$1 stdout"
  assert_stderr "$(printf 'usage: fence-grant <ticket> --paths <comma list> [--ranges <file:start-end,...>] [--reads <comma list>] [--new <comma list>] [--expect <file:line:symbol,...>] [--repo <owner/name>] [--part <n>] [--ignore-pr <n>] [--ignore-ticket <n>] [--swept-to <comment id>] [--removes <symbol,...>] [--doc-heading <docs/file.md#heading> (review warning, not a grant)] [--pre-plan <path-shape>] [--empty] [--host mac|box] [--dry] | --require <ticket> --phase plan|build|ship\n       non-sweep holds are advisory overlaps; sweep-* file claims remain exclusive')" "$1 usage"
  assert_no_probes "$1"
  assert_no_grant "$1"
}

assert_error() {
  assert_rc 3 "$1"
  assert_out "$2" "$1 output"
  assert_no_grant "$1"
}

write_blob() {
  mkdir -p "$T/blobs/${1%/*}"
  printf '%s' "$2" >"$T/blobs/$1"
}

set_pr() {
  number="$1"; branch="$2"; path="$3"
  GH_PRLIST="[{\"number\":$number,\"headRefName\":\"$branch\"}]"
  export GH_PRLIST
  printf '%s\n' "$path" >"$T/pr/$number.names"
  printf 'diff --git a/%s b/%s\nindex 1111111..2222222 100644\n' "$path" "$path" >"$T/pr/$number.diff"
}

# Host routing regression cases run in the default suite. The remote probe is
# entirely stubbed; no test can contact a real host.
HOST_SIM_BIN="$T/host-sim-bin"
mkdir -p "$HOST_SIM_BIN"
cat >"$HOST_SIM_BIN/hostname" <<'HOSTNAME_SIM_STUB'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf '%s\n' "${TEST_HOSTNAME_SHORT:-${TEST_HOSTNAME%%.*}}";;
  *) printf '%s\n' "${TEST_HOSTNAME:-unknown-host}";;
esac
HOSTNAME_SIM_STUB
chmod +x "$HOST_SIM_BIN/hostname"
cat >"$HOST_SIM_BIN/uname" <<'UNAME_SIM_STUB'
#!/usr/bin/env bash
[ "${1:-}" != -s ] || { printf '%s\n' "${TEST_UNAME:-Darwin}"; exit 0; }
exec /usr/bin/uname "$@"
UNAME_SIM_STUB
chmod +x "$HOST_SIM_BIN/uname"
BOX_PROBE_OUTPUT=$(cat <<'BOX_PROBE'
FWSEC=UPTIME
up
FWSEC=AGENTS
[]
FWSEC=DELEGATE
DELEGATEOK
FWSEC=DSESS
{"ok":true,"sessions":[]}
DSESSJSONOK
FWSEC=PILANES
PILANESOK
FWSEC=END
BOX_PROBE
)
BOX_LANE_PROBE_OUTPUT=$(cat <<'BOX_LANE_PROBE'
FWSEC=UPTIME
up
FWSEC=AGENTS
[{"name":"fiber-2013","status":"busy"}]
FWSEC=DELEGATE
DELEGATEOK
FWSEC=DSESS
{"ok":true,"sessions":[]}
DSESSJSONOK
FWSEC=PILANES
PILANESOK
FWSEC=END
BOX_LANE_PROBE
)
export BOX_PROBE_OUTPUT BOX_LANE_PROBE_OUTPUT
BOX_2021_LANE_PROBE_OUTPUT=${BOX_LANE_PROBE_OUTPUT//fiber-2013/fiber-2021}
BOX_2015_LANE_PROBE_OUTPUT=${BOX_LANE_PROBE_OUTPUT//fiber-2013/fiber-2015}
BOX_2019_LANE_PROBE_OUTPUT=${BOX_LANE_PROBE_OUTPUT//fiber-2013/fiber-2019}
export BOX_2021_LANE_PROBE_OUTPUT BOX_2015_LANE_PROBE_OUTPUT BOX_2019_LANE_PROBE_OUTPUT

# An absent ticket grants on the current Mac when both host probes succeed.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  TEST_UNAME=Darwin
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2030 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'Mac grants a ticket absent from both live-lane probes'
  assert_line 'GRANT docs/tui.md' 'absent Mac lane prints GRANT'
  [ -f "$FW_RUN/fiber-2030-fence-grant-1.md" ] || fail 'absent Mac lane writes its grant file'
) || exit 1

reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  TEST_UNAME=Darwin
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2031 --paths docs/tui.md --dry >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'Mac dry run grants a ticket absent from both live-lane probes'
  assert_line 'WOULD-GRANT docs/tui.md' 'absent Mac dry run predicts the path grant'
  assert_line WOULD-GRANT 'absent Mac dry run predicts GRANT'
  assert_no_grant 'absent Mac dry run writes no grant'
) || exit 1

reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME="$FW_BOX_HOST"
  TEST_UNAME=Linux
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2032 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'box grants a ticket absent from both live-lane probes'
  assert_line 'GRANT docs/tui.md' 'absent box lane prints GRANT'
  [ -f "$FW_RUN/fiber-2032-fence-grant-1.md" ] || fail 'absent box lane writes its grant file'
) || exit 1

reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME="$FW_BOX_HOST"
  TEST_UNAME=Linux
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2033 --paths docs/tui.md --dry >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'box dry run grants a ticket absent from both live-lane probes'
  assert_line 'WOULD-GRANT docs/tui.md' 'absent box dry run predicts the path grant'
  assert_line WOULD-GRANT 'absent box dry run predicts GRANT'
  assert_no_grant 'absent box dry run writes no grant'
) || exit 1

# A box probe must not inherit an open caller stdin pipe.
reset_case
(
  TEST_UNAME=Darwin
  SSH_BLOCK_STDIN=1
  export TEST_HOSTNAME TEST_UNAME SSH_BLOCK_STDIN
  mkfifo "$T/open-stdin"
  sleep 30 >"$T/open-stdin" &
  stdin_writer_pid=$!
  (
    bash "$FG" 2037 --paths docs/tui.md --host mac --dry <"$T/open-stdin" >"$T/out" 2>"$T/err"
    printf '%s\n' "$?" >"$T/probe.rc"
  ) &
  probe_pid=$!
  for _ in {1..150}; do
    [ ! -f "$T/probe.rc" ] || break
    sleep 0.1
  done
  if [ ! -f "$T/probe.rc" ]; then
    kill "$stdin_writer_pid" 2>/dev/null || true
    wait "$stdin_writer_pid" 2>/dev/null || true
    for _ in {1..20}; do
      [ ! -f "$T/probe.rc" ] || break
      sleep 0.1
    done
    kill "$probe_pid" 2>/dev/null || true
    wait "$probe_pid" 2>/dev/null || true
    fail 'box probe hangs while caller stdin stays open'
  fi
  kill "$stdin_writer_pid" 2>/dev/null || true
  wait "$stdin_writer_pid" 2>/dev/null || true
  wait "$probe_pid" || fail 'open-stdin box probe command failed'
  [ "$(cat "$T/probe.rc")" = 0 ] || fail "open-stdin box probe exit $(cat "$T/probe.rc"): $(cat "$T/out") $(cat "$T/err")"
  grep -qF 'WOULD-GRANT docs/tui.md' "$T/out" || fail 'open-stdin box probe completed without a grant result'
) || exit 1

# --empty uses the same absent-ticket routing rule on both current hosts.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  TEST_UNAME=Darwin
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2034 --empty >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'Mac --empty grants an absent ticket on the current host'
  assert_line GRANT 'Mac --empty prints GRANT for an absent ticket'
  [ -f "$FW_RUN/fiber-2034-fence-grant-1.md" ] || fail 'Mac --empty writes its grant file'
) || exit 1

reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME="$FW_BOX_HOST"
  TEST_UNAME=Linux
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2035 --empty >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'box --empty grants an absent ticket on the current host'
  assert_line GRANT 'box --empty prints GRANT for an absent ticket'
  [ -f "$FW_RUN/fiber-2035-fence-grant-1.md" ] || fail 'box --empty writes its grant file'
) || exit 1

# A failed probe without --host still refuses an absent ticket.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  TEST_UNAME=Darwin
  SSH_OUT='broken markers'
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2036 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_error 'markerless box probe refuses without --host' 'ERROR ssh box exit 0: no stderr; output lacks the FWSEC markers'
) || exit 1

# A failed --empty probe refuses and preserves the current box's bare route.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME="$FW_BOX_HOST"
  TEST_UNAME=Linux
  SSH_OUT='broken markers'
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2022 --empty >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 3 'box --empty refuses when a probe fails'
  assert_out '' 'failed box --empty does not print GRANT'
  grep -qF "Run on box: $FG 2022 --empty" "$T/err" || fail 'box refusal prints the bare on-box command'
  ! grep -qF 'Run on box: ssh ' "$T/err" || fail 'box refusal never sshs to itself'
  assert_no_grant 'failed box --empty writes no grant'
) || exit 1

# The tkt-drive grant step calls fence-grant with --repo, multiple --paths,
# and --reads but no --host. On the box, its local Claude and FW_SSH probes
# report the same lane; that lane must still resolve to the box and grant.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME="$FW_BOX_HOST"
  TEST_UNAME=Linux
  SSH_OUT="$BOX_2021_LANE_PROBE_OUTPUT"
  CLAUDE_JSON='[{"name":"fiber-2021","status":"busy"}]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2021 --repo owner/name --paths docs/tui.md,docs/events.md --reads docs/events.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'tkt-drive grant step grants its live box lane without --host'
  assert_line GRANT 'tkt-drive grant step prints GRANT'
  ! grep -qF 'cannot determine the lane host' "$T/err" || fail 'tkt-drive grant step resolves the box lane'
  [ -f "$FW_RUN/fiber-2021-fence-grant-1.md" ] || fail 'tkt-drive grant step writes its grant file'
) || exit 1

reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  TEST_UNAME=Darwin
  SSH_OUT="$BOX_LANE_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2013 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 3 'Mac refuses to write a live box lane grant'
  assert_out '' 'Mac refusal does not print GRANT'
  grep -qF "Run on box: ssh $FW_BOX_HOST '~/.agents/bin/fence-grant 2013 --paths docs/tui.md'" "$T/err" \
    || fail 'Mac refusal prints the installed box command'
  assert_no_grant 'Mac refuses box grant without writing locally'
  bash "$FG" 2013 --paths docs/tui.md --dry >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 3 'Mac dry run refuses a live box lane'
  assert_out '' 'refused dry run does not predict a grant'
  grep -qF 'Run on box:' "$T/err" || fail 'refused dry run names the box command'
  assert_no_grant 'refused dry run writes no grant locally'
) || exit 1

# A relative caller path is retained on local routes, but the ssh route must
# invoke the installed fence-grant instead of carrying that unusable path over.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  TEST_UNAME=Darwin
  SSH_OUT="$BOX_2019_LANE_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  (
    cd "$SCRIPT_DIR/.." || exit 1
    bash bin/fence-grant 2019 --paths docs/tui.md >"$T/out" 2>"$T/err"
  )
  RC=$?
  assert_rc 3 'relative-path caller refuses the live box lane on Mac'
  route=$(grep -F "Run on box: ssh $FW_BOX_HOST " "$T/err" | head -n 1)
  [ -n "$route" ] || fail 'relative-path refusal prints an ssh route'
  case "$route" in
    "Run on box: ssh $FW_BOX_HOST "*) remote_route=${route#"Run on box: ssh $FW_BOX_HOST "} ;;
    *) fail 'relative-path refusal route names the expected host' ;;
  esac
  case "$remote_route" in
    bin/*|"'bin/"*) fail 'ssh route does not start with the relative caller path' ;;
  esac
  [ "$remote_route" = "'~/.agents/bin/fence-grant 2019 --paths docs/tui.md'" ] \
    || fail "relative-path refusal names the installed command: $remote_route"
  assert_no_grant 'relative-path refusal does not write a grant'
) || exit 1

reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME="$FW_BOX_HOST"
  TEST_UNAME=Linux
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  run_fg 2014 --host box --paths docs/events.md
  assert_rc 0 'box grants for a box lane'
  assert_line GRANT 'box grant prints GRANT'
  [ -f "$FW_RUN/fiber-2014-fence-grant-1.md" ] || fail 'box grant writes its grant file'
) || exit 1

# With no --host, the local Claude probe and the local FW_SSH box probe both
# report the same box lane. They must not be counted as two different hosts.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME="$FW_BOX_HOST"
  TEST_UNAME=Linux
  SSH_OUT="$BOX_2021_LANE_PROBE_OUTPUT"
  CLAUDE_JSON='[{"name":"fiber-2021","status":"busy"}]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2021 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'box grants its live local lane without --host'
  assert_line 'GRANT docs/tui.md' 'box lane grant output'
  grep -qF 'agents --json' "$T/claude.log" || fail 'box grant used the local Claude probe'
  grep -qF 'FWSEC=AGENTS' "$T/ssh.log" || fail 'box grant used the FW_SSH box probe'
  [ -f "$FW_RUN/fiber-2021-fence-grant-1.md" ] || fail 'box lane grant writes its grant file'
) || exit 1

# A ticket absent from all local box probes uses the box as the current host.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME="$FW_BOX_HOST"
  TEST_UNAME=Linux
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2022 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'box grants a ticket absent from its live lanes'
  assert_line 'GRANT docs/tui.md' 'absent box ticket prints GRANT'
  [ -f "$FW_RUN/fiber-2022-fence-grant-1.md" ] || fail 'absent box ticket writes its grant file'
) || exit 1

# Mac-local lanes still resolve to Mac and grant without an explicit host.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  TEST_UNAME=Darwin
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[{"name":"fiber-2023","status":"busy"}]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2023 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'Mac grants its live lane without --host'
  assert_line 'GRANT docs/tui.md' 'Mac lane grant output is unchanged'
  [ -f "$FW_RUN/fiber-2023-fence-grant-1.md" ] || fail 'Mac lane grant writes its grant file'
) || exit 1

# A ticket absent from both Mac and box probes grants on the current Mac.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  TEST_UNAME=Darwin
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2015 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 0 'Mac grants a ticket absent from its live lanes'
  assert_line 'GRANT docs/tui.md' 'absent Mac ticket prints GRANT'
  [ -f "$FW_RUN/fiber-2015-fence-grant-1.md" ] || fail 'absent Mac ticket writes its grant file'
) || exit 1

# A ticket listed by both independent host probes remains ambiguous and refuses.
reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  TEST_UNAME=Darwin
  SSH_OUT="$BOX_2015_LANE_PROBE_OUTPUT"
  CLAUDE_JSON='[{"name":"fiber-2015","status":"busy"}]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2015 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 3 'ticket listed on both hosts is ambiguous'
  assert_out '' 'ambiguous lane host does not print GRANT'
  grep -qF "Run on Mac: $FG 2015 --paths docs/tui.md" "$T/err" || fail 'ambiguous lane refusal names the Mac route'
  grep -qF "Run on box: ssh $FW_BOX_HOST '~/.agents/bin/fence-grant 2015 --paths docs/tui.md'" "$T/err" || fail 'ambiguous lane refusal names the installed box route'
  assert_no_grant 'ambiguous lane host refuses without writing'
) || exit 1

reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=unknown.local
  TEST_UNAME=Linux
  SSH_OUT="$BOX_PROBE_OUTPUT"
  CLAUDE_JSON='[]'
  MAC_DSESS_JSON='{"ok":true,"sessions":[]}'
  export PATH TEST_HOSTNAME TEST_UNAME SSH_OUT CLAUDE_JSON MAC_DSESS_JSON
  bash "$FG" 2017 --paths docs/tui.md >"$T/out" 2>"$T/err"
  RC=$?
  assert_rc 3 'unrecognized current host refuses an absent ticket'
  assert_out '' 'unrecognized current host does not print GRANT'
  grep -qF 'Run on Mac:' "$T/err" || fail 'unrecognized current host refusal names the Mac route'
  grep -qF "Run on box: ssh $FW_BOX_HOST '~/.agents/bin/fence-grant " "$T/err" || fail 'unrecognized current host refusal names the installed box route'
  assert_no_grant 'unrecognized current host writes no grant'
) || exit 1

reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=unknown.local
  TEST_UNAME=Linux
  export PATH TEST_HOSTNAME TEST_UNAME
  run_fg 2018 --host box --paths docs/tui.md
  assert_rc 3 'unrecognized local host refuses a box grant'
  assert_out '' 'unrecognized local host refusal does not print GRANT'
  grep -qF 'Run on Mac:' "$T/err" || fail 'unrecognized local host refusal names the Mac route'
  grep -qF "Run on box: ssh $FW_BOX_HOST '~/.agents/bin/fence-grant " "$T/err" || fail 'unrecognized local host refusal names the installed box route'
  assert_no_grant 'unrecognized local host writes no grant'
) || exit 1

reset_case
(
  PATH="$HOST_SIM_BIN:$ORIGINAL_PATH"
  TEST_HOSTNAME=mac.local
  export PATH TEST_HOSTNAME
  run_fg 2016 --empty --host box
  assert_rc 3 'Mac refuses an empty box-lane grant'
  assert_out '' 'empty box-lane refusal does not print GRANT'
  assert_no_grant 'empty box-lane refusal writes no local grant'
) || exit 1

# A hunk-disjoint grant must not reap when the other lane's PR merges.
reset_case
mkdir -p "$T/claim-seed/docs" "$T/claim-gh-bin"
R="$T/claim-remote.git"
git init -q --bare "$R" || fail 'init claim remote'
git -c init.defaultBranch=main init -q "$T/claim-seed" || fail 'init claim seed'
git -C "$T/claim-seed" config user.email t@t.t || fail 'configure claim seed email'
git -C "$T/claim-seed" config user.name t || fail 'configure claim seed name'
printf 'one\ntwo\nthree\nfour\n' >"$T/claim-seed/docs/tui.md"
git -C "$T/claim-seed" add docs/tui.md || fail 'stage claim seed path'
git -C "$T/claim-seed" commit -qm seed || fail 'commit claim seed'
git -C "$T/claim-seed" remote add origin "$R" || fail 'add claim seed remote'
git -C "$T/claim-seed" push -q origin main || fail 'push claim seed'
ln -s "$FW_GH" "$T/claim-gh-bin/gh"
cat >"$T/claim-gh-bin/claude" <<'CLAUDE_LANECHECK_STUB'
#!/usr/bin/env bash
[ "${1:-}" = agents ] && [ "${2:-}" = --json ] || exit 2
printf '[]'
CLAUDE_LANECHECK_STUB
chmod +x "$T/claim-gh-bin/claude"
PATH="$T/claim-gh-bin:$ORIGINAL_PATH"
export PATH
REAL_FILE_CLAIM="$SCRIPT_DIR/../bin/file-claim"
cat >"$T/real-file-claim" <<'FC_WRAP'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$T/file-claim.log"
exec bash "$REAL_FILE_CLAIM" "$@"
FC_WRAP
chmod +x "$T/real-file-claim"
FW_FILE_CLAIM="$T/real-file-claim"
FILE_CLAIM_REMOTE="$R"
export REAL_FILE_CLAIM FW_FILE_CLAIM FILE_CLAIM_REMOTE
set_pr 11 fix/other docs/tui.md
GH_PRLIST_JSON='[{"number":11,"headRefName":"fix/other","changedFiles":1}]'
printf '[{"filename":"docs/tui.md"}]' >"$T/pr/11.files.json"
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/tui.md b/docs/tui.md
index 1111111..2222222 100644
--- a/docs/tui.md
+++ b/docs/tui.md
@@ -3,2 +3,2 @@
-three
+THREE
-four
+FOUR
DIFF
GH_TICKET_STATES='11:OPEN,77:OPEN'
export GH_PRLIST_JSON GH_TICKET_STATES
run_fg 77 --paths docs/tui.md --ranges docs/tui.md:1-2
assert_rc 0 'real file-claim accepts the path after a disjoint hunk probe'
assert_line 'GRANT docs/tui.md' 'hunk-disjoint path granted'
[ -f "$FW_RUN/fiber-77-fence-grant-1.md" ] || fail 'real hunk grant file exists'

# A planless takeover reuses the ticket's retained claim and makes a fresh
# fence grant without releasing and recreating the claim row.
claims_before="$(git -C "$R" show refs/claims/live:claims)"
: >"$T/file-claim.log"
run_fg 77 --paths docs/tui.md --ranges docs/tui.md:1-2
assert_rc 0 'takeover fence grant reuses retained claims'
assert_line 'GRANT docs/tui.md' 'takeover fence grant over retained claim'
[ -f "$FW_RUN/fiber-77-fence-grant-2.md" ] || fail 'takeover writes its fence grant'
claims_after="$(git -C "$R" show refs/claims/live:claims)"
[ "$claims_after" = "$claims_before" ] || fail 'takeover rewrites the retained claim instead of reusing it'
[ "$(grep -c '^claim ' "$T/file-claim.log")" = 1 ] || fail 'takeover grant invokes one claim operation'
! grep -q '^release ' "$T/file-claim.log" || fail 'takeover releases claims before re-granting'

# A lane hands the same PR to the owner, then tkt-start reuses its real claim.
GH_PRLIST_JSON='[{"number":11,"headRefName":"fix/other","changedFiles":1},{"number":4170,"headRefName":"fix/77-test","changedFiles":1}]'
GH_MERGED_PRLIST='[]'
GH_TICKET_STATES='11:OPEN,77:OPEN'
export GH_PRLIST_JSON GH_MERGED_PRLIST GH_TICKET_STATES
printf '[{"filename":"docs/tui.md"}]' >"$T/pr/4170.files.json"
printf '2020-01-01T00:00:00Z\t77\tmac\tfiber-77-build\tbuild77\n' >"$FW_RUN/roster"
: >"$FW_RUN/roster-done"
cp "$T/file-claim.log" "$T/file-claim-before-handoff.log"
: >"$T/file-claim.log"
claims_before_handoff="$(git -C "$R" show refs/claims/live:claims)"
awk -F '\t' '$1 == "docs/tui.md" && $2 == "fiber-77" { found = 1 } END { exit !found }' <<<"$claims_before_handoff" \
  || fail 'handoff integration starts with a real fiber-77 claim'
out=$(FW_RUN="$FW_RUN" bash "$SCRIPT_DIR/../bin/lanecheck" done 77 --handed-to-owner handoff-77 2>&1); handoff_rc=$?
if [ "$handoff_rc" = 0 ] \
  && printf '%s' "$out" | grep -qF 'handed-to-owner handoff-77 PR #4170' \
  && grep -qF 'handed-to-owner handoff-77 PR #4170' "$FW_RUN/roster-done"; then
  :
else
  fail "lanecheck handed-to-owner retires the lane (rc=$handoff_rc): $out"
fi
claims_after_retire="$(git -C "$R" show refs/claims/live:claims)"
[ "$claims_after_retire" = "$claims_before_handoff" ] || fail 'handed-to-owner retirement changes the real claim row'

out=$(cd "$T/claim-seed" && bash "$SCRIPT_DIR/../bin/tkt-start" \
  --run "$T/takeover-run" --repo aakshintala/fiber --issue 77 --spec "$T/issue.md" \
  --branch fiber-77-takeover --worktree "$T/takeover-worktree" \
  --workflow-doc docs/workflow.md --closing 'Resolves #77' --no-preflight \
  --takeover '#4170' --gate 'bash scripts/check' --files docs/tui.md 2>&1); takeover_rc=$?
if [ "$takeover_rc" != 0 ] || ! printf '%s' "$out" | grep -qF 'TKT tkt-start SKIPPED'; then
  fail "tkt-start takeover on handed-off PR succeeds (rc=$takeover_rc): $out"
fi
claims_after_takeover="$(git -C "$R" show refs/claims/live:claims)"
[ "$claims_after_takeover" = "$claims_before_handoff" ] || fail 'tkt-start takeover changes the retained real claim row'
[ "$(grep -c '^claim --lane fiber-77 --paths --repo aakshintala/fiber ' "$T/file-claim.log")" = 1 ] \
  || fail 'takeover uses file-claim exactly once for fiber-77'
! grep -q '^release ' "$T/file-claim.log" || fail 'handoff and takeover release the retained claim'
echo 'ok handed-to-owner-takeover-reuses-real-claims'
cp "$T/file-claim-before-handoff.log" "$T/file-claim.log"
GH_PRLIST_JSON='[{"number":11,"headRefName":"fix/other","changedFiles":1}]'
export GH_PRLIST_JSON

GH_TICKET_STATES='11:OPEN,12:OPEN,77:OPEN,78:OPEN'
export GH_TICKET_STATES
FILE_CLAIM_REMOTE="$R" bash "$REAL_FILE_CLAIM" claim --lane fiber-78 --grant --worktree t:own --repo aakshintala/fiber --self-pr 12 docs/tui.md >/dev/null 2>"$T/own-claim.err" || fail "own-PR claim setup: $(cat "$T/own-claim.err")"
GH_TICKET_STATES='11:MERGED,12:MERGED,77:OPEN,78:OPEN'
export GH_TICKET_STATES
out="$(bash "$REAL_FILE_CLAIM" reap --repo aakshintala/fiber 2>"$T/real-reap.err")" || fail "real file-claim reap succeeds after PRs close: $(cat "$T/real-reap.err")"
grep -qF 'REAP claim docs/tui.md by fiber-78 (PR #12 closed)' <<<"$out" || fail "reap still drops the lane's own closed PR claim: $out"
claim_rows="$(git -C "$R" show refs/claims/live:claims)"
grep -q '^docs/tui.md' <<<"$claim_rows" || fail 'foreign-PR claim survives reap'
awk -F '\t' '$2 == "fiber-77" { found = 1 } END { exit !found }' <<<"$claim_rows" || fail 'foreign-PR lane claim survives reap'
! awk -F '\t' '$2 == "fiber-78" { found = 1 } END { exit !found }' <<<"$claim_rows" || fail 'own-PR claim is removed by reap'
[ -f "$FW_RUN/fiber-77-fence-grant-1.md" ] || fail 'foreign-PR fence-grant file survives reap'
grep -qxF 'claim --lane fiber-77 --plan --repo aakshintala/fiber --exempt-pr 11 -- docs/tui.md' "$T/file-claim.log" || fail 'real hunk-probed PR uses --exempt-pr'
! grep -qF -- '--self-pr 11' "$T/file-claim.log" || fail 'foreign PR is not passed as --self-pr'
awk -F '\t' '$1 == "docs/tui.md" && $2 == "fiber-77" && $6 == "" { found = 1 } END { exit !found }' <<<"$claim_rows" || fail 'foreign PR is absent from stored claim ownership'

reset_case

# A real guard reaps before reading holders; dry runs remain read-only.
reset_case
run_fg 77 --paths docs/tui.md
assert_rc 0 'guard calls file-claim reap before checking holders'
[ "$(head -n 2 "$T/file-claim.log")" = "$(printf 'reap --repo aakshintala/fiber\nlist --repo aakshintala/fiber')" ] || fail 'reap precedes the guard holder list'

# Recursive trees are cached by immutable tree SHA across sweeps.
reset_case
rm -rf "$FW_TREE_CACHE"
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'tree cache miss'
[ "$(grep -c 'git/trees/' "$T/gh.log")" = 1 ] || fail 'cache miss fetches once'
[ -s "$FW_TREE_CACHE/aaaaaaaa.tree" ] || fail 'cache miss writes entry'
: >"$T/gh.log"
GH_TREE_FAIL=1
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'tree cache hit'
! grep -q 'git/trees/' "$T/gh.log" || fail 'cache hit fetches no tree'
GH_TREE_FAIL=0 GH_TREE_SHA=bbbbbbbb
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'new tree SHA'
grep -qF 'git/trees/bbbbbbbb?recursive=1' "$T/gh.log" || fail 'new SHA fetches its tree'
[ -s "$FW_TREE_CACHE/bbbbbbbb.tree" ] || fail 'new SHA writes entry'
GH_TREE_FAIL=1 GH_TREE_SHA=cccccccc
run_fg 88 --paths docs/tui.md --dry
assert_error 'failed fetch' 'ERROR gh trees main tree stub failure '
[ ! -e "$FW_TREE_CACHE/cccccccc.tree" ] || fail 'failed fetch leaves cache entry'

# Failed Mac delegate probes and refused JSON fail closed.
reset_case
MAC_DELEGATE_FAIL=1
export MAC_DELEGATE_FAIL
run_fg 77 --paths docs/tui.md
assert_error 'failed Mac delegate session command' 'ERROR mac delegate sessions: delegate session list failed, or the roster mapper refused the JSON'

reset_case
MAC_DSESS_JSON='not-json'
export MAC_DSESS_JSON
run_fg 77 --paths docs/tui.md
assert_error 'Mac delegate session mapper refuses JSON' 'ERROR mac delegate sessions: delegate session list failed, or the roster mapper refused the JSON'

# A live Mac delegate session maps to its ticket through the roster.
reset_case
printf '2026-11-06 launch\t1284\tmac\tfiber-1284-build\tabcdef12\n' >"$FW_RUN/roster"
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-1284\tgrant\t0\tt:stub\t\n')"
MAC_DSESS_JSON='{"ok":true,"sessions":[{"id":"abcdef123456","status":"running"}]}'
export FILE_CLAIM_LIST MAC_DSESS_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'live Mac session claim overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #1284' 'live Mac session claim overlap output'
assert_not_contains 'STALE docs/tui.md by fiber-1284' 'live Mac session claim is not stale'
assert_line 'WOULD-GRANT docs/tui.md' 'live Mac session overlap allows grant'

# A session's shared cwd carries no ticket: map its id through the roster.
reset_case
printf '2026-11-05 launch\t77\tbox\tfiber-77\tabcdef12\n' >"$FW_RUN/roster"
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
touch -t 202001010000 "$FW_RUN/fiber-77-fence-grant-1.md"
DSESS_JSON='{"ok":true,"sessions":[{"id":"abcdef123456","status":"running"}]}'
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'live roster grant overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'live roster overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'live roster overlap grants'

# Unmapped live sessions warn, but mapped lane holds remain visible and advisory.
reset_case
printf '2026-11-05 launch\t77\tbox\tfiber-77\tabcdef12\n' >"$FW_RUN/roster"
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
touch -t 202001010000 "$FW_RUN/fiber-77-fence-grant-1.md"
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-77\tgrant\t0\tt:stub\t\n')"
MAC_DSESS_JSON='{"ok":true,"sessions":[{"id":"abcdef123456","status":"running"},{"id":"orphan-session-987","status":"idle"}]}'
export FILE_CLAIM_LIST MAC_DSESS_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'unmapped live delegate session is warning-only'
assert_line 'OVERLAP docs/tui.md lane #77' 'mapped session lane still prints its overlap'
grep -qxF 'WARN fw-sess-lanes: UNMAPPED orphan-session-987' "$T/err" \
  || fail "unmapped live delegate session warns by id: $(cat "$T/err")"

# Prefix matching also works when the roster has the longer id.
printf '2026-11-05 launch\t77\tbox\tfiber-77\tabcdef1234567890\n' >"$FW_RUN/roster"
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'longer roster lane overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'longer roster overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'longer roster overlap grants'

printf '2026-11-05 launch\t77\tbox\tprep-77\tabcdef12\n' >"$FW_RUN/roster"
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'prep session holds nothing'
assert_line 'WOULD-GRANT' 'prep session grant'

printf '2026-11-05 launch\t77\tbox\tfiber-77\tabcdef12\n' >"$FW_RUN/roster"
DSESS_JSON='{"ok":true,"sessions":[{"id":"abcdef123456","status":"stopped"}]}'
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'stopped session holds nothing'
assert_line 'WOULD-GRANT' 'stopped session grant'

# A box has no Mac run directory of its own. Push the Mac roster through the
# existing lane-state path before asking fence-grant to map its live session.
reset_case
MAC_RUN="$T/mac-run"; BOX_RUN="$T/box-run"
mkdir -p "$MAC_RUN" "$BOX_RUN"
printf '2026-11-09 launch\t77\tbox\tfiber-77-build\tabcdef123456\n' >"$MAC_RUN/roster"
printf 'fixture notes\n' >"$MAC_RUN/fiber-77-notes.md"
printf '2026-11-09\t77\t%s/retired-state\n' "$T/mac-home" >"$MAC_RUN/roster-done"
[ ! -e "$BOX_RUN/roster" ] || fail 'box starts without a local roster'
BOX_SSH="$FW_SSH" FW_RUN="$MAC_RUN" FW_BOX_RUN="$BOX_RUN" \
  FW_MAC_HOME="$T/mac-home" FW_BOX_HOME="$T/box-home" \
  bash "$SCRIPT_DIR/../bin/box-push.sh" 77 >"$T/box-push.out" 2>"$T/box-push.err" \
  || fail "box-push accepts the Mac roster fixture: $(cat "$T/box-push.err")"
expected_roster_done=$(printf '2026-11-09\t77\t%s/retired-state' "$T/box-home")
[ "$(cat "$BOX_RUN/roster-done" 2>/dev/null)" = "$expected_roster_done" ] \
  || fail "box-push copies and rewrites roster-done: $(cat "$BOX_RUN/roster-done" 2>/dev/null)"
[ ! -e "$BOX_RUN/roster.tmp" ] && [ ! -e "$BOX_RUN/roster-done.tmp" ] \
  || fail 'box-push leaves no roster temporary files after rename'

state_run="$MAC_RUN/fiber-77-bound-2"
mkdir -p "$state_run"
printf '2026-11-09 shared\t77\tbox\tfiber-77-build\tabcdef123456\n' >"$MAC_RUN/roster"
printf 'state-local roster\n' >"$state_run/roster"
BOX_SSH="$FW_SSH" FW_RUN="$state_run" FW_BOX_RUN="$BOX_RUN" \
  FW_MAC_HOME="$T/mac-home" FW_BOX_HOME="$T/box-home" \
  bash "$SCRIPT_DIR/../bin/box-push.sh" 77 >"$T/box-push-bound.out" 2>"$T/box-push-bound.err" \
  || fail "box-push accepts a bound state run: $(cat "$T/box-push-bound.err")"
[ "$(cat "$BOX_RUN/roster")" = "$(printf '2026-11-09 shared\t77\tbox\tfiber-77-build\tabcdef123456')" ] \
  || fail "box-push sends the shared roster from a bound state run: $(cat "$BOX_RUN/roster" 2>/dev/null)"
DSESS_JSON='{"ok":true,"sessions":[{"id":"abcdef123456","status":"running"}]}'
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-77\tgrant\t0\tt:stub\t\n')"
export DSESS_JSON FILE_CLAIM_LIST
FW_RUN="$BOX_RUN" run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'box fence-grant resolves the live session from the pushed roster'
assert_line 'OVERLAP docs/tui.md lane #77' 'box fence-grant still catches the live overlap'

reset_case
run_fg 77 --paths docs/tui.md
assert_rc 0 'valid box sessions need one probe'
[ "$(grep -cF 'FWSEC=UPTIME' "$T/ssh.log")" = 1 ] || fail "valid box sessions use one full probe: $(cat "$T/ssh.log")"
[ "$(wc -l <"$T/ssh.log" | tr -d ' ')" = 1 ] || fail "valid box sessions have no retry: $(cat "$T/ssh.log")"
grep -qF '| cat" && echo DSESSJSONOK' "$T/ssh.log" || fail "box delegate success marker depends on command success: $(cat "$T/ssh.log")"

# Reproduce a command that makes its inherited stdout pipe nonblocking, then
# make a large delegate response contend with a throttled reader.
reset_case
mkdir -p "$HOME/.local/bin"
cat >"$HOME/.local/bin/delegate" <<'LARGE_DELEGATE'
#!/usr/bin/env python3
import fcntl
import json
import os
import sys

payload = json.dumps({
    "ok": True,
    "sessions": [{"id": "abcdef123456", "status": "running"}],
    "padding": "x" * 220000,
}, separators=(",", ":")).encode() + bytes([10])
flags = fcntl.fcntl(1, fcntl.F_GETFL)
if flags & os.O_NONBLOCK:
    try:
        written = os.write(1, payload)
    except BlockingIOError:
        sys.exit(1)
    sys.exit(0 if written == len(payload) else 1)
view = memoryview(payload)
while view:
    view = view[os.write(1, view):]
LARGE_DELEGATE
chmod +x "$HOME/.local/bin/delegate"
printf '%b\n' '2026-11-08 launch\t88\tbox\tfiber-88\tabcdef123456' >"$FW_RUN/roster"
printf 'Grant 1\n\nTicket: 88\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-88-fence-grant-1.md"
SSH_EXEC=1 CLAUDE_NONBLOCKING=1
export SSH_EXEC CLAUDE_NONBLOCKING
PATH="$T/stubs:$ORIGINAL_PATH"
export PATH
run_fg 77 --paths docs/tui.md
assert_rc 0 'large box sessions survive Claude nonblocking stdout'
assert_contains 'OVERLAP docs/tui.md lane #88' 'large box session section remains intact'
assert_line 'GRANT docs/tui.md' 'large box probe grants successfully'
grep -qF 'claude agents --json | cat' "$T/ssh.log" || fail "Claude gets its own pipe: $(cat "$T/ssh.log")"
grep -qF 'delegate session list --json 2>/dev/null | cat' "$T/ssh.log" || fail "delegate gets its own pipe: $(cat "$T/ssh.log")"

# A newline-less partial delegate response must not hide the following section.
reset_case
DSESS_JSON='{"ok":true,"sessions":[{"id":"'
DSESS_NO_NEWLINE=1 DSESS_FULL_FAIL=1
export DSESS_JSON DSESS_NO_NEWLINE DSESS_FULL_FAIL
run_fg 77 --paths docs/tui.md
assert_error 'newline-less box delegate output reports DSESS failure' 'ERROR box delegate sessions: no DSESSJSONOK marker, or the roster mapper refused the JSON'

reset_case
DSESS_FULL_FAIL=1
export DSESS_FULL_FAIL
run_fg 77 --paths docs/tui.md
assert_error 'failed box delegate command has no marker' 'ERROR box delegate sessions: no DSESSJSONOK marker, or the roster mapper refused the JSON'
[ "$(wc -l <"$T/ssh.log" | tr -d ' ')" = 1 ] || fail "failed box delegate command is not retried: $(cat "$T/ssh.log")"

reset_case
DSESS_JSON='{"ok":true,"sessions":[{"terminal":"'
DSESS_RETRY_JSON='{"ok":true,"sessions":[]}'
export DSESS_JSON DSESS_RETRY_JSON
run_fg 77 --paths docs/tui.md
assert_rc 0 'truncated box sessions recover on retry'
[ "$(grep -cF 'FWSEC=UPTIME' "$T/ssh.log")" = 1 ] || fail "truncated box sessions use one full probe: $(cat "$T/ssh.log")"
[ "$(wc -l <"$T/ssh.log" | tr -d ' ')" = 2 ] || fail "truncated box sessions use one retry: $(cat "$T/ssh.log")"
[ "$(grep -cF 'stub-box ~/.local/bin/delegate session list --json' "$T/ssh.log")" = 1 ] || fail "truncated box sessions retry only the session list: $(cat "$T/ssh.log")"

reset_case
DSESS_JSON='{"ok":true,"sessions":[{"terminal":"'
DSESS_RETRY_JSON="$DSESS_JSON"
export DSESS_JSON DSESS_RETRY_JSON
run_fg 77 --paths docs/tui.md
assert_error 'always-truncated box sessions fail closed' 'ERROR box delegate sessions: no DSESSJSONOK marker, or the roster mapper refused the JSON'
[ "$(grep -cF 'FWSEC=UPTIME' "$T/ssh.log")" = 1 ] || fail "always-truncated box sessions use one full probe: $(cat "$T/ssh.log")"
[ "$(wc -l <"$T/ssh.log" | tr -d ' ')" = 3 ] || fail "always-truncated box sessions use two retries: $(cat "$T/ssh.log")"
[ "$(grep -cF 'stub-box ~/.local/bin/delegate session list --json' "$T/ssh.log")" = 2 ] || fail "always-truncated box sessions retry only the session list: $(cat "$T/ssh.log")"

reset_case
SSH_OUT=$'FWSEC=UPTIME\nFWSEC=AGENTS\n[]\nFWSEC=DELEGATE\nDELEGATEOK\nFWSEC=DSESS\n{"ok":true,"sessions":[]}\nFWSEC=PILANES\nPILANESOK\nFWSEC=END'
run_fg 77 --paths docs/tui.md
assert_error 'session section missing marker' 'ERROR box delegate sessions: no DSESSJSONOK marker, or the roster mapper refused the JSON'

reset_case
DSESS_JSON='not-json'
run_fg 77 --paths docs/tui.md
assert_error 'session mapper refuses JSON' 'ERROR box delegate sessions: no DSESSJSONOK marker, or the roster mapper refused the JSON'

# --- Exit 0: free paths and grant-file writing --------------------------------
reset_case
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'free dry run'
! grep -q '^GRANT' "$T/out" || fail 'dry output has no actionable GRANT lines'
assert_line 'WOULD-GRANT docs/tui.md' 'dry path output'
assert_line 'WOULD-GRANT' 'dry closing output'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'free dry output'
assert_no_grant 'free dry run'

# A missing ticket-state library is reported with the shared-lib diagnostic.
reset_case
mkdir -p "$T/missinglib/lib"
cp "$FG" "$T/missinglib/fence-grant"
if bash "$T/missinglib/fence-grant" --require 77 --phase plan >"$T/out" 2>"$T/err"; then RC=0; else RC=$?; fi
assert_rc 2 'fence-grant refuses a missing ticket-state library'
assert_out '' 'missing ticket-state library stdout'
assert_stderr "fence-grant: cannot read shared lib: $(cd "$T/missinglib" && pwd)/lib/ticket-state.sh" 'missing ticket-state library stderr'

# Called through a relative symlink from a directory with no siblings (as
# flywheel's bin/fence-grant is), it finds file-claim and fw-sess-lanes beside
# its real path.
reset_case
mkdir -p "$T/realbin" "$T/realbin/lib" "$T/linkbin"
cp "$FG" "$T/realbin/fence-grant"
cp "$(dirname "$FG")/lib/lane-ticket.sh" "$T/realbin/lib/lane-ticket.sh"
cp "$(dirname "$FG")/lib/ticket-state.sh" "$T/realbin/lib/ticket-state.sh"
cp "$T/stubs/file-claim" "$T/realbin/file-claim"
cp "$(dirname "$FG")/fw-sess-lanes" "$T/realbin/fw-sess-lanes"
ln -sf ../realbin/fence-grant "$T/linkbin/fence-grant"
(unset FW_FILE_CLAIM; PATH="$UNAME_PIN:$PATH" bash "$T/linkbin/fence-grant" 77 --paths docs/tui.md --dry --host mac >"$T/out" 2>"$T/err"); RC=$?
assert_rc 0 'symlinked caller finds file-claim'
grep -q '^list' "$T/file-claim.log" || fail "symlinked caller: file-claim not called; log=$(cat "$T/file-claim.log")"

reset_case
run_fg 77 --paths docs/tui.md
assert_rc 0 'free grant file'
assert_line 'GRANT docs/tui.md' 'grant path output'
grep -qF "GRANT FILE host=$(hostname) path=$FW_RUN/fiber-77-fence-grant-1.md" "$T/err" \
  || fail "grant location identifies host and absolute file path: $(cat "$T/err")"
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nGRANT docs/tui.md\nGRANT')" 'free grant output'
[ -f "$FW_RUN/fiber-77-fence-grant-1.md" ] || fail 'first grant file exists'
grep -qxF 'Paths:' "$FW_RUN/fiber-77-fence-grant-1.md" || fail 'grant file has Paths section'
grep -qxF -- '- docs/tui.md' "$FW_RUN/fiber-77-fence-grant-1.md" || fail 'grant file records the path'
grep -qxF 'Ranges: none' "$FW_RUN/fiber-77-fence-grant-1.md" || fail 'grant file records no ranges'
[ ! -d "$FW_RUN/.fence-grant.lock" ] || fail 'grant lock removed'
run_fg 77 --paths docs/tui.md
assert_rc 0 'second grant file'
[ -f "$FW_RUN/fiber-77-fence-grant-2.md" ] || fail 'grant numbering increments'

reset_case
run_fg 77 --paths docs/tui.md,crates/new/file.rs --new crates/new/file.rs
assert_rc 0 'grant records declared new paths'
grant_file="$FW_RUN/fiber-77-fence-grant-1.md"
grep -qxF -- '- docs/tui.md' "$grant_file" || fail 'Paths section retains existing paths'
grep -qxF -- '- crates/new/file.rs' "$grant_file" || fail 'Paths section retains the new file as a held path'
grep -qxF '## New (do not exist on origin/main):' "$grant_file" || fail 'grant has a separate new-path section'
awk '
  $0 == "## New (do not exist on origin/main):" { in_new = 1; next }
  in_new && /^##([[:space:]]|$)/ { exit }
  in_new && $0 == "- crates/new/file.rs" { found = 1 }
  END { exit !found }
' "$grant_file" || fail 'new-path section lists the new file'
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'grant reader accepts new-path section'
assert_line 'OVERLAP docs/tui.md lane #77' 'Paths reader still sees existing paths'
run_fg --require 77 --phase build
assert_rc 0 '--require accepts a grant with a new-path section'

reset_case
run_fg 77 --paths docs/tui.md --swept-to 123456
assert_rc 0 'grant records swept-to comment'
grep -qxF 'Swept to comment 123456' "$FW_RUN/fiber-77-fence-grant-1.md" || fail 'grant records swept-to comment id'
grep -qxF '# The script owns grant numbering; hand-written grants take a letter suffix.' "$FG" || fail 'header explains grant numbering ownership'

reset_case
run_fg 77 --paths bin/job-record --dry
assert_rc 0 'matching docs are printed for a granted path'
assert_line 'DOC bin/job-record' 'DOC heading'
assert_contains 'docs/delegate-jobs.md:3:' 'DOC match includes doc location'

reset_case
run_fg 77 --paths docs/tui.md --removes assert_line --dry
assert_rc 0 'removed symbol test pin is a warning'
assert_line 'TEST assert_line' 'test-pin heading'
assert_contains 'suggested --paths test/fence-grant.sh' 'test-pin suggested path'

reset_case
write_blob docs/events.md $'## Delivery\n'
set_pr 11 fix/docs docs/events.md
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/events.md b/docs/events.md
index 1111111..2222222 100644
--- a/docs/events.md
+++ b/docs/events.md
@@ -1,2 +1,2 @@ ## Delivery
-old body
+new body
DIFF
run_fg 77 --paths docs/tui.md --doc-heading 'docs/events.md#Delivery' --dry
assert_rc 0 'cited doc heading warning does not hold grant'
assert_line 'WARN PR #11 touches cited doc heading docs/events.md#Delivery' 'cited heading warning'
assert_line 'WOULD-GRANT docs/tui.md' 'heading warning keeps unrelated grant free'

reset_case
write_blob docs/events.md $'## `unsafe`\n'
set_pr 11 fix/docs docs/events.md
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/events.md b/docs/events.md
index 1111111..2222222 100644
@@ -1,2 +1,2 @@
-## `unsafe`
+## `unsafe`
DIFF
run_fg 77 --paths docs/tui.md --doc-heading 'docs/events.md#unsafe' --dry
assert_rc 0 'backticked cited doc heading matches its anchor'
assert_line 'WARN PR #11 touches cited doc heading docs/events.md#unsafe' 'backticked heading warning'

reset_case
write_blob docs/events.md $'## intro\n'
run_fg 77 --paths docs/tui.md --doc-heading 'docs/events.md#unsafe' --dry
assert_rc 2 'missing cited doc heading'
assert_out 'ERROR doc heading not found: docs/events.md#unsafe' 'missing cited doc heading output'
assert_stderr '' 'missing cited doc heading stderr'
assert_no_grant 'missing cited doc heading'
! grep -q 'pr list' "$T/gh.log" || fail 'missing cited doc heading runs no PR or claim probes'
[ ! -s "$T/file-claim.log" ] || fail 'missing cited doc heading skips file-claim'
[ ! -s "$T/claude.log" ] || fail 'missing cited doc heading skips lane probes'
[ ! -s "$T/ssh.log" ] || fail 'missing cited doc heading skips box probes'

reset_case
GH_PRLIST='[{"number":11,"headRefName":"fix/one","changedFiles":3,"headRefOid":"1111111111111111111111111111111111111111","baseRefName":"main"},{"number":12,"headRefName":"fix/two","changedFiles":0,"headRefOid":"2222222222222222222222222222222222222222","baseRefName":"main"}]'
export GH_PRLIST
printf '%s\n' crates/main/src/a.rs crates/main/src/b.rs docs/tui.md >"$T/pr/11.names"
printf 'diff --git a/crates/main/src/a.rs b/crates/main/src/a.rs\n--- a/crates/main/src/a.rs\n+++ b/crates/main/src/a.rs\n@@ -1 +1 @@\n-a\n+b\ndiff --git a/crates/main/src/b.rs b/crates/main/src/b.rs\n--- a/crates/main/src/b.rs\n+++ b/crates/main/src/b.rs\n@@ -1 +1 @@\n-a\n+b\ndiff --git a/docs/tui.md b/docs/tui.md\n--- a/docs/tui.md\n+++ b/docs/tui.md\n@@ -1 +1 @@\n-a\n+b\n' >"$T/pr/11.diff"
printf '%s\n' crates/tui/src/a.rs >"$T/pr/12.names"
run_fg 77 --pre-plan 'crates/main/**'
assert_rc 0 'pre-plan reports open PR path counts'
assert_line 'WARN PRE-PLAN PR #11: 2 files under crates/main/**' 'pre-plan matching PR count'
assert_line 'WARN PRE-PLAN PR #12: 0 files under crates/main/**' 'pre-plan zero count'
! grep -q '^pr diff 12 ' "$T/gh.log" || fail 'pre-plan skips names fetch when changedFiles is zero'
! grep -q 'git/trees/' "$T/gh.log" || fail 'pre-plan skips path existence probes'

# The rate preflight is best-effort, runs before the first PR-list call, and
# sleeps only for a low remaining core quota.
reset_case
rate_reset=$(($(date +%s) + 2))
rate_hms=$(date -u -r "$rate_reset" '+%H:%M:%S' 2>/dev/null || date -u -d "@$rate_reset" '+%H:%M:%S')
RATE_SLEEP_LOG="$T/rate-sleeps"
export RATE_SLEEP_LOG GH_RATE_REMAINING=0 GH_RATE_RESET="$rate_reset"
PATH="$RATE_BIN:$ORIGINAL_PATH" run_fg 77 --pre-plan 'crates/main/**'
assert_rc 0 'low core quota still lets pre-plan proceed'
assert_stderr "fence-grant: GitHub core API limit exhausted; waiting until $rate_hms for the reset" 'low core quota wait message'
[ "$(cat "$RATE_SLEEP_LOG")" -ge 5 ] && [ "$(cat "$RATE_SLEEP_LOG")" -le 7 ] || fail "wait sleeps through reset plus five seconds: $(cat "$RATE_SLEEP_LOG")"
[ "$(grep -n '^api rate_limit ' "$T/gh.log" | cut -d: -f1)" -lt "$(grep -n '^pr list ' "$T/gh.log" | cut -d: -f1)" ] || fail 'rate preflight precedes the PR list'
unset GH_RATE_REMAINING GH_RATE_RESET

reset_case
RATE_SLEEP_LOG="$T/rate-sleeps"
: >"$RATE_SLEEP_LOG"
export RATE_SLEEP_LOG GH_RATE_REMAINING=4000 GH_RATE_RESET=0
PATH="$RATE_BIN:$ORIGINAL_PATH" run_fg 77 --pre-plan 'crates/main/**'
assert_rc 0 'high core quota still lets pre-plan proceed'
assert_stderr '' 'high core quota does not print a wait message'
[ ! -s "$RATE_SLEEP_LOG" ] || fail "high core quota does not sleep: $(cat "$RATE_SLEEP_LOG")"
unset GH_RATE_REMAINING GH_RATE_RESET

reset_case
RATE_SLEEP_LOG="$T/rate-sleeps"
: >"$RATE_SLEEP_LOG"
export RATE_SLEEP_LOG GH_RATE_LIMIT_FAIL=1
PATH="$RATE_BIN:$ORIGINAL_PATH" run_fg 77 --pre-plan 'crates/main/**'
assert_rc 0 'rate-limit API failure still lets pre-plan proceed'
assert_stderr '' 'rate-limit API failure is silent'
[ ! -s "$RATE_SLEEP_LOG" ] || fail "rate-limit API failure does not sleep: $(cat "$RATE_SLEEP_LOG")"
unset GH_RATE_LIMIT_FAIL

reset_case
RATE_SLEEP_LOG="$T/rate-sleeps"
: >"$RATE_SLEEP_LOG"
export RATE_SLEEP_LOG GH_RATE_LIMIT_BAD=1
PATH="$RATE_BIN:$ORIGINAL_PATH" run_fg 77 --pre-plan 'crates/main/**'
assert_rc 0 'malformed rate-limit response still lets pre-plan proceed'
assert_stderr '' 'malformed rate-limit response is silent'
[ ! -s "$RATE_SLEEP_LOG" ] || fail "malformed rate-limit response does not sleep: $(cat "$RATE_SLEEP_LOG")"
unset GH_RATE_LIMIT_BAD

# Compare diff paths with whitespace, renames, deletions and C-quoted UTF-8.
reset_case
write_blob 'docs/my file.md' 'old\n'
write_blob docs/new.md 'new\n'
write_blob docs/gone.md 'old\n'
write_blob 'docs/é.md' 'old\n'
write_blob 'docs/x"y.md' 'old\n'
GH_PRLIST='[{"number":11,"headRefName":"fix/quoted","changedFiles":5,"headRefOid":"3333333333333333333333333333333333333333","baseRefName":"main"}]'
export GH_PRLIST
cat >"$T/pr/11.diff" <<'DIFF'
diff --git "a/docs/my file.md" "b/docs/my file.md"
index 1111111..2222222 100644
--- "a/docs/my file.md"
+++ "b/docs/my file.md"
@@ -1 +1 @@
-old
+new
diff --git a/docs/old.md b/docs/new.md
similarity index 100%
rename from docs/old.md
rename to docs/new.md
diff --git a/docs/gone.md b/docs/gone.md
deleted file mode 100644
--- a/docs/gone.md
+++ /dev/null
diff --git "a/docs/\303\251.md" "b/docs/\303\251.md"
index 1111111..2222222 100644
--- "a/docs/\303\251.md"
+++ "b/docs/\303\251.md"
@@ -1 +1 @@
-old
+new
diff --git "a/docs/x\"y.md" "b/docs/x\"y.md"
index 1111111..2222222 100644
--- "a/docs/x\"y.md"
+++ "b/docs/x\"y.md"
@@ -1 +1 @@
-old
+new
DIFF
run_fg 77 --paths 'docs/my file.md,docs/new.md,docs/gone.md,docs/é.md,docs/x"y.md' --new 'docs/my file.md,docs/new.md,docs/gone.md,docs/é.md,docs/x"y.md' --dry
assert_rc 0 'compare names decode paths with spaces, renames, deletions and quoted UTF-8'
assert_line 'OVERLAP docs/my file.md PR #11' 'space-containing compare path is reported'
assert_line 'OVERLAP docs/new.md PR #11' 'pure rename destination is reported'
assert_line 'OVERLAP docs/gone.md PR #11' 'deleted compare path is reported'
assert_line 'OVERLAP docs/é.md PR #11' 'quoted UTF-8 compare path is decoded'
assert_line 'OVERLAP docs/x"y.md PR #11' 'escaped quote in compare path is decoded'

# Twenty open PRs exercise the cold cache, a warm second call and a moved head.
reset_case
python3 - "$T/prlist-20.json" <<'PY'
import json,sys
rows=[]
for n in range(1,21):
  rows.append({"number":n,"headRefName":"fix/other-%d"%n,"changedFiles":1,"headRefOid":"%040x"%n,"baseRefName":"main"})
with open(sys.argv[1],"w") as f: json.dump(rows,f)
PY
GH_PRLIST_JSON="$(cat "$T/prlist-20.json")"
export GH_PRLIST_JSON
_n=1
while [ "$_n" -le 20 ]; do
  printf '%s\n' docs/tui.md >"$T/pr/$_n.names"
  printf 'diff --git a/docs/tui.md b/docs/tui.md\nindex 1111111..2222222 100644\n--- a/docs/tui.md\n+++ b/docs/tui.md\n@@ -1 +1 @@\n-old\n+new\n' >"$T/pr/$_n.diff"
  _n=$((_n + 1))
done
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 '20-PR cold cache fixture'
[ "$(grep -c '^api repos/aakshintala/fiber/compare/' "$T/gh.log")" = 20 ] || fail "20-PR cold cache makes 20 compare calls: $(cat "$T/gh.log")"
[ "$(grep -c '^pr diff ' "$T/gh.log")" = 0 ] || fail "20-PR cacheable path does not use pr diff: $(cat "$T/gh.log")"
_n=1
while [ "$_n" -le 20 ]; do
  _sha=$(printf '%040x' "$_n")
  [ "$(grep -c "^api repos/aakshintala/fiber/compare/main...$_sha " "$T/gh.log")" = 1 ] || fail "cold cache fetches PR $_n exactly once: $(cat "$T/gh.log")"
  _n=$((_n + 1))
done
: >"$T/gh.log"
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'unchanged PR heads use cached diffs'
[ "$(grep -c '^api repos/aakshintala/fiber/compare/' "$T/gh.log")" = 0 ] || fail "unchanged PR heads make no compare calls: $(cat "$T/gh.log")"
[ "$(grep -c '^pr diff ' "$T/gh.log")" = 0 ] || fail "unchanged PR heads make no pr diff calls: $(cat "$T/gh.log")"
GH_PRLIST_JSON=$(python3 - "$T/prlist-20.json" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1]))
for row in rows:
  if row["number"] == 7:
    row["headRefOid"] = "f" * 40
print(json.dumps(rows))
PY
)
export GH_PRLIST_JSON
: >"$T/gh.log"
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'moved PR head refreshes its cache'
[ "$(grep -c '^api repos/aakshintala/fiber/compare/' "$T/gh.log")" = 1 ] || fail "moved PR fetches exactly one compare diff: $(cat "$T/gh.log")"
[ "$(grep -c '^api repos/aakshintala/fiber/compare/.*...f' "$T/gh.log")" = 1 ] || fail "only moved PR is fetched: $(cat "$T/gh.log")"
[ "$(find "$T/fence-grant-cache/aakshintala/fiber/7" -type f | wc -l | tr -d ' ')" = 1 ] || fail 'publishing new head evicts prior cached head'
# A base change invalidates only that PR's compare entry.
GH_PRLIST_JSON=$(python3 - "$T/prlist-20.json" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1]))
for row in rows:
  if row["number"] == 7: row["headRefOid"] = "f" * 40; row["baseRefName"] = "release"
print(json.dumps(rows))
PY
)
export GH_PRLIST_JSON
: >"$T/gh.log"
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'changed PR base refreshes its cache'
[ "$(grep -c '^api repos/aakshintala/fiber/compare/' "$T/gh.log")" = 1 ] || fail "base change fetches only one PR: $(cat "$T/gh.log")"
grep -q '^api repos/aakshintala/fiber/compare/release\.\.\.ffffffffffffffffffffffffffffffffffffffff ' "$T/gh.log" || fail "base change fetches PR 7 at its new base only: $(cat "$T/gh.log")"
# Compare failures use pr diff, and that fallback is deliberately uncached.
GH_PRLIST_JSON=$(python3 - "$T/prlist-20.json" <<'PY'
import json,sys
rows=json.load(open(sys.argv[1]))
for row in rows:
  if row["number"] == 7: row["headRefOid"] = "f" * 40; row["baseRefName"] = "fallback"
print(json.dumps(rows))
PY
)
export GH_PRLIST_JSON
GH_COMPARE_FAIL_SHA=ffffffffffffffffffffffffffffffffffffffff
export GH_COMPARE_FAIL_SHA
: >"$T/gh.log"
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'compare fallback result is usable'
: >"$T/gh.log"
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'compare fallback result is not cached'
[ "$(grep -c '^pr diff 7 ' "$T/gh.log")" = 2 ] || fail "fallback is fetched again rather than cached: $(cat "$T/gh.log")"

# A successful but incomplete compare response falls back uncached to pr diff.
reset_case
GH_PRLIST_JSON='[{"number":7,"headRefName":"fix/mismatch","changedFiles":1,"headRefOid":"1647000000000000000000000000000000000000","baseRefName":"main"}]'
export GH_PRLIST_JSON
GH_COMPARE_MISMATCH_SHA=1647000000000000000000000000000000000000
export GH_COMPARE_MISMATCH_SHA
printf 'docs/tui.md\n' >"$T/pr/7.names"
printf 'diff --git a/docs/tui.md b/docs/tui.md\nindex 1111111..2222222 100644\n--- a/docs/tui.md\n+++ b/docs/tui.md\n@@ -1 +1 @@\n-old\n+new\n' >"$T/pr/7.diff"
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'section-count mismatch uses pr diff fallback'
[ "$(grep -c '^pr diff 7 ' "$T/gh.log")" = 2 ] || fail "section-count mismatch uses pr diff for names and diff: $(cat "$T/gh.log")"
[ "$(grep -c '^api repos/aakshintala/fiber/compare/main\.\.\.1647000000000000000000000000000000000000 ' "$T/gh.log")" = 2 ] || fail "section-count mismatch compare is retried without caching: $(cat "$T/gh.log")"
[ -z "$(find "$FENCE_GRANT_CACHE_DIR/aakshintala/fiber/7" -type f -print 2>/dev/null)" ] || fail 'section-count mismatch is not cached'
# A mismatch whose pr diff fallback also fails refuses the grant and caches nothing.
GH_DIFF_FAIL=7
export GH_DIFF_FAIL
: >"$T/gh.log"
run_fg 77 --paths docs/tui.md --dry
[ "$RC" != 0 ] || fail "section-count mismatch with failed fallback fails closed: stdout=$(cat "$T/out")"
[ -z "$(find "$FENCE_GRANT_CACHE_DIR/aakshintala/fiber/7" -type f -print 2>/dev/null)" ] || fail 'section-count mismatch with failed fallback is not cached'

# If an entry disappears after the existence check, treat the failed copy as a miss.
reset_case
source "$SCRIPT_DIR/../bin/lib/pr-diff.sh"
GH_PRLIST_JSON='[{"number":7,"headRefName":"fix/cache-race","changedFiles":1,"headRefOid":"1647eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","baseRefName":"main"}]'
export GH_PRLIST_JSON
printf 'docs/tui.md\n' >"$T/pr/7.names"
printf 'diff --git a/docs/tui.md b/docs/tui.md\nindex 1111111..2222222 100644\n--- a/docs/tui.md\n+++ b/docs/tui.md\n@@ -1 +1 @@\n-old\n+new\n' >"$T/pr/7.diff"
race_cache="$FENCE_GRANT_CACHE_DIR/aakshintala/fiber/7/1647eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-main.diff"
mkdir -p "${race_cache%/*}"
cp "$T/pr/7.diff" "$race_cache"
mkdir -p "$T/cp-race-bin"
REAL_CP=$(command -v cp)
RACE_CACHE_FILE="$race_cache"
RACE_CP_TRIGGERED="$T/cp-race-triggered"
export REAL_CP RACE_CACHE_FILE RACE_CP_TRIGGERED
cat >"$T/cp-race-bin/cp" <<'CP_RACE'
#!/usr/bin/env bash
if [ "${1:-}" = "$RACE_CACHE_FILE" ] && [ ! -e "$RACE_CP_TRIGGERED" ]; then
  rm -f "$1"
  : >"$RACE_CP_TRIGGERED"
  exit 1
fi
exec "$REAL_CP" "$@"
CP_RACE
chmod +x "$T/cp-race-bin/cp"
PATH="$T/cp-race-bin:$ORIGINAL_PATH"
export PATH
pr_diff_fetch_cached "$FW_GH" aakshintala/fiber 7 1 1647eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee main --allow-escape-sequences >"$T/cache-race.out" 2>"$T/cache-race.err"
RC=$?
[ "$RC" = 0 ] || fail "evicted cache entry is refetched: exit $RC; stderr=$(cat "$T/cache-race.err")"
cmp -s "$T/pr/7.diff" "$T/cache-race.out" || fail 'evicted cache entry returns the refetched diff'
[ -e "$T/cp-race-triggered" ] || fail 'cache copy shim deleted the entry after its existence check'
[ "$(grep -c '^api repos/aakshintala/fiber/compare/main\.\.\.1647eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee ' "$T/gh.log")" = 1 ] || fail "evicted cache entry makes one compare call: $(cat "$T/gh.log")"

reset_case
run_fg 77 --paths=docs/tui.md --dry
assert_rc 0 'paths equals form'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'paths equals output'

reset_case
run_fg 77 --paths='docs/{tui,tui}.md' --dry
assert_rc 0 'duplicate brace expansion'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'duplicate brace output'

reset_case
run_fg 77 --paths='crates/tui/src/turn/{group,group_tests}.rs' --dry
assert_rc 0 'multiple brace expansion'
assert_out "$(printf 'WIDE crates/tui/src/turn/group.rs is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWIDE crates/tui/src/turn/group_tests.rs is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT crates/tui/src/turn/group.rs\nWOULD-GRANT crates/tui/src/turn/group_tests.rs\nWOULD-GRANT')" 'multiple brace output'

reset_case
run_fg 77 --paths docs/tui.md --ranges 'docs/{tui,tui}.md:1-2' --dry
assert_rc 0 'ranges brace expansion'

reset_case
run_fg 77 --paths='crates/new/{one,two}.rs' '--new=crates/new/{one,two}.rs' --dry
assert_rc 0 'new paths brace expansion'
assert_out "$(printf 'WIDE crates/new/one.rs is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWIDE crates/new/two.rs is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT crates/new/one.rs\nWOULD-GRANT crates/new/two.rs\nWOULD-GRANT')" 'new path output'

reset_case
write_blob docs/tui.md 'needle\n'
set_pr 11 fix/other docs/tui.md
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --ranges=docs/tui.md:1-5 --expect=docs/tui.md:1:needle --ignore-pr=11 --ignore-ticket=77
assert_rc 0 'combined equals forms'
assert_out "$(printf 'GRANT docs/tui.md\nGRANT')" 'combined equals forms output'
grep -qxF 'Ranges: docs/tui.md:1-5' "$FW_RUN/fiber-88-fence-grant-1.md" || fail 'equals ranges recorded'

reset_case
run_fg 77 --paths docs/tui.md --reads='docs/{x}.md' --dry
assert_rc 0 'reads equals form and literal braces'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nREAD docs/{x}.md\nWOULD-GRANT')" 'reads brace stays literal'

reset_case
run_fg 77 --paths docs/tui.md --reads=docs/x.md
assert_rc 0 'reads writes grant file'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nGRANT docs/tui.md\nREAD docs/x.md\nGRANT')" 'reads output order'
tail -n 2 "$FW_RUN/fiber-77-fence-grant-1.md" >"$T/reads-tail"
[ "$(cat "$T/reads-tail")" = "$(printf 'Reads:\n- docs/x.md')" ] || fail 'Reads is the final grant-file section'

# A read in a live lane grant stops the hold probe at the exact Reads: line.
reset_case
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/other.md\n\nReads:\n- docs/events.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/events.md --dry
assert_rc 0 'read path does not hold'
assert_out "$(printf 'WIDE docs/events.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/events.md\nWOULD-GRANT')" 'read path output'

reset_case
run_fg 77 --paths crates/tui/ --dry
assert_rc 0 'existing directory path'
assert_out "$(printf 'WIDE crates/tui/ is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT crates/tui/\nWOULD-GRANT')" 'directory path output'

# --- Exit 0: ordinary open-PR overlaps are advisory --------------------------
reset_case
set_pr 11 fix/other docs/tui.md
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'open PR overlap is advisory'
assert_out "$(printf 'OVERLAP docs/tui.md PR #11\nWIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'open PR overlap output'
assert_no_grant 'open PR overlap dry run'

# --- Exit 1: exclusive sweep claim remains held -------------------------------
reset_case
FILE_CLAIM_LIST=$(printf 'docs/tui.md\tsweep-4226\tplan\t0\tt:stub\t\n')
export FILE_CLAIM_LIST
run_fg 77 --paths docs/tui.md --dry
assert_rc 1 'sweep claim remains exclusive'
assert_out 'HELD docs/tui.md by lane sweep-4226' 'sweep claim output'
log="$FW_RUN/fence-grant-refusals.tsv"
[ "$(wc -l <"$log" | tr -d ' ')" = 1 ] || fail 'dry refusal writes one log row'
IFS="$(printf '\t')" read -r logged_at logged_ticket logged_kind logged_path logged_holder logged_age <"$log"
[[ "$logged_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail "refusal timestamp is UTC ISO 8601: $logged_at"
[ "$logged_ticket|$logged_kind|$logged_path|$logged_holder|$logged_age" = '77|DRY-REFUSE|docs/tui.md|lane sweep-4226|0' ] || fail 'dry refusal row fields'
assert_no_grant 'sweep claim'

reset_case
FILE_CLAIM_MODE=refuse
FILE_CLAIM_LIST=$(printf 'docs\tfiber-77\tplan\t17\tt:stub\t\n')
export FILE_CLAIM_MODE FILE_CLAIM_LIST
run_fg 77 --paths docs/tui.md
assert_rc 1 'file-claim refusal remains a refusal for child path'
assert_line 'HELD docs/tui.md by lane #77' 'file-claim refusal output'
[ "$(cut -f2- "$FW_RUN/fence-grant-refusals.tsv")" = "$(printf '77\tREFUSE\tdocs/tui.md\tlane #77\t17')" ] || fail 'directory claim age is logged for file-claim refusal'

reset_case
FILE_CLAIM_LIST=$(printf 'docs\tsweep-4226\tplan\t17\tt:stub\t\n')
export FILE_CLAIM_LIST
run_fg 77 --paths docs/tui.md --dry
assert_rc 1 'directory sweep claim remains exclusive for child path'
assert_out 'HELD docs/tui.md by lane sweep-4226' 'directory sweep claim output'
[ "$(cut -f2- "$FW_RUN/fence-grant-refusals.tsv")" = "$(printf '77\tDRY-REFUSE\tdocs/tui.md\tlane sweep-4226\t17')" ] || fail 'directory claim age is logged for held child path'

reset_case
FILE_CLAIM_LIST=$(printf 'docs/tui.md\tsweep-4226\tplan\t17\tt:stub\t\n')
export FILE_CLAIM_LIST
run_fg 77 --paths docs/tui.md
assert_rc 1 'non-dry sweep refusal stays held'
assert_out 'HELD docs/tui.md by lane sweep-4226' 'non-dry sweep refusal output'
[ "$(cut -f2- "$FW_RUN/fence-grant-refusals.tsv")" = "$(printf '77\tREFUSE\tdocs/tui.md\tlane sweep-4226\t17')" ] || fail 'non-dry refusal row and holder age'
assert_no_grant 'non-dry sweep refusal'

reset_case
FILE_CLAIM_LIST=$(printf 'docs/tui.md\tsweep-4226\tplan\t17\tt:stub\t\n')
export FILE_CLAIM_LIST
mkdir "$FW_RUN/fence-grant-refusals.tsv"
run_fg 77 --paths docs/tui.md --dry
assert_rc 1 'refusal log failure stays held'
assert_out 'HELD docs/tui.md by lane sweep-4226' 'refusal log failure output'
assert_no_grant 'refusal log failure'

reset_case
FILE_CLAIM_LIST=$(printf 'docs/tui.md\tsweep-4226\tplan\t0\tt:stub\t\n')
export FILE_CLAIM_LIST
run_fg 4226 --paths docs/tui.md --dry
assert_rc 1 'same-ticket sweep claim remains exclusive'
assert_out 'HELD docs/tui.md by lane sweep-4226' 'same-ticket sweep claim output'

reset_case
FILE_CLAIM_LIST=$(printf 'docs/tui.md\tsweep-4226\tplan\t0\tt:stub\t\n')
export FILE_CLAIM_LIST
run_fg 77 --paths docs/tui.md --ignore-ticket 4226 --dry
assert_rc 1 'ignored-ticket sweep claim remains exclusive'
assert_out 'HELD docs/tui.md by lane sweep-4226' 'ignored-ticket sweep claim output'

reset_case
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\nRanges: none\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'live lane overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'live lane overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'live lane overlap grants'

reset_case
printf 'Files granted: docs/tui.md\n' >"$FW_RUN/fiber-77-notes.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'notes-only lane overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'notes overlap source'
assert_line 'WOULD-GRANT docs/tui.md' 'notes overlap grants'

reset_case
printf 'Files granted: docs/tui.md\n' >"$FW_RUN/fiber-77-notes.md"
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'matching note and grant overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'deduplicated ordinary lane overlap'
[ "$(grep -c '^OVERLAP docs/tui.md lane #77$' "$T/out")" = 1 ] || fail 'matching note and grant overlap prints once'
assert_line 'WOULD-GRANT docs/tui.md' 'matching note and grant grants'

reset_case
cat >"$FW_RUN/fiber-77-fence-grant-1.md" <<'GRANT'
Grant 1

Ticket: 77
Paths:
- crates/a/tests.rs
- crates/b/tests.rs
- crates/c/tests.rs
Ranges: none

## Ruling
The refused `crates/d/tests.rs` sits in `crates/`.
GRANT
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths crates/d/tests.rs --dry
assert_rc 0 'headed grant prose does not hold a refused file'

reset_case
printf 'Grant 1\n\nTicket: 77\nThis hand-written fence grants docs/tui.md.\n\nReads:\n- docs/events.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'hand-written grant overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'legacy grant overlap'
assert_line 'WOULD-GRANT docs/tui.md' 'legacy grant overlap grants'

reset_case
printf 'Grant 1\n\nTicket: 77\nPart: 1\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
printf 'Grant 2\n\nTicket: 77\nPart: 2\nPaths:\n- docs/events.md\n' >"$FW_RUN/fiber-77-fence-grant-2.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'part-1 grant does not hold part-2 lane'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'part-specific grant output'

reset_case
run_fg 77 --paths docs/tui.md --part 2
assert_rc 0 'part-2 grant write'
grep -qxF 'Part: 2' "$FW_RUN/fiber-77-fence-grant-1.md" || fail 'grant file records its part'

reset_case
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\nRanges: docs/tui.md:3700-3710\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --ranges docs/tui.md:192-200 --dry
assert_rc 0 'ranged grant frees outside window'
assert_out "$(printf 'WOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'outside window output'

reset_case
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\nRanges: docs/tui.md:3700-3710\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --ranges docs/tui.md:3705-3706 --dry
assert_rc 0 'ranged grant overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'overlapping window output'
assert_line 'WOULD-GRANT docs/tui.md' 'overlapping ranged grant grants'

reset_case
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'fresh orphan grant overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'fresh orphan overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'fresh orphan overlap grants'
assert_not_contains 'mv ' 'fresh orphan has no destructive remedy'
grep -qxF 'list --lane fiber-77 --repo aakshintala/fiber' "$T/file-claim.log" || fail 'orphan liveness checks lane claims'

reset_case
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
FILE_CLAIM_LIST=$(printf 'docs/events.md\tfiber-77\tplan\t0\tt:stub\t\n')
export FILE_CLAIM_LIST
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'orphan grant with claims is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'orphan grant overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'orphan grant overlap grants'
assert_not_contains 'NO LIVE LANE' 'orphan grant with claims is not dead'

reset_case
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
touch -t 202001010000 "$FW_RUN/fiber-77-fence-grant-1.md"
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'old orphan grant expires'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'old orphan output'

reset_case
sleep 300 &
PI_PID=$!
printf '%s\n' "$PI_PID" >"$FW_RUN/fiber-77-pi.pid"
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'live Mac pi lane overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'Mac pi lane overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'Mac pi lane overlap grants'
kill "$PI_PID" 2>/dev/null || true
PI_PID=""

reset_case
printf 'Grant 1\n\nTicket: 88\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-88-fence-grant-1.md"
SSH_OUT=$'FWSEC=UPTIME\nFWSEC=AGENTS\n[]\nFWSEC=DELEGATE\nDELEGATEOK\nFWSEC=DSESS\n{"ok":true,"sessions":[]}\nDSESSJSONOK\nFWSEC=PILANES\nfiber-88\nPILANESOK\nFWSEC=END'
export SSH_OUT
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'live box pi lane overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #88' 'box pi lane overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'box pi lane overlap grants'

reset_case
sleep 300 &
DJ_PID=$!
write_delegate_job job-a RUNNING "$DJ_PID" /w/fiber-worktrees/tests/77-grid-read-ratchet
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
run_fg 88 --paths docs/tui.md --dry
kill "$DJ_PID" 2>/dev/null || true
assert_rc 0 'live Mac delegate lane overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'Mac delegate lane overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'Mac delegate lane overlap grants'

reset_case
unset FW_DELEGATE_DIR
sleep 300 &
DJ_PID=$!
write_delegate_job job-a RUNNING "$DJ_PID" /w/fiber-worktrees/tests/77-grid-read-ratchet
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-77\tgrant\t0\tt:stub\t\n')"
export FILE_CLAIM_LIST
run_fg 88 --paths docs/tui.md --dry
kill "$DJ_PID" 2>/dev/null || true
assert_rc 0 'Mac delegate probe reads under TMPDIR by default'
assert_line 'OVERLAP docs/tui.md lane #77' 'TMPDIR delegate lane overlap output'
assert_not_contains 'STALE' 'TMPDIR delegate claim is not stale'

reset_case
unset FW_DELEGATE_DIR
sleep 300 &
DJ_PID=$!
FW_DELEGATE_DIR="$XDG_CACHE_HOME/delegate/jobs"
write_delegate_job job-a RUNNING "$DJ_PID" /w/fiber-worktrees/tests/77-grid-read-ratchet
unset FW_DELEGATE_DIR
rmdir "$TMPDIR/delegate-jobs"
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-77\tgrant\t0\tt:stub\t\n')"
export FILE_CLAIM_LIST
run_fg 88 --paths docs/tui.md --dry
kill "$DJ_PID" 2>/dev/null || true
assert_rc 0 'Mac delegate probe reads the cache writer dir by default'
assert_line 'OVERLAP docs/tui.md lane #77' 'cache delegate lane overlap output'
assert_not_contains 'STALE' 'cache delegate claim is not stale'

reset_case
unset FW_DELEGATE_DIR
rmdir "$TMPDIR/delegate-jobs"
run_fg 77 --paths docs/tui.md
assert_error 'Mac delegate probe with no default job directory' 'ERROR mac delegate lanes: registry directory missing'

reset_case
sleep 300 &
DJ_PID=$!
write_delegate_job job-a DONE "$DJ_PID" /w/fiber-worktrees/tests/77-grid-read-ratchet
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
touch -t 202001010000 "$FW_RUN/fiber-77-fence-grant-1.md"
run_fg 88 --paths docs/tui.md --dry
kill "$DJ_PID" 2>/dev/null || true
assert_rc 0 'finished delegate job holds nothing'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'finished delegate job output'

reset_case
sleep 300 &
DJ_PID=$!
write_delegate_job job-a RUNNING "$DJ_PID" /w/fiber-worktrees/tests/77-grid-read-ratchet
printf '%s\n' "$DJ_PID" >"$FW_RUN/fiber-77-pi.pid"
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
run_fg 88 --paths docs/tui.md --dry
kill "$DJ_PID" 2>/dev/null || true
assert_rc 0 'lane in both sources overlaps once'
assert_line 'OVERLAP docs/tui.md lane #77' 'deduplicated overlap output'
[ "$(grep -c '^OVERLAP docs/tui.md lane #77$' "$T/out")" = 1 ] || fail 'a lane in both sources prints one overlap'
assert_line 'WOULD-GRANT docs/tui.md' 'deduplicated overlap grants'

reset_case
write_delegate_job job-a RUNNING 2147483646 /w/fiber-worktrees/tests/77-grid-read-ratchet
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
touch -t 202001010000 "$FW_RUN/fiber-77-fence-grant-1.md"
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'dead delegate supervisor holds nothing'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'dead delegate supervisor output'

reset_case
printf 'Grant 1\n\nTicket: 88\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-88-fence-grant-1.md"
SSH_OUT=$'FWSEC=UPTIME\nFWSEC=AGENTS\n[]\nFWSEC=DELEGATE\nfiber-88\nDELEGATEOK\nFWSEC=DSESS\n{"ok":true,"sessions":[]}\nDSESSJSONOK\nFWSEC=PILANES\nPILANESOK\nFWSEC=END'
export SSH_OUT
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'live box delegate lane overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #88' 'box delegate lane overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'box delegate lane overlap grants'

reset_case
write_blob docs/tui.md $'one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n'
set_pr 11 fix/other docs/tui.md
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/tui.md b/docs/tui.md
index 1111111..2222222 100644
--- a/docs/tui.md
+++ b/docs/tui.md
@@ -3,2 +3,2 @@
-three
+THREE
@@ -8 +8 @@
-eight
+EIGHT
DIFF
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'whole-file PR overlap is advisory'
assert_line 'OVERLAP docs/tui.md PR #11' 'whole-file PR overlap line'
assert_line 'WOULD-GRANT docs/tui.md' 'whole-file PR overlap grants'

reset_case
set_pr 11 fix/other docs/tui.md
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/tui.md b/docs/tui.md
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/docs/tui.md
@@ -0,0 +1,1 @@
+new
DIFF
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'PR-added file overlap is advisory'
assert_line 'OVERLAP docs/tui.md PR #11' 'PR-added file overlap line'
assert_line 'WOULD-GRANT docs/tui.md' 'PR-added file overlap grants'

reset_case
set_pr 11 fix/other docs/tui.md
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/tui.md b/docs/tui.md
index 1111111..2222222 100644
--- a/docs/tui.md
+++ b/docs/tui.md
@@ -3,2 +3,2 @@
-three
+THREE
DIFF
run_fg 77 --paths docs/tui.md --ranges docs/tui.md:1-2 --dry
assert_rc 0 'requested range outside PR hunk'
assert_out "$(printf 'WOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'non-overlap range output'
reset_case
set_pr 11 fix/other docs/tui.md
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/tui.md b/docs/tui.md
index 1111111..2222222 100644
--- a/docs/tui.md
+++ b/docs/tui.md
@@ -3,2 +3,2 @@
-three
+THREE
DIFF
run_fg 77 --paths docs/tui.md --ranges docs/tui.md:3-4 --dry
assert_rc 0 'requested range may overlap PR hunk'
assert_line 'OVERLAP docs/tui.md PR #11' 'overlapping range overlap line'
assert_line 'WOULD-GRANT docs/tui.md' 'overlapping range grants'

reset_case
set_pr 11 fix/other docs/tui.md
run_fg 77 --paths docs/tui.md --ignore-pr 11 --dry
assert_rc 0 'ignore PR holder'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'ignore PR output'
reset_case
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --ignore-ticket 77 --dry
assert_rc 0 'ignore ticket holder'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'ignore ticket output'
reset_case
printf 'Grant 1\n\nTicket: 66\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-66-fence-grant-1.md"
printf 'Grant 1\n\nTicket: 77\nPaths:\n- docs/tui.md\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-66","status":"busy"},{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --ignore-ticket 66 --ignore-ticket 77 --dry
assert_rc 0 'multiple ignored tickets'
assert_line 'WOULD-GRANT docs/tui.md' 'multiple ignored tickets output'

reset_case
set_pr 11 fix/other docs/tui.md
GH_PRLIST='[{"number":11,"headRefName":"fix/other"},{"number":12,"headRefName":"fix/another"}]'
export GH_PRLIST
printf '%s\n' docs/tui.md >"$T/pr/12.names"
printf 'diff --git a/docs/tui.md b/docs/tui.md\nindex 1111111..2222222 100644\n' >"$T/pr/12.diff"
run_fg 77 --paths docs/tui.md --ignore-pr 11 --ignore-pr 12 --dry
assert_rc 0 'multiple ignored PRs'
assert_line 'WOULD-GRANT docs/tui.md' 'multiple ignored PRs output'

reset_case
set_pr 11 x/77-slug docs/tui.md
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'own ticket PR skipped'
assert_out "$(printf 'OWN skipping PR #11: its branch names ticket 77\nWIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'own PR output'
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'same PR overlap is advisory for another ticket'
assert_line 'OVERLAP docs/tui.md PR #11' 'other ticket sees PR overlap'
assert_line 'WOULD-GRANT docs/tui.md' 'other ticket gets grant'

reset_case
GH_PRLIST='[{"number":11}]'
export GH_PRLIST
printf '%s\n' docs/tui.md >"$T/pr/11.names"
printf 'diff --git a/docs/tui.md b/docs/tui.md\n' >"$T/pr/11.diff"
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'PR without branch name overlaps but is not own'
assert_line 'OVERLAP docs/tui.md PR #11' 'missing branch name overlap'

# 406 fallback preserves renamed paths, ordinary hunk holds, additions and patchless whole-file holds.
reset_case
set_pr 11 fix/other docs/tui.md
GH_PRLIST='[{"number":11,"headRefName":"fix/other","changedFiles":4}]'
export GH_PRLIST
printf '%s\n' docs/tui.md crates/a/tests.rs main_journeys.rs bin/job-record >"$T/pr/11.names"
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/events.md b/docs/tui.md
similarity index 90%
rename from docs/events.md
rename to docs/tui.md
index 1111111..2222222 100644
--- a/docs/events.md
+++ b/docs/tui.md
@@ -3,2 +3,2 @@
-three
+THREE
diff --git a/crates/a/tests.rs b/crates/a/tests.rs
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/crates/a/tests.rs
@@ -0,0 +1,1 @@
+new
diff --git a/main_journeys.rs b/main_journeys.rs
index 1111111..2222222 100644
--- a/main_journeys.rs
+++ b/main_journeys.rs
@@ -3,2 +3,2 @@
-three
+THREE
diff --git a/bin/job-record b/bin/job-record
index 1111111..2222222 100644
DIFF
cat >"$T/pr/11.files.json" <<'FILES'
[
  {"filename":"docs/tui.md","previous_filename":"docs/events.md","status":"renamed","patch":"@@ -3,2 +3,2 @@\n-three\n+THREE"},
  {"filename":"crates/a/tests.rs","status":"added","patch":"@@ -0,0 +1,1 @@\n+new"},
  {"filename":"main_journeys.rs","status":"modified","patch":"@@ -3,2 +3,2 @@\n-three\n+THREE"},
  {"filename":"bin/job-record","status":"modified"}
]
FILES
run_fg 77 --paths docs/tui.md,docs/events.md,crates/a/tests.rs,main_journeys.rs,bin/job-record --ranges 'docs/tui.md:3-4,docs/events.md:1-2,crates/a/tests.rs:1-2,main_journeys.rs:3-4,bin/job-record:5-6' --dry
assert_rc 0 'ordinary diff fixture with rename, addition, modification and patchless file'
ordinary_pr_holds=$(cat "$T/out")
GH_DIFF_406_PR=11
export GH_DIFF_406_PR
run_fg 77 --paths docs/tui.md,docs/events.md,crates/a/tests.rs,main_journeys.rs,bin/job-record --ranges 'docs/tui.md:3-4,docs/events.md:1-2,crates/a/tests.rs:1-2,main_journeys.rs:3-4,bin/job-record:5-6' --dry
assert_rc 0 '406 API fallback returns equivalent PR holds'
[ "$(cat "$T/out")" = "$ordinary_pr_holds" ] || fail "406 API fallback holds differ from ordinary diff: $(cat "$T/out") vs $ordinary_pr_holds"
assert_line 'OVERLAP docs/events.md PR #11' '406 fallback includes the renamed source path'
assert_line 'OVERLAP bin/job-record PR #11' '406 fallback holds a file with no patch whole'
grep -qF 'api --paginate repos/aakshintala/fiber/pulls/11/files?per_page=100' "$T/gh.log" || fail '406 fallback reads paginated PR files API'
run_fg 77 --pre-plan 'crates/a/**'
assert_rc 0 'pre-plan name-only lookup falls back after HTTP 406'
assert_line 'WARN PRE-PLAN PR #11: 1 files under crates/a/**' 'pre-plan fallback counts paginated API filenames'

# A PR exceeding the files API cap fails closed with a PR-specific error.
reset_case
GH_PRLIST='[{"number":11,"headRefName":"fix/other","changedFiles":3001}]'
export GH_PRLIST GH_DIFF_406_PR=11
python3 - "$T/pr/11.files.json" <<'PY'
import json,sys
with open(sys.argv[1], "w") as f:
  json.dump([{"filename":"file-%04d.txt" % i,"status":"modified","patch":"@@ -1 +1 @@"} for i in range(3000)], f)
PY
run_fg 77 --paths docs/tui.md --dry
assert_rc 3 'over-3000 PR file list fails closed'
assert_contains 'ERROR gh pr diff 11' 'over-3000 error names the PR'
assert_contains 'PR #11' 'over-3000 diagnostic identifies the PR number'
assert_contains '3000' 'over-3000 error states the API limit'

# A correct existing path and symbol still goes through the holder sweep.
reset_case
write_blob docs/tui.md 'needle\n'
set_pr 11 fix/other docs/tui.md
run_fg 77 --paths docs/tui.md --expect docs/tui.md:1:needle --dry
assert_rc 0 'valid expect still checks then grants an overlap'
assert_not_contains 'NOSYMBOL' 'valid expect accepted'
assert_line 'OVERLAP docs/tui.md PR #11' 'valid expect overlap'

# --- Exit 2: bad arguments -----------------------------------------------------
USAGE='usage: fence-grant <ticket> --paths <comma list> [--ranges <file:start-end,...>] [--reads <comma list>] [--new <comma list>] [--expect <file:line:symbol,...>] [--repo <owner/name>] [--part <n>] [--ignore-pr <n>] [--ignore-ticket <n>] [--swept-to <comment id>] [--removes <symbol,...>] [--doc-heading <docs/file.md#heading> (review warning, not a grant)] [--pre-plan <path-shape>] [--empty] [--host mac|box] [--dry] | --require <ticket> --phase plan|build|ship
       non-sweep holds are advisory overlaps; sweep-* file claims remain exclusive'
reset_case
run_fg
assert_usage 'missing ticket'
reset_case
run_fg 12a --paths docs/tui.md
assert_usage 'non-digit ticket'
reset_case
run_fg 77 --dry
assert_usage 'missing paths'
reset_case
run_fg 77 --paths
assert_usage 'missing paths value'
reset_case
run_fg 77 --paths docs/tui.md --unknown
assert_usage 'unknown flag'
reset_case
run_fg 77 --paths docs/tui.md --ignore-pr 0
assert_usage 'zero ignore-pr'
reset_case
run_fg 77 --paths docs/tui.md --ignore-pr=011
assert_usage 'leading-zero ignore-pr'
reset_case
run_fg 77 --paths docs/tui.md --part two
assert_usage 'non-numeric part'
reset_case
run_fg 77 --paths docs/tui.md --ignore-ticket nope
assert_usage 'non-numeric ignored ticket'
reset_case
run_fg 77 --paths docs/tui.md --ignore-pr nope
assert_usage 'non-numeric ignored PR'

reset_case
run_fg 77 --paths docs/tui.md --ranges docs/events.md:1-3
assert_rc 2 'range outside paths'
assert_out 'ERROR --ranges names docs/events.md which is not under --paths' 'range outside paths output'
assert_stderr '' 'range outside paths stderr'
assert_no_grant 'range outside paths'

# --new only marks paths --paths already lists; alone it names that, not the
# generic usage line a caller once read as a grant (#1659).
reset_case
run_fg 77 --new docs/new.md
assert_rc 2 'new without paths'
assert_out '' 'new without paths stdout'
assert_stderr 'fence-grant: --new marks paths that --paths already lists; add them to --paths too' 'new without paths stderr'
assert_no_probes 'new without paths'
assert_no_grant 'new without paths'

reset_case
run_fg 77 --paths docs/tui.md:310-372 --dry
assert_rc 2 'paths with line range'
assert_out '' 'paths with line range stdout'
assert_stderr 'ERROR a line range belongs in --ranges, not --paths: docs/tui.md:310-372' 'paths with line range stderr'
assert_no_probes 'paths with line range'
assert_no_grant 'paths with line range'
reset_case
run_fg 77 --paths docs/tui.md --ranges docs/tui.md:one-3
assert_usage 'non-numeric range'
reset_case
run_fg 77 --paths docs/tui.md --ranges docs/tui.md:4-3
assert_usage 'reversed range'
reset_case
run_fg 77 --paths docs/tui.md --expect docs/tui.md:needle
assert_rc 2 'expect without line'
assert_out '' 'expect without line stdout'
assert_stderr "$USAGE" 'expect without line usage'
assert_no_grant 'expect without line'

for bad_repo in '' noslash a/b/c /x x/; do
  reset_case
  run_fg 77 --paths docs/tui.md --repo "$bad_repo"
  assert_usage "invalid repo $bad_repo"
done
reset_case
run_fg 77 --paths docs/tui.md --repo
assert_usage 'missing repo value'

# --- Exit 3: each failed or unparseable probe fails closed --------------------
reset_case
GH_SHA_FAIL=1
run_fg 77 --paths docs/tui.md
assert_error 'tree SHA lookup failure' 'ERROR gh tree SHA main sha stub failure '
! grep -q 'git/trees/' "$T/gh.log" || fail 'failed SHA lookup fetches no tree'

reset_case
GH_SHA_FAIL=1 GH_SHA_ERROR='API rate limit exceeded'
run_fg 77 --paths docs/tui.md
assert_error 'tree SHA rate limit' 'ERROR gh tree SHA main API rate limit exceeded '

reset_case
GH_TREE_FAIL=1 GH_TREE_ERROR='API rate limit exceeded'
rm -rf "$FW_TREE_CACHE"
run_fg 77 --paths docs/tui.md
assert_error 'tree fetch rate limit' 'ERROR gh trees main API rate limit exceeded '
[ ! -e "$FW_TREE_CACHE/aaaaaaaa.tree" ] || fail 'rate limited fetch leaves cache entry'

reset_case
GH_TREE_FAIL=1
export GH_TREE_FAIL
rm -rf "$FW_TREE_CACHE"
run_fg 77 --paths docs/tui.md
assert_error 'tree fetch failure' 'ERROR gh trees main tree stub failure '

reset_case
GH_TREE_JSON='not-json'
export GH_TREE_JSON
rm -rf "$FW_TREE_CACHE"
run_fg 77 --paths docs/tui.md
assert_error 'unparseable tree' 'ERROR tree of main unreadable or truncated'
[ ! -e "$FW_TREE_CACHE/aaaaaaaa.tree" ] || fail 'unparseable tree leaves cache entry'

reset_case
GH_TREE_JSON='{"truncated":true,"tree":[{"type":"blob","path":"docs/tui.md"}]}'
export GH_TREE_JSON
rm -rf "$FW_TREE_CACHE"
run_fg 77 --paths docs/tui.md
assert_error 'truncated tree' 'ERROR tree of main unreadable or truncated'
[ ! -e "$FW_TREE_CACHE/aaaaaaaa.tree" ] || fail 'truncated tree leaves cache entry'

reset_case
GH_TREE_JSON='{"truncated":false,"tree":[]}'
export GH_TREE_JSON
rm -rf "$FW_TREE_CACHE"
run_fg 77 --paths docs/tui.md
assert_error 'empty tree' 'ERROR tree of main is empty'

reset_case
write_blob docs/tui.md 'needle\n'
GH_BLOB_FAIL=1
export GH_BLOB_FAIL
run_fg 77 --paths docs/tui.md --expect docs/tui.md:1:needle
assert_error 'contents fetch failure' 'ERROR gh contents docs/tui.md blob stub failure '

reset_case
GH_PRLIST_FAIL=1
export GH_PRLIST_FAIL
run_fg 77 --paths docs/tui.md
assert_error 'PR list failure' 'ERROR gh pr list pr list stub failure '

reset_case
GH_PRLIST='not-json'
export GH_PRLIST
run_fg 77 --paths docs/tui.md
assert_error 'unparseable PR list' 'ERROR gh pr list '

reset_case
{
  printf '['
  i=1
  while [ "$i" -le 200 ]; do
    [ "$i" -eq 1 ] || printf ','
    printf '{"number":%s,"headRefName":"other"}' "$i"
    i=$((i + 1))
  done
  printf ']'
} >"$T/prlist-200.json"
GH_PRLIST_JSON="$(cat "$T/prlist-200.json")"
export GH_PRLIST_JSON
run_fg 77 --paths docs/tui.md
assert_error 'PR list reaches 200-entry limit' 'ERROR gh pr list truncated at 200'

reset_case
set_pr 11 fix/other docs/tui.md
GH_DIFFN_FAIL=11
export GH_DIFFN_FAIL
run_fg 77 --paths docs/tui.md
assert_error 'PR names fetch failure' 'ERROR gh pr diff 11 pr names stub failure '

reset_case
set_pr 11 fix/other docs/tui.md
GH_DIFF_FAIL=11
export GH_DIFF_FAIL
run_fg 77 --paths docs/tui.md
assert_error 'full PR diff fetch failure' 'ERROR gh pr diff 11 pr diff stub failure '

reset_case
printf '[{"number":11,"headRefName":"fix/other"}]' >"$T/prlist"
GH_PRLIST="$(cat "$T/prlist")"
export GH_PRLIST
printf '%s\n' docs/tui.md >"$T/pr/11.names"
run_fg 77 --paths docs/tui.md
assert_error 'empty full PR diff' 'ERROR gh pr diff 11 '

reset_case
CLAUDE_FAIL=1
export CLAUDE_FAIL
run_fg 77 --paths docs/tui.md
assert_error 'Claude command failure' 'ERROR claude agents claude stub failure '

reset_case
CLAUDE_JSON='not-json'
export CLAUDE_JSON
run_fg 77 --paths docs/tui.md
assert_error 'unparseable Claude output' 'ERROR claude agents '

reset_case
SSH_FAIL=1
export SSH_FAIL
run_fg 77 --paths docs/tui.md
assert_error 'ssh command failure' 'ERROR ssh box exit 255: ssh stub failure '
[ "$(wc -l <"$T/ssh.log" | tr -d ' ')" = 1 ] || fail "failed probe runs ssh once: $(cat "$T/ssh.log")"

# Keep the Mac probe healthy so this exercises the box command failure path.
reset_case
cat >"$T/claude-ok" <<'CLAUDE_OK'
#!/usr/bin/env bash
printf '[]'
CLAUDE_OK
chmod +x "$T/claude-ok"
FW_CLAUDE="$T/claude-ok"
PATH="$T/stubs:$ORIGINAL_PATH"
SSH_EXEC=1 CLAUDE_FAIL=1 CLAUDE_FAIL_WITH_OUTPUT=1
export FW_CLAUDE PATH SSH_EXEC CLAUDE_FAIL CLAUDE_FAIL_WITH_OUTPUT
run_fg 77 --paths docs/tui.md
assert_rc 3 'box Claude command failure'
assert_contains 'ERROR box claude agents' 'box Claude command failure output'
assert_no_grant 'box Claude command failure'
FW_CLAUDE="$T/stubs/claude"
export FW_CLAUDE
reset_case
SSH_OUT='broken markers'
export SSH_OUT
run_fg 77 --paths docs/tui.md
assert_error 'ssh output missing markers' 'ERROR ssh box exit 0: no stderr; output lacks the FWSEC markers'
[ "$(wc -l <"$T/ssh.log" | tr -d ' ')" = 1 ] || fail "markerless probe runs ssh once: $(cat "$T/ssh.log")"

reset_case
SSH_OUT=$'FWSEC=UPTIME\nFWSEC=AGENTS\n[]\nFWSEC=DELEGATE\nDELEGATEOK\nFWSEC=DSESS\n{"ok":true,"sessions":[]}\nDSESSJSONOK\nFWSEC=PILANES\nfiber-88\nFWSEC=END'
export SSH_OUT
run_fg 77 --paths docs/tui.md
assert_error 'box pi section missing marker' 'ERROR box pi lanes: no PILANESOK marker'

reset_case
SSH_OUT=$'FWSEC=UPTIME\nFWSEC=AGENTS\n[]\nFWSEC=DELEGATE\nDELEGATEOK\nFWSEC=DSESS\n{"ok":true,"sessions":[]}\nDSESSJSONOK\nFWSEC=PILANES\nFWSEC=END'
SSH_STDERR='cd: no such file or directory'
export SSH_OUT SSH_STDERR
run_fg 77 --paths docs/tui.md
assert_error 'box pi section shows probe stderr' 'ERROR box pi lanes: no PILANESOK marker; box stderr: cd: no such file or directory '

reset_case
rm -rf "$FW_RUN"
run_fg 77 --paths docs/tui.md
assert_error 'Mac pi probe missing run directory' 'ERROR mac pi lanes: run directory missing'

reset_case
SSH_OUT=$'FWSEC=UPTIME\nFWSEC=AGENTS\n[]\nFWSEC=DELEGATE\nfiber-88\nFWSEC=DSESS\n{"ok":true,"sessions":[]}\nDSESSJSONOK\nFWSEC=PILANES\nPILANESOK\nFWSEC=END'
export SSH_OUT
run_fg 77 --paths docs/tui.md
assert_error 'box delegate section missing marker' 'ERROR box delegate lanes: no DELEGATEOK marker'

reset_case
rm -rf "$T/delegate-jobs"
run_fg 77 --paths docs/tui.md
assert_error 'Mac delegate probe missing registry' 'ERROR mac delegate lanes: registry directory missing'

reset_case
mkdir "$FW_RUN/.fence-grant.lock"
FW_LOCK_TRIES=1 FW_LOCK_POLL=0 run_fg 77 --paths docs/tui.md
assert_error 'grant lock timeout' "ERROR cannot lock $FW_RUN/.fence-grant.lock"
reset_case
mkdir "$FW_RUN/.fence-grant.lock"
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'dry run ignores held lock'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'dry run with held lock output'
assert_no_grant 'dry run with held lock'

reset_case
mkdir -p "$T/missing-parent"
ln -s "$T/missing-parent/no-such-dir/grant.md" "$FW_RUN/fiber-77-fence-grant-1.md"
run_fg 77 --paths docs/tui.md
assert_rc 3 'grant write failure'
assert_out "ERROR cannot write $FW_RUN/fiber-77-fence-grant-1.md" 'grant write failure output'
[ -z "$(find "$FW_RUN" -type f -name 'fiber-*-fence-grant*.md' -print)" ] || fail 'grant write failure: wrote regular grant file'
[ -L "$FW_RUN/fiber-77-fence-grant-1.md" ] || fail 'write failure symlink fixture remains'

# --- Exit 4: invalid grant meaning and suggestions ---------------------------
reset_case
run_fg 77 --paths crates/turn/src/group.rs,crates/turn/src/group_tests.rs --dry
assert_rc 4 'missing paths suggestions'
assert_out "$(printf 'MISSING crates/turn/src/group.rs\n  did you mean: crates/tui/src/turn/group.rs\nMISSING crates/turn/src/group_tests.rs\n  did you mean: crates/tui/src/turn/group_tests.rs\nNO PROBE: 2 paths missing, no hold check ran; move them to --new')" 'missing path suggestion output'
assert_no_grant 'missing paths suggestions'

reset_case
set_pr 11 fix/other docs/tui.md
run_fg 77 --paths crates/turn/src/new.rs,docs/tui.md --new crates/turn/src/new.rs --dry
assert_rc 0 'new path accepted before advisory PR overlap'
assert_not_contains 'MISSING' 'new path is not missing'
assert_line 'OVERLAP docs/tui.md PR #11' 'other path overlaps PR'
assert_line 'WOULD-GRANT docs/tui.md' 'other path is granted'

reset_case
GH_TREE_JSON='{"truncated":false,"tree":[{"type":"blob","path":"crates/extensions/src/process/tests.rs"},{"type":"blob","path":"crates/extensions/src/process_tests.rs"}]}'
export GH_TREE_JSON
rm -rf "$FW_TREE_CACHE"
write_blob crates/extensions/src/process/tests.rs "$(python3 -c 'print("quiet\n" * 3153 + "other\n", end="")')"
write_blob crates/extensions/src/process_tests.rs "$(python3 -c 'print("quiet\n" * 3153 + "envelope_line\n", end="")')"
run_fg 77 --paths crates/extensions/src/process/tests.rs --expect crates/extensions/src/process/tests.rs:3154:envelope_line --dry
assert_rc 4 'expected symbol absent'
assert_out "$(printf 'NOSYMBOL crates/extensions/src/process/tests.rs:3154 does not hold envelope_line\n  did you mean: crates/extensions/src/process_tests.rs:3154\nNO PROBE: 1 path or symbol missing, no hold check ran; correct missing --paths/--expect entries')" 'NOSYMBOL suggestion output'
grep -qF 'contents/crates/extensions/src/process/tests.rs?ref=main' "$T/gh.log" || fail 'original blob fetched'
grep -qF 'contents/crates/extensions/src/process_tests.rs?ref=main' "$T/gh.log" || fail 'alternate blob fetched'
! cmp -s "$T/blobs/crates/extensions/src/process/tests.rs" "$T/blobs/crates/extensions/src/process_tests.rs" || fail 'same-basename fixture contents differ'
assert_no_grant 'expected symbol absent'
rm -rf "$FW_TREE_CACHE"

reset_case
write_blob crates/extensions/src/process/tests.rs "$(python3 -c 'print("quiet\n" * 3153 + "other\n", end="")')"
write_blob crates/extensions/src/process_tests.rs "$(python3 -c 'print("quiet\n" * 3153 + "envelope_line\n", end="")')"
for f in a b c d e; do write_blob "crates/$f/tests.rs" "$(python3 -c 'print("quiet\n" * 3153 + "envelope_line\n", end="")')"; done
run_fg 77 --paths crates/extensions/src/process/tests.rs --expect crates/extensions/src/process/tests.rs:3154:envelope_line --dry
assert_rc 4 'alternate suggestion sorts first'
[ "$(grep '^  did you mean:' "$T/out" | head -n 1)" = '  did you mean: crates/extensions/src/process_tests.rs:3154' ] || fail "spelling alternate did not sort first: $(cat "$T/out")"

reset_case
run_fg 77 --paths docs/tui.md --expect docs/missing.md:1:needle --dry
assert_rc 4 'expect file absent from tree'
assert_out "$(printf 'MISSING docs/missing.md\nNO PROBE: 1 path or symbol missing, no hold check ran; correct missing --paths/--expect entries')" 'missing expect file output'

reset_case
write_blob docs/tui.md 'needle\n'
run_fg 77 --paths docs/tui.md --expect docs/tui.md:1:needle --dry
assert_rc 0 'expected symbol present'
assert_out "$(printf 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT')" 'expected symbol present output'

# --repo routes every gh call, including the expected-symbol content read.
reset_case
rm -rf "$FW_TREE_CACHE"
write_blob docs/tui.md 'needle\n'
set_pr 11 fix/other docs/tui.md
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/tui.md b/docs/tui.md
index 1111111..2222222 100644
--- a/docs/tui.md
+++ b/docs/tui.md
@@ -1,1 +1,1 @@
-needle
+changed
DIFF
run_fg 77 --paths docs/tui.md --expect docs/tui.md:1:needle --repo other/x --dry
assert_rc 0 'repo routing through an overlapping PR'
grep -qF 'api repos/other/x/git/trees/aaaaaaaa?recursive=1' "$T/gh.log" || fail 'tree query uses --repo'
[ "$(grep -cF 'api repos/other/x/contents/docs/tui.md?ref=main' "$T/gh.log")" = 1 ] || fail 'expected-symbol content fetch uses --repo'
grep -qF 'pr list -R other/x ' "$T/gh.log" || fail 'PR list uses --repo'
grep -qF 'pr diff 11 -R other/x --name-only' "$T/gh.log" || fail 'PR names use --repo'
grep -qF 'pr diff 11 -R other/x --allow-escape-sequences' "$T/gh.log" || fail 'PR diff uses --repo'

reset_case
rm -rf "$FW_TREE_CACHE"
run_fg 77 --paths=docs/tui.md --repo=other/x --dry
assert_rc 0 '--repo equals form'
grep -qF 'api repos/other/x/git/trees/aaaaaaaa?recursive=1' "$T/gh.log" || fail 'repo equals form uses requested repo'

# --- WIDE: a path granted whole without ranges warns, non-blocking ---
reset_case
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'whole-file grant warns'
assert_line 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.' 'whole-file WIDE line'
assert_line 'WOULD-GRANT docs/tui.md' 'whole-file grant line'

reset_case
run_fg 77 --paths docs/tui.md
assert_rc 0 'whole-file grant writes file'
assert_line 'WIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.' 'whole-file WIDE line with file'
assert_line 'GRANT docs/tui.md' 'whole-file grant line with file'
[ -f "$FW_RUN/fiber-77-fence-grant-1.md" ] || fail 'whole-file grant file exists'
grep -qxF 'Ranges: none' "$FW_RUN/fiber-77-fence-grant-1.md" || fail 'whole-file grant file records no ranges'
grep -qxF -- '- docs/tui.md' "$FW_RUN/fiber-77-fence-grant-1.md" || fail 'whole-file grant file records the path'
! grep -qF 'WIDE' "$FW_RUN/fiber-77-fence-grant-1.md" || fail 'whole-file grant file holds no WIDE line'

reset_case
run_fg 77 --paths docs/tui.md --ranges docs/tui.md:1-5 --dry
assert_rc 0 'ranged grant is quiet'
assert_not_contains 'WIDE' 'ranged grant prints no WIDE'
assert_line 'WOULD-GRANT docs/tui.md' 'ranged grant line'

# --- The grant performs its claim: one ledger both fences read (#1101) ------
reset_case
run_fg 77 --paths docs/tui.md
assert_rc 0 'grant performs the claim'
grep -qxF 'claim --lane fiber-77 --plan --repo aakshintala/fiber -- docs/tui.md' "$T/file-claim.log" || fail 'claim args hold the granted path'
[ -f "$FW_RUN/fiber-77-fence-grant-1.md" ] || fail 'grant file still written'

reset_case
run_fg 77 --paths docs/tui.md --reads docs/x.md
assert_rc 0 'reads ride along unclaimed'
grep -qxF 'claim --lane fiber-77 --plan --repo aakshintala/fiber -- docs/tui.md' "$T/file-claim.log" || fail 'claim args hold only the granted path'
! grep -qF 'docs/x.md' "$T/file-claim.log" || fail 'a read is never claimed'

reset_case
set_pr 11 fix/other docs/tui.md
run_fg 77 --paths docs/tui.md --ignore-pr 11
assert_rc 0 'ignored PR stays ignored in the claim'
grep -qxF 'claim --lane fiber-77 --plan --repo aakshintala/fiber --exempt-pr 11 -- docs/tui.md' "$T/file-claim.log" || fail 'claim exempts the ignored PR without recording it'

reset_case
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'dry run probes only'
grep -qxF 'list --repo aakshintala/fiber' "$T/file-claim.log" || fail 'dry run reads claims'
! grep -q '^claim ' "$T/file-claim.log" || fail 'dry run claims nothing'

reset_case
FILE_CLAIM_MODE=overlap
export FILE_CLAIM_MODE
run_fg 88 --paths docs/tui.md
assert_rc 0 'ledger overlap still grants'
assert_line 'OVERLAP docs/tui.md lane #66' 'ledger overlap output'
assert_line 'GRANT docs/tui.md' 'ledger overlap grant'
grep -qxF 'overlap: docs/tui.md lane #66' "$FW_RUN/fiber-88-fence-grant-1.md" || fail 'ledger overlap is recorded in grant'
[ -f "$FW_RUN/fiber-88-fence-grant-1.md" ] || fail 'ledger overlap grant file exists'

reset_case
FILE_CLAIM_MODE=overlap
export FILE_CLAIM_MODE
run_fg 88 --paths docs/tui.md,docs/events.md
assert_rc 0 'file-claim overlap still grants the full set'
assert_line 'OVERLAP docs/tui.md lane #66' 'file-claim overlap first path'
assert_line 'OVERLAP docs/events.md lane #66' 'file-claim overlap second path'
[ "$(grep -c '^overlap:' "$FW_RUN/fiber-88-fence-grant-1.md")" = 2 ] || fail 'file-claim overlap set is recorded in grant'
assert_line 'GRANT docs/tui.md' 'first file-claim overlap grant'
assert_line 'GRANT docs/events.md' 'second file-claim overlap grant'

reset_case
FILE_CLAIM_MODE=overlap
export FILE_CLAIM_MODE
run_fg 88 --paths docs/tui.md --ignore-ticket 66
assert_rc 0 'ignored ticket overlap from final claim still grants'
assert_not_contains 'OVERLAP docs/tui.md lane #66' 'ignored ticket is suppressed in final claim output'
! grep -q '^overlap: docs/tui.md lane #66$' "$FW_RUN/fiber-88-fence-grant-1.md" || fail 'ignored ticket is not recorded as an overlap'

reset_case
FILE_CLAIM_MODE=overlap-cap
export FILE_CLAIM_MODE
run_fg 88 --paths docs/tui.md --ignore-ticket 66
assert_rc 1 'grant cap remains held with an ignored overlap'
assert_not_contains 'OVERLAP docs/tui.md lane #66' 'ignored ticket is suppressed beside a cap refusal'
assert_line 'HELD docs/tui.md by file-claim grant cap' 'cap refusal remains visible beside ignored overlap'
assert_no_grant 'ignored overlap with cap refusal'

reset_case
FILE_CLAIM_MODE=cap
export FILE_CLAIM_MODE
run_fg 88 --paths docs/tui.md
assert_rc 1 'file-claim grant cap stays held'
assert_out 'HELD docs/tui.md by file-claim grant cap' 'grant cap refusal output'
[ "$(cut -f2- "$FW_RUN/fence-grant-refusals.tsv")" = "$(printf '88\tREFUSE\tdocs/tui.md\t-\t-')" ] || fail 'file-claim cap refusal uses explicit unknown holder and age placeholders'
assert_no_grant 'grant cap refusal'

reset_case
FILE_CLAIM_MODE=error
export FILE_CLAIM_MODE
run_fg 88 --paths docs/tui.md
assert_rc 3 'broken claim probe fails closed'
assert_out 'ERROR file-claim claim stub file-claim: boom ' 'broken claim output'
assert_no_grant 'broken claim'

# --- Own-PR exemption reaches the claim (#1101 P2) ---------------------------
reset_case
set_pr 11 x/77-slug docs/tui.md
run_fg 77 --paths docs/tui.md
assert_rc 0 'own PR hold does not refuse the own lane claim'
assert_contains 'OWN skipping PR #11' 'own PR skip printed'
grep -qxF 'claim --lane fiber-77 --plan --repo aakshintala/fiber --self-pr 11 -- docs/tui.md' "$T/file-claim.log" || fail 'claim exempts the own PR'
[ -f "$FW_RUN/fiber-77-fence-grant-1.md" ] || fail 'own-PR grant file exists'

# --- A live claim holds the whole path, including ranged requests ------------
reset_case
set_pr 11 fix/other docs/tui.md
cat >"$T/pr/11.diff" <<'DIFF'
diff --git a/docs/tui.md b/docs/tui.md
index 1111111..2222222 100644
--- a/docs/tui.md
+++ b/docs/tui.md
@@ -3,2 +3,2 @@
-three
+THREE
DIFF
run_fg 77 --paths docs/tui.md --ranges docs/tui.md:1-2
assert_rc 0 'ranged grant survives the ledger despite the open PR'
assert_line 'GRANT docs/tui.md' 'ranged grant line'
grep -qxF 'claim --lane fiber-77 --plan --repo aakshintala/fiber --exempt-pr 11 -- docs/tui.md' "$T/file-claim.log" || fail 'hunk-probed PR is exempted without recording it'
grep -qxF 'Ranges: docs/tui.md:1-2' "$FW_RUN/fiber-77-fence-grant-1.md" || fail 'ranged grant file records the range'
rm "$FW_RUN/fiber-77-fence-grant-1.md"
CLAUDE_JSON='[{"name":"fiber-77","status":"busy"}]'
export CLAUDE_JSON
run_fg 88 --paths docs/tui.md --ranges docs/tui.md:5-6 --dry
assert_rc 0 'live whole-file claim overlap is advisory'
assert_line 'OVERLAP docs/tui.md lane #77' 'whole-file claim overlap output'
assert_line 'WOULD-GRANT docs/tui.md' 'whole-file claim allows ranged request'

reset_case
FILE_CLAIM_LIST=$(printf 'main_journeys.rs\tfiber-4226\tgrant\t0\tt:stub\t\n')
export FILE_CLAIM_LIST
CLAUDE_JSON='[{"name":"fiber-4226","status":"busy"}]'
export CLAUDE_JSON
run_fg 4278 --paths main_journeys.rs --ranges main_journeys.rs:539-539
assert_rc 0 'ranged grant overlaps #4226 whole-file claim'
assert_line 'OVERLAP main_journeys.rs lane #4226' 'whole-file claim overlap output'
assert_line 'GRANT main_journeys.rs' 'ranged overlap is granted'
grep -qxF 'overlap: main_journeys.rs lane #4226' "$FW_RUN/fiber-4278-fence-grant-1.md" || fail '#4226 overlap is recorded in the grant file'
grep -qxF 'Ranges: main_journeys.rs:539-539' "$FW_RUN/fiber-4278-fence-grant-1.md" || fail 'fiber#4278 range is recorded'

# --- Closed-ticket claims are stale even when their lane is live (#1313) -----
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\n')"
CLAUDE_JSON='[{"name":"fiber-66","status":"busy"}]'
GH_TICKET_STATES='66:CLOSED'
export FILE_CLAIM_LIST CLAUDE_JSON GH_TICKET_STATES
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'closed fiber claim does not hold'
assert_line 'STALE docs/tui.md by fiber-66 (ticket #66 closed)' 'closed fiber claim is stale'
assert_not_contains 'OVERLAP docs/tui.md lane #66' 'closed fiber claim does not overlap'
assert_line 'WOULD-GRANT docs/tui.md' 'closed fiber claim releases path'
[ "$(grep -c '^api graphql ' "$T/gh.log")" = 1 ] || fail 'closed fiber claim uses one ticket-state lookup'

# A branch-shaped claim is keyed to its ticket, not its holder name.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tarch/66-log-diag-leaf\tgrant\t0\tt:stub\t\n')"
CLAUDE_JSON='[{"name":"fiber-66","status":"idle"}]'
GH_TICKET_STATES='66:CLOSED'
export FILE_CLAIM_LIST CLAUDE_JSON GH_TICKET_STATES
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'closed branch claim does not hold'
assert_line 'STALE docs/tui.md by arch/66-log-diag-leaf (ticket #66 closed)' 'closed branch claim is stale'
assert_not_contains 'OVERLAP docs/tui.md lane #66' 'closed branch claim does not overlap'

# A phase-suffixed holder is keyed to its ticket too.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66-plan\tgrant\t0\tt:stub\t\n')"
CLAUDE_JSON='[{"name":"fiber-66-plan","status":"idle"}]'
GH_TICKET_STATES='66:CLOSED'
export FILE_CLAIM_LIST CLAUDE_JSON GH_TICKET_STATES
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'closed phase claim does not hold'
assert_line 'STALE docs/tui.md by fiber-66-plan (ticket #66 closed)' 'closed phase claim is stale'
assert_not_contains 'OVERLAP docs/tui.md lane #66' 'closed phase claim does not overlap'
grep -qF 'ticket_66: issueOrPullRequest(number: 66)' "$T/gh.log" || fail 'closed phase claim queries ticket #66'

# Merged pull requests are terminal in the same way as closed issues.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\n')"
GH_TICKET_STATES='66:MERGED'
export FILE_CLAIM_LIST GH_TICKET_STATES
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'merged ticket claim does not hold'
assert_line 'STALE docs/tui.md by fiber-66 (ticket #66 closed)' 'merged ticket claim is stale'

# Open tickets still hold when their lane is live between phases.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\n')"
CLAUDE_JSON='[{"name":"fiber-66","status":"idle"}]'
GH_TICKET_STATES='66:OPEN'
export FILE_CLAIM_LIST CLAUDE_JSON GH_TICKET_STATES
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'open ticket claim remains held'
assert_line 'OVERLAP docs/tui.md lane #66' 'open ticket live claim overlaps'
assert_not_contains 'STALE' 'open ticket claim is not stale'

# Sweep claims remain exclusive and do not need ticket-state lookups.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tsweep-66\tplan\t0\tt:stub\t\n')"
GH_TICKET_STATES='66:CLOSED'
export FILE_CLAIM_LIST GH_TICKET_STATES
run_fg 88 --paths docs/tui.md --dry
assert_rc 1 'closed-ticket sweep claim remains held'
assert_out 'HELD docs/tui.md by lane sweep-66' 'closed-ticket sweep hold output'
assert_no_ticket_state_probe 'sweep-only claims'

# All non-sweep claim ticket states are fetched in one batched request.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\ndocs/events.md\tarch/67-log-diag-leaf\tplan\t0\tt:stub\t\n')"
CLAUDE_JSON='[{"name":"fiber-66","status":"idle"},{"name":"fiber-67","status":"busy"}]'
GH_TICKET_STATES='66:OPEN,67:CLOSED'
export FILE_CLAIM_LIST CLAUDE_JSON GH_TICKET_STATES
run_fg 88 --paths docs/tui.md,docs/events.md --dry
assert_rc 0 'batched claim states keep open and close closed ticket claims'
assert_line 'OVERLAP docs/tui.md lane #66' 'batched open claim remains held'
assert_line 'STALE docs/events.md by arch/67-log-diag-leaf (ticket #67 closed)' 'batched closed claim is stale'
[ "$(grep -c '^api graphql ' "$T/gh.log")" = 1 ] || fail 'claim tickets use exactly one batched lookup'

# A ticket-state lookup failure holds claims for the live-lane check.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\n')"
GH_TICKET_FAIL=1
CLAUDE_JSON='[{"name":"fiber-66","status":"busy"}]'
export FILE_CLAIM_LIST GH_TICKET_FAIL CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'ticket-state lookup failure defers to lane liveness'
assert_line 'WARN ticket state lookup ticket state stub failure; claims held by lane liveness' 'ticket-state lookup failure warning'
assert_line 'OVERLAP docs/tui.md lane #66' 'ticket-state lookup failure keeps live claim held'
assert_no_grant 'ticket-state lookup failure'

# No non-sweep claims means no ticket-state API call.
reset_case
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'no-claim dry run succeeds'
assert_no_ticket_state_probe 'no claims'

# An unreadable whole response leaves all claim states unknown.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\n')"
GH_TICKET_BAD=1
CLAUDE_JSON='[{"name":"fiber-66","status":"idle"}]'
export FILE_CLAIM_LIST GH_TICKET_BAD CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'unreadable ticket-state response defers to lane liveness'
assert_line 'WARN ticket state lookup unreadable response; claims held by lane liveness' 'unreadable whole-response warning'
assert_line 'OVERLAP docs/tui.md lane #66' 'unreadable response keeps live claim held'

# A missing ticket in a readable response is unknown only for that ticket.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\n')"
GH_TICKET_MISSING=1
CLAUDE_JSON='[{"name":"fiber-66","status":"busy"}]'
export FILE_CLAIM_LIST GH_TICKET_MISSING CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'missing ticket-state entry defers to lane liveness'
assert_line 'WARN ticket state lookup ticket #66 missing from response; claims held by lane liveness' 'missing ticket-state warning'
assert_line 'OVERLAP docs/tui.md lane #66' 'missing ticket-state entry keeps live claim held'

reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\n')"
GH_TICKET_STATES='66:UNKNOWN'
CLAUDE_JSON='[{"name":"fiber-66","status":"busy"}]'
export FILE_CLAIM_LIST GH_TICKET_STATES CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'unknown ticket state defers to lane liveness'
assert_line 'WARN ticket state lookup ticket #66 unknown state UNKNOWN; claims held by lane liveness' 'unknown ticket-state warning'
assert_line 'OVERLAP docs/tui.md lane #66' 'unknown ticket state keeps live claim held'

# A missing ticket is held while a closed ticket in the same batch stays stale.
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\ndocs/events.md\tfiber-67\tplan\t0\tt:stub\t\n')"
GH_TICKET_OMIT=66
GH_TICKET_STATES='67:CLOSED'
CLAUDE_JSON='[{"name":"fiber-66","status":"idle"},{"name":"fiber-67","status":"busy"}]'
export FILE_CLAIM_LIST GH_TICKET_OMIT GH_TICKET_STATES CLAUDE_JSON
run_fg 88 --paths docs/tui.md,docs/events.md --dry
assert_rc 0 'missing and closed tickets have independent state handling'
assert_line 'WARN ticket state lookup ticket #66 missing from response; claims held by lane liveness' 'partial response warns for missing ticket'
assert_line 'OVERLAP docs/tui.md lane #66' 'missing ticket remains held by live lane'
assert_line 'STALE docs/events.md by fiber-67 (ticket #67 closed)' 'closed ticket remains stale in partial response'
assert_not_contains 'OVERLAP docs/events.md lane #67' 'closed ticket does not overlap'

# --- Live plan and grant claims are holders ---------------------------------
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tplan\t0\tt:stub\t\ndocs/events.md\tfiber-67\tgrant\t0\tt:stub\t\n')"
CLAUDE_JSON='[{"name":"fiber-66","status":"busy"},{"name":"fiber-67","status":"idle"}]'
export FILE_CLAIM_LIST CLAUDE_JSON
run_fg 88 --paths docs/tui.md,docs/events.md --dry
assert_rc 0 'live plan and grant claim overlaps are advisory'
assert_out "$(printf 'OVERLAP docs/tui.md lane #66\nOVERLAP docs/events.md lane #67\nWIDE docs/tui.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWIDE docs/events.md is granted whole (no --ranges): a lane needing one line of it will see an OVERLAP.\nWOULD-GRANT docs/tui.md\nWOULD-GRANT docs/events.md\nWOULD-GRANT')" 'live claim overlaps and grants'

# --- Claims match phase-suffixed live lane names -----------------------------
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\n')"
CLAUDE_JSON='[{"name":"fiber-66-plan","status":"busy"}]'
export FILE_CLAIM_LIST CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'phase-suffixed lane claim does not go stale'
assert_line 'OVERLAP docs/tui.md lane #66' 'phase-suffixed live claim overlap output'
assert_not_contains 'STALE' 'phase-suffixed live claim is not stale'

# --- Branch-named claims match their live ticket lane ------------------------
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tarch/66-some-slug\tgrant\t0\tt:stub\t\n')"
CLAUDE_JSON='[{"name":"fiber-66-plan","status":"busy"}]'
export FILE_CLAIM_LIST CLAUDE_JSON
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'branch-named claim does not go stale'
assert_line 'OVERLAP docs/tui.md lane #66' 'branch-named live claim overlap output'
assert_not_contains 'STALE' 'branch-named live claim is not stale'

# --- Branch-named claims still need a matching live lane ---------------------
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tarch/66-some-slug\tgrant\t0\tt:stub\t\n')"
export FILE_CLAIM_LIST
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'branch-named claim without a live lane does not hold'
assert_line 'STALE docs/tui.md by arch/66-some-slug' 'stale branch-named claim logged'

# --- Branch names use ticket numbers for own and ignored claim skips ---------
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tarch/77-own-claim\tgrant\t0\tt:stub\t\ndocs/events.md\ttests/66-ignored-claim\tgrant\t0\tt:stub\t\n')"
export FILE_CLAIM_LIST
run_fg 77 --paths docs/tui.md,docs/events.md --ignore-ticket 66 --dry
assert_rc 0 'branch-named own and ignored claims are skipped'
assert_not_contains 'STALE' 'branch-named own and ignored claims do not go stale'
assert_line 'WOULD-GRANT docs/tui.md' 'branch-named own claim does not hold requester'
assert_line 'WOULD-GRANT docs/events.md' 'branch-named ignored claim does not hold requester'
assert_no_ticket_state_probe 'own and ignored branch claims'

# --- A requester's own claim is not a holder or stale ------------------------
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-77\tgrant\t0\tt:stub\t\n')"
export FILE_CLAIM_LIST
run_fg 77 --paths docs/tui.md --dry
assert_rc 0 'requester own claim is ignored'
assert_not_contains 'STALE' 'own claim is not stale'
assert_line 'WOULD-GRANT docs/tui.md' 'own claim does not hold requester'
assert_no_ticket_state_probe 'requester own claim'

# --- Claims from a gone lane are logged and released -------------------------
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tfiber-66\tgrant\t0\tt:stub\t\n')"
export FILE_CLAIM_LIST
run_fg 88 --paths docs/tui.md --dry
assert_rc 0 'stale claim does not hold'
assert_line 'STALE docs/tui.md by fiber-66' 'stale claim logged'
[ "$(grep -c '^STALE docs/tui.md by fiber-66$' "$T/out")" = 1 ] || fail 'stale claim logs once'
assert_line 'WOULD-GRANT docs/tui.md' 'stale claim releases path'

# --- A non-fiber lane's claim is checked with no --ignore-ticket --------------
reset_case
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tother-lane\tgrant\t0\tt:stub\t\n')"
export FILE_CLAIM_LIST
run_fg 88 --paths docs/tui.md --dry
assert_line 'STALE docs/tui.md by other-lane' 'non-fiber claim is not skipped'

# --- A failed or malformed claims read fails closed -------------------------
reset_case
FILE_CLAIM_LIST_FAIL=1
export FILE_CLAIM_LIST_FAIL
run_fg 88 --paths docs/tui.md --dry
assert_rc 3 'failed claims read fails closed'
assert_out 'ERROR file-claim list stub file-claim list: boom ' 'failed claims read output'
assert_no_grant 'failed claims read'

reset_case
FILE_CLAIM_LIST_BAD=1
export FILE_CLAIM_LIST_BAD
run_fg 88 --paths docs/tui.md --dry
assert_rc 3 'malformed claims read fails closed'
assert_out 'ERROR file-claim list unparseable claims' 'malformed claims read output'
assert_no_grant 'malformed claims read'

# --- Launch requirements are phase-aware -----------------------------------
reset_case
run_fg --require 77 --phase plan
assert_rc 2 'plan phase without a grant is refused'
expected_refusal="fence-grant: issue 77 needs a fence grant matching $FW_RUN/fiber-77-fence-grant*.md or $FW_RUN/fiber-77-*-fence-grant*.md on host $(hostname); a grant written on another machine is invisible here; create one or set FW_NO_FENCE=<reason>"
assert_stderr "$expected_refusal" 'plan requirement explains the searched host and path'
grep -qF "matching $FW_RUN/fiber-77-fence-grant*.md or $FW_RUN/fiber-77-*-fence-grant*.md on host $(hostname)" "$T/err" \
  || fail 'require refusal shows searched glob and host'
grep -qF 'a grant written on another machine is invisible here' "$T/err" \
  || fail 'require refusal explains host-local visibility'

printf 'grant\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
run_fg --require 77 --phase plan
assert_rc 0 'plan phase accepts a grant'
assert_out '' 'plan grant check is silent'
assert_stderr '' 'plan grant check has no error'
rm "$FW_RUN/fiber-77-fence-grant-1.md"

run_fg --require 77 --phase build
assert_rc 2 'build phase without a grant is refused'
assert_stderr "$expected_refusal" 'build requirement explains the searched host and path'

printf 'Grant 1\n\nTicket: 4260\nPart: 1\nPaths:\n- docs/tui.md\nRanges: none\n' >"$FW_RUN/fiber-4260-fence-grant-1.md"
run_fg --require 426 --phase build
assert_rc 2 'ticket #426 does not accept only #4260 grant'
rm "$FW_RUN/fiber-4260-fence-grant-1.md"

printf 'grant\n' >"$FW_RUN/fiber-77-fence-grant-1.md"
run_fg --require 77 --phase build
assert_rc 0 'build phase accepts a grant'
assert_out '' 'existing grant check is silent'
assert_stderr '' 'existing grant check has no error'

rm "$FW_RUN/fiber-77-fence-grant-1.md"
run_fg --require 77 --phase build
assert_rc 2 'build phase remains guarded after grant removal'
FW_NO_FENCE='approved by flywheel'
export FW_NO_FENCE
run_fg --require 77 --phase ship
assert_rc 0 'ship phase accepts a reasoned override'
assert_out 'FW_NO_FENCE: approved by flywheel' 'override prints its reason'
unset FW_NO_FENCE

run_fg --require 77 --phase ship
assert_rc 2 'ship phase without a grant is refused'

# --- FW_RUN and box probes follow HOME and the current host ----------------
reset_case
HOST_BIN="$T/host-bin"
DEFAULT_HOME="$T/default-home"
DEFAULT_RUN="$DEFAULT_HOME/work/fiber-worktrees/flywheel/run"
mkdir -p "$HOST_BIN" "$DEFAULT_RUN" "$DEFAULT_HOME/.local/bin"
: >"$DEFAULT_RUN/roster"
: >"$T/host-ssh.log"
: >"$T/local-probe.log"
cat >"$HOST_BIN/hostname" <<'HOSTNAME_STUB'
#!/usr/bin/env bash
case "${1:-}" in
  -s) printf '%s\n' "${TEST_HOSTNAME_SHORT:-${TEST_HOSTNAME%%.*}}";;
  *) printf '%s\n' "$TEST_HOSTNAME";;
esac
HOSTNAME_STUB
cat >"$HOST_BIN/ssh" <<'HOST_SSH_STUB'
#!/usr/bin/env bash
[ "${1:-}" != -n ] || shift
printf '%s\n' "$1" >>"$T/host-ssh.log"
case "${2:-}" in
  *FWSEC=UPTIME*)
    printf '%s\n' '' 'FWSEC=UPTIME' '' 'FWSEC=AGENTS' '[]' '' 'FWSEC=DELEGATE' DELEGATEOK \
      '' 'FWSEC=DSESS' '{"ok":true,"sessions":[]}' DSESSJSONOK '' 'FWSEC=PILANES' PILANESOK '' 'FWSEC=END'
    ;;
  *) printf '%s\n' '{"ok":true,"sessions":[]}' DSESSJSONOK;;
esac
HOST_SSH_STUB
cat >"$HOST_BIN/uptime" <<'UPTIME_STUB'
#!/usr/bin/env bash
printf 'uptime\n' >>"$T/local-probe.log"
printf '%s\n' 'local uptime'
UPTIME_STUB
cat >"$HOST_BIN/free" <<'FREE_STUB'
#!/usr/bin/env bash
printf '%s\n' 'local free'
FREE_STUB
cat >"$HOST_BIN/df" <<'DF_STUB'
#!/usr/bin/env bash
printf '%s\n' 'local disk'
DF_STUB
cat >"$HOST_BIN/claude" <<'CLAUDE_BOX_STUB'
#!/usr/bin/env bash
printf '%s\n' '[]'
CLAUDE_BOX_STUB
cat >"$DEFAULT_HOME/.local/bin/delegate" <<'DELEGATE_BOX_STUB'
#!/usr/bin/env bash
count=0
[ ! -f "$T/local-delegate-count" ] || count=$(cat "$T/local-delegate-count")
count=$((count + 1))
printf '%s\n' "$count" >"$T/local-delegate-count"
if [ "$count" -eq 1 ]; then
  printf '%s\n' 'not-json'
else
  printf '%s\n' '{"ok":true,"sessions":[]}'
fi
DELEGATE_BOX_STUB
chmod +x "$HOST_BIN"/* "$DEFAULT_HOME/.local/bin/delegate"
(
  export HOME="$DEFAULT_HOME" PATH="$HOST_BIN:$PATH" FW_BOX_HOST=roundhouse-7010-plus-1.local
  unset FW_RUN FW_SSH
  export TEST_HOSTNAME=roundhouse-7010-plus-1.other TEST_HOSTNAME_SHORT=roundhouse-7010-plus-1
  run_fg 88 --paths docs/tui.md --dry --host box
  assert_rc 0 'box host probe succeeds locally'
  [ -s "$T/local-probe.log" ] || fail 'box host executes the one-round-trip probe locally'
  [ "$(cat "$T/local-delegate-count")" = 2 ] || fail 'box host retries malformed delegate sessions locally'
  [ ! -s "$T/host-ssh.log" ] || fail 'box host does not call ssh'
) || exit 1
(
  export HOME="$DEFAULT_HOME" PATH="$HOST_BIN:$PATH" FW_BOX_HOST=roundhouse-7010-plus-1.local
  unset FW_RUN FW_SSH
  export TEST_HOSTNAME=elsewhere.local
  rm -f "$T/local-delegate-count" "$T/local-probe.log" "$T/host-ssh.log"
  run_fg 88 --paths docs/tui.md --dry
  assert_rc 0 'off-box probe succeeds over ssh'
  [ ! -s "$T/local-probe.log" ] || fail 'off-box does not execute the probe locally'
  [ "$(head -n 1 "$T/host-ssh.log")" = roundhouse-7010-plus-1.local ] || fail 'off-box ssh targets FW_BOX_HOST'
) || exit 1
(
  export HOME="$DEFAULT_HOME" PATH="$HOST_BIN:$PATH" FW_BOX_HOST=roundhouse-7010-plus-1.local
  unset FW_RUN FW_SSH
  export TEST_HOSTNAME=elsewhere.local
  bash "$FG" --require 9876 --phase plan >"$T/default-run.out" 2>"$T/default-run.err"
  default_rc=$?
  [ "$default_rc" = 2 ] || fail 'missing default-path grant is refused'
  grep -qF "matching $DEFAULT_RUN/fiber-9876-fence-grant*.md or $DEFAULT_RUN/fiber-9876-*-fence-grant*.md" "$T/default-run.err" \
    || fail 'FW_RUN defaults under fake HOME'
) || exit 1

# Empty self-grants keep the standard file layout and satisfy phase checks.
FW_RUN="$T/run" PATH="$UNAME_PIN:$PATH" bash "$FG" 9876 --empty --host mac >"$T/empty.out" 2>"$T/empty.err"
empty_grant="$T/run/fiber-9876-fence-grant-1.md"
[ -f "$empty_grant" ] || fail 'empty grant writer creates the standard grant file'
grep -q '^Paths:$' "$empty_grant" || fail 'empty grant has a Paths block'
grep -q '^Ranges: none$' "$empty_grant" || fail 'empty grant has a Ranges line'
FW_RUN="$T/run" bash "$FG" --require 9876 --phase build >/dev/null 2>&1 \
  || fail 'empty grant satisfies the build-phase require check'

# A state run is a private subdirectory; lane facts and grants still live in
# the shared run. Ordinary grant overlaps are reported, while an exclusive
# sweep holder still refuses the grant.
. "$SCRIPT_DIR/../bin/lib/fw-lib.sh"
reset_case
configured_run="$T/configured-shared"
resolved_run=$(FW_RUN="$configured_run/" ticket_states_shared_run_dir "$configured_run/fiber-1798-bound-4")
[ "$resolved_run" = "$configured_run" ] \
  || fail "bound run maps to its configured shared parent after trimming slashes: $resolved_run"
roster_parent="$T/roster-shared"
mkdir -p "$roster_parent" "$T/unrelated-configured"
: >"$roster_parent/roster"
resolved_run=$(FW_RUN="$T/unrelated-configured" ticket_states_shared_run_dir "$roster_parent/fiber-1798-bound-5")
[ "$resolved_run" = "$roster_parent" ] \
  || fail "bound run maps to its parent when the parent has a roster: $resolved_run"
no_roster_run="$T/no-roster-parent/fiber-1798-bound-6"
mkdir -p "${no_roster_run%/*}"
resolved_run=$(FW_RUN="$no_roster_run" ticket_states_shared_run_dir "$no_roster_run")
[ "$resolved_run" = "$no_roster_run" ] \
  || fail "bound configured run without a parent roster stays as given: $resolved_run"
nested_run="$configured_run/sub/fiber-1798-bound-7"
mkdir -p "${nested_run%/*}"
resolved_run=$(FW_RUN="$configured_run" ticket_states_shared_run_dir "$nested_run")
[ "$resolved_run" = "$nested_run" ] \
  || fail "bound run under the configured run with an unmapped parent stays as given: $resolved_run"
grant_parent="$T/grant-shared"
mkdir -p "$grant_parent"
: >"$grant_parent/fiber-1798-fence-grant-1.md"
resolved_run=$(FW_RUN="$T/unrelated-configured" ticket_states_shared_run_dir "$grant_parent/fiber-1798-bound-8")
[ "$resolved_run" = "$grant_parent" ] \
  || fail "bound run maps to its parent when the parent holds a fence grant: $resolved_run"

reset_case
shared_run="$FW_RUN"
state_run="$shared_run/fiber-1798-bound-2"
mkdir -p "$state_run"
cp "$shared_run/roster" "$state_run/roster"
printf 'repo=example/fiber\nissue=1798\nrun=%s\n' "$state_run" >"$state_run/fiber-1798.state"
cat >"$shared_run/fiber-66-fence-grant-1.md" <<'HOLDER_GRANT'
Grant 1

Ticket: 66
Paths:
- docs/tui.md
Ranges: none
HOLDER_GRANT
CLAUDE_JSON='[{"name":"fiber-66","status":"busy"}]'
export CLAUDE_JSON
cat >"$T/self-grant-plan.md" <<'PLAN'
## Files

- `docs/tui.md`
PLAN
FW_RUN="$state_run" run_fg 1798 --paths docs/tui.md --dry
assert_rc 0 'nested-run dry probe reads shared holder grant'
assert_contains 'OVERLAP docs/tui.md lane #66' 'shared grant holder is visible from nested run'
FILE_CLAIM_LIST="$(printf 'docs/tui.md\tsweep-1798-holder\tplan\t0\tt:stub\t\n')"
export FILE_CLAIM_LIST
if PATH="$UNAME_PIN:$PATH" fw_self_grant tkt-job 1798 "$state_run" 1 build >"$T/nested-overlap.out" 2>&1; then
  fail 'nested-run self-grant refuses an exclusive overlapping holder'
fi
grep -qF 'HELD docs/tui.md by lane sweep-1798-holder' "$T/nested-overlap.out" \
  || fail "nested-run self-grant refusal identifies the holder: $(cat "$T/nested-overlap.out")"
[ ! -e "$shared_run/fiber-1798-fence-grant-1.md" ] || fail 'refused nested self-grant writes no shared grant'
[ ! -e "$state_run/fiber-1798-fence-grant-1.md" ] || fail 'refused nested self-grant writes no state-local grant'

printf 'Grant 1\n\nTicket: 1798\nPaths:\n- docs/events.md\nRanges: none\n' >"$state_run/fiber-1798-fence-grant-1.md"
[ ! -e "$shared_run/fiber-1798-fence-grant-1.md" ] || fail 'state-only require fixture has no shared grant'
if FW_RUN="$state_run" bash "$FG" --require 1798 --phase build >"$T/state-only.out" 2>"$T/state-only.err"; then
  fail 'fence-grant --require refuses a grant found only in the state run'
else
  state_only_rc=$?
fi
[ "$state_only_rc" = 2 ] || fail "state-only require exits 2: $state_only_rc"
grep -qF "matching $shared_run/fiber-1798-fence-grant*.md" "$T/state-only.err" \
  || fail "state-only require searches the shared run: $(cat "$T/state-only.err")"
rm "$state_run/fiber-1798-fence-grant-1.md"

FILE_CLAIM_LIST=''
export FILE_CLAIM_LIST
cat >"$T/self-grant-plan.md" <<'PLAN'
## Files

- `docs/events.md`
PLAN
PATH="$UNAME_PIN:$PATH" fw_self_grant tkt-job 1798 "$state_run" 1 build >"$T/nested-free.out" 2>&1 \
  || fail "nested-run self-grant grants a non-overlapping path: $(cat "$T/nested-free.out")"
[ -f "$shared_run/fiber-1798-fence-grant-1.md" ] || fail 'nested-run self-grant writes its grant in shared run'
[ ! -e "$state_run/fiber-1798-fence-grant-1.md" ] || fail 'nested-run self-grant does not hide its grant in state directory'
grep -qxF -- '- docs/events.md' "$shared_run/fiber-1798-fence-grant-1.md" \
  || fail 'shared self-grant records the requested non-overlapping path'
fw_has_grant_file 1798 "$state_run" || fail 'grant-file reader finds the shared grant from a nested state run'
fw_has_nonempty_grant 1798 "$state_run" || fail 'nonempty-grant reader finds the shared grant from a nested state run'
FW_RUN="$state_run" bash "$FG" --require 1798 --phase build >/dev/null 2>&1 \
  || fail 'fence-grant --require accepts the shared grant from a nested state run'

printf 'fence-grant tests passed\n'
