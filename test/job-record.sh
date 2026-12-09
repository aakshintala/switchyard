#!/usr/bin/env bash
# Tests for bin/job-record: print the winning <id>.json path across the five
# sources in docs/delegate-jobs.md#lookup-order. Fixtures live under a temp
# dir; the real /tmp/delegate-jobs and user cache are never read or written.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REC="$SCRIPT_DIR/../bin/job-record"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

BASE="${TMPDIR:-/tmp}"
while [ "$BASE" != "/" ] && [ "${BASE%/}" != "$BASE" ]; do
  BASE="${BASE%/}"
done
T="$(mktemp -d "$BASE/test-job-record.XXXXXX")"
trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
export XDG_CACHE_HOME="$T/cache"
mkdir -p "$T/override" "$T/tmp/delegate-jobs" "$T/sys" "$T/cwd" "$T/cwd/rel/dir" "$HOME"
export TMPDIR="$T/tmp"
export JOB_RECORD_SYSTEM_DIR="$T/sys"
unset DELEGATE_JOBS_DIR

# run_rec ID [ENV...]: run the helper, capture stdout in GOT and the exit in RC.
run_rec() {
  local id="$1"
  shift
  GOT="$(env "$@" bash "$REC" "$id" 2>"$T/stderr.txt")"
  RC=$?
}

# run_rec_args [ARGS...]: run with an explicit arg list (for arity cases).
run_rec_args() {
  GOT="$(bash "$REC" "$@" 2>"$T/stderr.txt")"
  RC=$?
}

plant() {
  printf '{}\n' >"$1"
}

miss() {
  local id="$1"
  shift
  run_rec "$id" "$@"
  [ "$RC" -eq 1 ] || fail "$id miss exits 1 (rc=$RC)"
  [ -z "$GOT" ] || fail "$id miss prints nothing: $GOT"
}

# --- record only in each directory ---
plant "$T/override/only-over.json"
run_rec only-over "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 0 ] || fail "override-only exits 0 (rc=$RC)"
[ "$GOT" = "$T/override/only-over.json" ] || fail "override-only path: $GOT"

plant "$T/tmp/delegate-jobs/only-tmp.json"
run_rec only-tmp "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 0 ] || fail "tmp-only exits 0 (rc=$RC)"
[ "$GOT" = "$T/tmp/delegate-jobs/only-tmp.json" ] || fail "tmp-only path: $GOT"

plant "$T/sys/only-sys.json"
run_rec only-sys "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 0 ] || fail "system-only exits 0 (rc=$RC)"
[ "$GOT" = "$T/sys/only-sys.json" ] || fail "system-only path: $GOT"

# --- none holds it ---
run_rec missing-id "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 1 ] || fail "missing exits 1 (rc=$RC)"
[ -z "$GOT" ] || fail "missing prints nothing: $GOT"

# --- precedence (lookup order: docs/delegate-jobs.md:7-13) ---
plant "$T/override/all-three.json"
plant "$T/tmp/delegate-jobs/all-three.json"
plant "$T/sys/all-three.json"
run_rec all-three "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 0 ] || fail "all-three exits 0"
[ "$GOT" = "$T/override/all-three.json" ] || fail "all-three wins override: $GOT"

plant "$T/override/over-tmp.json"
plant "$T/tmp/delegate-jobs/over-tmp.json"
run_rec over-tmp "DELEGATE_JOBS_DIR=$T/override"
[ "$GOT" = "$T/override/over-tmp.json" ] || fail "override beats tmp: $GOT"

plant "$T/tmp/delegate-jobs/tmp-sys.json"
plant "$T/sys/tmp-sys.json"
run_rec tmp-sys "DELEGATE_JOBS_DIR=$T/override"
[ "$GOT" = "$T/tmp/delegate-jobs/tmp-sys.json" ] || fail "tmp beats system: $GOT"

# --- default durable cache directory and legacy TMPDIR fallback ---
CACHE_JOBS="$T/cache/delegate/jobs"
mkdir -p "$CACHE_JOBS"
plant "$CACHE_JOBS/cache-only.json"
run_rec cache-only
[ "$RC" -eq 0 ] || fail "cache-only exits 0 (rc=$RC)"
[ "$GOT" = "$CACHE_JOBS/cache-only.json" ] || fail "cache-only path: $GOT"

plant "$CACHE_JOBS/cache-first.json"
plant "$T/tmp/delegate-jobs/cache-first.json"
run_rec cache-first
[ "$GOT" = "$CACHE_JOBS/cache-first.json" ] || fail "cache beats legacy TMPDIR: $GOT"

plant "$T/tmp/delegate-jobs/only-tmp-no-override.json"
run_rec only-tmp-no-override
[ "$RC" -eq 0 ] || fail "legacy TMPDIR fallback exits 0 (rc=$RC)"
[ "$GOT" = "$T/tmp/delegate-jobs/only-tmp-no-override.json" ] || fail "legacy TMPDIR fallback path: $GOT"

