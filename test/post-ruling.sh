#!/usr/bin/env bash
# Tests for bin/post-ruling: gh is a stub function (no network), HOME and
# TMPDIR point at a temp dir. Each case stages the script into a fixture
# bin/ beside a stub inbox-send, so the script's call through its own
# directory hits the stub and never the real inbox-send.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
POST="$SCRIPT_DIR/../bin/post-ruling"
URL="https://github.com/aakshintala/switchyard/issues/504#issuecomment-999"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-post-ruling.XXXXXX")"
mkdir -p "$T/tmp" "$T/home"
export HOME="$T/home" TMPDIR="$T/tmp"
trap 'rm -rf "$T"' EXIT
export T URL

# --- fake gh: logs argv. `issue comment` stores the posted body in
# $T/posted.md, appends it to the comment store $T/comments.json (the JSON
# shape gh api returns: id, body, html_url, created_at) under the next id
# from 999 up and prints its URL. Comments in $T/inject.json join the store
# on that post, so they show only on the re-read. `api --paginate` prints
# the store one comment per page, as gh's concatenated pages do. `api -X
# PATCH` replaces our comment's body and logs it to $T/patched.md.
# Touch $T/comment-fail, $T/edit-fail, $T/api-fail (every read),
# $T/reread-fail (reads after the post) or $T/patch-fail to fail that call.
gh() (
  set -euo pipefail
  {
    printf 'gh'
    printf ' %s' "$@"
    printf '\n'
  } >>"$T/gh.log"
  store="$T/comments.json"
  [ -e "$store" ] || echo '[]' >"$store"
  if [ "${1:-}" = "issue" ] && [ "${2:-}" = "comment" ]; then
    [ ! -e "$T/comment-fail" ] || { echo "fake gh: comment failed" >&2; exit 1; }
    body=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--body-file" ]; then body="$a"; fi
      prev="$a"
    done
    [ -n "$body" ] || { echo "fake gh: no --body-file" >&2; exit 2; }
    cp "$body" "$T/posted.md"
    id=$((999 + $(cat "$T/posts" 2>/dev/null || echo 0)))
    echo $((id - 998)) >"$T/posts"
    url="${URL%-999}-$id"
    if [ -e "$T/inject.json" ]; then
      jq -s '.[0] + .[1]' "$store" "$T/inject.json" >"$store.new" && mv "$store.new" "$store"
      rm -f "$T/inject.json"
    fi
    jq --argjson id "$id" --rawfile body "$body" --arg url "$url" \
      '. + [{id: $id, body: $body, html_url: $url, created_at: "2026-11-30T12:00:00Z"}]' \
      "$store" >"$store.new" && mv "$store.new" "$store"
    printf '%s\n' "$url"
    exit 0
  fi
  if [ "${1:-}" = "issue" ] && [ "${2:-}" = "edit" ]; then
    [ ! -e "$T/edit-fail" ] || { echo "fake gh: edit failed" >&2; exit 1; }
    exit 0
  fi
  if [ "${1:-}" = "api" ] && [ "${2:-}" = "--paginate" ] && [[ "${3:-}" == */timeline ]]; then
    [ ! -e "$T/timeline-fail" ] || { echo "fake gh: timeline failed" >&2; exit 1; }
    if [ -e "$T/timeline.json" ]; then jq -c '.[] | [.]' "$T/timeline.json"; fi
    exit 0
  fi
  if [ "${1:-}" = "api" ] && [ "${2:-}" = "--paginate" ]; then
    pr_file="${3%/comments}"; pr_file="$T/pr-${pr_file##*/}.json"
    if [ -e "$pr_file" ]; then jq -c '.[] | [.]' "$pr_file"; exit 0; fi
    [ ! -e "$T/api-fail" ] || { echo "fake gh: api failed" >&2; exit 1; }
    if [ -e "$T/reread-fail" ] && [ -e "$T/posts" ]; then
      echo "fake gh: re-read failed" >&2; exit 1
    fi
    jq -c '.[] | [.]' "$store"
    exit 0
  fi
  if [ "${1:-}" = "api" ] && [ "${2:-}" = "-X" ] && [ "${3:-}" = "PATCH" ]; then
    [ ! -e "$T/patch-fail" ] || { echo "fake gh: patch failed" >&2; exit 1; }
    id="${4##*/}"
    jq -j .body >"$T/patched.md"
    printf -- '--- %s\n' "$id" >>"$T/patch.log"
    cat "$T/patched.md" >>"$T/patch.log"
    jq --argjson id "$id" --rawfile body "$T/patched.md" \
      'map(if .id == $id then .body = $body else . end)' \
      "$store" >"$store.new" && mv "$store.new" "$store"
    exit 0
  fi
  echo "fake gh: unexpected call: $*" >&2
  exit 2
)
export -f gh

