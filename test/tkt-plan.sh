#!/usr/bin/env bash
# Tests for bin/tkt-plan: one Verifier round, post and plan-path set per call.
# Stub plan-check, post-plan, plan-sweep and tkt-job on a temp TKT_BIN; a symlink there
# reaches the real plan-gate. Real git on throwaway repos for the stale check.
# Never starts a real job. Never reads the real $HOME/.agents.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TKT="$SCRIPT_DIR/../bin/tkt-plan"
TKT_STATE="$SCRIPT_DIR/../bin/tkt-state"
REAL_BIN="$SCRIPT_DIR/../bin"
# shellcheck source=../bin/lib/plan-tokens.sh
. "$REAL_BIN/lib/plan-tokens.sh"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-tkt-plan.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/tmp" "$T/bin" "$T/cases"
export HOME="$T/home" TMPDIR="$T/tmp" TKT_BIN="$T/bin"
unset DELEGATE_JOBS_DIR
# The model-id check reads TKT_MODELS_FILE; the fixture is the real table
# plus the fake ids the cases below store.
jq '.models["test-model"] = {"label": "Test model", "backend": "test"}
  | .models["test-planner"] = {"label": "Test planner", "backend": "test"}' \
  "$SCRIPT_DIR/../delegate/config/models.json" >"$T/models.json" \
  || fail "fixture models table build failed"
export TKT_MODELS_FILE="$T/models.json"
# Direct fixture writes for provenance keys edit the state file, not tkt-state.
cat >"$T/bin/tkt-state-fixture" <<'EOF'
#!/usr/bin/env bash
if [ "${2:-}" = set ]; then
  case "${3:-}" in
    head|round|grant.*|fix_round.*|verify.*|job.*)
      state="$1"; key="$3"; value="${4-}"
      tmp="$(mktemp "$(dirname "$state")/.fixture-state.XXXXXX")" || exit 2
      if [ -f "$state" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
          case "$line" in "$key"=*) continue ;; esac
          printf '%s\n' "$line" >>"$tmp"
        done <"$state"
      fi
      printf '%s=%s\n' "$key" "$value" >>"$tmp"
      mv "$tmp" "$state"
      exit 0
      ;;
  esac
fi
exec "$REAL_TKT_STATE" "$@"
EOF
chmod +x "$T/bin/tkt-state-fixture"
export REAL_TKT_STATE="$REAL_BIN/tkt-state"
TKT_STATE="$T/bin/tkt-state-fixture"

# Files entries expose their read/write mark as a second parser field. A
# missing marker is a write, and the default pathspec mode still includes all.
parser_plan="$T/files-parser.md"
printf '## Files\n- `read.txt` (read)\n| `table.txt` | (read) |\n- `write.txt`\n- `new.txt` (new)\n- `newdir/c.txt` (new-confirmed)\n' >"$parser_plan"
parser_entries="$(awk -v mode=entries "$_plan_files_awk" "$parser_plan")"
[ "$parser_entries" = "$(printf 'read.txt\tread\ntable.txt\tread\nwrite.txt\twrite\nnew.txt\twrite\nnewdir/c.txt\twrite')" ] || fail "Files parser fields: [$parser_entries]"
[ "$(plan_files_pathspecs "$parser_plan")" = "$(printf 'read.txt\ntable.txt\nwrite.txt\nnew.txt\nnewdir/c.txt')" ] || fail "all Files paths include reads and writes"
[ "$(plan_files_pathspecs "$parser_plan" all)" = "$(printf 'read.txt\ntable.txt\nwrite.txt\nnew.txt\nnewdir/c.txt')" ] || fail "explicit all Files paths include reads and writes"
[ "$(plan_files_pathspecs "$parser_plan" writes)" = "$(printf 'write.txt\nnew.txt\nnewdir/c.txt')" ] || fail "writes include new entries and omit reads"
[ "$(plan_files_pathspecs "$parser_plan" new)" = "$(printf 'new.txt\nnewdir/c.txt')" ] || fail "new mode returns marked writes only"
[ "$(plan_files_pathspecs "$parser_plan" lines)" = "$(printf '2\tread.txt\n3\ttable.txt\n4\twrite.txt\n5\tnew.txt\n6\tnewdir/c.txt')" ] || fail "lines mode preserves new token and line number"

# A prose-suffixed (read) mark is a read in the shared reader.
prose_plan="$T/files-prose-read.md"
printf '## Files\n- `w2.txt`\n- `r9.rs` (read) -- reason\n' >"$prose_plan"
prose_entries="$(awk -v mode=entries "$_plan_files_awk" "$prose_plan")"
[ "$prose_entries" = "$(printf 'w2.txt\twrite\nr9.rs\tread')" ] || fail "prose-suffixed (read) is a read: [$prose_entries]"
[ "$(plan_files_pathspecs "$prose_plan" writes)" = "w2.txt" ] || fail "writes omit prose-suffixed reads"
[ "$(plan_records "$prose_plan" | awk -F '\t' '$5 == "r9.rs" { print $4 }')" = "1" ] || fail "plan_records marks the prose-suffixed form as a read"
[ "$(plan_records "$prose_plan" | awk -F '\t' '$5 == "w2.txt" { print $4 }')" = "0" ] || fail "plan_records leaves the plain write unread"

# Every backticked path in one Files list entry keeps the shared mark;
# the slash command `/reload` is not another path.
list_paths_plan="$T/files-list-paths.md"
printf '## Files\n- `crates/a/x.rs`, `crates/a/support/mod.rs` and `crates/a/y.rs`: edit `/reload`\n- `read.rs`, `read_support/mod.rs` and `read_y.rs` (read)\n- `new/a.rs`, `new/b.rs` and `new/c.rs` (new)\n' >"$list_paths_plan"
[ "$(plan_files_pathspecs "$list_paths_plan")" = "$(printf 'crates/a/x.rs\ncrates/a/support/mod.rs\ncrates/a/y.rs\nread.rs\nread_support/mod.rs\nread_y.rs\nnew/a.rs\nnew/b.rs\nnew/c.rs')" ] || fail "all Files paths from a list entry"
[ "$(plan_files_pathspecs "$list_paths_plan" writes)" = "$(printf 'crates/a/x.rs\ncrates/a/support/mod.rs\ncrates/a/y.rs\nnew/a.rs\nnew/b.rs\nnew/c.rs')" ] || fail "a Files list read mark applies to every path"
[ "$(plan_files_pathspecs "$list_paths_plan" new)" = "$(printf 'new/a.rs\nnew/b.rs\nnew/c.rs')" ] || fail "a Files list new mark applies to every path"
[ "$(plan_files_pathspecs "$list_paths_plan" lines)" = "$(printf '2\tcrates/a/x.rs\n2\tcrates/a/support/mod.rs\n2\tcrates/a/y.rs\n3\tread.rs\n3\tread_support/mod.rs\n3\tread_y.rs\n4\tnew/a.rs\n4\tnew/b.rs\n4\tnew/c.rs')" ] || fail "Files list paths preserve their source line"
[ "$(plan_records "$list_paths_plan" 1 | awk -F '\t' '$6 == "/reload" { print $5 }')" = 0 ] || fail "slash command is not a Files path"

[ -x "$REAL_BIN/plan-gate" ] || fail "real plan-gate missing"
ln -s "$REAL_BIN/plan-gate" "$T/bin/plan-gate" || fail "symlink plan-gate"

# Stub plan-check: mode file holds "ok" (exit 0), "lines" (exit 1, two lines), or "real" (runs bin/plan-check).
printf 'ok' >"$T/pcmode"
cat >"$T/bin/plan-check" <<EOF
#!/usr/bin/env bash
set -uo pipefail
printf 'check|%s\n' "\$*" >>"$T/stub.log"
if [ "\$(cat "$T/pcmode")" = real ]; then
  "$REAL_BIN/plan-check" "\$@"
  exit \$?
fi
pcmode="\$(cat "$T/pcmode")"
if [ "\$pcmode" = lines ] || [ "\$pcmode" = retry-once ] || [ "\$pcmode" = retry-always ]; then
  pc_count="\$(cat "$T/pc-count" 2>/dev/null || printf '0')"
  pc_count=\$((pc_count + 1))
  printf '%s' "\$pc_count" >"$T/pc-count"
  if [ "\$pcmode" != retry-once ] || [ "\$pc_count" -eq 1 ]; then
  printf 'missing path: bin/ghost (line 9): correct it, or mark the line new or removed\noutside Files: test/ghost (line 12): add it to Files, or mark the line reads\n'
  exit 1
  fi
fi
exit 0
EOF
chmod +x "$T/bin/plan-check"

# Stub tkt-job: mode file holds "ok" (PLAN OK report, exit 0), "lines" (three
# finding lines, exit 0), "ask" (no report, exit 1) or "ask-report" (with
# report=, exit 1). Writes --out-file.
printf 'ok' >"$T/mode"
cat >"$T/bin/tkt-job" <<EOF
#!/usr/bin/env bash
set -uo pipefail
state="\$1"
slot=""; out=""; rest=""; resume=""; prompt=""; tmpl=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    --slot) slot="\$2"; shift 2 ;;
    --template) tmpl="\$2"; shift 2 ;;
    --out-file) out="\$2"; shift 2 ;;
    --resume) resume="\$2"; shift 2 ;;
    --prompt) prompt="\$2"; shift 2 ;;
    *) rest="\$rest \$1"; shift ;;
  esac
done
printf 'job|slot=%s|tmpl=%s|out=%s|rest=%s\n' "\$slot" "\$tmpl" "\$out" "\$rest" >>"$T/stub.log"
if [ -n "\$resume" ]; then
  printf 'resume|slot=%s|job=%s|prompt=%s\n' "\$slot" "\$resume" "\$prompt" >>"$T/stub.log"
  sed 's/^/resume-prompt|/' "\$prompt" >>"$T/stub.log"
  bash "$TKT_STATE" "\$state" set "job.\$slot" resumed-job-id || exit 2
  echo "TKT tkt-job DONE id=resumed-job-id head=h commits=0 gate=none report=resume log=x"
  exit 0
fi
if [ "\$slot" = confirm ]; then
  confirm_job="\$(bash "$REAL_BIN/tkt-state" "\$state" get job.confirm 2>/dev/null || true)"
  printf 'confirm-job|%s\n' "\$confirm_job" >>"$T/stub.log"
  if [ -n "\$confirm_job" ]; then
    printf 'confirm-watch|%s\n' "\$confirm_job" >>"$T/stub.log"
  else
    printf 'confirm-dispatch\n' >>"$T/stub.log"
    bash "$TKT_STATE" "\$state" set job.confirm j1 || exit 2
  fi
fi
case "\$(cat "$T/mode")" in
  brief-lint)
    echo "TKT tkt-job BRIEF-LINT brief-lint: $T/brief.md:4: refused token --no-verify: quoted finding --no-verify"
    echo "brief-lint: $T/brief.md:4: refused token --no-verify: quoted finding --no-verify" >&2
    exit 1
    ;;
  ok)
    printf 'PLAN OK\nheld: every invariant survived its breaking input\n' >"\$out"
    echo "TKT tkt-job DONE id=j1 head=h commits=0 gate=none report=PLAN OK log=x"
    ;;
  lines)
    printf '1. Rulings miss a contradiction in bin/x\n2. Files leaves out test/x\n3. Gate skips package y\n' >"\$out"
    echo "TKT tkt-job DONE id=j1 head=h commits=0 gate=none report=1. Rulings log=x"
    ;;
  last)
    for n in \$(seq 1 18); do printf 'finding %s\n' "\$n"; done >"\$out"
    printf 'PLAN OK\n' >>"\$out"
    echo "TKT tkt-job DONE id=j1 head=h commits=0 gate=none report=finding 1 log=x"
    ;;
  conflict)
    for n in \$(seq 1 18); do printf 'finding %s\n' "\$n"; done >"\$out"
    printf 'STATUS: PLAN OK\nPLAN OK\n' >>"\$out"
    echo "TKT tkt-job DONE id=j1 head=h commits=0 gate=none report=finding 1 log=x"
    ;;
  ask)
    echo "TKT tkt-job ASK id=j1 log=x"
    echo "which design rules the retry?"
    exit 1
    ;;
  ask-report)
    echo "TKT tkt-job ASK id=j1 report=which design rules the retry? log=x"
    echo "which design rules the retry?"
    exit 1
    ;;
  concerns)
    printf 'PLAN OK\nheld: every invariant survived its breaking input\n' >"\$out"
    echo "TKT tkt-job CONCERNS id=j1 log=x"
    echo "reviewer is uneasy about one edge"
    exit 1
    ;;
  concerns-noise)
    printf 'PLAN OK\nheld: every invariant survived its breaking input\n' >"\$out"
    echo "watch noise" >&2
    echo >&2
    echo "TKT tkt-job CONCERNS id=j1 log=x"
    echo "reviewer is uneasy about one edge"
    exit 1
    ;;
  silent)
    echo "TKT tkt-job DONE id=j1 head=h commits=0 gate=none report=x log=x"
    exit 0
    ;;
  nested)
    # Controlled interleave: a second verify on the same state runs while this
    # job holds its report path. It runs in ok mode, so it cannot nest again.
    printf 'ok' >"$T/mode"
    bash "$REAL_BIN/tkt-plan" "\$state" verify >"$T/nested.out" 2>&1
    printf 'PLAN OK\nouter\n' >"\$out"
    echo "TKT tkt-job DONE id=j1 head=h commits=0 gate=none report=PLAN OK log=x"
    ;;
  blocked)
    echo "TKT tkt-job BLOCKED id=j1 log=x"
    exit 1
    ;;
esac
EOF
chmod +x "$T/bin/tkt-job"

# Stub post-plan: two comment URLs on stdout; the posted plan is copied to $T/posted.md.
cat >"$T/bin/post-plan" <<EOF
#!/usr/bin/env bash
set -uo pipefail
printf 'post|%s\n' "\$*" >>"$T/stub.log"
cp "\$2" "$T/posted.md"
printf 'https://github.com/o/r/issues/1#issuecomment-11\nhttps://github.com/o/r/issues/1#issuecomment-12\n'
EOF
chmod +x "$T/bin/post-plan"

# Stub plan-sweep: prints one progress line on stderr, then the PACK line for
# --out; with sweepmode=fail it prints an unresolved line on stdout and exits 1.
cat >"$T/bin/plan-sweep" <<EOF
#!/usr/bin/env bash
set -uo pipefail
printf 'sweep|%s\n' "\$*" >>"$T/stub.log"
out=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    --out) out="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'plan-sweep: stub progress\n' >&2
if [ "\$(cat "$T/sweepmode" 2>/dev/null || printf 'ok')" = fail ]; then
  printf 'unresolved symbol: x (line 3)\n'
  exit 1
fi
printf 'stub pack for %s\n' "\$out" >"\$out" || exit 1
printf 'PACK %s symbols=0 files=0 outside=0\n' "\$out"
EOF
chmod +x "$T/bin/plan-sweep"