# --- locator fallback, parsing and legacy-source precedence ---
LOCATORS="$T/cache/delegate/locators"
OUTSIDE="$T/outside jobs"
mkdir -p "$LOCATORS" "$OUTSIDE"
plant "$OUTSIDE/loc-only.json"
printf '%s\n' "$OUTSIDE/loc-only.json" >"$LOCATORS/loc-only"
run_rec loc-only
[ "$RC" -eq 0 ] || fail "locator-only exits 0 (rc=$RC)"
[ "$GOT" = "$OUTSIDE/loc-only.json" ] || fail "locator-only exact path: $GOT"

plant "$OUTSIDE/layered.json"
printf '%s\n' "$OUTSIDE/layered.json" >"$LOCATORS/layered"
plant "$T/override/layered.json"
plant "$T/tmp/delegate-jobs/layered.json"
plant "$T/sys/layered.json"
run_rec layered "DELEGATE_JOBS_DIR=$T/override"
[ "$GOT" = "$T/override/layered.json" ] || fail "override beats locator: $GOT"
rm -f "$T/override/layered.json"
run_rec layered "DELEGATE_JOBS_DIR=$T/override"
[ "$GOT" = "$T/tmp/delegate-jobs/layered.json" ] || fail "tmp beats locator: $GOT"
rm -f "$T/tmp/delegate-jobs/layered.json"
run_rec layered "DELEGATE_JOBS_DIR=$T/override"
[ "$GOT" = "$T/sys/layered.json" ] || fail "system beats locator: $GOT"
rm -f "$T/sys/layered.json"
run_rec layered "DELEGATE_JOBS_DIR=$T/override"
[ "$GOT" = "$OUTSIDE/layered.json" ] || fail "locator wins after legacy misses: $GOT"

# Paths with spaces are plain text and are not shell-evaluated.
plant "$OUTSIDE/space path.json"
printf '%s\n' "$OUTSIDE/space path.json" >"$LOCATORS/space-path"
run_rec space-path
[ "$RC" -eq 0 ] || fail "space path locator exits 0 (rc=$RC)"
[ "$GOT" = "$OUTSIDE/space path.json" ] || fail "space path is preserved: $GOT"

miss stale-locator
printf '%s\n' "$OUTSIDE/missing.json" >"$LOCATORS/stale-locator"
printf '%s' 'relative/path.json' >"$LOCATORS/relative-locator"
miss relative-locator
: >"$LOCATORS/empty-locator"
miss empty-locator
plant "$OUTSIDE/line-one.json"
printf '%s\n%s\n' "$OUTSIDE/line-one.json" "$OUTSIDE/line-two.json" >"$LOCATORS/multiline-locator"
miss multiline-locator
printf '%s\n' "$OUTSIDE/missing.json" >"$LOCATORS/unreadable-file"
chmod 000 "$LOCATORS/unreadable-file"
miss unreadable-file
chmod 600 "$LOCATORS/unreadable-file"
mkdir -p "$LOCATORS/unreadable-locator"
miss unreadable-locator
mkdir -p "$OUTSIDE/directory.json"
printf '%s\n' "$OUTSIDE/directory.json" >"$LOCATORS/directory-target"
miss directory-target
printf 'touch %s\n' "$T/locator-pwned" >"$LOCATORS/no-evaluation"
miss no-evaluation
[ ! -e "$T/locator-pwned" ] || fail "locator contents are never executed"

# An empty, unset or relative XDG cache uses the test-owned HOME fallback.
HOME_LOCATORS="$HOME/.cache/delegate/locators"
mkdir -p "$HOME_LOCATORS"
for mode in unset empty relative; do
  id="home-$mode"
  target="$OUTSIDE/$id.json"
  plant "$target"
  printf '%s\n' "$target" >"$HOME_LOCATORS/$id"
  case "$mode" in
    unset) run_rec "$id" -u XDG_CACHE_HOME ;;
    empty) run_rec "$id" "XDG_CACHE_HOME=" ;;
    relative) run_rec "$id" "XDG_CACHE_HOME=relative/cache" ;;
  esac
  [ "$RC" -eq 0 ] || fail "$mode XDG uses HOME fallback (rc=$RC)"
  [ "$GOT" = "$target" ] || fail "$mode XDG fallback path: $GOT"
done

# --- empty DELEGATE_JOBS_DIR is ignored ---
plant "$T/tmp/delegate-jobs/empty-tmp.json"
run_rec empty-tmp "DELEGATE_JOBS_DIR="
[ "$RC" -eq 0 ] || fail "empty override falls back to tmp (rc=$RC)"
[ "$GOT" = "$T/tmp/delegate-jobs/empty-tmp.json" ] || fail "empty override tmp path: $GOT"

plant "$T/sys/empty-sys.json"
run_rec empty-sys "DELEGATE_JOBS_DIR="
[ "$RC" -eq 0 ] || fail "empty override falls back to system (rc=$RC)"
[ "$GOT" = "$T/sys/empty-sys.json" ] || fail "empty override system path: $GOT"