# stage: reset logs and flags, copy the script into a fixture bin/ beside
# a stub inbox-send that records its call and stdin.
stage() {
  rm -rf "$T/fbin" "$T/gh.log" "$T/inbox.log" "$T/inbox-body.txt" "$T/posted.md"
  rm -f "$T/comment-fail" "$T/edit-fail" "$T/inbox-fail" "$T/api-fail" "$T/reread-fail" "$T/patch-fail"
  rm -f "$T"/pr-*.json "$T/timeline.json" "$T/timeline-fail" "$T/comments.json" "$T/inject.json" "$T/posts" "$T/patched.md" "$T/patch.log"
  rm -f "$T/stdout.txt" "$T/stderr.txt"
  mkdir -p "$T/fbin/lib"
  cp "$POST" "$T/fbin/post-ruling" || fail "cannot stage post-ruling"
  cp "$SCRIPT_DIR/../bin/lib/redact-paths" "$T/fbin/lib/redact-paths" || fail "cannot stage redact-paths"
  cat >"$T/fbin/inbox-send" <<STUB
#!/usr/bin/env bash
set -euo pipefail
[ ! -e "$T/inbox-fail" ] || { echo "fake inbox-send: failed" >&2; exit 1; }
{
  printf 'inbox-send'
  printf ' %s' "\$@"
  printf '\n'
} >>"$T/inbox.log"
cat >"$T/inbox-body.txt"
STUB
  chmod +x "$T/fbin/inbox-send"
}

run_post() {
  rm -f "$T/stdout.txt" "$T/stderr.txt"
  bash "$T/fbin/post-ruling" "$@" >"$T/stdout.txt" 2>"$T/stderr.txt"
  rc=$?
}

# with_id: the id line and a blank line, then the file, as posted and copied.
with_id() {
  printf '%s\n\n' "$1"
  cat "$2"
}

with_archive() {
  with_id "$1" "$2"
  printf '\ncomment: %s\n' "$3"
}

# --- case (a): the four steps in order
stage
RUN="$T/run-a"; mkdir -p "$RUN"
INBOX="$T/inbox-a"; mkdir -p "$INBOX"
printf 'ruling one\n' >"$T/ruling-a.md"
run_post 504 "$T/ruling-a.md" --repo aakshintala/switchyard --run "$RUN" --remove-label needs-ruling --inbox "$INBOX" --sender surveyor
[ "$rc" = "0" ] || fail "four steps exits 0 (got $rc: $(cat "$T/stderr.txt"))"
COPY="$RUN/switchyard-504-ruling-1.md"
[ -f "$COPY" ] || fail "four steps writes $COPY"
with_archive RULING-504-1 "$T/ruling-a.md" 999 | cmp -s - "$COPY" || fail "the copy holds the id line, file and comment trailer"
with_id RULING-504-1 "$T/ruling-a.md" | cmp -s - "$T/posted.md" || fail "the comment body is the id line and the file"
[ "$(head -n 1 "$T/posted.md")" = "RULING-504-1" ] || fail "the posted body's first line is the id"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-504-1 url=$URL copy=$COPY" ] || fail "stdout names the url and the copy (got: $(cat "$T/stdout.txt"))"
grep -Fq "gh issue comment 504 " "$T/gh.log" \
  && grep -Fq -- "--body-file $T/tmp/post-ruling-body." "$T/gh.log" \
  || fail "step 1 posts the temporary body file as a comment"
grep -q -F "gh issue edit 504 --repo aakshintala/switchyard --remove-label needs-ruling" "$T/gh.log" || fail "step 3 removes the label"
[ "$(cat "$T/inbox-body.txt")" = "ruling RULING-504-1 for #504 posted: $URL; copy: $COPY" ] || fail "step 4 sends the inbox line (got: $(cat "$T/inbox-body.txt"))"
grep -q -F "inbox-send $INBOX surveyor" "$T/inbox.log" || fail "step 4 calls inbox-send with the dir and sender"
lc="$(grep -n -F 'gh issue comment' "$T/gh.log" | cut -d: -f1)"
le="$(grep -n -F 'gh issue edit' "$T/gh.log" | cut -d: -f1)"
[ "$lc" -lt "$le" ] || fail "the comment lands before the label edit"