# Stub gh on PATH (tkt-plan resolves gh from PATH, not TKT_BIN). Each call is
# logged as gh|<args>. The mode file holds: ok; nonl (body has no trailing
# newline); nocomments; empty (both calls print nothing); blank (body is only
# whitespace); fail (both calls exit 1); comments-fail (body ok, --comments exits 1).
mkdir -p "$T/ghbin"
printf 'ok' >"$T/ghmode"
: >"$T/gh.log"
cat >"$T/ghbin/gh" <<EOF
#!/usr/bin/env bash
set -uo pipefail
printf 'gh|%s\n' "\$*" >>"$T/gh.log"
if [ "\${1:-}" = api ]; then
  case "\${2:-}" in
   repos/*/labels/yard-off) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
   repos/*/issues/comments/*)
     if [ -f "$T/comment.json" ]; then cat "$T/comment.json"; exit 0; fi
     echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
   *) echo "gh stub: unexpected API endpoint \${2:-}" >&2; exit 2 ;;
  esac
fi
if [ "\${1:-}" = issue ] && [ "\${2:-}" = view ] && [[ " \$* " == *" --json labels "* ]]; then
  printf '{"labels":[]}\n'
  exit 0
fi
mode="\$(cat "$T/ghmode")"
comments=0
for a in "\$@"; do [ "\$a" = --comments ] && comments=1; done
case "\$mode:\$comments" in
  ok:0) printf 'BODY-TEXT-791\n' ;;
  ok:1) printf 'COMMENT-TEXT-791\n' ;;
  nonl:0) printf 'BODY-TEXT-791' ;;
  nonl:1) printf 'COMMENT-TEXT-791\n' ;;
  nocomments:0) printf 'BODY-TEXT-791\n' ;;
  nocomments:1|empty:*|blank:1) ;;
  blank:0) printf '   \n' ;;
  comments-fail:0) printf 'BODY-TEXT-791\n' ;;
  comments-fail:1) echo "gh: comments unavailable" >&2; exit 1 ;;
  fail:*) echo "gh: could not reach the API" >&2; exit 1 ;;
  *) echo "gh stub: unknown mode \$mode" >&2; exit 2 ;;
esac
EOF
chmod +x "$T/ghbin/gh"
REAL_GIT="$(command -v git)"
cat >"$T/ghbin/git" <<EOF
#!/usr/bin/env bash
set -uo pipefail
for arg in "\$@"; do
  if [ "\$arg" = fetch ]; then
    printf 'fetch|%s\\n' "\$*" >>"$T/git-fetch.log"
    if [ -f "$T/fetch-fail" ]; then
      echo 'fatal: simulated fetch failure' >&2
      exit 1
    fi
    exit 0
  fi
done
if [ -f "$T/hash-object-fail" ]; then
  for arg in "\$@"; do
    if [ "\$arg" = --stdin ]; then
      echo 'fatal: simulated hash-object failure' >&2
      exit 1
    fi
  done
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$T/ghbin/git"
printf 'empty' >"$T/cargomode"
: >"$T/cargo.log"
cat >"$T/ghbin/cargo" <<EOF
#!/usr/bin/env bash
set -uo pipefail
printf 'cwd|%s\n' "\$(pwd -P)" >>"$T/cargo.log"
printf 'slot|%s\n' "\${CARGO_SLOT_VISITED:+yes}" >>"$T/cargo.log"
printf 'env|%s\n' "\${TKT_PLAN_TEST_ENV:-}" >>"$T/cargo.log"
for arg in "\$@"; do printf 'arg|%s\n' "\$arg" >>"$T/cargo.log"; done
case "\$(cat "$T/cargomode")" in
  empty) ;;
  match) printf 'selector_test: test-binary\n' ;;
  fail)
    for line in \$(seq 1 12); do printf 'output line %s\n' "\$line"; done
    exit 7
    ;;
  *) echo 'cargo stub: unknown mode' >&2; exit 2 ;;
esac
EOF
chmod +x "$T/ghbin/cargo"
export PATH="$T/ghbin:$PATH"

# Commit FILE with CONTENT in the repo at DIR; prints nothing.
wcommit() {
  printf '%s' "$3" >"$1/$2"
  git -C "$1" add "$2"
  git -C "$1" -c user.email=t@t -c user.name=t commit -qm "$2"
}

# New case: a repo whose file f.txt changed since BASE_TAG, plan at that base,
# and a base state file. Sets CDIR, WT, S. $1 is the case name.
setup_case() {
  CDIR="$T/cases/$1"
  mkdir -p "$CDIR/run"
  printf 'ok' >"$T/ghmode"
  printf 'ok' >"$T/pcmode"
  printf '0' >"$T/pc-count"
  git init -q "$CDIR/wt"
  wcommit "$CDIR/wt" f.txt "v1"
  git -C "$CDIR/wt" rev-parse HEAD >"$CDIR/base"
  wcommit "$CDIR/wt" f.txt "v2"
  git -C "$CDIR/wt" update-ref refs/remotes/origin/main HEAD
  WT="$CDIR/wt"
  {
    printf 'Base: %s\n' "$(cat "$CDIR/base")"
    printf '\n## Files\n\n- `f.txt`\n\n## Gate\n\n`true`\n'
  } >"$CDIR/plan.md"
  S="$CDIR/tkt.state"
  {
    printf 'repo=%s\n' switchyard
    printf 'issue=%s\n' 518
    printf 'run=%s\n' "$CDIR/run"
    printf 'worktree=%s\n' "$WT"
    printf 'branch=%s\n' tkt-plan
    printf 'plan=%s\n' "$CDIR/plan.md"
    printf 'model.verifier=%s\n' test-model
  } >"$S"
}

# Point the case plan at the current HEAD, so the stale check passes.
rebase_plan() {
  git -C "$WT" rev-parse HEAD >"$CDIR/base"
  {
    printf 'Base: %s\n' "$(cat "$CDIR/base")"
    printf '\n## Files\n\n- `f.txt`\n\n## Gate\n\n`true`\n'
  } >"$CDIR/plan.md"
}

set_plan_base() {
  local new_base="$1"
  { printf 'Base: %s\n' "$new_base"; tail -n +2 "$CDIR/plan.md"; } >"$CDIR/plan.tmp"
  mv "$CDIR/plan.tmp" "$CDIR/plan.md"
}

# Run tkt-plan on the current case state; sets OUT and RC, stderr kept in file.
run_plan() {
  OUT="$(bash "$TKT" "$S" "$@" 2>"$CDIR/stderr.txt")"; RC=$?
}

first_line() {
  head -n 1 <<<"$OUT"
}

expect_verdict() {
  case "$(first_line)" in
    $1) ;;
    *) fail "$2: verdict [$(first_line)] rc=$RC: $(cat "$CDIR/stderr.txt")" ;;
  esac
}

state_get() { bash "$TKT_STATE" "$S" get "$1" 2>/dev/null || true; }

expect_plan_verdict() {
  [ "$(state_get plan_verdict)" = "$1" ] || fail "$3: plan_verdict is [$(state_get plan_verdict)], expected [$1]"
  [ "$(state_get plan_verdict_base)" = "$2" ] || fail "$3: plan_verdict_base is [$(state_get plan_verdict_base)], expected [$2]"
  if [ -z "$1" ]; then
    [ -z "$(state_get plan_verdict_hash)" ] || fail "$3: cleared verdict leaves plan_verdict_hash [$(state_get plan_verdict_hash)]"
  fi
}

expect_current_plan_verdict_hash() {
  expected_hash="$(git hash-object "$(state_get plan)")"
  [ "$(state_get plan_verdict_hash)" = "$expected_hash" ] || fail "$1: plan_verdict_hash is [$(state_get plan_verdict_hash)], expected [$expected_hash]"
}

: >"$T/stub.log"

if [ -z "${TKT_PLAN_TEST_ONLY:-}" ]; then
setup_case questions-stop
rebase_plan
cat >>"$CDIR/plan.md" <<'EOF'

## Open questions

1. Which fallback applies when the primary path is missing?
2. Should the planner resume automatically after a plan-check failure?
EOF
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 1 ] || fail "open questions stop verify (rc=$RC)"
expect_verdict "TKT tkt-plan QUESTIONS log=*" "open questions stop"
grep -Fq 'Which fallback applies when the primary path is missing?' <<<"$OUT" || fail "QUESTIONS prints the first question"
grep -Fq 'Should the planner resume automatically after a plan-check failure?' <<<"$OUT" || fail "QUESTIONS prints the second question"
grep -Fq "resolve each from the ticket, a flywheel answer on it for a slot or fence question, or a surveyor answer on it for any other, then rerun tkt-plan $S verify; for a question none of these settles, report BLOCKED with the question for flywheel or surveyor" <<<"$OUT" || fail "QUESTIONS routes the reader to the ticket or surveyor"
grep -Fq "then rerun tkt-plan $S verify" <<<"$OUT" || fail "QUESTIONS prints the verify route"
expect_plan_verdict questions "$(cat "$CDIR/base")" "open questions stop"
[ -z "$(state_get verifier_round)" ] || fail "QUESTIONS does not spend a Verifier round"
[ "$(grep -c '^job|slot=verifier-' "$T/stub.log" || true)" = 0 ] || fail "QUESTIONS starts no Verifier"

awk '
  /^## Open questions[[:space:]]*$/ { in_questions=1; next }
  /^## / && in_questions { in_questions=0 }
  !in_questions { print }
' "$CDIR/plan.md" >"$CDIR/plan.tmp" || fail "remove resolved questions"
mv "$CDIR/plan.tmp" "$CDIR/plan.md" || fail "save resolved questions"
printf '\n## Open questions\n\nnone\n' >>"$CDIR/plan.md"
run_plan verify
[ "$RC" -eq 0 ] || fail "verify continues after questions are resolved in the plan (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "verify after resolving questions in plan"
[ "$(state_get verifier_round)" = 1 ] || fail "verify after resolving questions runs the first Verifier round"
[ "$(grep -c '^job|slot=verifier-' "$T/stub.log" || true)" = 1 ] || fail "verify after resolving questions starts one Verifier"
: >"$T/stub.log"

# An empty questions section and a section containing only `none` both pass through.
setup_case questions-empty
rebase_plan
cat >>"$CDIR/plan.md" <<'EOF'

## Open questions

EOF
run_plan verify
[ "$RC" -eq 0 ] || fail "empty questions section continues verify (rc=$RC)"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "empty questions section"
[ "$(grep -c '^job|slot=verifier-' "$T/stub.log" || true)" = 1 ] || fail "empty questions section starts Verifier"

setup_case questions-none
rebase_plan
cat >>"$CDIR/plan.md" <<'EOF'

## Open questions

none
EOF
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 0 ] || fail "none questions section continues verify (rc=$RC)"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "none questions section"
# Empty markers match lanecheck's unanswered-question rules.
setup_case questions-empty-markers
rebase_plan
cat >>"$CDIR/plan.md" <<'EOF'

## Open questions

- nothing
- NONE.
- n/a
- no
- -
EOF
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 0 ] || fail "empty question markers continue verify (rc=$RC)"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "empty question markers"
[ "$(grep -c '^job|slot=verifier-' "$T/stub.log" || true)" = 1 ] || fail "empty question markers start Verifier"
: >"$T/stub.log"

# --- #2385: a question parked for surveyor or flywheel does not stop verify ---
setup_case parked-only
rebase_plan
cat >>"$CDIR/plan.md" <<'EOF'

## Open questions

1. Which route does the fallback take? Parked for: surveyor
- Does the retry share the slot? `Parked for: flywheel`
EOF
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 0 ] || fail "parked-only questions continue verify (rc=$RC): $(first_line) $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "parked-only verify"
[ "$(grep -c '^job|slot=verifier-' "$T/stub.log" || true)" = 1 ] || fail "parked-only verify runs the Verifier round"
expect_plan_verdict ok "$(cat "$CDIR/base")" "parked-only verify"
grep -Fxq 'PARKED n=1 for=surveyor question=1. Which route does the fallback take? Parked for: surveyor' <<<"$OUT" || fail "parked verify names the surveyor question: $OUT"
grep -Fxq 'PARKED n=2 for=flywheel question=- Does the retry share the slot? `Parked for: flywheel`' <<<"$OUT" || fail "parked verify names the flywheel question: $OUT"
run_plan post
[ "$RC" -eq 0 ] || fail "parked plan posts (rc=$RC): $(first_line) $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan POSTED urls=* log=*" "parked plan post"
grep -Fxq 'PARKED n=1 for=surveyor question=1. Which route does the fallback take? Parked for: surveyor' <<<"$OUT" || fail "parked post names the question and role: $OUT"
grep -Fxq '1. Which route does the fallback take? Parked for: surveyor' "$T/posted.md" || fail "posted plan comment names the surveyor question and role"
grep -Fxq -- '- Does the retry share the slot? `Parked for: flywheel`' "$T/posted.md" || fail "posted plan comment names the flywheel question and role"
: >"$T/stub.log"

# A parked question next to an unparked one stops at QUESTIONS, as today.
setup_case parked-mixed
rebase_plan
cat >>"$CDIR/plan.md" <<'EOF'

## Open questions

1. Which route does the fallback take? Parked for: surveyor
2. Which fallback applies when the primary path is missing?
EOF
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 1 ] || fail "mixed parked and open questions stop verify (rc=$RC)"
expect_verdict "TKT tkt-plan QUESTIONS log=*" "mixed parked and open questions"
grep -Fq 'Which fallback applies when the primary path is missing?' <<<"$OUT" || fail "mixed QUESTIONS prints the open question"
grep -Fq 'Parked for: surveyor' <<<"$OUT" || fail "mixed QUESTIONS prints the parked question"
grep -Fq 'Parked for: surveyor or Parked for: flywheel' <<<"$OUT" || fail "QUESTIONS route names the parked marker: $OUT"
expect_plan_verdict questions "$(cat "$CDIR/base")" "mixed parked and open questions"
[ "$(grep -c '^job|slot=verifier-' "$T/stub.log" || true)" = 0 ] || fail "mixed QUESTIONS starts no Verifier"
run_plan post
[ "$RC" -eq 1 ] || fail "mixed questions post refuses (rc=$RC)"
expect_verdict "TKT tkt-plan POST-FAIL reason=verdict verdict=questions log=*" "mixed questions post"

# Any other role, or another case of a known one, leaves the question unparked.
setup_case parked-unknown-role
rebase_plan
cat >>"$CDIR/plan.md" <<'EOF'

## Open questions

1. Which route does the fallback take? Parked for: owner
2. Which slot? Parked for: Surveyor
3. Which fence? Parked for: surveyors
EOF
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 1 ] || fail "unknown parked role stops verify (rc=$RC)"
expect_verdict "TKT tkt-plan QUESTIONS log=*" "unknown parked role"
grep -q '^PARKED ' <<<"$OUT" && fail "an unknown role is not reported as parked: $OUT"
[ "$(grep -c '^job|slot=verifier-' "$T/stub.log" || true)" = 0 ] || fail "unknown parked role starts no Verifier"

# park-ok records a member's ruling comment for one parked question, pinned to its text.
setup_case park-ok
rebase_plan
bash "$TKT_STATE" "$S" set repo o/r || fail "seed park-ok repo"
cat >>"$CDIR/plan.md" <<'EOF'

## Open questions

1. Which route does the fallback take? Parked for: surveyor
EOF
printf '{"body":"route A","issue_url":"https://api.github.com/repos/o/r/issues/518","author_association":"MEMBER","html_url":"https://github.com/o/r/issues/518#issuecomment-77"}\n' >"$T/comment.json"
run_plan park-ok 1 https://github.com/o/s/issues/518#issuecomment-77
[ "$RC" -eq 2 ] || fail "park-ok refuses a comment URL on another repo (rc=$RC)"
grep -Fq 'not an issue comment URL' "$CDIR/stderr.txt" || fail "park-ok names the bad URL: $(cat "$CDIR/stderr.txt")"
run_plan park-ok 2 https://github.com/o/r/issues/518#issuecomment-77
[ "$RC" -eq 2 ] || fail "park-ok refuses a question number the plan lacks (rc=$RC)"
printf '{"body":"route A","issue_url":"https://api.github.com/repos/o/r/issues/518","author_association":"NONE"}\n' >"$T/comment.json"
run_plan park-ok 1 https://github.com/o/r/issues/518#issuecomment-77
[ "$RC" -eq 2 ] || fail "park-ok refuses a non-member comment (rc=$RC)"
grep -Fq '(author)' "$CDIR/stderr.txt" || fail "park-ok names the author refusal: $(cat "$CDIR/stderr.txt")"
[ -z "$(state_get park_ok.1)" ] || fail "a refused park-ok records nothing"
printf '{"body":"route A","issue_url":"https://api.github.com/repos/o/r/issues/518","author_association":"MEMBER"}\n' >"$T/comment.json"
run_plan park-ok 1 https://github.com/o/r/issues/518#issuecomment-77
[ "$RC" -eq 0 ] || fail "park-ok records a member ruling (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PARK-OK n=1 for=surveyor log=*" "park-ok"
park_hash="$(printf '%s\n' '1. Which route does the fallback take? Parked for: surveyor' | shasum -a 256 | awk '{print $1}')"
[ "$(state_get park_ok.1)" = "https://github.com/o/r/issues/518#issuecomment-77 $park_hash" ] || fail "park-ok stores the URL and question hash: [$(state_get park_ok.1)]"
rm -f "$T/comment.json"
: >"$T/stub.log"

# --- a stale plan stops before plan-check ---
setup_case stale
run_plan verify
[ "$RC" -eq 1 ] || fail "STALE exits 1 (rc=$RC)"
expect_verdict "TKT tkt-plan STALE n=1 base=* log=*" "STALE"
grep -q "f.txt" <<<"$OUT" || fail "STALE digest names the changed file"
grep -q "^check|" "$T/stub.log" && fail "STALE runs before plan-check"
grep -q "STALE" "$CDIR/tkt.journal" || fail "STALE is journaled"

# --- every path on a Files entry is a pathspec ---
# f.txt changed; it is the second path on the entry, so the plan is stale.
setup_case prose-b
printf 'Base: %s\n\n## Files\n\n- `g.txt`, `f.txt`\n\n## Gate\n\n`true`\n' "$(cat "$CDIR/base")" >"$CDIR/plan.md"
run_plan verify
expect_verdict "TKT tkt-plan STALE n=1 base=* log=*" "prose-b"
# f.txt changed and is the first path; the additional g.txt path is unchanged.
setup_case prose-a
printf 'Base: %s\n\n## Files\n\n- `f.txt`, `g.txt`\n\n## Gate\n\n`true`\n' "$(cat "$CDIR/base")" >"$CDIR/plan.md"
run_plan verify
expect_verdict "TKT tkt-plan STALE n=1 base=* log=*" "prose-a"
# A prose line under ## Files names f.txt (changed on main) and `crates`: no pathspec from it, so not stale.
setup_case prose-line
printf 'Base: %s\n\n## Files\n\n- `g.txt`\nSweep run over `f.txt` and `crates`\n\n## Gate\n\n`true`\n' "$(cat "$CDIR/base")" >"$CDIR/plan.md"
run_plan verify
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "prose-line"
# Prose before a list item's first backticked token adds no pathspec: f.txt is not the path.
setup_case prose-item
printf 'Base: %s\n\n## Files\n\n- Sweep run over `f.txt`\n- `g.txt`\n\n## Gate\n\n`true`\n' "$(cat "$CDIR/base")" >"$CDIR/plan.md"
run_plan verify
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "prose-item"
# A list item whose path is a bare directory that changed on main: STALE names the Files line.
setup_case bare-dir
mkdir -p "$CDIR/wt/crates" && wcommit "$CDIR/wt" crates/c.txt "c1" && git -C "$CDIR/wt" update-ref refs/remotes/origin/main HEAD
printf 'Base: %s\n\n## Files\n\n- `g.txt`\n- `crates`\n\n## Gate\n\n`true`\n' "$(cat "$CDIR/base")" >"$CDIR/plan.md"
run_plan verify
expect_verdict "TKT tkt-plan STALE n=1 base=* log=*" "bare-dir"
grep -q 'Files line 6: `crates` is a bare directory' <<<"$OUT" || fail "bare-dir names the Files line"
: >"$T/stub.log"

# --- plan-check lines block the round ---
setup_case check
rebase_plan
printf 'lines' >"$T/pcmode"
run_plan verify
[ "$RC" -eq 1 ] || fail "PLAN-CHECK exits 1"
expect_verdict "TKT tkt-plan PLAN-CHECK report_lines=2 log=*" "PLAN-CHECK"
grep -q "missing path: bin/ghost" <<<"$OUT" || fail "PLAN-CHECK lists the first line"
grep -q "outside Files: test/ghost" <<<"$OUT" || fail "PLAN-CHECK lists the second line"
grep -Fq 'planner job not recorded in job.planner; not resumed' <<<"$OUT" || fail "PLAN-CHECK reports that the planner job was not recorded"
grep -q "^job|" "$T/stub.log" && fail "PLAN-CHECK starts no job"
printf 'ok' >"$T/pcmode"

# --- a PLAN-CHECK planner resume refuses a blank required role before dispatch ---
setup_case plan-check-resume-missing-planner
rebase_plan
bash "$TKT_STATE" "$S" set job.planner planner-job-1471 || fail "seed planner job without planner role"
bash "$TKT_STATE" "$S" set model.planner '   ' || fail "seed blank planner role"
printf 'lines' >"$T/pcmode"
run_plan verify
[ "$RC" -eq 2 ] || fail "missing planner role exits 2 (rc=$RC)"
grep -Fq 'missing required role: model.planner' "$CDIR/stderr.txt" || fail "missing planner role names the required role: $(cat "$CDIR/stderr.txt")"
grep -Fq "tkt-state $S set model.planner <id>" "$CDIR/stderr.txt" || fail "missing planner role gives the state repair route: $(cat "$CDIR/stderr.txt")"
[ "$(cat "$T/pc-count")" = 1 ] || fail "missing planner role refuses after the initial PLAN-CHECK"
[ "$(grep -c '^resume|' "$T/stub.log" || true)" -eq 0 ] || fail "missing planner role dispatches no resume"
printf 'ok' >"$T/pcmode"

# --- a recorded planner job gets one plan-check retry before the Verifier ---
: >"$T/stub.log"
setup_case plan-check-resume-clean
rebase_plan
bash "$TKT_STATE" "$S" set job.planner planner-job-1471 || fail "seed planner job"
bash "$TKT_STATE" "$S" set model.planner test-planner || fail "seed planner role"
printf 'retry-once' >"$T/pcmode"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "clean plan-check retry continues (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "clean plan-check retry"
[ "$(cat "$T/pc-count")" = 2 ] || fail "clean plan-check retry checks twice"
grep -Fq 'resume|slot=planner|job=planner-job-1471|prompt=' "$T/stub.log" || fail "resume uses the planner slot, recorded job and prompt file"
grep -Fxq 'resume-prompt|missing path: bin/ghost (line 9): correct it, or mark the line new or removed' "$T/stub.log" || fail "resume prompt carries first plan-check line"
grep -Fxq 'resume-prompt|outside Files: test/ghost (line 12): add it to Files, or mark the line reads' "$T/stub.log" || fail "resume prompt carries second plan-check line"
first_check_line="$(grep -n '^check|' "$T/stub.log" | sed -n '1s/:.*//p')"
resume_line="$(grep -n '^resume|' "$T/stub.log" | sed -n '1s/:.*//p')"
second_check_line="$(grep -n '^check|' "$T/stub.log" | sed -n '2s/:.*//p')"
verifier_line="$(grep -n '^job|slot=verifier-r1' "$T/stub.log" | sed -n '1s/:.*//p')"
[ "$first_check_line" -lt "$resume_line" ] && [ "$resume_line" -lt "$second_check_line" ] && [ "$second_check_line" -lt "$verifier_line" ] || fail "resume and recheck precede the Verifier"
[ "$(state_get verifier_round)" = 1 ] || fail "planner resume does not count as a Verifier round"
[ "$(state_get job.planner)" = resumed-job-id ] || fail "resume keeps the planner slot on the resumed job"

# --- a second failing plan-check stops before any Verifier round ---
: >"$T/stub.log"
setup_case plan-check-resume-still-fails
rebase_plan
bash "$TKT_STATE" "$S" set job.planner planner-job-1471 || fail "seed failing planner job"
bash "$TKT_STATE" "$S" set model.planner test-planner || fail "seed planner role for failing resume"
printf 'retry-always' >"$T/pcmode"
run_plan verify
[ "$RC" -eq 1 ] || fail "second plan-check failure exits 1"
expect_verdict "TKT tkt-plan PLAN-CHECK report_lines=2 log=*" "second plan-check failure"
grep -q 'missing path: bin/ghost' <<<"$OUT" || fail "second plan-check failure reports its lines"
[ "$(cat "$T/pc-count")" = 2 ] || fail "second plan-check failure checks exactly twice"
[ "$(grep -c '^resume|' "$T/stub.log")" -eq 1 ] || fail "second plan-check failure resumes exactly once"
[ "$(grep -c '^job|slot=verifier-' "$T/stub.log" || true)" -eq 0 ] || fail "second plan-check failure spends no Verifier round"
[ -z "$(state_get verifier_round)" ] || fail "second plan-check failure leaves Verifier round count unchanged"
printf 'ok' >"$T/pcmode"

# --- real plan-check line-number citation guidance reaches PLAN-CHECK output ---
setup_case citation-hint
mkdir -p "$WT/src"
wcommit "$WT" src/lib.rs $'pub fn existing() {}\n'
git -C "$WT" update-ref refs/remotes/origin/main HEAD
git -C "$WT" rev-parse HEAD >"$CDIR/base"
printf 'Base: %s\n\n## Files\n\n- `src/lib.rs`\n\n## Rulings\n\nSee `src/lib.rs:1`.\n\n## Gate\n\n`true`\n' "$(cat "$CDIR/base")" >"$CDIR/plan.md"
printf 'real' >"$T/pcmode"
run_plan verify
[ "$RC" -eq 1 ] || fail "citation-hint PLAN-CHECK exits 1 (rc=$RC)"
expect_verdict "TKT tkt-plan PLAN-CHECK report_lines=1 log=*" "citation-hint PLAN-CHECK"
grep -Fq "line-number citation:" <<<"$OUT" || fail "citation-hint output identifies the line-number citation"
grep -Fq 'cite `path::symbol` or a doc heading' <<<"$OUT" || fail "citation-hint output suggests a stable citation"
printf 'ok' >"$T/pcmode"

# --- resolving only an unresolved-symbol line does not consume a confirm round ---
setup_case confirm-unresolved-free
mkdir -p "$WT/src"
wcommit "$WT" src/cited.rs $'pub fn available() {}\n'
git -C "$WT" update-ref refs/remotes/origin/main HEAD
B="$(git -C "$WT" rev-parse HEAD)"
{
  printf 'Base: %s\n\n## Files\n\n- `src/cited.rs`\n\n## Rulings\n\nSee `src/cited.rs::absent`.\n\n## Gate\n\n`true`\n' "$B"
} >"$CDIR/plan.md"
printf 'round 2, line 1: cite the existing symbol\ndone: corrected the plan citation\n' >"$CDIR/edits.md"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "confirm-unresolved-free seed verifier round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "confirm-unresolved-free seed confirm round"
printf 'real' >"$T/pcmode"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "unresolved-symbol confirm check stops without spending a round"
expect_verdict "TKT tkt-plan PLAN-CHECK report_lines=2 log=*" "unresolved symbol is reported before confirm accounting"
grep -Fq 'Unresolved symbols:' <<<"$OUT" || fail "confirm PLAN-CHECK names the unresolved section"
grep -Fq 'src/cited.rs::absent' <<<"$OUT" || fail "confirm PLAN-CHECK names the unresolved citation"
[ "$(state_get confirmed_for)" = 2 ] || fail "unresolved PLAN-CHECK preserves the prior confirm counter"
sed 's/::absent/::available/' "$CDIR/plan.md" >"$CDIR/plan.fixed.md"
mv "$CDIR/plan.fixed.md" "$CDIR/plan.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "unresolved-only repair is free (rc=$RC): $(first_line)"
expect_verdict "TKT tkt-plan UNRESOLVED-FIX log=*" "unresolved-only plan repair"
[ "$(state_get confirmed_for)" = 2 ] || fail "unresolved-only confirm retry does not move confirmed_for"
run_plan verify
[ "$RC" -eq 0 ] || fail "unresolved-only repair verifies without a confirm round (rc=$RC): $(first_line)"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "unresolved-only repair verify"
grep -Fq 'slot=verifier-r3-unresolved' "$T/stub.log" || fail "unresolved-only repair uses its free verifier slot"
[ "$(state_get verifier_round)" = 2 ] || fail "unresolved-only repair does not increment verifier_round"
[ "$(state_get confirmed_for)" = 2 ] || fail "unresolved-only repair keeps the confirm counter unchanged"
: >"$T/stub.log"

# --- plan-check lines block confirm without consuming its round or grant ---
setup_case confirm-plan-check
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "confirm-plan-check seed round"
printf 'ok' >"$T/mode"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
printf 'lines' >"$T/pcmode"
jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "confirm-plan-check exits 1"
expect_verdict "TKT tkt-plan PLAN-CHECK report_lines=2 log=*" "confirm PLAN-CHECK"
grep -q "missing path: bin/ghost" <<<"$OUT" || fail "confirm PLAN-CHECK lists the first line"
grep -q "outside Files: test/ghost" <<<"$OUT" || fail "confirm PLAN-CHECK lists the second line"
[ "$(grep -c '^job|' "$T/stub.log" || true)" = "$jobs_before" ] || fail "confirm PLAN-CHECK starts no job"
[ -z "$(bash "$TKT_STATE" "$S" get confirmed_for 2>/dev/null || true)" ] || fail "confirm PLAN-CHECK leaves the confirm round open"
printf 'ok' >"$T/pcmode"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "confirm after PLAN-CHECK exits 0 (rc=$RC)"
[ "$(grep -c '^job|' "$T/stub.log" || true)" -eq "$((jobs_before + 1))" ] || fail "confirm after PLAN-CHECK runs a job"
[ "$(bash "$TKT_STATE" "$S" get confirmed_for)" = "2" ] || fail "confirm after PLAN-CHECK records the round"

# --- tkt-job brief-lint refusals keep their status through tkt-plan verify ---
setup_case brief-lint
rebase_plan
printf 'brief-lint' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "brief-lint refusal exits 1 (rc=$RC)"
head -n 1 <<<"$OUT" | grep -Fq "TKT tkt-plan BRIEF-LINT brief-lint: $T/brief.md:4: refused token --no-verify" || fail "tkt-plan names brief-lint path, line and token: $(head -n 1 <<<"$OUT")"
grep -Fq "brief-lint: $T/brief.md:4: refused token --no-verify" <<<"$OUT" || fail "tkt-plan includes brief-lint details"
: >"$T/stub.log"