# --- relative override resolves against the caller's directory ---
plant "$T/cwd/rel/dir/rel-id.json"
plant "$T/tmp/delegate-jobs/rel-id.json"
GOT="$(cd "$T/cwd" && DELEGATE_JOBS_DIR=rel/dir bash "$REC" rel-id 2>"$T/stderr.txt")"
RC=$?
[ "$RC" -eq 0 ] || fail "relative override exits 0 (rc=$RC)"
[ "$GOT" = "$T/cwd/rel/dir/rel-id.json" ] || fail "relative override path: $GOT"

# --- duplicates collapse: override naming the tmp dir still reaches system ---
plant "$T/sys/dup-sys.json"
run_rec dup-sys "DELEGATE_JOBS_DIR=$T/tmp/delegate-jobs"
[ "$RC" -eq 0 ] || fail "duplicate dirs still reach system (rc=$RC)"
[ "$GOT" = "$T/sys/dup-sys.json" ] || fail "duplicate dirs system path: $GOT"

# --- an override naming a directory with a space skips no later directory ---
# (dedup compares whole directory strings, never space-delimited words).
mkdir -p "$T/with space"
plant "$T/tmp/delegate-jobs/space-id.json"
run_rec space-id "DELEGATE_JOBS_DIR=$T/with space $T/tmp/delegate-jobs"
[ "$RC" -eq 0 ] || fail "space-named override still reaches tmp (rc=$RC)"
[ "$GOT" = "$T/tmp/delegate-jobs/space-id.json" ] || fail "space-named override tmp path: $GOT"

# --- a directory named <id>.json is no hit ---
mkdir -p "$T/override/dir-id.json"
plant "$T/tmp/delegate-jobs/dir-id.json"
run_rec dir-id "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 0 ] || fail "dir-named id skips to the file (rc=$RC)"
[ "$GOT" = "$T/tmp/delegate-jobs/dir-id.json" ] || fail "dir-named id path: $GOT"

# --- unique hex prefixes of at least 8 characters resolve to the full id ---
full_id=deadbeef-1234-5678-9abc-def012345678
plant "$T/override/$full_id.json"
run_rec deadbeef "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 0 ] || fail "unique 8-char prefix exits 0 (rc=$RC)"
[ "$GOT" = "$T/override/$full_id.json" ] || fail "unique prefix resolves to full id path: $GOT"
run_rec deadbee "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 1 ] || fail "7-char hex prefix is not resolved (rc=$RC)"

# Duplicate copies of one id are one match, while distinct ids are ambiguous.
plant "$T/tmp/delegate-jobs/$full_id.json"
run_rec deadbeef "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 0 ] || fail "duplicate copies of one prefixed id remain unique (rc=$RC)"
other_id=deadbeef-aaaa-bbbb-cccc-000000000000
plant "$T/sys/$other_id.json"
run_rec deadbeef "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 2 ] || fail "ambiguous prefix exits 2 (rc=$RC)"
[ -z "$GOT" ] || fail "ambiguous prefix prints no path: $GOT"
grep -Fq 'ambiguous job id prefix' "$T/stderr.txt" || fail "ambiguous prefix explains refusal"

locator_id=cafebabe-aaaa-bbbb-cccc-0123456789ab
locator_target="$T/cache/delegate/jobs/$locator_id.json"
mkdir -p "$T/cache/delegate/jobs" "$T/cache/delegate/locators"
plant "$locator_target"
printf '%s\n' "$locator_target" >"$T/cache/delegate/locators/$locator_id"
run_rec cafebabe "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 0 ] || fail "unique locator prefix exits 0 (rc=$RC)"
[ "$GOT" = "$locator_target" ] || fail "unique locator prefix resolves target: $GOT"

# --- empty id and ids with a slash never reach a path join ---
mkdir -p "$T/override/a" "$LOCATORS/a"
plant "$T/override/a/b.json"
plant "$OUTSIDE/slash-id.json"
printf '%s\n' "$OUTSIDE/slash-id.json" >"$LOCATORS/a/b"
run_rec "" "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 1 ] || fail "empty id exits 1 (rc=$RC)"
[ -z "$GOT" ] || fail "empty id prints nothing: $GOT"
run_rec "a/b" "DELEGATE_JOBS_DIR=$T/override"
[ "$RC" -eq 1 ] || fail "slash id exits 1 (rc=$RC)"
[ -z "$GOT" ] || fail "slash id prints nothing: $GOT"

# --- arity other than one is usage on stderr, exit 2, empty stdout ---
run_rec_args
[ "$RC" -eq 2 ] || fail "zero args exits 2 (rc=$RC)"
[ -z "$GOT" ] || fail "zero args prints nothing: $GOT"
grep -q "usage" "$T/stderr.txt" || fail "zero args prints usage"

run_rec_args one two
[ "$RC" -eq 2 ] || fail "two args exits 2 (rc=$RC)"
[ -z "$GOT" ] || fail "two args prints nothing: $GOT"
grep -q "usage" "$T/stderr.txt" || fail "two args prints usage"

echo "job-record: all cases passed"