# --- case (b): no --inbox skips step 4
stage
RUN="$T/run-b"; mkdir -p "$RUN"
printf 'ruling two\n' >"$T/ruling-b.md"
run_post 505 "$T/ruling-b.md" --repo aakshintala/switchyard --run "$RUN" --remove-label needs-ruling
[ "$rc" = "0" ] || fail "no inbox exits 0 (got $rc: $(cat "$T/stderr.txt"))"
[ ! -e "$T/inbox.log" ] || fail "no inbox makes no inbox call"
[ ! -e "$T/inbox-body.txt" ] || fail "no inbox sends no inbox line"
[ -f "$RUN/switchyard-505-ruling-1.md" ] || fail "no inbox still writes the copy"

# --- case: the posted ruling body redacts home and lane worktree paths
stage
RUN="$T/run-redact"; mkdir -p "$RUN"
mac_top=Users
mac_home="/$mac_top/fixture"
printf 'Host: %s/project/file and /srv/lanes/sample-worktrees/lane-a/src/file\n' \
  "$mac_home" >"$T/ruling-redact.md"
run_post 514 "$T/ruling-redact.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "redacted ruling exits 0 (got $rc: $(cat "$T/stderr.txt"))"
grep -Fq 'Host: ~/project/file and <lane worktree>/src/file' "$T/posted.md" \
  || fail "posted ruling body redacts both host path kinds"
! grep -Fq "/$mac_top/" "$T/posted.md" || fail "posted ruling body has no home prefix"
! grep -Fq '/srv/lanes' "$T/posted.md" || fail "posted ruling body has no lane prefix"
with_archive RULING-514-1 "$T/ruling-redact.md" 999 | cmp -s - "$RUN/switchyard-514-ruling-1.md" \
  || fail "the local ruling copy retains unredacted text and the comment trailer"

# --- case (c): a failing comment stops before the copy
stage
RUN="$T/run-c"; mkdir -p "$RUN"
printf 'ruling three\n' >"$T/ruling-c.md"
touch "$T/comment-fail"
run_post 506 "$T/ruling-c.md" --repo aakshintala/switchyard --run "$RUN" --remove-label needs-ruling
[ "$rc" = "1" ] || fail "failed comment exits 1 (got $rc)"
[ ! -e "$RUN/switchyard-506-ruling-1.md" ] || fail "failed comment writes no copy"
if [ -e "$T/gh.log" ]; then grep -q -F 'issue edit' "$T/gh.log" && fail "failed comment makes no label edit"; fi

# --- case (d): a second ruling for the same issue increments k
stage
RUN="$T/run-d"; mkdir -p "$RUN"
printf 'first\n' >"$T/ruling-d1.md"
printf 'second\n' >"$T/ruling-d2.md"
run_post 507 "$T/ruling-d1.md" --repo aakshintala/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "first ruling exits 0 (got $rc: $(cat "$T/stderr.txt"))"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-507-1 url=$URL copy=$RUN/switchyard-507-ruling-1.md" ] || fail "first ruling gets k=1 (got: $(cat "$T/stdout.txt"))"
run_post 507 "$T/ruling-d2.md" --repo aakshintala/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "second ruling exits 0 (got $rc: $(cat "$T/stderr.txt"))"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-507-2 url=${URL%-999}-1000 copy=$RUN/switchyard-507-ruling-2.md" ] || fail "second ruling gets id 2 and k=2 (got: $(cat "$T/stdout.txt"))"
with_archive RULING-507-2 "$T/ruling-d2.md" 1000 | cmp -s - "$RUN/switchyard-507-ruling-2.md" || fail "second copy holds its own bytes and comment trailer"

# --- case: an existing copy under the final n is never overwritten
stage
RUN="$T/run-taken"; mkdir -p "$RUN"
printf 'old bytes\n' >"$RUN/switchyard-521-ruling-1.md"
printf 'new\n' >"$T/ruling-taken.md"
run_post 521 "$T/ruling-taken.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "taken name exits 0 (got $rc: $(cat "$T/stderr.txt"))"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-521-1 url=$URL copy=$RUN/switchyard-521-ruling-1-999.md" ] \
  || fail "taken name gains the comment id (got: $(cat "$T/stdout.txt"))"
[ "$(cat "$RUN/switchyard-521-ruling-1.md")" = "old bytes" ] || fail "the existing copy is left alone"
with_archive RULING-521-1 "$T/ruling-taken.md" 999 | cmp -s - "$RUN/switchyard-521-ruling-1-999.md" \
  || fail "taken copy holds the id line, file and comment trailer"