# --- LINES, then PLAN-OK, then the round limit ---
setup_case rounds
rebase_plan
printf 'lines' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "LINES exits 1"
expect_verdict "TKT tkt-plan LINES report_lines=3 out=* log=*" "LINES"
grep -q "Files leaves out test/x" <<<"$OUT" || fail "LINES digest carries the report"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "1" ] || fail "LINES counts the round"
grep -q "verifier-out-r1.md" "$T/stub.log" || fail "round 1 writes verifier-out-r1.md"
grep -q "slot=verifier-r1" "$T/stub.log" || fail "round 1 uses slot verifier-r1"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "PLAN-OK exits 0"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "PLAN-OK"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "PLAN-OK counts the round"
grep -q "slot=verifier-r2" "$T/stub.log" || fail "round 2 dispatches a new job on slot verifier-r2"
grep -q "verifier.md" "$T/stub.log" || fail "verify fills the verifier brief"
run_plan verify
[ "$RC" -eq 1 ] || fail "ROUND-LIMIT exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 log=*" "ROUND-LIMIT"
[ "$(grep -c '^job|' "$T/stub.log")" -eq 2 ] || fail "ROUND-LIMIT starts no third job"

# --- confirm is the final pass: it records the round, then verify stops ---
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "confirm PLAN-OK exits 0"
expect_verdict "TKT tkt-plan PLAN-OK out=*confirm-out.md log=*" "confirm"
grep -qx 'staleness-check: none (no confirm-edits file)' <<<"$OUT" || fail "confirm reports no edits file for the staleness check"
[ "$(bash "$TKT_STATE" "$S" get confirmed_for)" = "2" ] || fail "confirm records the round it covers"
grep -q "slot=confirm" "$T/stub.log" || fail "confirm runs the confirm slot"
grep -q "confirm.md" "$T/stub.log" || fail "confirm fills the confirm brief"
jobs_before="$(grep -c '^job|' "$T/stub.log")"
run_plan verify
[ "$RC" -eq 1 ] || fail "verify after confirm exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 confirm=done log=*" "verify after confirm"
[ "$(grep -c '^job|' "$T/stub.log")" = "$jobs_before" ] || fail "verify after confirm starts no job"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "a second confirm exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT confirm=done log=*" "second confirm"
[ "$(grep -c '^job|' "$T/stub.log")" = "$jobs_before" ] || fail "a second confirm starts no job"

# --- confirm compares the plan with the verify snapshot, not edit mtimes ---
setup_case confirm-applied-plan-newer-edits
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 1 || fail "confirm-applied-plan-newer-edits seed round"
run_plan verify
[ "$RC" -eq 0 ] || fail "confirm-applied-plan-newer-edits verify exits 0 (rc=$RC)"
expected_verified_hash="$(git -C "$WT" hash-object "$CDIR/plan.md")"
edits="$CDIR/run/switchyard-518-confirm-edits-p2.md"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$edits"
cat "$edits" >>"$CDIR/plan.md"
touch -t 202001010001 "$CDIR/plan.md"
touch -t 202001010002 "$edits"
run_plan confirm --edits "$edits"
[ "$RC" -eq 0 ] || fail "confirm accepts applied edits even when the edits file is newer (rc=$RC)"
[ "$(state_get verified_plan_hash)" = "$expected_verified_hash" ] || fail "verify records the plan content hash"
expect_verdict "TKT tkt-plan PLAN-OK out=*confirm-out.md log=*" "confirm applied edits with newer mtime"
grep -qx 'staleness-check: hash' <<<"$OUT" || fail "confirm reports the hash staleness check"

setup_case confirm-unchanged-since-verify
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 1 || fail "confirm-unchanged-since-verify seed round"
run_plan verify
[ "$RC" -eq 0 ] || fail "confirm-unchanged-since-verify verify exits 0 (rc=$RC)"
edits="$CDIR/run/switchyard-518-confirm-edits-p2.md"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$edits"
touch -t 202001010001 "$CDIR/plan.md"
touch -t 202001010002 "$edits"
run_plan confirm --edits "$edits"
[ "$RC" -eq 1 ] || fail "confirm rejects unchanged plan since verify (rc=$RC)"
expect_verdict "TKT tkt-plan STALE-CONFIRM edits=* plan=* log=*" "confirm unchanged plan since verify"
grep -qx 'staleness-check: hash' <<<"$OUT" || fail "stale confirm reports the hash staleness check"

# --- confirm with no recorded plan hash skips the stale-confirm check ---
setup_case confirm-stale-edits
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "confirm-stale-edits seed round"
edits="$CDIR/run/switchyard-518-confirm-edits-p2.md"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$edits"
touch -t 202001010001 "$CDIR/plan.md"
touch -t 202001010002 "$edits"
[ -z "$(state_get verified_plan_hash)" ] || fail "confirm-stale-edits has no recorded plan hash"
# Another ticket's newer edits file in the shared run dir does not block this one.
other="$CDIR/run/switchyard-5180-confirm-edits-p2.md"
printf 'other ticket\n' >"$other"
touch -t 202001010003 "$other"
printf 'ok' >"$T/mode"
jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
run_plan confirm --edits "$edits"
[ "$RC" -eq 0 ] || fail "confirm with no recorded hash accepts newer edits (rc=$RC)"
expect_verdict "TKT tkt-plan PLAN-OK out=*confirm-out.md log=*" "confirm with no recorded plan hash"
grep -qx 'staleness-check: skipped (no verified_plan_hash)' <<<"$OUT" || fail "confirm reports the missing-hash staleness check was skipped"
[ "$(grep -c '^job|' "$T/stub.log" || true)" -eq "$((jobs_before + 1))" ] || fail "confirm with no recorded hash runs a job"
[ "$(state_get confirmed_for)" = "2" ] || fail "confirm with no recorded hash records the round"

# --- every ROUND-LIMIT prints open lines from the latest report ---
setup_case round-open-lines
rebase_plan
printf 'lines' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-open-lines first verify exits 1"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-open-lines second verify exits 1"
jobs_before="$(grep -c '^job|' "$T/stub.log")"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-open-lines limit exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 log=*" "round-open-lines"
grep -qx '1. Rulings miss a contradiction in bin/x' <<<"$OUT" || fail "ROUND-LIMIT keeps the first open line"
grep -qx '3. Gate skips package y' <<<"$OUT" || fail "ROUND-LIMIT keeps the final open line"
[ "$(grep -c '^job|' "$T/stub.log")" = "$jobs_before" ] || fail "round-open-lines limit starts no job"

setup_case round-no-report
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "round-no-report seed round"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-no-report limit exits 1"
grep -qx 'none (no report: round 2 ended without one)' <<<"$OUT" || fail "missing report names the unfinished round"

setup_case round-empty-report
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "round-empty-report seed round"
: >"$CDIR/empty.md"
bash "$TKT_STATE" "$S" set last_report "$CDIR/empty.md" || fail "round-empty-report seed report"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-empty-report limit exits 1"
grep -qx 'none' <<<"$OUT" || fail "an empty report prints none"

setup_case round-plan-ok-prefix
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "round-plan-ok-prefix seed round"
printf 'PLAN OK with trailing text\nopen finding\n' >"$CDIR/report.md"
bash "$TKT_STATE" "$S" set last_report "$CDIR/report.md" || fail "round-plan-ok-prefix seed report"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-plan-ok-prefix limit exits 1"
grep -qx 'PLAN OK with trailing text' <<<"$OUT" || fail "PLAN OK with trailing text is not treated as success"
grep -qx 'open finding' <<<"$OUT" || fail "trailing-text report keeps its open lines"

# A verdict on the last line passes; line 1 stays the fast path.
setup_case verdict-last
rebase_plan
printf 'last' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "verdict-last verify exits 0 (rc=$RC)"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "verdict-last"
expect_plan_verdict ok "$(cat "$CDIR/base")" "verdict-last"
printf 'ok' >"$T/mode"

setup_case verdict-last-confirm
rebase_plan
printf 'last' >"$T/mode"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "verdict-last confirm exits 0 (rc=$RC)"
expect_verdict "TKT tkt-plan PLAN-OK out=*confirm-out.md log=*" "verdict-last confirm"
printf 'ok' >"$T/mode"

setup_case verdict-last-round-limit
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "verdict-last-round-limit seed round"
{ for n in $(seq 1 18); do printf 'finding %s\n' "$n"; done; printf 'PLAN OK\n'; } >"$CDIR/report.md"
bash "$TKT_STATE" "$S" set last_report "$CDIR/report.md" || fail "verdict-last-round-limit seed report"
run_plan verify
[ "$RC" -eq 1 ] || fail "verdict-last-round-limit exits 1"
grep -qx 'none' <<<"$OUT" || fail "ROUND-LIMIT shows no open lines for a verdict-last pass"

# Two verdict lines that disagree (one carries text beside PLAN OK) are not a pass.
setup_case verdict-conflict
rebase_plan
printf 'conflict' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "verdict-conflict verify exits 1 (rc=$RC)"
expect_verdict "TKT tkt-plan LINES report_lines=20 out=* log=*" "verdict-conflict"
expect_plan_verdict lines "$(cat "$CDIR/base")" "verdict-conflict"
printf 'ok' >"$T/mode"

setup_case round-stale-confirm-report
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "round-stale-confirm-report seed round"
printf '2. Current Verifier finding\n' >"$CDIR/verifier.md"
printf 'stale confirm finding\n' >"$CDIR/run/switchyard-518-confirm-out.md"
bash "$TKT_STATE" "$S" set last_report "$CDIR/verifier.md" || fail "round-stale-confirm-report seed latest report"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-stale-confirm-report limit exits 1"
grep -qx '2. Current Verifier finding' <<<"$OUT" || fail "ROUND-LIMIT uses last_report"
grep -q 'stale confirm finding' <<<"$OUT" && fail "ROUND-LIMIT ignores a stale confirm report"

setup_case round-report-cap
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "round-report-cap seed round"
: >"$CDIR/report.md"
for n in $(seq 1 40); do printf 'line-%s\n' "$n" >>"$CDIR/report.md"; done
bash "$TKT_STATE" "$S" set last_report "$CDIR/report.md" || fail "round-report-cap seed report"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-report-cap limit exits 1"
[ "$(grep -c '^line-' <<<"$OUT")" -eq 38 ] || fail "ROUND-LIMIT caps report lines at 38"
grep -qx 'line-38' <<<"$OUT" || fail "ROUND-LIMIT includes the 38th report line"
grep -qx 'line-39' <<<"$OUT" && fail "ROUND-LIMIT omits report lines after 38"

setup_case round-ok-reports
rebase_plan
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "round-ok-reports first verify exits 0"
run_plan verify
[ "$RC" -eq 0 ] || fail "round-ok-reports second verify exits 0"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-ok-reports limit exits 1"
grep -qx 'none' <<<"$OUT" || fail "a PLAN OK report has no open lines"

setup_case round-confirm-report
rebase_plan
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "round-confirm-report verify 1 exits 0"
run_plan verify
[ "$RC" -eq 0 ] || fail "round-confirm-report verify 2 exits 0"
printf 'lines' >"$T/mode"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "round-confirm-report confirm exits 1"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-confirm-report verify limit exits 1"
grep -qx '3. Gate skips package y' <<<"$OUT" || fail "verify ROUND-LIMIT uses the confirm report"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "round-confirm-report second confirm exits 1"
grep -qx '3. Gate skips package y' <<<"$OUT" || fail "confirm ROUND-LIMIT uses the confirm report"

setup_case round-confirm-ok
rebase_plan
printf 'lines' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-confirm-ok verify 1 exits 1"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-confirm-ok verify 2 exits 1"
printf 'ok' >"$T/mode"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "round-confirm-ok confirm exits 0"
run_plan verify
[ "$RC" -eq 1 ] || fail "round-confirm-ok verify limit exits 1"
grep -qx 'none' <<<"$OUT" || fail "latest PLAN OK confirm report replaces prior lines"

# --- a terminal BLOCKED confirm is dispatched again; a live one is watched ---
setup_case confirm-blocked-rerun
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "confirm-blocked-rerun seed round"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
printf 'blocked' >"$T/mode"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "confirm-blocked-rerun first confirm exits 1"
grep -Fxq 'staleness-check: none (no confirm-edits file)' <<<"$OUT" || fail "confirm-blocked-rerun prints the staleness check on a job exit"
[ "$(state_get job.confirm)" = "j1" ] || fail "confirm-blocked-rerun stores the blocked job"
[ -z "$(state_get confirmed_for)" ] || fail "confirm-blocked-rerun leaves the round open"
mkdir -p "$TMPDIR/delegate-jobs"
printf '{"status":"BLOCKED"}\n' >"$TMPDIR/delegate-jobs/j1.json"
printf 'ok' >"$T/mode"
dispatches_before="$(grep -c '^confirm-dispatch$' "$T/stub.log" || true)"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "confirm-blocked-rerun retry exits 0 (rc=$RC)"
[ "$(grep -c '^confirm-dispatch$' "$T/stub.log" || true)" -eq "$((dispatches_before + 1))" ] || fail "confirm-blocked-rerun dispatches a second job"
[ "$(grep -c '^confirm-watch|' "$T/stub.log" || true)" -eq 0 ] || fail "confirm-blocked-rerun does not replay the blocked job"
[ "$(state_get confirmed_for)" = "2" ] || fail "confirm-blocked-rerun records the round after its report"

setup_case confirm-running-job
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "confirm-running-job seed round"
bash "$TKT_STATE" "$S" set job.confirm j-running || fail "confirm-running-job seed job"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
printf '{"status":"RUNNING"}\n' >"$TMPDIR/delegate-jobs/j-running.json"
printf 'ok' >"$T/mode"
dispatches_before="$(grep -c '^confirm-dispatch$' "$T/stub.log" || true)"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "confirm-running-job exits 0 (rc=$RC)"
[ "$(grep -c '^confirm-dispatch$' "$T/stub.log" || true)" = "$dispatches_before" ] || fail "confirm-running-job does not dispatch again"
[ "$(grep -c '^confirm-watch|j-running$' "$T/stub.log" || true)" -eq 1 ] || fail "confirm-running-job watches the stored job"
[ "$(state_get job.confirm)" = "j-running" ] || fail "confirm-running-job retains the stored job"

# --- a LINES confirm still spends the one confirm round ---
setup_case confirm-lines
rebase_plan
printf 'lines' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "confirm-lines round 1 exits 1"
run_plan verify
[ "$RC" -eq 1 ] || fail "confirm-lines round 2 exits 1"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "confirm LINES exits 1"
expect_verdict "TKT tkt-plan LINES report_lines=* out=*confirm-out.md log=*" "confirm LINES"
run_plan verify
[ "$RC" -eq 1 ] || fail "verify after a LINES confirm exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 confirm=done log=*" "verify after LINES confirm"
printf 'ok' >"$T/mode"

# --- two Verifier ASKs count the rounds, then the limit stops the third ---
setup_case ask
rebase_plan
jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
printf 'ask' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "ASK exits 1"
expect_verdict "TKT tkt-plan ASK id=j1 log=*" "ASK passthrough"
grep -q "which design rules the retry?" <<<"$OUT" || fail "ASK digest carries the question"
# Contract: docs/agents/workflow.md:5-6: each non-drift-exempt ASK consumes its round.
[ "$(bash "$TKT_STATE" "$S" get verifier_round 2>/dev/null || printf '0')" = "1" ] || fail "first ASK counts round 1"
grep -q "slot=verifier-r1" "$T/stub.log" || fail "first ASK uses slot verifier-r1"
printf 'ask-report' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "second ASK exits 1"
expect_verdict "TKT tkt-plan ASK id=j1 report=* log=*" "second ASK passthrough"
grep -q "which design rules the retry?" <<<"$OUT" || fail "second ASK digest carries the question"
# Contract: docs/agents/workflow.md:5-6: a second ASK is round 2.
[ "$(bash "$TKT_STATE" "$S" get verifier_round 2>/dev/null || printf '0')" = "2" ] || fail "second ASK counts round 2"
grep -q "slot=verifier-r2" "$T/stub.log" || fail "second ASK uses slot verifier-r2"
run_plan verify
[ "$RC" -eq 1 ] || fail "ROUND-LIMIT after two ASKs exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 log=*" "ROUND-LIMIT after two ASKs"
# Contract: docs/agents/workflow.md:7: ROUND-LIMIT dispatches no additional job.
[ "$(grep -c '^job|' "$T/stub.log")" = "$((jobs_before + 2))" ] || fail "ROUND-LIMIT after two ASKs starts no third job"
printf 'ok' >"$T/mode"

# --- post runs post-plan behind a real plan-gate check ---
setup_case post
bash "$TKT_STATE" "$S" set plan_verdict ok || fail "seed post verdict"
bash "$TKT_STATE" "$S" set plan_verdict_base "$(cat "$CDIR/base")" || fail "seed post verdict base"
: >"$T/stub.log"
run_plan post
[ "$RC" -eq 0 ] || fail "POSTED exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan POSTED urls=*issuecomment-11* log=*" "POSTED"
grep -q "issuecomment-12" <<<"$OUT" || fail "POSTED lists every URL"
grep -q "post|518.*--repo switchyard" "$T/stub.log" || fail "post passes issue and repo to post-plan"
post_run="$(state_get post_run)"
[[ "$post_run" =~ ^[A-Za-z0-9._-]+$ ]] || fail "post stores a valid per-state run id"
grep -Fq -- "--run $post_run" "$T/stub.log" || fail "post passes the stored run id to post-plan"
run_plan post
[ "$RC" -eq 0 ] || fail "same-state post exits 0"
post_run_again="$(state_get post_run)"
[ "$post_run_again" = "$post_run" ] || fail "same-state post keeps its run id"
[ "$(grep -c '^post|' "$T/stub.log")" = "2" ] || fail "same-state post invokes post-plan again"
second_post="$(grep '^post|' "$T/stub.log" | sed -n '2p')"
case "$second_post" in *"--run $post_run"*) ;; *) fail "same-state post passes the same run id again";; esac
run_plan post --part P3
[ "$RC" -eq 0 ] || fail "--part post exits 0"
grep -q "post|.*--part P3" "$T/stub.log" || fail "--part reaches post-plan"

# --- post with no --part takes the label from the state's part ---
# An unlabelled post reuses post-plan's own unlabelled comments and deletes the
# leftovers, so on a part-2 state it overwrites part 1's posted plan. fiber
# #4078 hit that. The state knows the part, so post must use it.
setup_case post-part-from-state
bash "$TKT_STATE" "$S" set plan_verdict ok || fail "seed part-state verdict"
bash "$TKT_STATE" "$S" set plan_verdict_base "$(cat "$CDIR/base")" || fail "seed part-state base"
bash "$TKT_STATE" "$S" set part 2 || fail "seed part"
: >"$T/stub.log"
run_plan post
[ "$RC" -eq 0 ] || fail "post on a part-2 state exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q "post|.*--part P2" "$T/stub.log" || fail "state part=2 defaults the label to P2"
grep -q 'using P2 from the state' "$CDIR/stderr.txt" || fail "post says which label it chose"
# An explicit --part still wins over the state.
: >"$T/stub.log"
run_plan post --part P9
[ "$RC" -eq 0 ] || fail "explicit --part over a part-2 state exits 0"
grep -q "post|.*--part P9" "$T/stub.log" || fail "explicit --part wins over the state"
# part=1 stays unlabelled: part 1's comment was posted that way, and labelling
# it now would orphan that comment instead of editing it.
bash "$TKT_STATE" "$S" set part 1 || fail "seed part one"
: >"$T/stub.log"
run_plan post
[ "$RC" -eq 0 ] || fail "post on a part-1 state exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q -- "--part" "$T/stub.log" && fail "part=1 posts unlabelled"

# --- set stores the plan path and invalidates plan-specific state, but keeps completed round counts ---
setup_case set
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm"
bash "$TKT_STATE" "$S" set job.verifier-r1 j-old-1 || fail "seed round 1 job"
bash "$TKT_STATE" "$S" set job.verifier-r2 j-old-2 || fail "seed round 2 job"
bash "$TKT_STATE" "$S" set job.confirm j-old-c || fail "seed confirm job"
bash "$TKT_STATE" "$S" set job.lane j-old-lane || fail "seed lane job"
bash "$TKT_STATE" "$S" set job.fix1 j-old-fix1 || fail "seed fix1 job"
bash "$TKT_STATE" "$S" set job.fix2 j-old-fix2 || fail "seed fix2 job"
bash "$TKT_STATE" "$S" set job.fix3 j-old-fix3 || fail "seed fix3 job"
bash "$TKT_STATE" "$S" set last_report "$CDIR/old-report.md" || fail "seed last report"
printf '# another plan\n' >"$CDIR/other.md"
{
  printf 'Base: %s\n' "$(cat "$CDIR/base")"
  printf '\n## Files\n\n- `f.txt`\n'
} >"$CDIR/other.md"
run_plan set "$CDIR/other.md"
[ "$RC" -eq 0 ] || fail "SET exits 0"
expect_verdict "TKT tkt-plan SET plan=$CDIR/other.md log=*" "SET"
grep -q '^plan-sweep: stub progress$' "$CDIR/stderr.txt" || fail "SET replays the sweep progress on stderr"
[ "$(bash "$TKT_STATE" "$S" get plan)" = "$CDIR/other.md" ] || fail "SET stores the plan path"
[ "$(bash "$TKT_STATE" "$S" get pack)" = "$CDIR/run/switchyard-518-pack.md" ] || fail "SET stores the pack path"
grep -q "sweep|.*--plan $CDIR/other.md" "$T/stub.log" || fail "SET refreshes the pack for the plan"
grep -q "sweep|.*--cwd $WT" "$T/stub.log" || fail "SET sweeps the worktree"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "SET preserves the round counter"
[ "$(bash "$TKT_STATE" "$S" get confirmed_for)" = "2" ] || fail "SET preserves the confirm-round count"
[ -z "$(bash "$TKT_STATE" "$S" get last_report 2>/dev/null || true)" ] || fail "SET clears the last report"
[ -z "$(bash "$TKT_STATE" "$S" get job.verifier-r1)" ] || fail "SET retires the round 1 job"
[ -z "$(bash "$TKT_STATE" "$S" get job.verifier-r2)" ] || fail "SET retires the round 2 job"
[ -z "$(bash "$TKT_STATE" "$S" get job.confirm)" ] || fail "SET retires the confirm job"
[ -z "$(bash "$TKT_STATE" "$S" get job.lane)" ] || fail "SET retires the lane job"
[ -z "$(bash "$TKT_STATE" "$S" get job.fix1)" ] || fail "SET retires the fix1 job"
[ -z "$(bash "$TKT_STATE" "$S" get job.fix2)" ] || fail "SET retires the fix2 job"
[ -z "$(bash "$TKT_STATE" "$S" get job.fix3)" ] || fail "SET retires the fix3 job"