# --- case: file and run paths with spaces
stage
RUN="$T/run dir"; mkdir -p "$RUN"
printf 'spaced\n' >"$T/my ruling.md"
run_post 510 "$T/my ruling.md" --repo aakshintala/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "spaced paths exit 0 (got $rc: $(cat "$T/stderr.txt"))"
[ -f "$RUN/switchyard-510-ruling-1.md" ] || fail "spaced paths write the copy"
with_archive RULING-510-1 "$T/my ruling.md" 999 | cmp -s - "$RUN/switchyard-510-ruling-1.md" || fail "spaced copy holds identical bytes and comment trailer"

# --- case (e): usage errors exit 2 and post nothing
stage
RUN="$T/run-e"; mkdir -p "$RUN"
printf 'ruling\n' >"$T/ruling-e.md"
usage_fails() {
  run_post "$@"
  [ "$rc" = "2" ] || fail "usage [$*] exits 2 (got $rc)"
  if [ -e "$T/gh.log" ]; then grep -q -F 'issue comment' "$T/gh.log" && fail "usage [$*] posts nothing"; fi
  [ -z "$(ls "$RUN"/switchyard-*-ruling-*.md 2>/dev/null)" ] || fail "usage [$*] writes no copy"
}
usage_fails
usage_fails 504
usage_fails 504 "$T/ruling-e.md"
usage_fails 504 "$T/ruling-e.md" --repo aakshintala/switchyard
usage_fails 504 "$T/ruling-e.md" --run "$RUN"
usage_fails abc "$T/ruling-e.md" --repo aakshintala/switchyard --run "$RUN"
usage_fails 504 "$T/ruling-e.md" --repo aakshintala/switchyard --run "$RUN" --bogus x
usage_fails 504 "$T/ruling-e.md" --repo aakshintala/switchyard --run "$RUN" --inbox "$T/inbox-e"
usage_fails 504 "$T/ruling-e.md" --repo aakshintala/switchyard --run "$RUN" --sender surveyor

# --- case: a missing --run or --inbox dir exits 1 with nothing posted
stage
printf 'ruling\n' >"$T/ruling-p.md"
run_post 511 "$T/ruling-p.md" --repo aakshintala/switchyard --run "$T/no-such-run"
[ "$rc" = "1" ] || fail "missing run exits 1 (got $rc)"
if [ -e "$T/gh.log" ]; then grep -q -F 'issue comment' "$T/gh.log" && fail "missing run posts nothing"; fi
[ ! -e "$T/no-such-run" ] || fail "missing run is not created"
RUN="$T/run-p"; mkdir -p "$RUN"
run_post 511 "$T/ruling-p.md" --repo aakshintala/switchyard --run "$RUN" --inbox "$T/no-such-inbox" --sender surveyor
[ "$rc" = "1" ] || fail "missing inbox exits 1 (got $rc)"
if [ -e "$T/gh.log" ]; then grep -q -F 'issue comment' "$T/gh.log" && fail "missing inbox posts nothing"; fi
[ -z "$(ls "$RUN"/switchyard-*-ruling-*.md 2>/dev/null)" ] || fail "missing inbox writes no copy"

# --- case: a failed label removal or inbox keeps the earlier results printed
stage
RUN="$T/run-f"; mkdir -p "$RUN"
INBOX="$T/inbox-f"; mkdir -p "$INBOX"
printf 'ruling\n' >"$T/ruling-f.md"
touch "$T/edit-fail"
run_post 512 "$T/ruling-f.md" --repo aakshintala/switchyard --run "$RUN" --remove-label needs-ruling --inbox "$INBOX" --sender surveyor
[ "$rc" = "1" ] || fail "failed label edit exits 1 (got $rc)"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-512-1 url=$URL copy=$RUN/switchyard-512-ruling-1.md" ] || fail "failed label edit keeps the results printed (got: $(cat "$T/stdout.txt"))"
[ -f "$RUN/switchyard-512-ruling-1.md" ] || fail "failed label edit keeps the copy"
[ ! -e "$T/inbox.log" ] || fail "failed label edit skips the inbox"
rm -f "$T/edit-fail"
touch "$T/inbox-fail"
run_post 513 "$T/ruling-f.md" --repo aakshintala/switchyard --run "$RUN" --remove-label needs-ruling --inbox "$INBOX" --sender surveyor
[ "$rc" = "1" ] || fail "failed inbox exits 1 (got $rc)"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-513-1 url=${URL%-999}-1000 copy=$RUN/switchyard-513-ruling-1.md" ] || fail "failed inbox keeps the results printed (got: $(cat "$T/stdout.txt"))"
[ -f "$RUN/switchyard-513-ruling-1.md" ] || fail "failed inbox keeps the copy"