# --- a re-set of the same plan keeps the rounds and the job slots ---
setup_case reset-same
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set job.verifier-r1 j-keep || fail "seed job"
bash "$TKT_STATE" "$S" set last_report "$CDIR/kept-report.md" || fail "seed same-path report"
run_plan set "$CDIR/plan.md"
[ "$RC" -eq 0 ] || fail "same-path SET exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan SET plan=$CDIR/plan.md log=*" "same-path SET"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "same-path SET keeps the round counter"
[ "$(bash "$TKT_STATE" "$S" get job.verifier-r1)" = "j-keep" ] || fail "same-path SET keeps the job slots"
[ "$(bash "$TKT_STATE" "$S" get last_report)" = "$CDIR/kept-report.md" ] || fail "same-path SET keeps the last report"
grep -q "sweep|.*--plan $CDIR/plan.md" "$T/stub.log" || fail "same-path SET still refreshes the pack"
# An unchanged re-set reuses the successful sweep result.
: >"$T/stub.log"
run_plan set "$CDIR/plan.md"
[ "$RC" -eq 0 ] || fail "unchanged same-path SET exits 0"
[ "$(grep -c '^sweep|' "$T/stub.log" || true)" -eq 0 ] || fail "unchanged same-path SET skips plan-sweep"
# Editing a plan in place changes the content key and sweeps again.
printf '\nPlan note: changed.\n' >>"$CDIR/plan.md"
: >"$T/stub.log"
run_plan set "$CDIR/plan.md"
[ "$RC" -eq 0 ] || fail "edited same-path SET exits 0"
[ "$(grep -c '^sweep|' "$T/stub.log" || true)" -eq 1 ] || fail "edited same-path SET runs plan-sweep again"
# A missing pack artifact invalidates an otherwise matching cache entry.
rm -f "$(bash "$TKT_STATE" "$S" get pack)"
: >"$T/stub.log"
run_plan set "$CDIR/plan.md"
[ "$RC" -eq 0 ] || fail "SET after pack deletion exits 0"
[ "$(grep -c '^sweep|' "$T/stub.log" || true)" -eq 1 ] || fail "SET after pack deletion runs plan-sweep"
# A verify after two counted rounds, with no confirm, stops before any job.
jobs_before="$(grep -c '^job|' "$T/stub.log")"
run_plan verify
[ "$RC" -eq 1 ] || fail "verify at round 2 exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 log=*" "verify at round 2"
[ "$(grep -c '^job|' "$T/stub.log")" = "$jobs_before" ] || fail "verify at round 2 starts no job"

# --- a new plan path resets the pack cache, even with identical content ---
setup_case reset-new-path
run_plan set "$CDIR/plan.md"
[ "$RC" -eq 0 ] || fail "initial cache SET exits 0"
cp "$CDIR/plan.md" "$CDIR/plan-copy.md"
: >"$T/stub.log"
run_plan set "$CDIR/plan-copy.md"
[ "$RC" -eq 0 ] || fail "new-path cache SET exits 0"
[ "$(grep -c '^sweep|' "$T/stub.log" || true)" -eq 1 ] || fail "new plan path runs plan-sweep despite identical content"
[ "$(state_get pack_plan_hash)" = "$(git -C "$WT" hash-object "$CDIR/plan-copy.md")" ] || fail "new-path SET stores the swept plan hash"

# --- a failing sweep prints its stdout once and its progress once ---
setup_case set-fail
{
  printf 'Base: %s\n' "$(cat "$CDIR/base")"
  printf '\n## Files\n\n- `f.txt`\n'
} >"$CDIR/other.md"
printf 'fail' >"$T/sweepmode"
run_plan set "$CDIR/other.md"
[ "$RC" -eq 2 ] || fail "failing SET exits 2"
[ "$(grep -c '^unresolved symbol: x (line 3)$' "$CDIR/stderr.txt")" = 1 ] || fail "failing SET prints the unresolved line exactly once: $(cat "$CDIR/stderr.txt")"
[ "$(grep -c '^plan-sweep: stub progress$' "$CDIR/stderr.txt")" = 1 ] || fail "failing SET prints the progress line once: $(cat "$CDIR/stderr.txt")"
printf 'ok' >"$T/sweepmode"

# --- set lists task-gate selectors before writing state ---
write_task_gate_plan() {
  local path="$1" gate="$2"
  {
    printf 'Base: %s\n\n## Files\n\n- `f.txt`\n\n## Tasks\n\n1. Add the selected test.\n   Gate: `%s`\n' "$(cat "$CDIR/base")" "$gate"
  } >"$path"
}

setup_case selector-no-filter
write_task_gate_plan "$CDIR/no-filter.md" 'cargo nextest run --lib'
: >"$T/cargo.log"
run_plan set "$CDIR/no-filter.md"
[ "$RC" -eq 0 ] || fail "task gate without a selector sets (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ ! -s "$T/cargo.log" ] || fail "a task gate without a selector never invokes cargo"

setup_case selector-zero
selector_expr='test(/selector::tests::/) and binary(foo)'
write_task_gate_plan "$CDIR/zero.md" "cargo nextest run --lib -E '$selector_expr'"
: >"$T/cargo.log"
: >"$T/stub.log"
printf 'empty' >"$T/cargomode"
run_plan set "$CDIR/zero.md"
[ "$RC" -eq 1 ] || fail "zero-test selector refuses with exit 1 (rc=$RC)"
expect_verdict "TKT tkt-plan SET-FAIL reason=selector log=*" "zero-test selector"
grep -Fq "selector: $selector_expr" <<<"$OUT" || fail "zero-test selector is named: $OUT"
grep -Fxq "arg|$selector_expr" "$T/cargo.log" || fail "quoted -E expression reaches cargo as one argv element"
grep -Fxq 'arg|list' "$T/cargo.log" || fail "selector check changes nextest run to list"
grep -Fxq 'arg|--message-format' "$T/cargo.log" || fail "selector check requests oneline output"
grep -Fxq 'arg|oneline' "$T/cargo.log" || fail "selector check uses oneline output"
grep -Fxq 'slot|yes' "$T/cargo.log" || fail "selector list goes through cargo-slot"
grep -Fxq "cwd|$(cd "$WT" && pwd -P)" "$T/cargo.log" || fail "selector list runs in the ticket worktree"
[ "$(state_get plan)" = "$CDIR/plan.md" ] || fail "zero-test selector refuses before changing the stored plan"
[ "$(grep -c '^sweep|' "$T/stub.log" || true)" -eq 0 ] || fail "zero-test selector refuses before sweeping the plan"

setup_case selector-match
write_task_gate_plan "$CDIR/match.md" "cargo fmt --check && cargo nextest run --lib --filter-expr '$selector_expr'"
: >"$T/cargo.log"
printf 'match' >"$T/cargomode"
run_plan set "$CDIR/match.md"
[ "$RC" -eq 0 ] || fail "matching selector sets (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan SET plan=$CDIR/match.md log=*" "matching selector"
grep -Fxq "arg|$selector_expr" "$T/cargo.log" || fail "--filter-expr expression reaches cargo as one argv element"
grep -Fxq 'arg|list' "$T/cargo.log" || fail "chained task gate checks only its nextest command"

setup_case selector-fail
write_task_gate_plan "$CDIR/fail.md" "cargo nextest run --lib -E '$selector_expr'"
: >"$T/cargo.log"
printf 'fail' >"$T/cargomode"
run_plan set "$CDIR/fail.md"
[ "$RC" -eq 1 ] || fail "failing list command refuses with exit 1 (rc=$RC)"
expect_verdict "TKT tkt-plan SET-FAIL reason=selector log=*" "failing selector list"
grep -Fq "selector: $selector_expr" <<<"$OUT" || fail "failing selector is named: $OUT"
grep -Fq 'output line 3' <<<"$OUT" || fail "selector refusal includes the start of the final ten output lines"
grep -Fq 'output line 12' <<<"$OUT" || fail "selector refusal includes the last output line"
if grep -Fq 'output line 2' <<<"$OUT"; then fail "selector refusal limits output to its last ten lines"; fi
[ "$(state_get plan)" = "$CDIR/plan.md" ] || fail "failing selector refuses before changing the stored plan"

setup_case selector-env-prefix
write_task_gate_plan "$CDIR/env.md" "TKT_PLAN_TEST_ENV=seen PATH=/nonexistent CARGO_SLOT_REAL=/nonexistent cargo nextest run --lib -E '$selector_expr'"
: >"$T/cargo.log"
printf 'fail' >"$T/cargomode"
run_plan set "$CDIR/env.md"
[ "$RC" -eq 1 ] || fail "env-prefixed task gate is listed and refused on a failing list (rc=$RC)"
expect_verdict "TKT tkt-plan SET-FAIL reason=selector log=*" "env-prefixed selector"
grep -Fxq 'env|seen' "$T/cargo.log" || fail "leading VAR=value words reach the list command's environment"
grep -Fxq 'slot|yes' "$T/cargo.log" || fail "a gate's PATH or CARGO_SLOT_* words cannot route the list around cargo-slot"
if grep -Fq 'arg|TKT_PLAN_TEST_ENV=seen' "$T/cargo.log"; then fail "leading VAR=value words are not passed to cargo as arguments"; fi

# --- with gate.script set, set rejects a hand-expanded Gate line before any write ---
setup_case set-gate
bash "$TKT_STATE" "$S" set gate.script scripts/check || fail "gate seed script"
{
  printf 'Base: %s\n' "$(cat "$CDIR/base")"
  printf '\n## Files\n\n- `f.txt`\n\n## Gate\n\ncargo fmt --check && cargo nextest run\n'
} >"$CDIR/hand.md"
run_plan set "$CDIR/hand.md"
[ "$RC" -eq 1 ] || fail "hand-expanded Gate line: SET exits 1 (rc=$RC)"
expect_verdict "TKT tkt-plan SET-FAIL reason=gate log=*" "hand-expanded Gate line"
grep -q 'must run the gate script scripts/check' <<<"$OUT" || fail "SET-FAIL log names the gate script: $OUT"
[ "$(state_get plan)" = "$CDIR/plan.md" ] || fail "rejected SET leaves the plan path unchanged"
{
  printf 'Base: %s\n' "$(cat "$CDIR/base")"
  printf '\n## Files\n\n- `f.txt`\n\n## Gate\n\nscripts/check --base %s\n' "$(cat "$CDIR/base")"
} >"$CDIR/scripted.md"
run_plan set "$CDIR/scripted.md"
[ "$RC" -eq 0 ] || fail "scripts/check Gate line: SET exits 0 (rc=$RC: $(cat "$CDIR/stderr.txt"))"
expect_verdict "TKT tkt-plan SET plan=$CDIR/scripted.md log=*" "scripts/check Gate line"

# --- a backticked Base line is read as the bare SHA ---
setup_case basetick
printf 'Base: `%s`\n\n## Files\n\n- `f.txt`\n' "$(cat "$CDIR/base")" >"$CDIR/tick.md"
run_plan set "$CDIR/tick.md"
[ "$RC" -eq 0 ] || fail "a backticked Base: SET exits 0 (rc=$RC: $(cat "$CDIR/stderr.txt"))"
expect_verdict "TKT tkt-plan SET plan=$CDIR/tick.md log=*" "a backticked Base"
grep -q "sweep|.*--base $(cat "$CDIR/base") --plan $CDIR/tick.md" "$T/stub.log" || fail "a backticked Base: SET sweeps with the bare SHA"

# --- a 39-hex Base is refused before any state write (#2374) ---
setup_case short-base
SHORT="$(cut -c1-39 "$CDIR/base")"
printf 'Base: %s\n\n## Files\n\n- `f.txt`\n\n## Gate\n\n`true`\n' "$SHORT" >"$CDIR/short.md"
cp "$S" "$CDIR/short.before"
run_plan set "$CDIR/short.md"
[ "$RC" -eq 2 ] || fail "a 39-hex Base: SET exits 2 (rc=$RC)"
grep -qx "tkt-plan: plan $CDIR/short.md Base line is not a full 40-hex sha: $SHORT" "$CDIR/stderr.txt" || fail "a 39-hex Base: SET names the plan and the value: $(cat "$CDIR/stderr.txt")"
cmp -s "$S" "$CDIR/short.before" || fail "a 39-hex Base: SET leaves the state file byte-identical"

# --- a missing plan key exits 2 and names it ---
setup_case missing-key
grep -v '^plan=' "$S" >"$CDIR/noplan.state"
S="$CDIR/noplan.state"
run_plan verify
[ "$RC" -eq 2 ] || fail "a missing plan key exits 2"
grep -q "plan" "$CDIR/stderr.txt" || fail "a missing plan key names plan"

# --- usage errors exit 2 ---
setup_case usage
run_plan bogus-sub
[ "$RC" -eq 2 ] || fail "an unknown subcommand exits 2"
run_plan verify --bogus
[ "$RC" -eq 2 ] || fail "an unknown flag exits 2"
run_plan confirm
[ "$RC" -eq 2 ] || fail "confirm without --edits exits 2"
run_plan set
[ "$RC" -eq 2 ] || fail "set without a file exits 2"
OUT="$(bash "$TKT" 2>"$T/err-u.txt")"; [ "$?" = "2" ] || fail "no args exits 2"
grep -q "usage" "$T/err-u.txt" || fail "no args prints usage"

# --- a held lock exits 2 naming the pid, and runs nothing ---
setup_case locked
mkdir "$S.lock"
printf '424242\n' >"$S.lock/pid"
run_plan verify
[ "$RC" -eq 2 ] || fail "a held lock exits 2"
grep -q "424242" "$CDIR/stderr.txt" || fail "a held lock names the pid"
rm -rf "$S.lock"

# --- head drift exits 3 naming the stored head and the worktree HEAD ---
setup_case drift
H="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set head 0000000000000000000000000000000000000000 || fail "set fake head"
run_plan verify
[ "$RC" -eq 3 ] || fail "drift exits 3"
grep -q "0000000000000000000000000000000000000000" "$CDIR/stderr.txt" || fail "drift names the stored head"
grep -q "$H" "$CDIR/stderr.txt" || fail "drift names the worktree HEAD"
grep -q "tkt-state" "$CDIR/stderr.txt" || fail "drift names tkt-state"
grep -q "set head" "$CDIR/stderr.txt" || fail "drift names set head"

# --- job-commits: a fast-forward of this state's own job commits is not drift (#2534) ---
# jc_case <name> <commits...>: state head = HEAD, then one commit per name; a job
# record lists the first <n> of them; origin/tkt-plan = new HEAD.
jc_fake_record() { # id sha...
  local id="$1"; shift
  mkdir -p "$T/jobs"
  jq -n --args '{id:$ARGS.positional[0], result:{changeSet:{newCommits:$ARGS.positional[1:]}}}' "$id" "$@" >"$T/jobs/$id.json"
}
jc_setup() {
  setup_case "$1"
  JC_S="$(git -C "$WT" rev-parse HEAD)"
  bash "$TKT_STATE" "$S" set head "$JC_S" || fail "$1: seed head"
  wcommit "$WT" j1.txt one; JC_1="$(git -C "$WT" rev-parse HEAD)"
  wcommit "$WT" j2.txt two; JC_2="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" update-ref refs/remotes/origin/tkt-plan HEAD
  rm -rf "$T/jobs"; export DELEGATE_JOBS_DIR="$T/jobs"
}
jc_ok() { [ "$RC" -ne 3 ] || fail "$1: drifted: $(cat "$CDIR/stderr.txt")"; }
jc_drift() { [ "$RC" -eq 3 ] || fail "$1: expected drift, rc=$RC"; grep -q "head drift" "$CDIR/stderr.txt" || fail "$1: no drift message"; [ "$(state_get head)" = "$JC_S" ] || fail "$1: head moved"; }

jc_setup jc-ff
jc_fake_record jobaaaa1 "$JC_1" "${JC_2:0:12}"
bash "$TKT_STATE" "$S" set job.planner jobaaaa1 || fail "jc-ff: job key"
run_plan verify
jc_ok jc-ff
[ "$(state_get head)" = "$JC_2" ] || fail "jc-ff: head not advanced"
grep -Fq "job-commits head $JC_S -> $JC_2 jobs=jobaaaa1 commits=$JC_1:jobaaaa1,$JC_2:jobaaaa1" "$CDIR/tkt.journal" || fail "jc-ff: journal: $(cat "$CDIR/tkt.journal")"

jc_setup jc-hand
jc_fake_record jobaaaa1 "$JC_1"
bash "$TKT_STATE" "$S" set job.planner jobaaaa1 || fail "jc-hand: job key"
run_plan verify
jc_drift jc-hand

jc_setup jc-nff
jc_fake_record jobaaaa1 "$JC_1" "$JC_2"
bash "$TKT_STATE" "$S" set job.planner jobaaaa1 || fail "jc-nff: job key"
git -C "$WT" checkout -q --detach "$JC_1~1" 2>/dev/null || fail "jc-nff: checkout"
wcommit "$WT" other.txt x; git -C "$WT" update-ref refs/remotes/origin/tkt-plan HEAD
JC_X="$(git -C "$WT" rev-parse HEAD)"; jc_fake_record jobaaaa1 "$JC_1" "$JC_2" "$JC_X"
bash "$TKT_STATE" "$S" set head "$JC_2" || fail "jc-nff: head"; JC_S="$JC_2"
run_plan verify
jc_drift jc-nff

jc_setup jc-missing
bash "$TKT_STATE" "$S" set job.planner jobmissing1 || fail "jc-missing: job key"
run_plan verify
jc_drift jc-missing

# An unpushed head the job owns is not drift either (DECISION-2575-1).
jc_setup jc-origin
jc_fake_record jobaaaa1 "$JC_1" "$JC_2"
bash "$TKT_STATE" "$S" set job.planner jobaaaa1 || fail "jc-origin: job key"
git -C "$WT" update-ref refs/remotes/origin/tkt-plan "$JC_1"
run_plan verify
jc_ok jc-origin
[ "$(state_get head)" = "$JC_2" ] || fail "jc-origin: head not advanced"

# fiber #6197: a fix round's gate failed, so its commits were never pushed or
# recorded; the job record names them by headBefore and headAfter only.
jc_setup jc-gatefail
mkdir -p "$T/jobs"
jq -n --arg hb "$JC_S" --arg ha "$JC_2" '{id:"jobfix1", result:{changeSet:{headBefore:$hb, headAfter:$ha, newCommits:[]}}}' >"$T/jobs/jobfix1.json"
bash "$TKT_STATE" "$S" set job.fix1 jobfix1 || fail "jc-gatefail: job key"
bash "$TKT_STATE" "$S" set round 1 || fail "jc-gatefail: round"
git -C "$WT" update-ref refs/remotes/origin/tkt-plan "$JC_S"
run_plan verify
jc_ok jc-gatefail
[ "$(state_get head)" = "$JC_2" ] || fail "jc-gatefail: head not advanced"
[ "$(state_get round)" = 1 ] || fail "jc-gatefail: round changed"
grep -Fq "job-commits head $JC_S -> $JC_2 jobs=jobfix1 commits=$JC_1:jobfix1,$JC_2:jobfix1" "$CDIR/tkt.journal" || fail "jc-gatefail: journal: $(cat "$CDIR/tkt.journal")"

# An unpushed child commit no record names still drifts.
jc_setup jc-gatefail-unowned
mkdir -p "$T/jobs"
jq -n --arg hb "$JC_S" --arg ha "$JC_1" '{id:"jobfix1", result:{changeSet:{headBefore:$hb, headAfter:$ha, newCommits:[]}}}' >"$T/jobs/jobfix1.json"
bash "$TKT_STATE" "$S" set job.fix1 jobfix1 || fail "jc-gatefail-unowned: job key"
git -C "$WT" update-ref refs/remotes/origin/tkt-plan "$JC_S"
run_plan verify
jc_drift jc-gatefail-unowned
unset DELEGATE_JOBS_DIR

# --- verify with no --model resolves model.verifier through the real tkt-job ---
mkdir -p "$T/realbin" "$T/home/.agents/skills/planning/briefs"
for b in plan-check plan-gate post-plan plan-sweep; do ln -s "$T/bin/$b" "$T/realbin/$b" || fail "symlink $b"; done
ln -s "$REAL_BIN/tkt-job" "$T/realbin/tkt-job" || fail "symlink real tkt-job"
ln -s "$REAL_BIN/tkt-state" "$T/realbin/tkt-state" || fail "symlink real tkt-state"
ln -s "$REAL_BIN/fill-brief" "$T/realbin/fill-brief" || fail "symlink real fill-brief"
ln -s "$REAL_BIN/lib" "$T/realbin/lib" || fail "symlink real lib"
ln -s "$REAL_BIN/job-record" "$T/realbin/job-record" || fail "symlink real job-record"
cat >"$T/realbin/delegate" <<EOF
#!/usr/bin/env bash
set -uo pipefail
printf 'delegate|%s\n' "\$*" >>"$T/stub.log"
cmd="\${1:-}"; shift || true
case "\$cmd" in
  run)
    model=""
    while [ \$# -gt 0 ]; do
      case "\$1" in
        --model) model="\$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    printf 'run|model=%s\n' "\$model" >>"$T/stub.log"
    mkdir -p "\$TMPDIR/delegate-jobs"
    printf '%s' '{"result":{"status":"DONE","text":"PLAN OK\\nholds: every check ran\\n","changeSet":{}}}' >"\$TMPDIR/delegate-jobs/rmodel1.json"
    printf 'rmodel1\n'
    ;;
  watch)
    # A case that leaves \$T/watch-finish/<id> gets that record written as the
    # job's end before watch returns; other cases see no change.
    if [ -f "$T/watch-finish/\$1" ]; then
      mkdir -p "\$TMPDIR/delegate-jobs"
      cp "$T/watch-finish/\$1" "\$TMPDIR/delegate-jobs/\$1.json"
    fi
    exit 0 ;;
  *) echo "stub delegate: unknown command \$cmd" >&2; exit 2 ;;
esac
EOF
chmod +x "$T/realbin/delegate"
printf 'Verify the plan.\n\nPlan: __PLAN__\nBase: __BASE__\n__EXTRA__\n' >"$T/home/.agents/skills/planning/briefs/verifier.md"

setup_case realmodel
rebase_plan
TKT_BIN="$T/realbin" run_plan verify
[ "$RC" -eq 0 ] || fail "real tkt-job PLAN-OK exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "real tkt-job"
grep -Fxq 'When the plan passes, the report must start with this exact first line, with nothing before or after it on that line:' "$CDIR/run/switchyard-518-verifier-r1-1.md" || fail "Verifier brief contains verdict-line instruction"
grep -Fxq 'PLAN OK' "$CDIR/run/switchyard-518-verifier-r1-1.md" || fail "Verifier brief contains verbatim verdict line"