# comments: write the comment store from `<id> <body>` lines on stdin, in
# the JSON shape gh api returns.
comments() {
  jq -R -s --arg url "${URL%-999}" '
    [split("\n")[] | select(length > 0) | capture("^(?<id>[0-9]+) (?<body>.*)$")
     | {id: (.id | tonumber), body: .body, html_url: ($url + "-" + .id),
        created_at: "2026-11-29T12:00:00Z"}]' >"$1"
}

# --- case: the copy is named for the final n, not a per-run counter
stage
RUN="$T/run-n3"; mkdir -p "$RUN"
printf 'ruling\n' >"$T/ruling-n3.md"
printf '%s\n' '100 RULING-520-1 first' '101 RULING-520-2 second' | comments "$T/comments.json"
run_post 520 "$T/ruling-n3.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "third ruling exits 0 (got $rc: $(cat "$T/stderr.txt"))"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-520-3 url=$URL copy=$RUN/switchyard-520-ruling-3.md" ] \
  || fail "third ruling is copied under its number (got: $(cat "$T/stdout.txt"))"
with_archive RULING-520-3 "$T/ruling-n3.md" 999 | cmp -s - "$RUN/switchyard-520-ruling-3.md" \
  || fail "third copy holds the id line, file and comment trailer"
[ ! -e "$RUN/switchyard-520-ruling-1.md" ] || fail "no per-run counter copy is written"

# --- case: allocation reads every comment before posting
stage
RUN="$T/run-alloc"; mkdir -p "$RUN"
printf 'ruling\n' >"$T/ruling-alloc.md"
printf '100 an ordinary comment\n' | comments "$T/comments.json"
run_post 504 "$T/ruling-alloc.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "no earlier ruling exits 0 (got $rc: $(cat "$T/stderr.txt"))"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-504-1 url=$URL copy=$RUN/switchyard-504-ruling-1.md" ] \
  || fail "no earlier ruling allocates 1 (got: $(cat "$T/stdout.txt"))"
grep -Fq "gh api --paginate repos/example/switchyard/issues/504/comments" "$T/gh.log" \
  || fail "allocation reads the issue's comments"
la="$(grep -n -F 'gh api --paginate' "$T/gh.log" | head -n 1 | cut -d: -f1)"
lc="$(grep -n -F 'gh issue comment' "$T/gh.log" | cut -d: -f1)"
[ "$la" -lt "$lc" ] || fail "allocation reads before it posts"
[ ! -e "$T/patch.log" ] || fail "no collision makes no edit"

# --- case: a gap allocates the highest plus 1
stage
RUN="$T/run-gap"; mkdir -p "$RUN"
printf 'ruling\n' >"$T/ruling-gap.md"
printf '%s\n' '100 RULING-504-1 first' '101 a note' \
  '102 RULING-504-3 third; supersedes RULING-504-1' | comments "$T/comments.json"
run_post 504 "$T/ruling-gap.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "gap exits 0 (got $rc: $(cat "$T/stderr.txt"))"
[ "$(head -n 1 "$T/posted.md")" = "RULING-504-4" ] || fail "gap posts RULING-504-4 (got: $(head -n 1 "$T/posted.md"))"
grep -Fq "id=RULING-504-4 " "$T/stdout.txt" || fail "gap prints RULING-504-4 (got: $(cat "$T/stdout.txt"))"

# --- case: another issue's token and unbounded tokens never count
stage
RUN="$T/run-other"; mkdir -p "$RUN"
printf 'ruling\n' >"$T/ruling-other.md"
printf '%s\n' '100 RULING-5040-9 for another issue' '101 RULING-504-2 here' \
  '102 XRULING-504-8 and RULING-504-7a are not tokens' | comments "$T/comments.json"
run_post 504 "$T/ruling-other.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "other issue exits 0 (got $rc: $(cat "$T/stderr.txt"))"
grep -Fq "id=RULING-504-3 " "$T/stdout.txt" || fail "RULING-5040-9 is ignored for 504 (got: $(cat "$T/stdout.txt"))"

# --- case: a lower-id comment that took the same number first renumbers ours
stage
RUN="$T/run-clash"; mkdir -p "$RUN"
INBOX="$T/inbox-clash"; mkdir -p "$INBOX"
printf 'ruling\n' >"$T/ruling-clash.md"
printf '100 RULING-504-1 first\n' | comments "$T/comments.json"
printf '998 RULING-504-2 raced\n' | comments "$T/inject.json"
run_post 504 "$T/ruling-clash.md" --repo example/switchyard --run "$RUN" --inbox "$INBOX" --sender surveyor
[ "$rc" = "0" ] || fail "collision exits 0 (got $rc: $(cat "$T/stderr.txt"))"
[ "$(head -n 1 "$T/posted.md")" = "RULING-504-2" ] || fail "collision first posts RULING-504-2"
grep -Fq "gh api -X PATCH repos/example/switchyard/issues/comments/999 " "$T/gh.log" \
  || fail "collision edits our comment"