grep -q "run|model=test-model" "$T/stub.log" || fail "real tkt-job dispatches with model.verifier"
[ "$(bash "$TKT_STATE" "$S" get job.verifier-r1)" = "rmodel1" ] || fail "real tkt-job stores the round 1 job id"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "1" ] || fail "real tkt-job counts the round"

# --- verify without model.verifier and without --model names the missing key ---
grep -v '^model.verifier=' "$S" >"$CDIR/nomodel.state"
S="$CDIR/nomodel.state"
TKT_BIN="$T/realbin" run_plan verify
[ "$RC" -eq 2 ] || fail "a missing model.verifier exits 2"
grep -q "model.verifier" "$CDIR/stderr.txt" || fail "a missing model.verifier names the key"
[ "$(grep -c '^run|' "$T/stub.log")" -eq 1 ] || fail "a missing model.verifier dispatches no job"

# --- a stale verifier job id never replays: verify resets the round slot ---
setup_case verifier-stale
rebase_plan
printf 'ok' >"$T/pcmode"
bash "$TKT_STATE" "$S" set job.verifier-r1 j-stale || fail "seed stale job"
runs_before="$(grep -c '^run|' "$T/stub.log")"
TKT_BIN="$T/realbin" run_plan verify
[ "$RC" -eq 0 ] || fail "stale verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "stale verify"
[ "$(grep -c '^run|' "$T/stub.log")" = "$((runs_before + 1))" ] || fail "stale verify dispatches a fresh job"
[ "$(bash "$TKT_STATE" "$S" get job.verifier-r1)" != "j-stale" ] || fail "stale verify retires the stale job id"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "1" ] || fail "stale verify counts the round"

# --- a rerun keeps a running Verifier: no second dispatch (#2585) ---
setup_case verifier-running
rebase_plan
printf 'ok' >"$T/pcmode"
mkdir -p "$TMPDIR/delegate-jobs"
printf '{"status":"RUNNING"}\n' >"$TMPDIR/delegate-jobs/j-vrunning.json"
# The fake watch ends the job as DONE before it returns, so tkt-job collects it.
mkdir -p "$T/watch-finish"
printf '%s' '{"status":"DONE","result":{"status":"DONE","text":"PLAN OK\nholds: collected from j-vrunning\n","changeSet":{}}}' >"$T/watch-finish/j-vrunning"
bash "$TKT_STATE" "$S" set job.verifier-r1 j-vrunning || fail "verifier-running seed job"
runs_before="$(grep -c '^run|' "$T/stub.log")"
TKT_BIN="$T/realbin" run_plan verify
rm -f "$T/watch-finish/j-vrunning"
[ "$RC" -eq 0 ] || fail "verifier-running collects a PLAN OK (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "verifier-running"
grep -q 'holds: collected from j-vrunning' "$(state_get last_report)" || fail "verifier-running reports the adopted job's text"
[ "$(grep -c '^run|' "$T/stub.log")" = "$runs_before" ] || fail "verifier-running dispatches no second Verifier"
[ "$(bash "$TKT_STATE" "$S" get job.verifier-r1)" = "j-vrunning" ] || fail "verifier-running keeps the stored job id"
grep -q 'tkt-plan slot verifier-r1 keeps running job=j-vrunning' "$CDIR/tkt.journal" || fail "verifier-running journals the keep"

# --- a finished (failed) round's job is cleared and a fresh one dispatched ---
setup_case verifier-finished
rebase_plan
printf 'ok' >"$T/pcmode"
printf '{"status":"ERROR"}\n' >"$TMPDIR/delegate-jobs/j-verror.json"
bash "$TKT_STATE" "$S" set job.verifier-r1 j-verror || fail "verifier-finished seed job"
runs_before="$(grep -c '^run|' "$T/stub.log")"
TKT_BIN="$T/realbin" run_plan verify
[ "$RC" -eq 0 ] || fail "verifier-finished exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(grep -c '^run|' "$T/stub.log")" = "$((runs_before + 1))" ] || fail "verifier-finished dispatches a fresh job"
[ "$(bash "$TKT_STATE" "$S" get job.verifier-r1)" = "rmodel1" ] || fail "verifier-finished stores the fresh job id"
! grep -q 'keeps running job=j-verror' "$CDIR/tkt.journal" || fail "verifier-finished journals no keep"

# --- DONE_WITH_CONCERNS: the report is the product, so the round stands ---
setup_case concerns
rebase_plan
printf 'ok' >"$T/pcmode"
printf 'concerns' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "CONCERNS verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "CONCERNS verify"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "1" ] || fail "CONCERNS verify counts the round"

# --- stray stderr lines before the verdict do not hide DONE_WITH_CONCERNS ---
setup_case concerns-noise
rebase_plan
printf 'ok' >"$T/pcmode"
printf 'concerns-noise' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "concerns-noise verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "concerns-noise verify"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "1" ] || fail "concerns-noise verify counts the round"

# --- BLOCKED still fails the verify, and the round is not counted ---
setup_case blocked
rebase_plan
printf 'blocked' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "BLOCKED verify exits 1"
expect_verdict "TKT tkt-plan BLOCKED id=j1 log=*" "BLOCKED verify"
[ "$(bash "$TKT_STATE" "$S" get verifier_round 2>/dev/null)" != "1" ] || fail "BLOCKED verify must not count the round"

# --- replan clears the stale slots, keeping verifier counts ---
setup_case replan
bash "$TKT_STATE" "$S" set round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set job.lane j-lane || fail "seed lane"
bash "$TKT_STATE" "$S" set job.fix1 j-fix1 || fail "seed fix1"
bash "$TKT_STATE" "$S" set job.fix2 j-fix2 || fail "seed fix2"
bash "$TKT_STATE" "$S" set job.fix3 j-fix3 || fail "seed fix3"
bash "$TKT_STATE" "$S" set job.preflight j-pre || fail "seed preflight"
bash "$TKT_STATE" "$S" set findings /tmp/old-findings.md || fail "seed findings"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed verifier_round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirmed_for"
bash "$TKT_STATE" "$S" set last_report "$CDIR/replan-report.md" || fail "seed replan report"
bash "$TKT_STATE" "$S" set plan_verdict ok || fail "seed replan verdict"
bash "$TKT_STATE" "$S" set plan_verdict_base "$(cat "$CDIR/base")" || fail "seed replan verdict base"
replan_plan_hash="$(git -C "$WT" hash-object "$CDIR/plan.md")"
bash "$TKT_STATE" "$S" set plan_verdict_hash "$replan_plan_hash" || fail "seed replan verdict hash"
bash "$TKT_STATE" "$S" set verified_plan_hash "$replan_plan_hash" || fail "seed replan verified plan hash"
bash "$TKT_STATE" "$S" set pack_plan_hash old-plan-hash || fail "seed replan pack hash"
bash "$TKT_STATE" "$S" set reviewed "$(cat "$CDIR/base")" || fail "seed replan reviewed head"
bash "$TKT_STATE" "$S" set review_status done || fail "seed replan review status"
bash "$TKT_STATE" "$S" set job.verifier-r1 j-v1 || fail "seed verifier job"
run_plan replan
[ "$RC" -eq 0 ] || fail "replan exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan REPLAN cleared=round,job.lane,job.fix1,job.fix2,job.fix3,job.preflight,findings,reviewed,review_status log=*" "replan"
[ -z "$(bash "$TKT_STATE" "$S" get round 2>/dev/null || true)" ] || fail "replan clears round"
[ -z "$(bash "$TKT_STATE" "$S" get job.lane 2>/dev/null || true)" ] || fail "replan clears job.lane"
[ -z "$(bash "$TKT_STATE" "$S" get job.fix1 2>/dev/null || true)" ] || fail "replan clears job.fix1"
[ -z "$(bash "$TKT_STATE" "$S" get job.fix2 2>/dev/null || true)" ] || fail "replan clears job.fix2"
[ -z "$(bash "$TKT_STATE" "$S" get job.fix3 2>/dev/null || true)" ] || fail "replan clears job.fix3"
[ -z "$(bash "$TKT_STATE" "$S" get job.preflight 2>/dev/null || true)" ] || fail "replan clears job.preflight"
[ -z "$(bash "$TKT_STATE" "$S" get findings 2>/dev/null || true)" ] || fail "replan clears findings"
[ "$(state_get plan_verdict)" = "ok" ] || fail "replan keeps matching plan verdict"
[ "$(state_get plan_verdict_base)" = "$(cat "$CDIR/base")" ] || fail "replan keeps matching plan verdict base"
[ "$(state_get plan_verdict_hash)" = "$replan_plan_hash" ] || fail "replan keeps matching plan verdict hash"
[ -z "$(bash "$TKT_STATE" "$S" get verified_plan_hash 2>/dev/null || true)" ] || fail "replan clears verified plan hash"
[ -z "$(bash "$TKT_STATE" "$S" get pack_plan_hash 2>/dev/null || true)" ] || fail "replan clears pack plan hash"
[ -z "$(bash "$TKT_STATE" "$S" get reviewed 2>/dev/null || true)" ] || fail "replan clears reviewed head"
[ -z "$(bash "$TKT_STATE" "$S" get review_status 2>/dev/null || true)" ] || fail "replan clears review status"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "replan keeps verifier_round"
[ "$(bash "$TKT_STATE" "$S" get confirmed_for)" = "2" ] || fail "replan keeps confirmed_for"
[ "$(bash "$TKT_STATE" "$S" get last_report)" = "$CDIR/replan-report.md" ] || fail "replan keeps last_report"
[ "$(bash "$TKT_STATE" "$S" get job.verifier-r1)" = "j-v1" ] || fail "replan keeps verifier jobs"
setup_case replan-stale-verdict
bash "$TKT_STATE" "$S" set plan_verdict ok || fail "seed stale replan verdict"
bash "$TKT_STATE" "$S" set plan_verdict_base "$(cat "$CDIR/base")" || fail "seed stale replan verdict base"
bash "$TKT_STATE" "$S" set plan_verdict_hash stale-plan-hash || fail "seed stale replan verdict hash"
run_plan replan
[ "$RC" -eq 0 ] || fail "replan with stale verdict exits 0"
expect_plan_verdict "" "" "replan clears a stale plan verdict"

setup_case replan-missing-verdict-hash
bash "$TKT_STATE" "$S" set plan_verdict ok || fail "seed replan verdict without hash"
bash "$TKT_STATE" "$S" set plan_verdict_base "$(cat "$CDIR/base")" || fail "seed replan verdict base without hash"
run_plan replan
[ "$RC" -eq 0 ] || fail "replan with unhashable verdict exits 0"
expect_plan_verdict "" "" "replan clears a verdict without a matching hash"

run_plan replan
[ "$RC" -eq 0 ] || fail "replan twice exits 0"
run_plan replan extra
[ "$RC" -eq 2 ] || fail "replan with an argument exits 2"
setup_case replan-noplan
bash "$TKT_STATE" "$S" set job.lane j-keep || fail "seed lane"
bash "$TKT_STATE" "$S" set round 2 || fail "seed round"
grep -v '^plan=' "$S" >"$CDIR/noplan.state"
S="$CDIR/noplan.state"
run_plan replan
[ "$RC" -eq 2 ] || fail "replan without plan exits 2"
grep -q "missing key: plan" "$CDIR/stderr.txt" || fail "replan without plan names plan"
[ "$(bash "$TKT_STATE" "$S" get job.lane)" = "j-keep" ] || fail "replan without plan leaves lane untouched"

# --- drift exemption from the recorded verified_base ---
setup_case drift-a
rebase_plan
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-a exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "1" ] || fail "drift-a counts round 1"
[ "$(bash "$TKT_STATE" "$S" get verified_base)" = "$(cat "$CDIR/base")" ] || fail "drift-a records verified_base"

# Cited-symbol re-anchor: unrelated changes move the base without another
# Verifier round when every cited declaration and body is unchanged.
setup_case reanchor-untouched
mkdir -p "$WT/src"
wcommit "$WT" src/lib.rs $'pub fn cited_one() {\n    let value = 1;\n}\npub fn cited_two() {\n    let value = 2;\n}\npub fn unrelated() {\n    let value = 10;\n}\n'
A="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" update-ref refs/remotes/origin/main "$A"
{
  printf 'Base: %s\n\n## Files\n\n- `src/lib.rs`\n\n## Tasks\n\n1. Preserve `src/lib.rs::cited_one` and `src/lib.rs::cited_two`.\n\n## Gate\n\n`true`\n' "$A"
} >"$CDIR/plan.md"
printf 'real' >"$T/pcmode"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "reanchor-untouched initial verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(state_get plan_verdict)" = ok ] || fail "reanchor-untouched initial verify records an OK verdict"
[ "$(state_get verified_base)" = "$A" ] || fail "reanchor-untouched initial verify records base A"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "reanchor-untouched seed exhausted Verifier count"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "reanchor-untouched seed confirm count"
wcommit "$WT" src/lib.rs $'pub fn cited_one() {\n    let value = 1;\n}\npub fn cited_two() {\n    let value = 2;\n}\npub fn unrelated() {\n    let value = 11;\n}\n'
B="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" update-ref refs/remotes/origin/main "$B"
set_plan_base "$B"
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 0 ] || fail "reanchor-untouched is mechanical (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan REANCHORED base=$B log=*" "reanchor-untouched"
[ "$(state_get verified_base)" = "$B" ] || fail "reanchor-untouched advances verified_base"
[ "$(state_get verifier_round)" = 2 ] || fail "reanchor-untouched does not spend a Verifier round"
[ "$(state_get confirmed_for)" = 2 ] || fail "reanchor-untouched preserves the confirm count"
[ "$(grep -c '^job|' "$T/stub.log" || true)" = 0 ] || fail "reanchor-untouched starts no Verifier job"

# Braces inside strings are data, not the end of a cited symbol's body.
setup_case reanchor-brace-in-string
mkdir -p "$WT/src"
wcommit "$WT" src/lib.rs $'pub fn cited() {\n    let marker = "}";\n    let value = 1;\n}\npub fn unrelated() {\n    let value = 10;\n}\n'
A="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" update-ref refs/remotes/origin/main "$A"
{
  printf 'Base: %s\n\n## Files\n\n- `src/lib.rs`\n\n## Tasks\n\n1. Preserve `src/lib.rs::cited`.\n\n## Gate\n\n`true`\n' "$A"
} >"$CDIR/plan.md"
printf 'real' >"$T/pcmode"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "reanchor-brace-in-string initial verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "reanchor-brace-in-string seed exhausted Verifier count"
wcommit "$WT" src/lib.rs $'pub fn cited() {\n    let marker = "}";\n    let value = 2;\n}\npub fn unrelated() {\n    let value = 10;\n}\n'
B="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" update-ref refs/remotes/origin/main "$B"
set_plan_base "$B"
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 0 ] || fail "reanchor-brace-in-string dispatches a drift verify (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "reanchor-brace-in-string"
grep -q 'slot=verifier-r3-drift' "$T/stub.log" || fail "reanchor-brace-in-string checks the changed body"
grep -Fq 'Re-anchor review is limited to these cited symbols: src/lib.rs::cited.' <<<"$OUT" || fail "reanchor-brace-in-string names the changed citation"

# With only the Base line changed, a changed cited body reopens only that
# citation, even when both planning counters are exhausted.
setup_case reanchor-changed-symbol
mkdir -p "$WT/src"
wcommit "$WT" src/lib.rs $'pub fn cited_one() {\n    let value = 1;\n}\npub fn cited_two() {\n    let value = 2;\n}\npub fn unrelated() {\n    let value = 10;\n}\n'
A="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" update-ref refs/remotes/origin/main "$A"
{
  printf 'Base: %s\n\n## Files\n\n- `src/lib.rs`\n\n## Tasks\n\n1. Preserve `src/lib.rs::cited_one` and `src/lib.rs::cited_two`.\n\n## Gate\n\n`true`\n' "$A"
} >"$CDIR/plan.md"
printf 'real' >"$T/pcmode"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "reanchor-changed-symbol initial verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(state_get plan_verdict)" = ok ] || fail "reanchor-changed-symbol initial verify records an OK verdict"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "reanchor-changed-symbol seed exhausted Verifier count"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "reanchor-changed-symbol seed confirm count"
wcommit "$WT" src/lib.rs $'pub fn cited_one() {\n    let value = 1;\n}\npub fn cited_two() {\n    let value = 22;\n}\npub fn unrelated() {\n    let value = 10;\n}\n'
B="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" update-ref refs/remotes/origin/main "$B"
set_plan_base "$B"
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 0 ] || fail "reanchor-changed-symbol dispatches a drift verify (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "reanchor-changed-symbol"
[ "$(state_get verified_base)" = "$B" ] || fail "reanchor-changed-symbol advances verified_base after review"
[ "$(state_get verifier_round)" = 2 ] || fail "reanchor-changed-symbol leaves Verifier count unchanged"
[ "$(state_get confirmed_for)" = 2 ] || fail "reanchor-changed-symbol leaves confirm count unchanged"
grep -q 'slot=verifier-r3-drift' "$T/stub.log" || fail "reanchor-changed-symbol uses a drift Verifier slot"
[ "$(grep -c '^job|' "$T/stub.log" || true)" = 1 ] || fail "reanchor-changed-symbol starts exactly one Verifier job"
reanchor_extra="$CDIR/run/switchyard-518-verifier-extra-r3-drift.md"
grep -Fq 'Re-anchor review is limited to these cited symbols: src/lib.rs::cited_two.' "$reanchor_extra" || fail "reanchor-changed-symbol names the changed citation"
grep -Fq 'Re-anchor review is limited to these cited symbols: src/lib.rs::cited_two.' <<<"$OUT" || fail "reanchor-changed-symbol emits the changed citation"
if grep -Fq 'src/lib.rs::cited_one' "$reanchor_extra"; then fail "reanchor-changed-symbol does not name the untouched citation"; fi
if grep -Fq 'src/lib.rs::cited_one' <<<"$OUT"; then fail "reanchor-changed-symbol does not emit the untouched citation"; fi

# A cited symbol renamed in the new base follows the same focused review path,
# rather than stopping as an unresolved-symbol plan-check error.
wcommit "$WT" src/lib.rs $'pub fn cited_one() {\n    let value = 1;\n}\npub fn renamed_two() {\n    let value = 22;\n}\npub fn unrelated() {\n    let value = 10;\n}\n'
C="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" update-ref refs/remotes/origin/main "$C"
set_plan_base "$C"
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 0 ] || fail "reanchor-renamed-symbol dispatches a drift verify (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "reanchor-renamed-symbol"
[ "$(state_get verified_base)" = "$C" ] || fail "reanchor-renamed-symbol advances verified_base after review"
[ "$(state_get verifier_round)" = 2 ] || fail "reanchor-renamed-symbol leaves Verifier count unchanged"
[ "$(state_get confirmed_for)" = 2 ] || fail "reanchor-renamed-symbol leaves confirm count unchanged"
grep -q 'slot=verifier-r3-drift' "$T/stub.log" || fail "reanchor-renamed-symbol uses a drift Verifier slot"
grep -Fq 'Re-anchor review is limited to these cited symbols: src/lib.rs::cited_two.' "$reanchor_extra" || fail "reanchor-renamed-symbol names the missing citation"
grep -Fq 'Re-anchor review is limited to these cited symbols: src/lib.rs::cited_two.' <<<"$OUT" || fail "reanchor-renamed-symbol emits the missing citation"
if grep -Fq 'src/lib.rs::cited_one' "$reanchor_extra"; then fail "reanchor-renamed-symbol does not name the untouched citation"; fi
if grep -Fq 'src/lib.rs::cited_one' <<<"$OUT"; then fail "reanchor-renamed-symbol does not emit the untouched citation"; fi