with_id RULING-504-3 "$T/ruling-clash.md" | cmp -s - "$T/patched.md" \
  || fail "collision edits the body to RULING-504-3 (got: $(cat "$T/patched.md"))"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-504-3 url=$URL copy=$RUN/switchyard-504-ruling-3.md" ] \
  || fail "collision prints the final id (got: $(cat "$T/stdout.txt"))"
with_archive RULING-504-3 "$T/ruling-clash.md" 999 | cmp -s - "$RUN/switchyard-504-ruling-3.md" \
  || fail "collision copy holds the final id and comment trailer"
[ "$(cat "$T/inbox-body.txt")" = "ruling RULING-504-3 for #504 posted: $URL; copy: $RUN/switchyard-504-ruling-3.md" ] \
  || fail "collision inbox names the final id (got: $(cat "$T/inbox-body.txt"))"

# --- case: a higher-id comment with the same number does not move ours
stage
RUN="$T/run-later"; mkdir -p "$RUN"
printf 'ruling\n' >"$T/ruling-later.md"
printf '1005 RULING-504-1 later\n' | comments "$T/inject.json"
run_post 504 "$T/ruling-later.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "later twin exits 0 (got $rc: $(cat "$T/stderr.txt"))"
grep -Fq "id=RULING-504-1 " "$T/stdout.txt" || fail "a later twin keeps our number"
[ ! -e "$T/patch.log" ] || fail "a later twin makes no edit"

# --- case: a failed re-read or edit prints the current id and exits 1
stage
RUN="$T/run-unconf"; mkdir -p "$RUN"
printf 'ruling\n' >"$T/ruling-unconf.md"
touch "$T/reread-fail"
run_post 504 "$T/ruling-unconf.md" --repo example/switchyard --run "$RUN" --remove-label needs-ruling
[ "$rc" = "1" ] || fail "failed re-read exits 1 (got $rc)"
[ "$(cat "$T/stdout.txt")" = "RULING id=RULING-504-1 url=$URL copy=$RUN/switchyard-504-ruling-1.md" ] \
  || fail "failed re-read prints the current id (got: $(cat "$T/stdout.txt"))"
grep -Fq "not confirmed" "$T/stderr.txt" || fail "failed re-read says the number was not confirmed"
! grep -Fq "issue edit" "$T/gh.log" || fail "failed re-read skips the label"
stage
RUN="$T/run-patchfail"; mkdir -p "$RUN"
printf '998 RULING-504-1 raced\n' | comments "$T/inject.json"
touch "$T/patch-fail"
run_post 504 "$T/ruling-unconf.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "1" ] || fail "failed edit exits 1 (got $rc)"
grep -Fq "id=RULING-504-1 " "$T/stdout.txt" || fail "failed edit prints the id still on the comment (got: $(cat "$T/stdout.txt"))"
grep -Fq "not confirmed" "$T/stderr.txt" || fail "failed edit says the number was not confirmed"

# --- case: a failed first read exits 1 with nothing posted
stage
RUN="$T/run-readfail"; mkdir -p "$RUN"
touch "$T/api-fail"
run_post 504 "$T/ruling-unconf.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "1" ] || fail "failed read exits 1 (got $rc)"
! grep -Fq "issue comment" "$T/gh.log" || fail "failed read posts nothing"
[ -z "$(ls "$RUN")" ] || fail "failed read writes no copy"
[ ! -s "$T/stdout.txt" ] || fail "failed read prints no RULING line"

# --- case: a file that names its own number exits 2 before any post
stage
RUN="$T/run-own"; mkdir -p "$RUN"
printf '\nRULING-504-5\n\nruling\n' >"$T/ruling-own.md"
run_post 504 "$T/ruling-own.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "2" ] || fail "own number exits 2 (got $rc)"
! grep -Fq "issue comment" "$T/gh.log" || fail "own number posts nothing"
grep -Fq "names its own ruling number (RULING-504-5)" "$T/stderr.txt" || fail "own number names the token (got: $(cat "$T/stderr.txt"))"
[ -z "$(ls "$RUN")" ] || fail "own number writes no copy"
grep -Fq "drop the RULING-504-5 id from the first line and keep the rest" "$T/stderr.txt" \
  || fail "own number says to keep the rest of the line (got: $(cat "$T/stderr.txt"))"
for first in '# RULING-504-5 (surveyor): summary' '**RULING-504-5**' '> `RULING-504-5`'; do
  printf '%s\n\nruling\n' "$first" >"$T/ruling-own.md"
  run_post 504 "$T/ruling-own.md" --repo example/switchyard --run "$RUN"
  [ "$rc" = "2" ] || fail "own number wrapped in markup exits 2 ($first, got $rc)"
  ! grep -Fq "issue comment" "$T/gh.log" || fail "own number wrapped in markup posts nothing ($first)"
done
printf 'RULING-5040-9 summary\n\nruling\n' >"$T/ruling-own.md"
stage
run_post 504 "$T/ruling-own.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "another issue's id on the first line is allowed (got $rc: $(cat "$T/stderr.txt"))"
rm -f "$RUN"/*
printf 'ruling text\nsupersedes RULING-504-3\n' >"$T/ruling-ref.md"
run_post 504 "$T/ruling-ref.md" --repo example/switchyard --run "$RUN" --number 7
[ "$rc" = "2" ] || fail "--number is a usage error (got $rc)"
run_post 504 "$T/ruling-ref.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "a later reference is allowed (got $rc: $(cat "$T/stderr.txt"))"

# posted: nothing was posted by this run.
posted_nothing() {
  if [ -e "$T/gh.log" ]; then ! grep -Fq "issue comment" "$T/gh.log" || fail "$1 posts nothing"; fi
}
DUP_URL="https://github.com/example/switchyard/issues/504#issuecomment-777"

# --- case: post-ruling's own archive copy (`comment: <id>` last) exits 2
stage
RUN="$T/run-arch"; mkdir -p "$RUN"
printf 'ruling text\n' >"$T/ruling-arch-src.md"
with_archive RULING-504-4 "$T/ruling-arch-src.md" 777 >"$T/ruling-arch.md"
printf '\n\n' >>"$T/ruling-arch.md"
run_post 504 "$T/ruling-arch.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "2" ] || fail "archive copy exits 2 (got $rc)"
posted_nothing "archive copy"
grep -Fq "already posted" "$T/stderr.txt" || fail "archive copy says already posted (got: $(cat "$T/stderr.txt"))"
grep -Fq "$DUP_URL" "$T/stderr.txt" || fail "archive copy gives the comment URL (got: $(cat "$T/stderr.txt"))"
grep -Fq "do not re-post" "$T/stderr.txt" || fail "archive copy says not to re-post (got: $(cat "$T/stderr.txt"))"
[ -z "$(ls "$RUN")" ] || fail "archive copy writes no copy"

# --- case: a first-line id already on the issue says it is posted
stage
RUN="$T/run-ownposted"; mkdir -p "$RUN"
printf '%s\n' '100 an ordinary comment' '777 RULING-504-5 ruling' '800 supersedes RULING-504-5' \
  | comments "$T/comments.json"
printf 'RULING-504-5\n\nruling\n' >"$T/ruling-ownposted.md"
run_post 504 "$T/ruling-ownposted.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "2" ] || fail "posted own number exits 2 (got $rc)"
posted_nothing "posted own number"
grep -Fq "already posted" "$T/stderr.txt" || fail "posted own number says already posted (got: $(cat "$T/stderr.txt"))"
grep -Fq "$DUP_URL" "$T/stderr.txt" || fail "posted own number gives the first comment's URL (got: $(cat "$T/stderr.txt"))"
! grep -Fq "keep the rest" "$T/stderr.txt" || fail "posted own number drops the keep-the-rest advice"
[ -z "$(ls "$RUN")" ] || fail "posted own number writes no copy"

# --- case: a first-line id whose comment lookup fails fails closed
stage
RUN="$T/run-ownlookup"; mkdir -p "$RUN"
touch "$T/api-fail"
printf 'RULING-504-5\n\nruling\n' >"$T/ruling-ownlookup.md"
run_post 504 "$T/ruling-ownlookup.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "2" ] || fail "own number with failed lookup exits 2 (got $rc)"
posted_nothing "own number with failed lookup"
grep -Fq "cannot be read" "$T/stderr.txt" || fail "failed lookup says the comments cannot be read (got: $(cat "$T/stderr.txt"))"
! grep -Fq "keep the rest" "$T/stderr.txt" || fail "failed lookup drops the keep-the-rest advice"

# --- case: a body identical to an existing ruling (id aside) exits 2
stage
RUN="$T/run-dup"; mkdir -p "$RUN"
printf 'same ruling\nsecond line\n' >"$T/ruling-dup.md"
jq -n --arg b "$(printf 'RULING-504-2\n\nsame ruling\nsecond line\n')" \
  '[{id: 100, body: "RULING-504-1\n\nother", html_url: "x", created_at: "2026-11-29T12:00:00Z"},
    {id: 777, body: $b, html_url: "x", created_at: "2026-11-29T12:00:00Z"}]' >"$T/comments.json"
run_post 504 "$T/ruling-dup.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "2" ] || fail "duplicate body exits 2 (got $rc)"
posted_nothing "duplicate body"
grep -Fq "comment 777 at $DUP_URL" "$T/stderr.txt" \
  || fail "duplicate body gives the comment id and URL (got: $(cat "$T/stderr.txt"))"
[ -z "$(ls "$RUN")" ] || fail "duplicate body writes no copy"

# --- case: a fresh ruling beside earlier ones still posts
stage
RUN="$T/run-fresh"; mkdir -p "$RUN"
printf 'new ruling\nsecond line\n' >"$T/ruling-fresh.md"
run_post 504 "$T/ruling-fresh.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "fresh ruling exits 0 (got $rc: $(cat "$T/stderr.txt"))"
with_id RULING-504-1 "$T/ruling-fresh.md" | cmp -s - "$T/posted.md" || fail "fresh ruling is posted"
run_post 504 "$T/ruling-dup.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "a second, different ruling exits 0 (got $rc: $(cat "$T/stderr.txt"))"
grep -Fq "id=RULING-504-2 " "$T/stdout.txt" || fail "a second, different ruling gets 2 (got: $(cat "$T/stdout.txt"))"

# --- cases: rulings on a PR the issue's timeline cross-references
tl_pr() { # tl_pr <pr> <repo>: a timeline with one cross-referenced PR
  jq -n --argjson n "$1" --arg r "$2" \
    '[{event: "commented"}, {event: "cross-referenced", source: {issue: {number: $n, pull_request: {}, repository: {full_name: $r}}}},
      {event: "cross-referenced", source: {issue: {number: 77, repository: {full_name: $r}}}}]' >"$T/timeline.json"
}
stage
RUN="$T/run-pr"; mkdir -p "$RUN"
printf 'pr ruling\n' >"$T/ruling-pr.md"
jq -n '[{id: 100, body: "RULING-504-2\n\nx", html_url: "x", created_at: "2026-11-29T12:00:00Z"}]' >"$T/comments.json"
jq -n '[{id: 200, body: "RULING-504-4\n\ny", html_url: "x", created_at: "2026-11-29T12:00:00Z"}]' >"$T/pr-31.json"
tl_pr 31 example/switchyard
run_post 504 "$T/ruling-pr.md" --repo example/switchyard --run "$RUN"
[ "$rc" = "0" ] || fail "PR ruling exits 0 (got $rc: $(cat "$T/stderr.txt"))"
grep -Fq "id=RULING-504-5 " "$T/stdout.txt" || fail "a ruling on the linked PR counts (got: $(cat "$T/stdout.txt"))"

stage
RUN="$T/run-pr-other"; mkdir -p "$RUN"
jq -n '[{id: 100, body: "RULING-504-2\n\nx", html_url: "x", created_at: "2026-11-29T12:00:00Z"}]' >"$T/comments.json"
jq -n '[{id: 200, body: "RULING-504-4\n\ny", html_url: "x", created_at: "2026-11-29T12:00:00Z"}]' >"$T/pr-31.json"
tl_pr 31 other/repo
run_post 504 "$T/ruling-pr.md" --repo example/switchyard --run "$RUN"
grep -Fq "id=RULING-504-3 " "$T/stdout.txt" || fail "a PR in another repo is ignored (got: $(cat "$T/stdout.txt"))"

stage
RUN="$T/run-pr-none"; mkdir -p "$RUN"
jq -n '[{id: 100, body: "RULING-504-2\n\nx", html_url: "x", created_at: "2026-11-29T12:00:00Z"}]' >"$T/comments.json"
echo '[]' >"$T/timeline.json"
run_post 504 "$T/ruling-pr.md" --repo example/switchyard --run "$RUN"
grep -Fq "id=RULING-504-3 " "$T/stdout.txt" || fail "no linked PRs gives today's numbering (got: $(cat "$T/stdout.txt"))"

stage
RUN="$T/run-pr-fail"; mkdir -p "$RUN"
touch "$T/timeline-fail"
run_post 504 "$T/ruling-pr.md" --repo example/switchyard --run "$RUN"
[ "$rc" != "0" ] || fail "timeline failure exits non-zero"
posted_nothing "timeline failure"
grep -Fq "timeline" "$T/stderr.txt" || fail "timeline failure says so (got: $(cat "$T/stderr.txt"))"

echo "post-ruling: all cases passed"