setup_case drift-b
rebase_plan
A="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm"
bash "$TKT_STATE" "$S" set verified_base "$A" || fail "seed verified_base"
wcommit "$WT" f.txt v3
git -C "$WT" update-ref refs/remotes/origin/main HEAD
rebase_plan
B="$(cat "$CDIR/base")"
[ "$A" != "$B" ] || fail "drift-b needs a new base"
# Drift follows the task paths, so the drift fixture names its Files entry as a task.
{
  printf 'Base: %s\n' "$B"
  printf '\n## Files\n\n- `f.txt`\n\n## Tasks\n\n1. Check `f.txt`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
printf 'ok' >"$T/mode"
jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-b exempt exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "drift-b"
[ "$(bash "$TKT_STATE" "$S" get last_report)" = "$CDIR/run/switchyard-518-verifier-out-r3-drift.md" ] || fail "drift-b records the exempt report as last_report"
grep -q "slot=verifier-r3-drift" "$T/stub.log" || fail "drift-b uses the drift slot"
grep -q "verifier-out-r3-drift.md" "$T/stub.log" || fail "drift-b writes the drift report"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "drift-b leaves verifier_round"
[ "$(bash "$TKT_STATE" "$S" get confirmed_for)" = "2" ] || fail "drift-b leaves confirmed_for"
[ "$(bash "$TKT_STATE" "$S" get verified_base)" = "$B" ] || fail "drift-b updates verified_base"
[ -r "$CDIR/run/switchyard-518-verifier-extra-r3-drift.md" ] || fail "drift-b writes the drift extra file"
# Contract: skills/planning/SKILL.md step 3: an exempt verify dispatches one drift job.
[ "$(grep -c '^job|' "$T/stub.log")" = "$((jobs_before + 1))" ] || fail "drift-b starts one job"
jobs_drift="$(grep -c '^job|' "$T/stub.log")"
run_plan verify
[ "$RC" -eq 1 ] || fail "drift-d spent exemption exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 confirm=done log=*" "drift-d spent"
# Contract: skills/planning/SKILL.md step 3: a ROUND-LIMIT verify dispatches no job.
[ "$(grep -c '^job|' "$T/stub.log")" = "$jobs_drift" ] || fail "drift-d starts no job"

# Expand task token forms before using them as Git pathspecs: brace alternatives
# and unique suffixes resolve to real paths; glob tokens pass through directly.
resolved_drift_case() {
  local name="$1" changed="$2" other="$3" token="$4" a b
  setup_case "$name"
  mkdir -p "$WT/$(dirname "$changed")"
  wcommit "$WT" "$changed" before
  if [ -n "$other" ]; then
    mkdir -p "$WT/$(dirname "$other")"
    wcommit "$WT" "$other" unchanged
  fi
  git -C "$WT" update-ref refs/remotes/origin/main HEAD
  git -C "$WT" rev-parse HEAD >"$CDIR/base"
  a="$(cat "$CDIR/base")"
  {
    printf 'Base: %s\n' "$a"
    printf '\n## Files\n\n- `%s`\n' "$changed"
    if [ -n "$other" ]; then printf -- '- `%s`\n' "$other"; fi
    printf '\n## Tasks\n\n1. Edit `%s`.\n\n## Gate\n\n`true`\n' "$token"
  } >"$CDIR/plan.md"
  bash "$TKT_STATE" "$S" set verifier_round 2 || fail "$name seed round"
  bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "$name seed confirm"
  bash "$TKT_STATE" "$S" set verified_base "$a" || fail "$name seed verified_base"
  wcommit "$WT" "$changed" after
  git -C "$WT" update-ref refs/remotes/origin/main HEAD
  git -C "$WT" rev-parse HEAD >"$CDIR/base"
  b="$(cat "$CDIR/base")"
  {
    printf 'Base: %s\n' "$b"
    printf '\n## Files\n\n- `%s`\n' "$changed"
    if [ -n "$other" ]; then printf -- '- `%s`\n' "$other"; fi
    printf '\n## Tasks\n\n1. Edit `%s`.\n\n## Gate\n\n`true`\n' "$token"
  } >"$CDIR/plan.md"
  [ "$a" != "$b" ] || fail "$name needs a new base"
  printf 'ok' >"$T/mode"
  run_plan verify
  [ "$RC" -eq 0 ] || fail "$name exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "$name"
  grep -q "slot=verifier-r3-drift" <<<"$(tail -n 1 "$T/stub.log")" || fail "$name uses the drift slot"
  [ "$(bash "$TKT_STATE" "$S" get verifier_round)" = 2 ] || fail "$name leaves verifier_round"
}

resolved_drift_case drift-j src/later.rs src/lib.rs 'src/{lib,later}.rs'
resolved_drift_case drift-k src/a.rs '' a.rs
resolved_drift_case drift-l src/a.rs '' 'src/*.rs'

# --- drift follows the task paths: a task-path change is drift ---
setup_case drift-i
mkdir -p "$WT/src"
wcommit "$WT" src/a.rs "a1"
wcommit "$WT" src/b.rs "b1"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
git -C "$WT" rev-parse HEAD >"$CDIR/base"
{
  printf 'Base: %s\n' "$(cat "$CDIR/base")"
  printf '\n## Files\n\n- `src/a.rs`\n- `src/b.rs`\n\n## Tasks\n\n1. Edit `src/a.rs`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
A="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm"
bash "$TKT_STATE" "$S" set verified_base "$A" || fail "seed verified_base"
wcommit "$WT" src/a.rs "a2"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
git -C "$WT" rev-parse HEAD >"$CDIR/base"
{
  printf 'Base: %s\n' "$(cat "$CDIR/base")"
  printf '\n## Files\n\n- `src/a.rs`\n- `src/b.rs`\n\n## Tasks\n\n1. Edit `src/a.rs`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
B="$(cat "$CDIR/base")"
[ "$A" != "$B" ] || fail "drift-i needs a new base"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-i exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "drift-i"
grep -q "slot=verifier-r3-drift" <<<"$(tail -n 1 "$T/stub.log")" || fail "drift-i uses the drift slot"
grep -q "verifier-out-r3-drift.md" <<<"$(tail -n 1 "$T/stub.log")" || fail "drift-i writes the drift report"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "drift-i leaves verifier_round"
[ "$(bash "$TKT_STATE" "$S" get confirmed_for)" = "2" ] || fail "drift-i leaves confirmed_for"
[ "$(bash "$TKT_STATE" "$S" get verified_base)" = "$B" ] || fail "drift-i updates verified_base"

# --- a Files change no task names is not drift: the round limit applies ---
setup_case drift-h
mkdir -p "$WT/src"
wcommit "$WT" src/a.rs "a1"
wcommit "$WT" src/b.rs "b1"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
git -C "$WT" rev-parse HEAD >"$CDIR/base"
{
  printf 'Base: %s\n' "$(cat "$CDIR/base")"
  printf '\n## Files\n\n- `src/a.rs`\n- `src/b.rs`\n\n## Tasks\n\n1. Edit `src/a.rs`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
A="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm"
bash "$TKT_STATE" "$S" set verified_base "$A" || fail "seed verified_base"
wcommit "$WT" src/b.rs "b2"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
git -C "$WT" rev-parse HEAD >"$CDIR/base"
{
  printf 'Base: %s\n' "$(cat "$CDIR/base")"
  printf '\n## Files\n\n- `src/a.rs`\n- `src/b.rs`\n\n## Tasks\n\n1. Edit `src/a.rs`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
B="$(cat "$CDIR/base")"
[ "$A" != "$B" ] || fail "drift-h needs a new base"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "drift-h exits 1 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 confirm=done log=*" "drift-h Files outside tasks"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "drift-h leaves verifier_round"
[ "$(bash "$TKT_STATE" "$S" get verified_base)" = "$A" ] || fail "drift-h leaves verified_base"

# A changed plan File also uses the drift slot after two rounds when no confirm ran.
setup_case drift-files-no-confirm
mkdir -p "$WT/src"
wcommit "$WT" src/a.rs "a1"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
A="$(git -C "$WT" rev-parse HEAD)"
{
  printf 'Base: %s\n' "$A"
  printf '\n## Files\n\n- `src/a.rs`\n\n## Tasks\n\n1. Edit `src/a.rs`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "drift-files-no-confirm seed exhausted Verifier count"
bash "$TKT_STATE" "$S" set verified_base "$A" || fail "drift-files-no-confirm seed verified_base"
wcommit "$WT" src/a.rs "a2"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
B="$(git -C "$WT" rev-parse HEAD)"
{
  printf 'Base: %s\n' "$B"
  printf '\n## Files\n\n- `src/a.rs`\n\n## Tasks\n\n1. Edit `src/a.rs`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-files-no-confirm exempt verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "drift-files-no-confirm"
grep -q 'slot=verifier-r3-drift' "$T/stub.log" || fail "drift-files-no-confirm uses the drift slot"
[ "$(state_get verifier_round)" = 2 ] || fail "drift-files-no-confirm leaves exhausted Verifier count unchanged"
[ -z "$(state_get confirmed_for)" ] || fail "drift-files-no-confirm does not invent a confirm"

# --- no resolvable task path: Files paths are the drift fallback ---
setup_case drift-no-task-path
mkdir -p "$WT/src"
wcommit "$WT" src/a.rs "a1"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
git -C "$WT" rev-parse HEAD >"$CDIR/base"
A="$(cat "$CDIR/base")"
{
  printf 'Base: %s\n' "$A"
  printf '\n## Files\n\n- `src/a.rs`\n\n## Tasks\n\n1. Sweep with `perl -pi -e '\''s/old/new/'\'' src/a.rs`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "drift-no-task-path seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "drift-no-task-path seed confirm"
bash "$TKT_STATE" "$S" set verified_base "$A" || fail "drift-no-task-path seed verified_base"
wcommit "$WT" src/a.rs "a2"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
git -C "$WT" rev-parse HEAD >"$CDIR/base"
B="$(cat "$CDIR/base")"
{
  printf 'Base: %s\n' "$B"
  printf '\n## Files\n\n- `src/a.rs`\n\n## Tasks\n\n1. Sweep with `perl -pi -e '\''s/old/new/'\'' src/a.rs`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
[ "$A" != "$B" ] || fail "drift-no-task-path needs a new base"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-no-task-path exempt exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "drift-no-task-path"
grep -q "slot=verifier-r3-drift" <<<"$(tail -n 1 "$T/stub.log")" || fail "drift-no-task-path uses the drift slot"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = 2 ] || fail "drift-no-task-path leaves verifier_round"
[ "$(bash "$TKT_STATE" "$S" get verified_base)" = "$B" ] || fail "drift-no-task-path updates verified_base"

setup_case drift-c
rebase_plan
A="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm"
bash "$TKT_STATE" "$S" set verified_base "$A" || fail "seed verified_base"
printf 'ok' >"$T/mode"
jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
run_plan verify
[ "$RC" -eq 1 ] || fail "drift-c exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 confirm=done log=*" "drift-c no change"
# Contract: skills/planning/SKILL.md step 3: a ROUND-LIMIT verify dispatches no job.
[ "$(grep -c '^job|' "$T/stub.log")" = "$jobs_before" ] || fail "drift-c starts no job"

setup_case drift-c2
rebase_plan
A="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set verified_base "$A" || fail "seed verified_base"
wcommit "$WT" g.txt other
git -C "$WT" update-ref refs/remotes/origin/main HEAD
rebase_plan
printf 'ok' >"$T/mode"
jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
run_plan verify
[ "$RC" -eq 1 ] || fail "drift-c2 exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 log=*" "drift-c2 same-Files edit"
# Contract: skills/planning/SKILL.md step 3: a ROUND-LIMIT verify dispatches no job.
[ "$(grep -c '^job|' "$T/stub.log")" = "$jobs_before" ] || fail "drift-c2 starts no job"

# #4767: exhausted rounds and a completed confirm do not block an unchanged
# plan when its recorded Base moves only for a change outside plan Files.
setup_case drift-reanchor-no-files
rebase_plan
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-reanchor-no-files initial verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
A="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "drift-reanchor-no-files seed exhausted Verifier count"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "drift-reanchor-no-files seed completed confirm"
mkdir -p "$WT/docs"
wcommit "$WT" docs/extensions.md "unrelated documentation sentence"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
B="$(git -C "$WT" rev-parse HEAD)"
set_plan_base "$B"
[ "$A" != "$B" ] || fail "drift-reanchor-no-files needs a recorded Base change"
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-reanchor-no-files records PLAN OK (rc=$RC): $(first_line)"
expect_verdict "TKT tkt-plan PLAN-OK drift=none log=*" "drift-reanchor-no-files"
expect_plan_verdict ok "$B" "drift-reanchor-no-files records the unchanged plan at the new Base"
[ "$(state_get verified_base)" = "$B" ] || fail "drift-reanchor-no-files advances verified_base"
[ "$(state_get verifier_round)" = 2 ] || fail "drift-reanchor-no-files leaves the exhausted count unchanged"
[ "$(state_get confirmed_for)" = 2 ] || fail "drift-reanchor-no-files preserves the completed confirm"
[ "$(grep -c '^job|' "$T/stub.log" || true)" = 0 ] || fail "drift-reanchor-no-files starts no Verifier job"

# Same #4767 sequence, but the plan body changed since its PLAN OK: the
# no-drift shortcut does not apply and the round limit holds.
setup_case drift-reanchor-no-files-edited
rebase_plan
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-reanchor-no-files-edited initial verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
A="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "drift-reanchor-no-files-edited seed exhausted Verifier count"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "drift-reanchor-no-files-edited seed completed confirm"
mkdir -p "$WT/docs"
wcommit "$WT" docs/extensions.md "unrelated documentation sentence"
git -C "$WT" update-ref refs/remotes/origin/main HEAD
B="$(git -C "$WT" rev-parse HEAD)"
set_plan_base "$B"
printf '\n## Tasks\n\n1. Edit `f.txt`.\n' >>"$CDIR/plan.md"
: >"$T/stub.log"
run_plan verify
[ "$RC" -eq 1 ] || fail "drift-reanchor-no-files-edited exits 1 (rc=$RC): $(first_line)"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 confirm=done log=*" "drift-reanchor-no-files-edited"
[ "$(state_get verified_base)" = "$A" ] || fail "drift-reanchor-no-files-edited leaves verified_base"
[ "$(grep -c '^job|' "$T/stub.log" || true)" = 0 ] || fail "drift-reanchor-no-files-edited starts no Verifier job"

setup_case drift-e
rebase_plan
A="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm"
bash "$TKT_STATE" "$S" set verified_base "$A" || fail "seed verified_base"
wcommit "$WT" f.txt v3
git -C "$WT" update-ref refs/remotes/origin/main HEAD
rebase_plan
B="$(cat "$CDIR/base")"
# Drift follows the task paths, so the drift fixture names its Files entry as a task.
{
  printf 'Base: %s\n' "$B"
  printf '\n## Files\n\n- `f.txt`\n\n## Tasks\n\n1. Check `f.txt`.\n\n## Gate\n\n`true`\n'
} >"$CDIR/plan.md"
printf 'ask' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "drift-e ask exits 1"
expect_verdict "TKT tkt-plan ASK id=j1 log=*" "drift-e ask"
[ "$(bash "$TKT_STATE" "$S" get verified_base)" = "$A" ] || fail "drift-e leaves verified_base"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "drift-e leaves verifier_round"
[ "$(bash "$TKT_STATE" "$S" get confirmed_for)" = "2" ] || fail "drift-e leaves confirmed_for"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-e retry exits 0"
expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "drift-e retry exempt"
grep -q "slot=verifier-r3-drift" "$T/stub.log" || fail "drift-e retry uses the drift slot"

setup_case drift-f
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 1 || fail "seed round 1"
wcommit "$WT" f.txt v3
git -C "$WT" update-ref refs/remotes/origin/main HEAD
rebase_plan
B="$(cat "$CDIR/base")"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-f exits 0"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "drift-f counts the round"
grep -q "slot=verifier-r2" "$T/stub.log" || fail "drift-f uses the counted slot"
grep -q "slot=verifier-r2-drift" "$T/stub.log" && fail "drift-f must not use the drift slot"
[ "$(bash "$TKT_STATE" "$S" get verified_base)" = "$B" ] || fail "drift-f records verified_base"

setup_case drift-err
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm"
bash "$TKT_STATE" "$S" set verified_base deadbeefdeadbeefdeadbeefdeadbeefdeadbeef || fail "seed bogus base"
printf 'ok' >"$T/mode"
jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
run_plan verify
[ "$RC" -eq 1 ] || fail "drift-err exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 confirm=done log=*" "drift-err git error"
# Contract: skills/planning/SKILL.md step 3: a ROUND-LIMIT verify dispatches no job.
[ "$(grep -c '^job|' "$T/stub.log")" = "$jobs_before" ] || fail "drift-err starts no job"

setup_case drift-g
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm round"
VBASE="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set verified_base "$VBASE" || fail "seed verified_base"
run_plan set "$CDIR/plan.md"
[ "$RC" -eq 0 ] || fail "drift-g same-path set exits 0"
[ "$(bash "$TKT_STATE" "$S" get verified_base)" = "$VBASE" ] || fail "drift-g same-path keeps verified_base"
printf '# another plan\n' >"$CDIR/other2.md"
{
  printf 'Base: %s\n' "$VBASE"
  printf '\n## Files\n\n- `f.txt`\n'
} >"$CDIR/other2.md"
run_plan set "$CDIR/other2.md"
[ "$RC" -eq 0 ] || fail "drift-g new-path set exits 0"
[ -z "$(bash "$TKT_STATE" "$S" get verified_base 2>/dev/null || true)" ] || fail "drift-g new-path clears verified_base"
[ "$(bash "$TKT_STATE" "$S" get verifier_round)" = "2" ] || fail "drift-g new-path preserves verifier_round"
[ "$(bash "$TKT_STATE" "$S" get confirmed_for)" = "2" ] || fail "drift-g new-path preserves the confirm-round count"

# --- verify passes the ticket text, body then comments, in its run file ---
setup_case ticket-ok
rebase_plan
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "ticket-ok exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
X="$CDIR/run/switchyard-518-verifier-extra-r1.md"
grep -qF "EXTRA=@$X" "$T/stub.log" || fail "ticket-ok passes the run file as EXTRA"
[ -r "$X" ] || fail "ticket-ok writes the run file"
grep -qx '## Ticket switchyard#518' "$X" || fail "ticket-ok heads the ticket text"
L_BODY="$(grep -n '^BODY-TEXT-791$' "$X" | cut -d: -f1)"
L_COMM="$(grep -n '^COMMENT-TEXT-791$' "$X" | cut -d: -f1)"
[ -n "$L_BODY" ] && [ -n "$L_COMM" ] && [ "$L_BODY" -lt "$L_COMM" ] || fail "ticket-ok puts the body before the comments"
grep -qx '## Ticket comments' "$X" || fail "ticket-ok heads the comments"

# --- a caller --extra file follows the ticket text; the job gets the run file ---
setup_case ticket-extra
rebase_plan
printf 'CALLER-LINE\n' >"$CDIR/caller.md"
run_plan verify --extra "$CDIR/caller.md"
[ "$RC" -eq 0 ] || fail "ticket-extra exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
X="$CDIR/run/switchyard-518-verifier-extra-r1.md"
grep -qF "EXTRA=@$X" "$T/stub.log" || fail "ticket-extra passes the run file as EXTRA"
grep -qF "EXTRA=@$CDIR/caller.md" "$T/stub.log" && fail "ticket-extra never passes the caller file as EXTRA"
L_COMM="$(grep -n '^COMMENT-TEXT-791$' "$X" | cut -d: -f1)"
L_CALL="$(grep -n '^CALLER-LINE$' "$X" | cut -d: -f1)"
[ -n "$L_COMM" ] && [ -n "$L_CALL" ] && [ "$L_COMM" -lt "$L_CALL" ] || fail "ticket-extra puts the caller extra after the ticket"
grep -qx '## Extra' "$X" || fail "ticket-extra heads the caller extra"

# --- --extra wins over state extra ---
setup_case ticket-precedence
rebase_plan
printf 'STATE-LINE\n' >"$CDIR/state-extra.md"
bash "$TKT_STATE" "$S" set extra "$CDIR/state-extra.md" || fail "seed state extra"
printf 'CALLER-LINE\n' >"$CDIR/caller.md"
run_plan verify --extra "$CDIR/caller.md"
[ "$RC" -eq 0 ] || fail "ticket-precedence exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
X="$CDIR/run/switchyard-518-verifier-extra-r1.md"
grep -q '^CALLER-LINE$' "$X" || fail "ticket-precedence uses the --extra file"
grep -q 'STATE-LINE' "$X" && fail "ticket-precedence ignores state extra when --extra is set"

# --- state extra, bare path and @-prefixed, follows the ticket text once ---
setup_case ticket-state-bare
rebase_plan
printf 'STATE-LINE\n' >"$CDIR/state-extra.md"
bash "$TKT_STATE" "$S" set extra "$CDIR/state-extra.md" || fail "seed bare state extra"
run_plan verify
[ "$RC" -eq 0 ] || fail "ticket-state-bare exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
X="$CDIR/run/switchyard-518-verifier-extra-r1.md"
L_COMM="$(grep -n '^COMMENT-TEXT-791$' "$X" | cut -d: -f1)"
L_STATE="$(grep -n '^STATE-LINE$' "$X" | cut -d: -f1)"
[ -n "$L_COMM" ] && [ -n "$L_STATE" ] && [ "$L_COMM" -lt "$L_STATE" ] || fail "ticket-state-bare puts state extra after the ticket"

setup_case ticket-state-at
rebase_plan
printf 'STATE-LINE\n' >"$CDIR/state-extra.md"
bash "$TKT_STATE" "$S" set extra "@$CDIR/state-extra.md" || fail "seed @ state extra"
run_plan verify
[ "$RC" -eq 0 ] || fail "ticket-state-at exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
X="$CDIR/run/switchyard-518-verifier-extra-r1.md"
grep -q '^STATE-LINE$' "$X" || fail "ticket-state-at reads the path after one @"
grep -qF "EXTRA=@@" "$T/stub.log" && fail "ticket-state-at never doubles the @"

# --- no comments: the body alone, and no comments heading ---
setup_case ticket-nocomments
rebase_plan
printf 'nocomments' >"$T/ghmode"
run_plan verify
printf 'ok' >"$T/ghmode"
[ "$RC" -eq 0 ] || fail "ticket-nocomments exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
X="$CDIR/run/switchyard-518-verifier-extra-r1.md"
grep -qx 'BODY-TEXT-791' "$X" || fail "ticket-nocomments keeps the body"
grep -q '## Ticket comments' "$X" && fail "ticket-nocomments omits the comments heading"

# --- a body with no trailing newline still ends its line before the caller extra ---
setup_case ticket-nonl
rebase_plan
printf 'CALLER-LINE' >"$CDIR/caller.md"
printf 'nonl' >"$T/ghmode"
run_plan verify --extra "$CDIR/caller.md"
printf 'ok' >"$T/ghmode"
[ "$RC" -eq 0 ] || fail "ticket-nonl exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
X="$CDIR/run/switchyard-518-verifier-extra-r1.md"
grep -qx '## Extra' "$X" || fail "ticket-nonl starts the extra heading on its own line"
grep -qx 'CALLER-LINE' "$X" || fail "ticket-nonl keeps the caller line whole"

# --- an unreadable caller extra exits 2 before any ticket read ---
setup_case ticket-bad-extra
rebase_plan
gh_before="$(grep -c '^gh|' "$T/gh.log" || true)"
run_plan verify --extra "$CDIR/nope.md"
[ "$RC" -eq 2 ] || fail "ticket-bad-extra exits 2 (rc=$RC)"
grep -q "cannot read extra file: $CDIR/nope.md" "$CDIR/stderr.txt" || fail "ticket-bad-extra names the file"
[ "$(grep -c '^gh|' "$T/gh.log" || true)" = "$gh_before" ] || fail "ticket-bad-extra reads no ticket"

# A ticket read that fails: exit 2 with the ticket message, no job, and only
# the verifier verdict metadata cleared.
# $1 is the case, $2 the gh mode, $3 (optional) the seeded verifier_round.
ticket_fail_case() {
  setup_case "$1"
  rebase_plan
  printf 'ok' >"$T/mode"
  [ -z "${3:-}" ] || bash "$TKT_STATE" "$S" set verifier_round "$3" || fail "$1 seed round"
  bash "$TKT_STATE" "$S" set job.verifier-r1 j-keep || fail "$1 seed job"
  bash "$TKT_STATE" "$S" set plan_verdict ok || fail "$1 seed verdict"
  bash "$TKT_STATE" "$S" set plan_verdict_base "$(cat "$CDIR/base")" || fail "$1 seed verdict base"
  grep -v -e '^plan_verdict=' -e '^plan_verdict_base=' -e '^plan_verdict_hash=' -e '^plan_verdict_at=' "$S" >"$CDIR/expected.state"
  printf '%s' "$2" >"$T/ghmode"
  jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
  run_plan verify
  printf 'ok' >"$T/ghmode"
  [ "$RC" -eq 2 ] || fail "$1 exits 2 (rc=$RC)"
  grep -q "tkt-plan: cannot read ticket text for switchyard#518" "$CDIR/stderr.txt" || fail "$1 names the ticket"
  [ "$(grep -c '^job|' "$T/stub.log" || true)" = "$jobs_before" ] || fail "$1 starts no job"
  grep -v -e '^plan_verdict=' -e '^plan_verdict_base=' -e '^plan_verdict_hash=' -e '^plan_verdict_at=' "$S" >"$CDIR/actual.state"
  cmp -s "$CDIR/actual.state" "$CDIR/expected.state" || fail "$1 clears only the verdict metadata"
  [ "$(bash "$TKT_STATE" "$S" get job.verifier-r1)" = "j-keep" ] || fail "$1 keeps the job slot"
}

ticket_fail_case ticket-fail fail
ticket_fail_case ticket-comments-fail comments-fail
ticket_fail_case ticket-fail-round fail 1

# A missing or whitespace-only ticket body is still passed through as a spec;
# the empty shape itself does not refuse the Verifier dispatch.
for ticket_case in ticket-empty-allowed ticket-blank-allowed; do
  setup_case "$ticket_case"
  rebase_plan
  if [ "$ticket_case" = ticket-empty-allowed ]; then printf 'empty' >"$T/ghmode"; else printf 'blank' >"$T/ghmode"; fi
  run_plan verify
  printf 'ok' >"$T/ghmode"
  [ "$RC" -eq 0 ] || fail "$ticket_case dispatches despite an empty-shaped body (rc=$RC): $(cat "$CDIR/stderr.txt")"
  grep -q '^job|slot=verifier' "$T/stub.log" || fail "$ticket_case starts the Verifier"
done

# --- the ticket is read only once a job is about to start ---
gh_count() { grep -c '^gh|' "$T/gh.log" || true; }

setup_case order-round-limit
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
gh_before="$(gh_count)"
run_plan verify
[ "$RC" -eq 1 ] || fail "order round-limit exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 log=*" "order round-limit"
grep -q "tkt-plan .* post" <<<"$OUT" || fail "order round-limit names the post command"
[ "$(gh_count)" = "$gh_before" ] || fail "ROUND-LIMIT reads no ticket"

setup_case order-confirmed
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm"
gh_before="$(gh_count)"
run_plan verify
[ "$RC" -eq 1 ] || fail "order confirmed exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 confirm=done log=*" "order confirmed"
grep -q "tkt-plan .* post" <<<"$OUT" || fail "confirm=done names the post command"
[ "$(gh_count)" = "$gh_before" ] || fail "confirm=done reads no ticket"

setup_case order-stale
gh_before="$(gh_count)"
run_plan verify
[ "$RC" -eq 1 ] || fail "order stale exits 1"
expect_verdict "TKT tkt-plan STALE n=1 base=* log=*" "order stale"
[ "$(gh_count)" = "$gh_before" ] || fail "STALE reads no ticket"

setup_case order-plan-check
rebase_plan
printf 'lines' >"$T/pcmode"
gh_before="$(gh_count)"
run_plan verify
printf 'ok' >"$T/pcmode"
[ "$RC" -eq 1 ] || fail "order plan-check exits 1"
expect_verdict "TKT tkt-plan PLAN-CHECK report_lines=2 log=*" "order plan-check"
[ "$(gh_count)" = "$gh_before" ] || fail "PLAN-CHECK reads no ticket"

# --- confirm passes the ticket text, then the state extra, in its run file ---
setup_case confirm-ticket
rebase_plan
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
printf 'ok' >"$T/mode"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "confirm-ticket exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
X="$CDIR/run/switchyard-518-confirm-extra.md"
grep -qF "EXTRA=@$X" "$T/stub.log" || fail "confirm passes the confirm extra file as EXTRA"
L_BODY="$(grep -n '^BODY-TEXT-791$' "$X" | cut -d: -f1)"
L_COMM="$(grep -n '^COMMENT-TEXT-791$' "$X" | cut -d: -f1)"
[ -n "$L_BODY" ] && [ -n "$L_COMM" ] && [ "$L_BODY" -lt "$L_COMM" ] || fail "confirm extra holds the body then the comments"

setup_case confirm-state-extra
rebase_plan
printf 'STATE-LINE\n' >"$CDIR/state-extra.md"
bash "$TKT_STATE" "$S" set extra "$CDIR/state-extra.md" || fail "seed confirm state extra"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "confirm-state-extra exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
X="$CDIR/run/switchyard-518-confirm-extra.md"
L_COMM="$(grep -n '^COMMENT-TEXT-791$' "$X" | cut -d: -f1)"
L_STATE="$(grep -n '^STATE-LINE$' "$X" | cut -d: -f1)"
[ -n "$L_COMM" ] && [ -n "$L_STATE" ] && [ "$L_COMM" -lt "$L_STATE" ] || fail "confirm puts the state extra after the ticket"

setup_case confirm-bad-extra
rebase_plan
bash "$TKT_STATE" "$S" set extra "$CDIR/nope.md" || fail "seed missing state extra"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
gh_before="$(gh_count)"
jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 2 ] || fail "confirm-bad-extra exits 2 (rc=$RC)"
grep -q "cannot read extra file: $CDIR/nope.md" "$CDIR/stderr.txt" || fail "confirm-bad-extra names the file"
[ "$(gh_count)" = "$gh_before" ] || fail "confirm-bad-extra reads no ticket"
[ "$(grep -c '^job|' "$T/stub.log" || true)" = "$jobs_before" ] || fail "confirm-bad-extra starts no job"

# A confirm whose ticket read fails: exit 2, no job, no state write.
# $1 is the case, $2 the gh mode.
confirm_fail_case() {
  setup_case "$1"
  rebase_plan
  printf 'ok' >"$T/mode"
  printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
  cp "$S" "$CDIR/before.state"
  printf '%s' "$2" >"$T/ghmode"
  jobs_before="$(grep -c '^job|' "$T/stub.log" || true)"
  run_plan confirm --edits "$CDIR/edits.md"
  printf 'ok' >"$T/ghmode"
  [ "$RC" -eq 2 ] || fail "$1 exits 2 (rc=$RC)"
  grep -q "tkt-plan: cannot read ticket text for switchyard#518" "$CDIR/stderr.txt" || fail "$1 names the ticket"
  [ "$(grep -c '^job|' "$T/stub.log" || true)" = "$jobs_before" ] || fail "$1 starts no job"
  cmp -s "$S" "$CDIR/before.state" || fail "$1 writes no state"
}

confirm_fail_case confirm-fail fail

# --- confirm also reads an empty-shaped issue body without treating its shape as a refusal ---
setup_case confirm-empty-body
rebase_plan
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
printf 'empty' >"$T/ghmode"
run_plan confirm --edits "$CDIR/edits.md"
printf 'ok' >"$T/ghmode"
[ "$RC" -eq 0 ] || fail "confirm-empty-body dispatches (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q '^job|slot=confirm' "$T/stub.log" || fail "confirm-empty-body starts confirm"

setup_case confirm-order
rebase_plan
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed confirm"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
gh_before="$(gh_count)"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "confirm-order exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT confirm=done log=*" "confirm-order"
grep -q "tkt-plan .* post" <<<"$OUT" || fail "confirm-order names the post command"
[ "$(gh_count)" = "$gh_before" ] || fail "a used confirm reads no ticket"

# --- real templates: the filled verify and confirm briefs carry the ticket text ---
cp "$SCRIPT_DIR/../skills/planning/briefs/verifier.md" "$T/home/.agents/skills/planning/briefs/verifier.md" || fail "copy the real verifier brief"
cp "$SCRIPT_DIR/../skills/planning/briefs/confirm.md" "$T/home/.agents/skills/planning/briefs/confirm.md" || fail "copy the real confirm brief"
setup_case real-brief
rebase_plan
printf 'pack\n' >"$CDIR/pack.md"
bash "$TKT_STATE" "$S" set pack "$CDIR/pack.md" || fail "seed pack"
printf 'ok' >"$T/mode"
TKT_BIN="$T/realbin" run_plan verify
VB="$CDIR/run/switchyard-518-verifier-r1-1.md"
[ -r "$VB" ] || fail "real verify fills the verifier brief"
grep -q 'BODY-TEXT-791' "$VB" && grep -q 'COMMENT-TEXT-791' "$VB" || fail "real verify brief carries the ticket text"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
TKT_BIN="$T/realbin" run_plan confirm --edits "$CDIR/edits.md"
CB="$CDIR/run/switchyard-518-confirm-1.md"
[ -r "$CB" ] || fail "real confirm fills the confirm brief"
grep -q 'BODY-TEXT-791' "$CB" && grep -q 'COMMENT-TEXT-791' "$CB" || fail "real confirm brief carries the ticket text"

# --- PLAN OK permits post, then a new plan path clears the recorded pair ---
setup_case verdict-ok-post-set
rebase_plan
base_now="$(cat "$CDIR/base")"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "PLAN OK verify exits 0"
expect_plan_verdict ok "$base_now" "PLAN OK verify"
run_plan post
[ "$RC" -eq 0 ] || fail "post after PLAN OK exits 0"
expect_verdict "TKT tkt-plan POSTED urls=* log=*" "post after PLAN OK"
printf 'Base: %s\n\n## Files\n\n- `f.txt`\n\n## Gate\n\n`true`\n' "$base_now" >"$CDIR/other.md"
run_plan set "$CDIR/other.md"
[ "$RC" -eq 0 ] || fail "set of a new plan path exits 0"
expect_plan_verdict skipped "$(cat "$CDIR/base")" "set of a new plan path skips the Verifier by default"
run_plan post
[ "$RC" -eq 0 ] || fail "post after new-path set exits 0"
expect_verdict "TKT tkt-plan POSTED urls=* log=*" "post after new-path set"

# --- editing the Base invalidates the accepted verdict text ---
setup_case verdict-stale-base
rebase_plan
base_now="$(cat "$CDIR/base")"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "stale-base setup verify exits 0"
expect_plan_verdict ok "$base_now" "stale-base setup"
{
  printf 'Base: %s\n' "$(git -C "$WT" rev-parse HEAD^)"
  tail -n +2 "$CDIR/plan.md"
} >"$CDIR/changed.md"
mv "$CDIR/changed.md" "$CDIR/plan.md"
run_plan post
[ "$RC" -eq 0 ] || fail "post after Base changes exits 0"
expect_verdict "TKT tkt-plan POSTED urls=* log=*" "edited plan Base does not lock post"

# --- verdict-ok-ancestor-unchanged: an unchanged Files path survives a descendant Base ---
setup_case verdict-ok-ancestor-unchanged
stored_base="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set plan_verdict ok || fail "ancestor-unchanged: seed ok verdict"
bash "$TKT_STATE" "$S" set plan_verdict_base "$stored_base" || fail "ancestor-unchanged: seed verdict base"
printf 'unrelated\n' >"$WT/other.txt"
git -C "$WT" add other.txt
git -C "$WT" -c user.email=t@t -c user.name=t commit -qm unrelated
current_base="$(git -C "$WT" rev-parse HEAD)"
set_plan_base "$current_base"
run_plan post
[ "$RC" -eq 0 ] || fail "ancestor-unchanged: descendant base with unchanged Files exits 0"
expect_verdict "TKT tkt-plan POSTED urls=* log=*" "ancestor-unchanged"

# --- every verify refusal after argument parsing, except ROUND-LIMIT, clears the previous verdict ---
seed_ok_verdict() {
  current_base="$(cat "$CDIR/base")"
  bash "$TKT_STATE" "$S" set plan_verdict ok || fail "seed verify verdict"
  bash "$TKT_STATE" "$S" set plan_verdict_base "$current_base" || fail "seed verify verdict base"
}
setup_case verdict-clear-check
rebase_plan
seed_ok_verdict
printf 'lines' >"$T/pcmode"
run_plan verify
[ "$RC" -eq 1 ] || fail "PLAN-CHECK verify exits 1"
expect_verdict "TKT tkt-plan PLAN-CHECK report_lines=2 log=*" "PLAN-CHECK clears verdict"
expect_plan_verdict "" "" "PLAN-CHECK clears pair"
printf 'ok' >"$T/pcmode"
setup_case verdict-clear-stale
seed_ok_verdict
run_plan verify
[ "$RC" -eq 1 ] || fail "STALE verify exits 1"
expect_verdict "TKT tkt-plan STALE n=1 base=* log=*" "STALE clears verdict"
expect_plan_verdict "" "" "STALE clears pair"
setup_case verdict-clear-ask
rebase_plan
seed_ok_verdict
printf 'ask' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "ASK verify exits 1"
expect_verdict "TKT tkt-plan ASK id=j1 log=*" "ASK clears verdict"
expect_plan_verdict "" "" "ASK clears pair"
printf 'ok' >"$T/mode"
setup_case verdict-clear-round
rebase_plan
seed_ok_verdict
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed round limit"
run_plan verify
[ "$RC" -eq 1 ] || fail "ROUND-LIMIT verify exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 log=*" "ROUND-LIMIT keeps verdict"
# ROUND-LIMIT is a budget refusal, not a judgment of the plan: it keeps the verdict (#1491).
expect_plan_verdict ok "$current_base" "ROUND-LIMIT keeps pair"
setup_case verdict-clear-model
rebase_plan
seed_ok_verdict
sed '/^model.verifier=/d' "$S" >"$CDIR/no-model.state"
S="$CDIR/no-model.state"
run_plan verify
[ "$RC" -eq 2 ] || fail "missing model verify exits 2"
expect_plan_verdict "" "" "missing model clears pair"
setup_case verdict-clear-ticket
rebase_plan
seed_ok_verdict
printf 'fail' >"$T/ghmode"
run_plan verify --model test-model
printf 'ok' >"$T/ghmode"
[ "$RC" -eq 2 ] || fail "ticket read failure verify exits 2"
expect_plan_verdict "" "" "ticket read failure clears pair"

# --- replan clears verdict state ---
setup_case verdict-replan
rebase_plan
seed_ok_verdict
run_plan replan
[ "$RC" -eq 0 ] || fail "replan with verdict exits 0"
expect_plan_verdict "" "" "replan clears verdict"

# --- an exempt drift verify still records the report verdict and current base ---
setup_case verdict-drift
rebase_plan
base_now="$(cat "$CDIR/base")"
old_base="$(git -C "$WT" rev-list --max-parents=0 HEAD)"
bash "$TKT_STATE" "$S" set verified_base "$old_base" || fail "seed older verified base"
printf 'Base: %s\n\n## Files\n\n- `f.txt`\n\n## Tasks\n\n- update `f.txt`\n\n## Gate\n\n`true`\n' "$base_now" >"$CDIR/plan.md"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "drift-exempt verify exits 0"
expect_plan_verdict ok "$base_now" "drift-exempt verify"

# --- confirm records the report verdict and keeps it on pre-report exits ---
setup_case verdict-confirm-lines
rebase_plan
base_now="$(cat "$CDIR/base")"
printf 'round 1, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
printf 'lines' >"$T/mode"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "confirm LINES exits 1"
expect_plan_verdict lines "$base_now" "confirm LINES"
expect_current_plan_verdict_hash "confirm LINES stores current plan hash"
setup_case verdict-confirm-ok
rebase_plan
base_now="$(cat "$CDIR/base")"
printf 'round 1, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
printf 'ok' >"$T/mode"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "confirm PLAN OK exits 0"
expect_plan_verdict ok "$base_now" "confirm PLAN OK"
expect_current_plan_verdict_hash "confirm PLAN OK stores current plan hash"
setup_case verdict-confirm-preserves
rebase_plan
base_now="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set plan_verdict lines || fail "seed confirm LINES verdict"
bash "$TKT_STATE" "$S" set plan_verdict_base "$base_now" || fail "seed confirm LINES base"
bash "$TKT_STATE" "$S" set confirmed_for 1 || fail "seed confirm limit"
printf 'round 1, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "limited confirm exits 1"
expect_verdict "TKT tkt-plan ROUND-LIMIT confirm=done log=*" "limited confirm keeps previous verdict"
expect_plan_verdict lines "$base_now" "limited confirm keeps pair"

# --- same-path default set clears an advisory LINES verdict ---
setup_case verdict-set-preserves
rebase_plan
base_now="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set plan_verdict lines || fail "seed same-path LINES verdict"
bash "$TKT_STATE" "$S" set plan_verdict_base "$base_now" || fail "seed same-path LINES base"
run_plan set "$CDIR/plan.md"
[ "$RC" -eq 0 ] || fail "same-path default set exits 0"
expect_plan_verdict skipped "$base_now" "same-path default set clears advisory LINES"
setup_case verdict-set-preserves-ok
rebase_plan
old_base="$(git -C "$WT" rev-parse HEAD^)"
bash "$TKT_STATE" "$S" set plan_verdict ok || fail "seed same-path OK verdict"
bash "$TKT_STATE" "$S" set plan_verdict_base "$old_base" || fail "seed same-path OK base"
run_plan set "$CDIR/plan.md" --no-verifier
[ "$RC" -eq 0 ] || fail "same-path set --no-verifier preserves OK"
expect_plan_verdict ok "$old_base" "same-path --no-verifier preserves OK pair"

# --- an accepted word with a mismatched base is advisory even with --no-verifier ---
setup_case verdict-stale-flag
rebase_plan
base_now="$(cat "$CDIR/base")"
bash "$TKT_STATE" "$S" set plan_verdict ok || fail "seed stale flag verdict"
bash "$TKT_STATE" "$S" set plan_verdict_base 0000000000000000000000000000000000000000 || fail "seed stale flag base"
run_plan post --no-verifier
[ "$RC" -eq 0 ] || fail "post --no-verifier with stale pair exits 0"
expect_verdict "TKT tkt-plan POSTED urls=* log=*" "post --no-verifier with stale pair"
expect_plan_verdict skipped "$base_now" "post --no-verifier refreshes stale advisory word"

# --- verify refuses a report without a fresh report verdict ---
setup_case verdict-clear-blocked
rebase_plan
seed_ok_verdict
printf 'blocked' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "BLOCKED verify exits 1"
expect_verdict "TKT tkt-plan BLOCKED id=j1 log=*" "BLOCKED clears verdict"
expect_plan_verdict "" "" "BLOCKED clears pair"
printf 'ok' >"$T/mode"

# --- set --no-verifier refreshes a stored skipped verdict at the current base ---
setup_case verdict-set-skipped-old-base
rebase_plan
base_now="$(cat "$CDIR/base")"
old_base="$(git -C "$WT" rev-parse HEAD^)"
bash "$TKT_STATE" "$S" set plan_verdict skipped || fail "seed old skipped verdict for set"
bash "$TKT_STATE" "$S" set plan_verdict_base "$old_base" || fail "seed old skipped base for set"
run_plan set "$CDIR/plan.md" --no-verifier
[ "$RC" -eq 0 ] || fail "set --no-verifier refreshes an old skipped verdict"
expect_plan_verdict skipped "$base_now" "set --no-verifier refreshes skipped"

# --- post refreshes an old skipped snapshot by default ---
setup_case verdict-post-skipped-old-base
rebase_plan
base_now="$(cat "$CDIR/base")"
old_base="$(git -C "$WT" rev-parse HEAD^)"
bash "$TKT_STATE" "$S" set plan_verdict skipped || fail "seed old skipped verdict for post"
bash "$TKT_STATE" "$S" set plan_verdict_base "$old_base" || fail "seed old skipped base for post"
run_plan post
[ "$RC" -eq 0 ] || fail "default post accepts old skipped verdict"
expect_verdict "TKT tkt-plan POSTED urls=* log=*" "default post accepts stale skipped"
expect_plan_verdict skipped "$base_now" "default post refreshes skipped"
run_plan post --no-verifier
[ "$RC" -eq 0 ] || fail "post --no-verifier accepts old skipped verdict"
expect_verdict "TKT tkt-plan POSTED urls=* log=*" "post --no-verifier accepts old skipped"
expect_plan_verdict skipped "$base_now" "post --no-verifier preserves refreshed skipped"

# --- a verify never overwrites an earlier Verifier report ---
# A Verifier report already on disk still reserves its name; SET no longer resets the count to make it look like round 1.
setup_case verify-no-overwrite
rebase_plan
seeded="$CDIR/run/switchyard-518-verifier-out-r1.md"
printf 'known verifier finding\n' >"$seeded"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "verify-no-overwrite exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(cat "$seeded")" = "known verifier finding" ] || fail "verify-no-overwrite leaves the seeded report unchanged"
grep -q "out=$CDIR/run/switchyard-518-verifier-out-r1-2.md|" "$T/stub.log" || fail "verify-no-overwrite writes verifier-out-r1-2.md"
[ "$(state_get last_report)" = "$CDIR/run/switchyard-518-verifier-out-r1-2.md" ] || fail "verify-no-overwrite records the new report as last_report"
expect_verdict "TKT tkt-plan PLAN-OK out=$CDIR/run/switchyard-518-verifier-out-r1-2.md log=*" "verify-no-overwrite"

# The next free suffix skips every report that exists.
setup_case verify-free-suffix
rebase_plan
printf 'first\n' >"$CDIR/run/switchyard-518-verifier-out-r1.md"
printf 'second\n' >"$CDIR/run/switchyard-518-verifier-out-r1-2.md"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "verify-free-suffix exits 0 (rc=$RC)"
[ "$(cat "$CDIR/run/switchyard-518-verifier-out-r1-2.md")" = "second" ] || fail "verify-free-suffix leaves the -2 report unchanged"
grep -q "out=$CDIR/run/switchyard-518-verifier-out-r1-3.md|" "$T/stub.log" || fail "verify-free-suffix writes verifier-out-r1-3.md"

# A confirm round never overwrites an earlier confirm report. Reach the confirm
# round as confirm-lines does: two LINES verifies, then confirm.
setup_case confirm-no-overwrite
rebase_plan
printf 'lines' >"$T/mode"
run_plan verify
run_plan verify
printf 'ok' >"$T/mode"
seeded="$CDIR/run/switchyard-518-confirm-out.md"
printf 'known confirm finding\n' >"$seeded"
printf 'round 2, line 1: add bin/x to Files\ndone: added\n' >"$CDIR/edits.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "confirm-no-overwrite exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(cat "$seeded")" = "known confirm finding" ] || fail "confirm-no-overwrite leaves the seeded report unchanged"
grep -q "out=$CDIR/run/switchyard-518-confirm-out-2.md|" "$T/stub.log" || fail "confirm-no-overwrite writes confirm-out-2.md"
[ "$(state_get last_report)" = "$CDIR/run/switchyard-518-confirm-out-2.md" ] || fail "confirm-no-overwrite records the new report as last_report"
expect_verdict "TKT tkt-plan PLAN-OK out=$CDIR/run/switchyard-518-confirm-out-2.md log=*" "confirm-no-overwrite"

# --- a verify reserves its report path before the job runs ---
# An empty file is a reservation another round holds: the round takes the next
# suffix and leaves the reservation alone.
setup_case verify-empty-reservation
rebase_plan
: >"$CDIR/run/switchyard-518-verifier-out-r1.md"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "verify-empty-reservation exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ -e "$CDIR/run/switchyard-518-verifier-out-r1.md" ] && [ ! -s "$CDIR/run/switchyard-518-verifier-out-r1.md" ] || fail "verify-empty-reservation leaves the reservation empty"
grep -q "out=$CDIR/run/switchyard-518-verifier-out-r1-2.md|" "$T/stub.log" || fail "verify-empty-reservation writes r1-2"
[ "$(state_get last_report)" = "$CDIR/run/switchyard-518-verifier-out-r1-2.md" ] || fail "verify-empty-reservation records r1-2"

# Controlled interleave: the job for round 1 holds r1, and a second verify on
# the same state runs before that job writes. The second must take r1-2, and
# the first must still write its own report to r1.
setup_case verify-interleave
rebase_plan
printf 'nested' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "verify-interleave outer exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
r1="$CDIR/run/switchyard-518-verifier-out-r1.md"
r2="$CDIR/run/switchyard-518-verifier-out-r1-2.md"
grep -qx 'outer' "$r1" || fail "verify-interleave keeps the outer report in r1"
grep -qx 'outer' "$r2" && fail "verify-interleave keeps the nested verify out of r1-2's outer text"
grep -q 'PLAN OK' "$r2" || fail "verify-interleave writes the nested report to r1-2"
[ "$(state_get last_report)" = "$r1" ] || fail "verify-interleave records the outer report as last_report"
printf 'ok' >"$T/mode"

# A job that exits 0 without writing its report is "wrote no report", not
# LINES report_lines=0, and leaves its reservation empty.
setup_case job-silent-no-report
rebase_plan
printf 'silent' >"$T/mode"
run_plan verify
[ "$RC" -eq 3 ] || fail "job-silent-no-report exits 3 (rc=$RC)"
grep -q 'wrote no report' "$CDIR/stderr.txt" || fail "job-silent-no-report says it wrote no report"
grep -q '^LINES' <<<"$OUT" && fail "job-silent-no-report is not LINES report_lines=0"
r1="$CDIR/run/switchyard-518-verifier-out-r1.md"
[ -e "$r1" ] && [ ! -s "$r1" ] || fail "job-silent-no-report leaves the reservation empty"
printf 'ok' >"$T/mode"

# A blocked job leaves its empty reservation, and the next round does not reuse it.
setup_case job-blocked-reservation
rebase_plan
printf 'blocked' >"$T/mode"
run_plan verify
case "$(first_line)" in *BLOCKED*) ;; *) fail "job-blocked-reservation verdict is BLOCKED: [$(first_line)]" ;; esac
r1="$CDIR/run/switchyard-518-verifier-out-r1.md"
[ -e "$r1" ] && [ ! -s "$r1" ] || fail "job-blocked-reservation leaves the reservation empty"
printf 'ok' >"$T/mode"
run_plan verify
[ "$RC" -eq 0 ] || fail "job-blocked-reservation retry exits 0 (rc=$RC)"
grep -q "out=$CDIR/run/switchyard-518-verifier-out-r1-2.md|" "$T/stub.log" || fail "job-blocked-reservation retry writes r1-2"

# --- one edited-plan re-confirm is free, the next one is refused ---
setup_case confirm-free-reconfirm
rebase_plan
prior_confirm="$CDIR/run/switchyard-518-confirm-out.md"
printf 'prior confirmation\n' >"$prior_confirm"
printf 'line 1 was edited\n' >"$CDIR/run/switchyard-518-confirm-edits-1.md"
printf 'line 1 was edited\n' >"$CDIR/edits.md"
touch -t 202001010000 "$prior_confirm"
touch -t 202101010000 "$CDIR/run/switchyard-518-confirm-edits-1.md"
touch -t 204001010000 "$CDIR/plan.md"
bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "seed prior confirm"
bash "$TKT_STATE" "$S" set last_report "$prior_confirm" || fail "seed prior report"
bash "$TKT_STATE" "$S" set last_confirm_report "$prior_confirm" || fail "seed last confirm report"
bash "$TKT_STATE" "$S" set verifier_round 2 || fail "seed confirm verifier round"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 0 ] || fail "free re-confirm exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(state_get confirm_reconfirm_used)" = "1" ] || fail "free re-confirm records that it was used"
printf 'line 2 was edited\n' >"$CDIR/run/switchyard-518-confirm-edits-2.md"
touch -t 203001010000 "$CDIR/run/switchyard-518-confirm-edits-2.md"
run_plan confirm --edits "$CDIR/edits.md"
[ "$RC" -eq 1 ] || fail "second re-confirm exits 1 (rc=$RC)"
expect_verdict "TKT tkt-plan ROUND-LIMIT confirm=done log=*" "second re-confirm"

# --- LINES and PLAN-CHECK name the line count, not a finding count (#1109) ---
# `n=` reads as a finding count; `report_lines=` says what the number is.
setup_case verdict-line-count
rebase_plan
printf 'lines' >"$T/mode"
run_plan verify
[ "$RC" -eq 1 ] || fail "verdict-line-count LINES exits 1"
expect_verdict "TKT tkt-plan LINES report_lines=3 out=* log=*" "verdict-line-count LINES names report_lines"
case "$(first_line)" in *" n="*) fail "verdict-line-count LINES carries no bare n=: [$(first_line)]";; esac
printf 'ok' >"$T/mode"

setup_case verdict-plan-check-line-count
rebase_plan
printf 'lines' >"$T/pcmode"
run_plan verify
printf 'ok' >"$T/pcmode"
[ "$RC" -eq 1 ] || fail "verdict-plan-check-line-count exits 1"
expect_verdict "TKT tkt-plan PLAN-CHECK report_lines=2 log=*" "verdict-plan-check-line-count names report_lines"
case "$(first_line)" in *" n="*) fail "verdict-plan-check-line-count carries no bare n=: [$(first_line)]";; esac
fi

if [ -z "${TKT_PLAN_TEST_ONLY:-}" ] || [ "$TKT_PLAN_TEST_ONLY" = unresolved-insertion ]; then
  # Inserting a task beside an unresolved-symbol fix is not an exempt repair.
  setup_case confirm-unresolved-insertion
  mkdir -p "$WT/src"
  wcommit "$WT" src/cited.rs $'pub fn available() {}\n'
  git -C "$WT" update-ref refs/remotes/origin/main HEAD
  B="$(git -C "$WT" rev-parse HEAD)"
  {
    printf 'Base: %s\n\n## Files\n\n- `src/cited.rs`\n\n## Tasks\n\n1. Preserve `src/cited.rs::absent`.\n\n## Gate\n\n`true`\n' "$B"
  } >"$CDIR/plan.md"
  bash "$TKT_STATE" "$S" set verifier_round 2 || fail "confirm-unresolved-insertion seed verifier round"
  bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "confirm-unresolved-insertion seed confirm round"
  printf 'real' >"$T/pcmode"
  run_plan verify
  [ "$RC" -eq 1 ] || fail "unresolved-symbol finding is recorded before the insertion test (rc=$RC)"
  expect_verdict "TKT tkt-plan PLAN-CHECK report_lines=* log=*" "confirm-unresolved-insertion unresolved baseline"
  awk '{ if ($0 == "1. Preserve `src/cited.rs::absent`.") { print "1. Preserve `src/cited.rs::available`."; print "2. Add an independent task."; } else print }' "$CDIR/plan.md" >"$CDIR/plan.tmp" && mv "$CDIR/plan.tmp" "$CDIR/plan.md"
  : >"$T/stub.log"
  run_plan verify
  [ "$RC" -eq 1 ] || fail "inserted task beside an unresolved fix reaches ROUND-LIMIT (rc=$RC): $(first_line)"
  expect_verdict "TKT tkt-plan ROUND-LIMIT round=2 confirm=done log=*" "confirm-unresolved-insertion is not unresolved-only"
  [ "$(grep -c '^job|slot=verifier-' "$T/stub.log" || true)" = 0 ] || fail "confirm-unresolved-insertion starts no free Verifier job"
  [ "$(state_get verifier_round)" = 2 ] || fail "confirm-unresolved-insertion preserves the exhausted count"
  : >"$T/stub.log"
fi

if [ -z "${TKT_PLAN_TEST_ONLY:-}" ] || [ "$TKT_PLAN_TEST_ONLY" = stale-recovery ]; then
  # A changed cited symbol with a plan-body edit gets a full drift review, not
  # the symbol-limited note reserved for an unchanged plan body.
  setup_case reanchor-body-edited
  mkdir -p "$WT/src"
  wcommit "$WT" src/lib.rs $'pub fn cited_one() {\n    let value = 1;\n}\npub fn cited_two() {\n    let value = 2;\n}\n'
  A="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" update-ref refs/remotes/origin/main "$A"
  {
    printf 'Base: %s\n\n## Files\n\n- `src/lib.rs`\n\n## Tasks\n\n1. Preserve `src/lib.rs::cited_one` and `src/lib.rs::cited_two`.\n\n## Gate\n\n`true`\n' "$A"
  } >"$CDIR/plan.md"
  printf 'real' >"$T/pcmode"
  printf 'ok' >"$T/mode"
  run_plan verify
  [ "$RC" -eq 0 ] || fail "reanchor-body-edited initial verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  bash "$TKT_STATE" "$S" set verifier_round 2 || fail "reanchor-body-edited seed exhausted Verifier count"
  bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "reanchor-body-edited seed confirm count"
  wcommit "$WT" src/lib.rs $'pub fn cited_one() {\n    let value = 1;\n}\npub fn cited_two() {\n    let value = 22;\n}\n'
  B="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" update-ref refs/remotes/origin/main "$B"
  awk '{ if ($0 == "1. Preserve `src/lib.rs::cited_one` and `src/lib.rs::cited_two`.") print "1. Carefully preserve `src/lib.rs::cited_one` and `src/lib.rs::cited_two`."; else print }' "$CDIR/plan.md" >"$CDIR/plan.tmp" && mv "$CDIR/plan.tmp" "$CDIR/plan.md"
  set_plan_base "$B"
  : >"$T/stub.log"
  run_plan verify
  [ "$RC" -eq 0 ] || fail "reanchor-body-edited dispatches a drift verify (rc=$RC): $(cat "$CDIR/stderr.txt")"
  expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "reanchor-body-edited"
  grep -q 'slot=verifier-r3-drift' "$T/stub.log" || fail "reanchor-body-edited uses a drift Verifier slot"
  reanchor_edited_extra="$CDIR/run/switchyard-518-verifier-extra-r3-drift.md"
  if grep -Fq 'Re-anchor review is limited to these cited symbols:' "$reanchor_edited_extra"; then fail "reanchor-body-edited does not limit review of an edited plan body"; fi
  if grep -Fq 'Re-anchor review is limited to these cited symbols:' <<<"$OUT"; then fail "reanchor-body-edited output does not limit review of an edited plan body"; fi

  # Task-path drift remains exempt for a cited plan whose body changed, so
  # mechanical re-anchor does not apply.
  setup_case reanchor-task-path-drift
  mkdir -p "$WT/src"
  wcommit "$WT" src/lib.rs $'pub fn cited() {\n    let value = 1;\n}\n'
  wcommit "$WT" task.txt "task source v1"
  A="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" update-ref refs/remotes/origin/main "$A"
  {
    printf 'Base: %s\n\n## Files\n\n- `src/lib.rs`\n- `task.txt`\n\n## Tasks\n\n1. Inspect `task.txt` and preserve `src/lib.rs::cited`.\n\n## Gate\n\n`true`\n' "$A"
  } >"$CDIR/plan.md"
  printf 'real' >"$T/pcmode"
  printf 'ok' >"$T/mode"
  run_plan verify
  [ "$RC" -eq 0 ] || fail "reanchor-task-path-drift initial verify exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  bash "$TKT_STATE" "$S" set verifier_round 2 || fail "reanchor-task-path-drift seed exhausted Verifier count"
  bash "$TKT_STATE" "$S" set confirmed_for 2 || fail "reanchor-task-path-drift seed confirm count"
  wcommit "$WT" task.txt "task source v2"
  B="$(git -C "$WT" rev-parse HEAD)"
  git -C "$WT" update-ref refs/remotes/origin/main "$B"
  awk '{ if ($0 == "1. Inspect `task.txt` and preserve `src/lib.rs::cited`.") print "1. Inspect `task.txt` carefully and preserve `src/lib.rs::cited`."; else print }' "$CDIR/plan.md" >"$CDIR/plan.tmp" && mv "$CDIR/plan.tmp" "$CDIR/plan.md"
  set_plan_base "$B"
  : >"$T/stub.log"
  run_plan verify
  [ "$RC" -eq 0 ] || fail "reanchor-task-path-drift exempt verify runs at the round limit (rc=$RC): $(first_line)"
  expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "reanchor-task-path-drift"
  grep -q 'slot=verifier-r3-drift' "$T/stub.log" || fail "reanchor-task-path-drift uses the drift slot"
  [ "$(state_get verifier_round)" = 2 ] || fail "reanchor-task-path-drift leaves the round budget unchanged"
  [ "$(state_get confirmed_for)" = 2 ] || fail "reanchor-task-path-drift preserves the confirm count"

  # A build stale-recovery verify exempts changed plan Files even when the
  # plan's resolved Task paths do not include the changed file.
  setup_case build-stale-recovery-drift
  wcommit "$WT" task.txt "task source"
  git -C "$WT" update-ref refs/remotes/origin/main HEAD
  A="$(git -C "$WT" rev-parse HEAD)"
  bash "$TKT_STATE" "$S" set verifier_round 2 || fail "build-stale-recovery-drift seed round"
  bash "$TKT_STATE" "$S" set verified_base "$A" || fail "build-stale-recovery-drift seed verified base"
  wcommit "$WT" f.txt v3
  git -C "$WT" update-ref refs/remotes/origin/main HEAD
  B="$(git -C "$WT" rev-parse HEAD)"
  {
    printf 'Base: %s\n' "$B"
    printf '\n## Files\n\n- `f.txt`\n- `task.txt`\n\n## Tasks\n\n1. Inspect `task.txt`.\n\n## Gate\n\n`true`\n'
  } >"$CDIR/plan.md"
  bash "$TKT_STATE" "$S" set build_stale_recovery_base "$B" || fail "build-stale-recovery-drift seed recovery Base"
  bash "$TKT_STATE" "$S" set build_stale_recovery_plan_hash "$(git -C "$WT" hash-object "$CDIR/plan.md")" || fail "build-stale-recovery-drift seed recovery plan hash"
  printf 'ok' >"$T/mode"
  run_plan verify
  [ "$RC" -eq 0 ] || fail "build-stale-recovery-drift exempt verify runs at the round limit (rc=$RC): $(first_line)"
  expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "build-stale-recovery-drift"
  grep -q 'slot=verifier-r3-drift' "$T/stub.log" || fail "build-stale-recovery-drift uses the drift slot"
  [ "$(state_get verifier_round)" = 2 ] || fail "build-stale-recovery-drift leaves the round budget unchanged"
  [ -z "$(state_get build_stale_recovery_base)" ] || fail "build-stale-recovery-drift clears the recovery Base"
  [ -z "$(state_get build_stale_recovery_plan_hash)" ] || fail "build-stale-recovery-drift clears the recovery plan hash"
  # Build stale recovery keeps the drift exemption for a plan with citations.
  setup_case build-stale-recovery-cited
  mkdir -p "$WT/src"
  wcommit "$WT" src/lib.rs $'pub fn cited() {\n    let value = 1;\n}\n'
  wcommit "$WT" task.txt "task source"
  git -C "$WT" update-ref refs/remotes/origin/main HEAD
  A="$(git -C "$WT" rev-parse HEAD)"
  bash "$TKT_STATE" "$S" set verifier_round 2 || fail "build-stale-recovery-cited seed round"
  bash "$TKT_STATE" "$S" set verified_base "$A" || fail "build-stale-recovery-cited seed verified base"
  wcommit "$WT" f.txt v3
  git -C "$WT" update-ref refs/remotes/origin/main HEAD
  B="$(git -C "$WT" rev-parse HEAD)"
  {
    printf 'Base: %s\n' "$B"
    printf '\n## Files\n\n- `f.txt`\n- `task.txt`\n- `src/lib.rs`\n\n## Tasks\n\n1. Inspect `task.txt`.\n\n## Rulings\nPreserve `src/lib.rs::cited`.\n\n## Gate\n\n`true`\n'
  } >"$CDIR/plan.md"
  bash "$TKT_STATE" "$S" set build_stale_recovery_base "$B" || fail "build-stale-recovery-cited seed recovery Base"
  bash "$TKT_STATE" "$S" set build_stale_recovery_plan_hash "$(git -C "$WT" hash-object "$CDIR/plan.md")" || fail "build-stale-recovery-cited seed recovery plan hash"
  printf 'ok' >"$T/mode"
  : >"$T/stub.log"
  run_plan verify
  [ "$RC" -eq 0 ] || fail "build-stale-recovery-cited exempt verify runs at the round limit (rc=$RC): $(first_line)"
  expect_verdict "TKT tkt-plan PLAN-OK out=* log=*" "build-stale-recovery-cited"
  grep -q 'slot=verifier-r3-drift' "$T/stub.log" || fail "build-stale-recovery-cited uses the drift slot"
  [ "$(state_get verifier_round)" = 2 ] || fail "build-stale-recovery-cited leaves the round budget unchanged"
  [ -z "$(state_get build_stale_recovery_base)" ] || fail "build-stale-recovery-cited clears the recovery Base"
  [ -z "$(state_get build_stale_recovery_plan_hash)" ] || fail "build-stale-recovery-cited clears the recovery plan hash"
fi

if [ -z "${TKT_PLAN_TEST_ONLY:-}" ] || [ "$TKT_PLAN_TEST_ONLY" = advisory-set ]; then
  # A needs-plan ticket may get one advisory Verifier pass, but no verdict is
  # required to set its plan.
  setup_case advisory-default-set
  rebase_plan
  base_now="$(cat "$CDIR/base")"
  run_plan set "$CDIR/plan.md"
  [ "$RC" -eq 0 ] || fail "default set without a Verifier exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  expect_plan_verdict skipped "$base_now" "default set without a Verifier"
  bash "$TKT_STATE" "$S" set plan_verdict lines || fail "seed advisory LINES before set"
  bash "$TKT_STATE" "$S" set plan_verdict_base "$base_now" || fail "seed advisory LINES base before set"
  run_plan set "$CDIR/plan.md"
  [ "$RC" -eq 0 ] || fail "default set accepts an advisory LINES verdict"
  expect_plan_verdict skipped "$base_now" "default set clears advisory LINES"
fi

if [ -z "${TKT_PLAN_TEST_ONLY:-}" ] || [ "$TKT_PLAN_TEST_ONLY" = advisory-missing-post ]; then
  setup_case advisory-missing-post
  rebase_plan
  run_plan post
  [ "$RC" -eq 0 ] || fail "post without a Verifier exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  expect_verdict "TKT tkt-plan POSTED urls=* log=*" "post without a Verifier"
fi

if [ -z "${TKT_PLAN_TEST_ONLY:-}" ] || [ "$TKT_PLAN_TEST_ONLY" = advisory-lines ]; then
  setup_case advisory-lines-post
  rebase_plan
  base_now="$(cat "$CDIR/base")"
  printf 'lines' >"$T/mode"
  run_plan verify
  [ "$RC" -eq 1 ] || fail "advisory Verifier LINES exits 1"
  expect_plan_verdict lines "$base_now" "advisory Verifier LINES"
  run_plan post
  [ "$RC" -eq 0 ] || fail "advisory LINES does not lock post (rc=$RC): $(cat "$CDIR/stderr.txt")"
  expect_verdict "TKT tkt-plan POSTED urls=* log=*" "advisory LINES does not lock post"
  expect_plan_verdict lines "$base_now" "advisory LINES does not lock lane dispatch"
fi

# --check reports the live verify precondition result and leaves state unchanged.
if [ -z "${TKT_PLAN_TEST_ONLY:-}" ] || [ "$TKT_PLAN_TEST_ONLY" = check ]; then
assert_plan_check_pair() {
  local label="$1" rc=0 check_rc=0 real_out check_out real_line check_line
  shift
  cp "$S" "$CDIR/check-before.state" || fail "$label copy baseline state"
  cp "$S" "$CDIR/real.state" || fail "$label copy real-run state"
  real_out="$(bash "$TKT" "$CDIR/real.state" "$@" 2>"$CDIR/real.stderr")" || rc=$?
  : >"$T/stub.log"
  check_out="$(bash "$TKT" "$S" "$@" --check 2>"$CDIR/check.stderr")" || check_rc=$?
  [ "$check_rc" = "$rc" ] || fail "$label check exit $check_rc differs from real exit $rc: $check_out"
  real_line="$(head -n 1 <<<"$real_out" | sed 's/ log=.*$//')"
  check_line="$(head -n 1 <<<"$check_out" | sed 's/ log=.*$//')"
  [ "$check_line" = "$real_line" ] || fail "$label check verdict [$check_line] differs from real [$real_line]"
  cmp -s "$CDIR/check-before.state" "$S" || fail "$label --check changed state bytes"
  ! grep -q '^job|' "$T/stub.log" || fail "$label --check started a job"
}

setup_case check-round-limit
rebase_plan
bash "$TKT_STATE" "$S" set verifier_round 2 >/dev/null || fail "seed plan check ROUND-LIMIT"
assert_plan_check_pair check-round-limit verify

setup_case check-stale
assert_plan_check_pair check-stale verify

setup_case check-plan-check
rebase_plan
printf 'lines' >"$T/pcmode"
assert_plan_check_pair check-plan-check verify

setup_case check-questions
rebase_plan
printf '\n## Open questions\n\n- Which acceptance rule applies?\n' >>"$CDIR/plan.md"
assert_plan_check_pair check-questions verify

setup_case check-success
rebase_plan
cp "$S" "$CDIR/check-before.state" || fail "save plan CHECK-OK baseline"
: >"$T/stub.log"
check_rc=0; out="$(bash "$TKT" "$S" verify --check 2>"$CDIR/check.stderr")" || check_rc=$?
[ "$check_rc" = 0 ] || fail "CHECK-OK plan exits $check_rc: $out $(cat "$CDIR/check.stderr")"
grep -Fq 'TKT tkt-plan CHECK-OK dispatch Verifier round 1' <<<"$out" || fail "CHECK-OK plan names its next step: $out"
cmp -s "$CDIR/check-before.state" "$S" || fail "CHECK-OK plan changed state bytes"
! grep -q '^job|' "$T/stub.log" || fail "CHECK-OK plan started a job"

setup_case check-flag-error
rebase_plan
cp "$S" "$CDIR/real.state" || fail "copy invalid-plan-flag real state"
real_rc=0; bash "$TKT" "$CDIR/real.state" verify --bad-flag >"$CDIR/real.out" 2>"$CDIR/real.stderr" || real_rc=$?
check_rc=0; bash "$TKT" "$S" verify --check --bad-flag >"$CDIR/check.out" 2>"$CDIR/check.stderr" || check_rc=$?
[ "$real_rc" = "$check_rc" ] || fail "invalid plan flag check exit differs from real"
cmp -s "$CDIR/real.stderr" "$CDIR/check.stderr" || fail "invalid plan flag check differs from real usage"
cmp -s "$CDIR/real.state" "$S" || fail "invalid plan flag check changed state"
fi

echo "tkt-plan: all cases passed"
