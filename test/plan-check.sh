#!/usr/bin/env bash
# Tests for bin/plan-check. Exits non-zero on the first failed case.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CHECK="$SCRIPT_DIR/../bin/plan-check"
# shellcheck source=../bin/lib/plan-tokens.sh
. "$SCRIPT_DIR/../bin/lib/plan-tokens.sh"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

# A slash-prefixed token after a Files entry is not expanded as a path.
token_calls=""
capture_expansion() { token_calls="$token_calls$1:$2"$'\n'; }
CUR_SEC=files
CUR_FILES_ENTRY=0
expand_token "/reload" capture_expansion
[ -z "$token_calls" ] || fail "slash command outside a Files entry path is ignored"
unset CUR_SEC CUR_FILES_ENTRY

T="$(mktemp -d "${TMPDIR:-/tmp}/test-plan-check.XXXXXX")"
trap 'rm -rf "$T"' EXIT

# Fixture repo: two commits. BASE1 has no src/later.rs; BASE2 (HEAD) has it.
R="$T/repo"
mkdir -p "$R/src" "$R/docs" "$R/crates/a" "$R/crates/b" "$R/cfg" "$R/xtask/tests/class_data" "$T/empty"
printf 'pub fn make_widget() {}\npub struct WidgetThing;\n' >"$R/src/lib.rs"
printf 'pub fn foo() {}\n' >"$R/foo.rs"
mkdir -p "$R/crates/tui/src"
printf 'pub fn tui_marker() {}\n' >"$R/crates/tui/src/marker.rs"
printf '# guide\n' >"$R/docs/guide.md"
printf 'license\n' >"$R/LICENSE"
printf 'a\n' >"$R/crates/a/x.rs"
printf 'b\n' >"$R/crates/b/x.rs"
printf 'x = 1\n' >"$R/cfg/unique.toml"
printf '{}\n' >"$R/xtask/tests/class_data/9v45-session-list.json"
git -C "$R" init -q
git -C "$R" add -A
git -C "$R" -c user.name=test -c user.email=test@example.com commit -q -m one
BASE1="$(git -C "$R" rev-parse HEAD)"
printf 'later\n' >"$R/src/later.rs"
printf 'make_widget();\nWidgetThing;\n' >"$R/src/caller.rs"
printf 'all:\n\t@true\n' >"$R/Makefile"
git -C "$R" add -A
git -C "$R" -c user.name=test -c user.email=test@example.com commit -q -m two
BASE2="$(git -C "$R" rev-parse HEAD)"

# mkplan NAME BODY: writes a plan whose Base is BASE2. The body starts on line 4.
mkplan() {
  printf '# Plan: #1 test\nBase: %s\n\n%b' "$BASE2" "$2" >"$T/$1.md"
  printf '%s' "$T/$1.md"
}

# run ARGS...: sets out (stdout) and code (exit status)
run() {
  out="$(bash "$CHECK" "$@" 2>"$T/err.txt")"
  code=$?
}

# expect_clean NAME PLAN: exit 0, nothing on stdout or stderr
expect_clean() {
  run "$2" --cwd "$R"
  [ "$code" = 0 ] || fail "$1: exits 0, got $code [$out]"
  [ -z "$out" ] || fail "$1: nothing on stdout, got [$out]"
  [ ! -s "$T/err.txt" ] || fail "$1: nothing on stderr"
}

# expect_task_warning_clean NAME PLAN: clean exit plus the advisory drift warning.
expect_task_warning_clean() {
  run "$2" --cwd "$R"
  [ "$code" = 0 ] || fail "$1: exits 0, got $code [$out]"
  [ -z "$out" ] || fail "$1: nothing on stdout, got [$out]"
  grep -Fq 'warning: no resolvable path in ## Tasks; drift exemption will use ## Files paths' "$T/err.txt" || fail "$1: warning names the Files fallback"
}

# expect_problems NAME PLAN WANT: exit 1, stdout is WANT (printf %b)
expect_problems() {
  run "$2" --cwd "$R"
  [ "$code" = 1 ] || fail "$1: exits 1, got $code"
  want="$(printf '%b' "$3")"
  [ "$out" = "$want" ] || fail "$1: got [$out], want [$want]"
}

# expect_code NAME CODE ARGS...: exit status only
expect_code() {
  name="$1"; want="$2"; shift 2
  run "$@"
  [ "$code" = "$want" ] || fail "$name: exits $want, got $code"
  [ -z "$out" ] || fail "$name: nothing on stdout"
}

# 1. a clean plan: resolved paths, a basename, symbols, a path in Rulings
clean="$(mkplan clean '## Files\n- `src/lib.rs`\n- `cfg/unique.toml`\n\n## Rulings\nKeep `docs/guide.md` and call `make_widget()` on `WidgetThing`.\n\n## Tasks\n1. Edit `src/lib.rs` and `unique.toml`.\n')"
expect_clean "clean plan" "$clean"

# Every path in a Files list entry is checked even when its top-level segment
# does not exist at the base. The line has three paths; the latter two must not
# inherit the first token's exemption from the top-level check only.
expect_problems "three-path Files entry checks every path" "$(mkplan three_files_paths '## Files\n- `src/lib.rs`, `ghost/support/mod.rs` and `ghost/y.rs` `/reload`: edit\n')" \
  'missing path: ghost/support/mod.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it: add (new) to the line if this PR creates it\nmissing path: ghost/y.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it: add (new) to the line if this PR creates it'

# Tasks with a command but no resolvable path warn without changing the exit status.
expect_task_warning_clean "unresolvable Tasks path warning" "$(mkplan no_task_path '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Sweep with `perl -pi -e '\''s/old/new/'\'' src/lib.rs`.\n')"

# Line-number citations are unstable; cite source symbols and doc headings instead.
expect_clean "symbol citation" "$(mkplan symbolcite '## Files\n- `src/lib.rs`\n\n## Rulings\n`src/lib.rs::make_widget()` and `src/lib.rs::WidgetThing`.\n')"
expect_problems "path line citation rejected" "$(mkplan linecite '## Files\n- `src/lib.rs`\n\n## Rulings\nSee `foo.rs:120`.\n')" \
  'line-number citation: foo.rs:120 (line 8): cite `path::symbol` or a doc heading'
expect_problems "prose line citation rejected" "$(mkplan prose_linecite '## Rulings\nThe parser is shown at line 120.\n')" \
  'line-number citation: line 120 (line 5): cite `path::symbol` or a doc heading'
expect_clean "deadline number is not a line citation" "$(mkplan deadline '## Rulings\nThe deadline 40 days from submission.\n')"
expect_problems "second path citation after a quoted panic is still rejected" "$(mkplan second_linecite '## Rulings\nThe original panic was "panic at a.rs:20"; review b.rs:30.\n')" \
  'line-number citation: b.rs:30 (line 5): cite `path::symbol` or a doc heading'
expect_problems "apostrophes in contractions do not quote citations" "$(mkplan apostrophe '## Rulings\nThe lane'\''s error at foo.rs:120 isn'\''t fixed.\n')" \
  'line-number citation: foo.rs:120 (line 5): cite `path::symbol` or a doc heading'
expect_clean "line citations inside fenced code are legal" "$(mkplan linecode '## Rulings\n```text\nSee foo.rs:120 and line 120.\n```\n')"
expect_clean "line citations inside tilde-fenced code are legal" "$(mkplan linetilde '## Rulings\n~~~text\nSee foo.rs:120 and line 120.\n~~~\n')"
expect_clean "line citations in quoted panic messages are legal" "$(mkplan linepanic '## Rulings\n> panic: foo.rs:120\n> error: line 120\n')"
expect_clean "inline quoted panic citation is legal" "$(mkplan inlinepanic '## Rulings\nThe exact message was "panic at line 120".\n')"
expect_problems "quoted error word does not shield a prose citation" "$(mkplan quotedword '## Rulings\nThe word "error" appears before `src/lib.rs:120`.\n')" \
  'line-number citation: src/lib.rs:120 (line 5): cite `path::symbol` or a doc heading'

# Unresolved symbols have a section separate from ordinary plan findings.
run "$(mkplan unresolved '## Rulings\nSee `src/lib.rs::NoSuch`.\n')" --cwd "$R"
[ "$code" = 1 ] || fail "unresolved symbol exits 1, got $code"
case "$out" in *"Unresolved symbols:"*"missing symbol: src/lib.rs::NoSuch"*) ;; *) fail "unresolved symbol has its own output section: [$out]" ;; esac
case "$out" in *"Findings:"*) fail "unresolved symbol is not mixed into findings: [$out]" ;; esac

expect_clean "two adjacent symbol citations" "$(mkplan citepairs '## Rulings\n`src/lib.rs::make_widget()` and `src/lib.rs::WidgetThing`.\n')"
printf 'changed working tree\n' >"$R/src/lib.rs"
expect_clean "citations read the base" "$(mkplan citebase '## Rulings\n`src/lib.rs::make_widget()`.\n')"
git -C "$R" checkout -q -- src/lib.rs

# Quoted doc sections must be actual headings, not just text in the file.
expect_clean "doc heading exists" "$(mkplan headingok '## Rulings\nSee `docs/guide.md`, "guide".\n')"
expect_problems "doc heading missing" "$(mkplan headingbad '## Rulings\nSee `docs/guide.md`, "Order".\n')" \
  'missing heading: docs/guide.md, "Order": correct the citation'

# Changed symbols expose sites outside Files as warnings, never errors.
run "$(mkplan sweep '## Files\n- `src/lib.rs::make_widget`\n\n## Tasks\nChange `WidgetThing` in `src/lib.rs`.\n')" --cwd "$R"
[ "$code" = 0 ] || fail "completeness warning exits 0, got $code"
[ -z "$out" ] || fail "completeness warning is not an error"
grep -Fq 'warning: make_widget occurs outside Files: src/caller.rs' "$T/err.txt" || fail "warning names call site"
grep -Fq 'warning: WidgetThing occurs outside Files: src/caller.rs' "$T/err.txt" || fail "warning names construction site"
run "$(mkplan fileentrysym '## Files\n- `src/lib.rs` `WidgetThing`\n')" --cwd "$R"
[ "$code" = 0 ] || fail "later symbol-shaped Files token exits 0, got $code [$out]"
[ -z "$out" ] || fail "later symbol-shaped Files token is not a missing path"
grep -Fq 'warning: WidgetThing occurs outside Files: src/caller.rs' "$T/err.txt" || fail "later Files symbol still feeds the symbol sweep"
expect_clean "Files cover suppresses warning" "$(mkplan sweeppass '## Files\n- `src/`\n\n## Tasks\nChange `WidgetThing` in `src/lib.rs`.\n')"
run "$(mkplan sweepfail '## Files\n- `src/lib.rs::make_widget`\n\n## Rulings\nSee `src/nope.rs`.\n')" --cwd "$R"
[ "$code" = 1 ] || fail "completeness warning preserves error exit"
grep -Fq 'warning: make_widget occurs outside Files: src/caller.rs' "$T/err.txt" || fail "warning accompanies error"

# 2. a missing path outside Files
expect_problems "missing path" "$(mkplan missing '## Rulings\nSee `src/nope.rs`.\n')" \
  'missing path: src/nope.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it'

# 3. a path on a line with the word new is exempt; a task line needs new too
expect_problems "symbol-shaped Files entry is missing" "$(mkplan filesym '## Files\n- `feed_row`\n')" 'missing path: feed_row (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it: add (new) to the line if this PR creates it'
expect_clean "LICENSE Files entry resolves" "$(mkplan license '## Files\n- `LICENSE`\n')"
expect_clean "Makefile Files entry resolves" "$(mkplan makefile '## Files\n- `Makefile`\n')"
make_absent="$T/make-absent.md"
printf '# Plan: #1 test\nBase: %s\n\n## Files\n- `Makefile`\n' "$BASE1" >"$make_absent"
expect_problems "missing Makefile Files entry" "$make_absent" 'missing path: Makefile (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it: add (new) to the line if this PR creates it'
expect_problems "new symbol-shaped Files entry needs a path" "$(mkplan newfeed '## Files\n- `feed_row` (new)\n')" 'new Files entry feed_row must contain a slash or dot and cannot start with ./: give the full path'
expect_problems "new Files entry rejects a dot-slash path" "$(mkplan newdot '## Files\n- `./feed_row.rs` (new)\n')" 'new Files entry ./feed_row.rs must contain a slash or dot and cannot start with ./: give the full path'
expect_clean "new root Files path with extension passes" "$(mkplan newroot '## Files\n- `bar.rs` (new)\n')"
expect_clean "new Files path with a base parent resolves" "$(mkplan newpath '## Files\n- `crates/tui/src/feed_row.rs` (new)\n')"
expect_problems "new Files path needs a parent on the base" "$(mkplan newparent '## Files\n- `crates/tui/src/nosuchdir/x.rs` (new)\n')" 'new Files entry crates/tui/src/nosuchdir/x.rs needs a parent directory on the base: give the full path, or, for a file in a new directory, mark it (new-confirmed)'
make_confirmed="$T/make-confirmed.md"
printf '# Plan: #1 test\nBase: %s\n\n## Files\n- `Makefile` (new-confirmed)\n' "$BASE1" >"$make_confirmed"
newcrate_confirmed="$(mkplan newcrateconfirmed '## Files\n- `crates/newcrate/src/lib.rs` (new-confirmed)\n')"
expect_clean "new-confirmed path under a new directory passes" "$newcrate_confirmed"
expect_problems "new-confirmed feed_row needs a path" "$(mkplan feedconfirmed '## Files\n- `feed_row` (new-confirmed)\n')" 'new Files entry feed_row must contain a slash or dot and cannot start with ./: give the full path'
expect_problems "new-confirmed Makefile needs a path" "$make_confirmed" 'new Files entry Makefile must contain a slash or dot and cannot start with ./: give the full path'
expect_problems "symbol-shaped Files table entry is missing" "$(mkplan tablefeed '## Files\n| `feed_row` | write |\n')" 'missing path: feed_row (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it: add (new) to the line if this PR creates it'
claim_remote="$T/file-claim.git"
git init --bare -q "$claim_remote"
git -C "$R" push -q "$claim_remote" "$BASE2:refs/heads/main"
mkdir -p "$T/stubbin"
cat >"$T/stubbin/gh" <<'STUB_EOF'
#!/usr/bin/env bash
[ "$1" = "pr" ] && [ "$2" = "list" ] && { printf '[]'; exit 0; }
exit 1
STUB_EOF
chmod +x "$T/stubbin/gh"
claim_out="$(PATH="$T/stubbin:$PATH" FILE_CLAIM_REMOTE="$claim_remote" bash "$SCRIPT_DIR/../bin/file-claim" claim --lane fiber-1243 --plan-file "$newcrate_confirmed" --repo test/repo --worktree test:plan-check 2>"$T/claim.err")"; claim_code=$?
[ "$claim_code" = 0 ] || fail "file-claim --plan-file accepts newcrate path, got $claim_code [$(cat "$T/claim.err")]"
case "$claim_out" in *"GRANT crates/newcrate/src/lib.rs new"*) ;; *) fail "file-claim --plan-file claims newcrate path: $claim_out" ;; esac
claim_blob="$(git --git-dir="$claim_remote" show refs/claims/live:claims)"
case "$claim_blob" in *$'crates/newcrate/src/lib.rs\tfiber-1243\tplan\t'*) ;; *) fail "claims ref contains newcrate path" ;; esac
expect_task_warning_clean "new exempts a Files path and its task line" "$(mkplan newok '## Files\n- `src/brand.rs` (New file)\n\n## Tasks\n1. Write new `src/brand.rs` with `WidgetThing`.\n')"

# 3b. new paths close to a base filename need confirmation; new-confirmed bypasses it
expect_problems "new path close to a base filename" "$(mkplan nearnew '## Files\n- `xtask/tests/class_data/9v45-sessions-list.json` (new)\n')" \
  'new path xtask/tests/class_data/9v45-sessions-list.json is close to existing xtask/tests/class_data/9v45-session-list.json: confirm new, or correct it'
expect_clean "new-confirmed path close to a base filename" "$(mkplan nearconfirmed '## Files\n- `xtask/tests/class_data/9v45-sessions-list.json` (new-confirmed)\n')"
expect_clean "new path without a close base filename" "$(mkplan farnew '## Files\n- `src/brand.rs` (new)\n')"
expect_problems "new path already exists at base" "$(mkplan existingnew '## Files\n- `src/lib.rs` (new)\n')" \
  'new path src/lib.rs already exists at base: drop the new mark'
expect_clean "backticked new does not mark an existing Files path" "$(mkplan backtickednew '## Files\n- `src/lib.rs`: set in `fn new`\n')"
expect_problems "bare new still marks an existing Files path" "$(mkplan bareexistingnew '## Files\n- `src/lib.rs`: set in `fn new` (new)\n')" \
  'new path src/lib.rs already exists at base: drop the new mark'
expect_problems "backticked delete does not exempt a missing Files path" "$(mkplan backtickeddelete '## Files\n- `src/nope.rs`: call `delete`\n')" \
  'missing path: src/nope.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it: add (new) to the line if this PR creates it'

# 3a. a new task path that is not in Files is still checked by check 2
expect_problems "new task path outside Files" "$(mkplan newout '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Create new `bin/brand-new-check`.\n')" \
  'outside Files: bin/brand-new-check (line 8): add it to Files, or mark the line (reads) if the task only reads it'

# 4. new as part of a longer word does not exempt
expect_problems "newer is not new" "$(mkplan newer '## Files\n- `src/nope.rs` (newer)\n')" \
  'missing path: src/nope.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it: add (new) to the line if this PR creates it'

# 5. an ambiguous suffix (two files end in /x.rs) resolves but stays out of the Files check
expect_task_warning_clean "ambiguous suffix is not outside Files" "$(mkplan ambig '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Edit `x.rs`.\n')"

# 6. a task path outside Files
expect_problems "task path outside Files" "$(mkplan outside '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Edit `docs/guide.md` and `src/lib.rs`.\n')" \
  'outside Files: docs/guide.md (line 8): add it to Files, or mark the line (reads) if the task only reads it'

# 7. the Red commit section is checked the same way
expect_problems "red commit outside Files" "$(mkplan red '## Files\n- `src/lib.rs`\n\n## Red commit\n`docs/guide.md`\n')" \
  'outside Files: docs/guide.md (line 8): add it to Files, or mark the line (reads) if the task only reads it'

# 8. the same token printed once, on its first line
expect_problems "problem printed once per path, plus line-citation finding" "$(mkplan once '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Edit `docs/guide.md:3`.\n2. Edit `docs/guide.md`.\n')" \
  'outside Files: docs/guide.md (line 8): add it to Files, or mark the line (reads) if the task only reads it\nline-number citation: docs/guide.md:3 (line 8): cite `path::symbol` or a doc heading'

# 9. fenced blocks and the Gate section are skipped
expect_clean "fence and Gate skipped" "$(mkplan skip '## Files\n- `src/lib.rs`\n\n## Rulings\n```\nsee `src/gone.rs` and `src/gone2.rs`\n```\n\n## Gate\n`src/gone.rs`\n')"

# 10. prose symbols are never checked: backticked tokens outside Files pass
expect_clean "symbols in prose pass" "$(mkplan syms '## Rulings\nCall `NoSuchThing()` and `Frob_Thing`.\nAdd `Brand_New` (new).\nUse `make_widget()` and `make_widget()` again.\n')"

# 10a. the `example` word means nothing to the tools (see #443): prose lines
# are clean either way, and an example line with a missing path still reports it
expect_clean "example prose lines pass" "$(mkplan exampleok '## Rulings\nAn example `c_history` value.\n')"
expect_clean "unmarked symbol passes" "$(mkplan exampleno '## Rulings\nThe `c_history` value.\n')"
expect_problems "example does not exempt a missing path" "$(mkplan examplepath '## Rulings\nAn example `src/nope.rs`.\n')" \
  'missing path: src/nope.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it'

# 11. a plain lowercase word or a prose token is not a symbol or a path
expect_clean "plain words are not checked" "$(mkplan words '## Rulings\nUse `cargo`, `run` and `bash test/run` as written.\n')"

# 11a. skip rule: placeholders, globs, spaces, bare extensions and `/`, `.`, `..` are not checked
expect_clean "skipped tokens" "$(mkplan skiptok '## Rulings\n`providers/<name>.lua` `tests/*.json` `a b/x.rs` `.lua` `/` `.` `..` `../x`\n')"

# 11b. suffix rule: a path matching nothing is reported only under a top-level entry
expect_problems "suffix: top-level zero match is missing" "$(mkplan topzero '## Rulings\nSee `docs/nope.md` and `providers/acme.json`.\n')" \
  'missing path: docs/nope.md (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it'
expect_clean "suffix: non-top-level zero match is skipped" "$(mkplan fixture '## Rulings\nSee `providers/acme.json`.\n')"
expect_clean "suffix: a Files suffix resolves for a task" "$(mkplan suffixok '## Files\n- `unique.toml`\n\n## Tasks\n1. Edit `cfg/unique.toml`.\n')"

# 11c. brace rule: one group expands per alternative; two groups are skipped
expect_problems "braces: each alternative checked" "$(mkplan braces '## Files\n- `src/{lib,later}.rs`\n\n## Rulings\nSee `src/{nope,lib}.rs` and `{a,b}/{c,d}.rs`.\n')" \
  'missing path: src/nope.rs (line 8): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it'
expect_problems "braces: an alternative outside Files" "$(mkplan bouts '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Edit `src/{lib,later}.rs`.\n')" \
  'outside Files: src/later.rs (line 8): add it to Files, or mark the line (reads) if the task only reads it'

# 11d. path::symbol checks both halves.
expect_clean "path::symbol exists" "$(mkplan splitok '## Rulings\n`src/lib.rs::make_widget`.\n')"
expect_problems "path::symbol missing" "$(mkplan split1 '## Rulings\n`src/lib.rs::NoSuch`.\n')" \
  'Unresolved symbols:\nmissing symbol: src/lib.rs::NoSuch does not contain NoSuch (plan line 5): correct the citation (the symbol must appear somewhere in src/lib.rs at the base)'
# A qualified path is checked one segment at a time: Rust writes
# `impl Type { fn method`, never `Type::method`.
expect_clean "path::Type::method with both segments" "$(mkplan qualok '## Rulings\n`src/lib.rs::WidgetThing::make_widget()`.\n')"
expect_problems "path::Type::method with the method absent" "$(mkplan qualbad '## Rulings\n`src/lib.rs::WidgetThing::no_such()`.\n')" \
  'Unresolved symbols:\nmissing symbol: src/lib.rs::WidgetThing::no_such() does not contain no_such (plan line 5): correct the citation (a qualified path such as Type::method is checked one segment at a time; each segment must appear somewhere in src/lib.rs at the base)'
expect_problems "bare path::method is unchanged" "$(mkplan barebad '## Rulings\n`src/lib.rs::no_such()`.\n')" \
  'Unresolved symbols:\nmissing symbol: src/lib.rs::no_such() does not contain no_such() (plan line 5): correct the citation (the symbol must appear somewhere in src/lib.rs at the base)'
expect_problems "path::symbol: missing path" "$(mkplan split2 '## Rulings\n`src/nope.rs::make_widget`.\n')" \
  'missing path: src/nope.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it'

# 11e. directory rule: a directory resolves by its trailing slash; Files covers it by prefix
expect_clean "directory covered by a Files path" "$(mkplan dirok '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Edit `src/`.\n')"
expect_problems "directory not covered by Files" "$(mkplan dirout '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Edit `src/` and `docs/`.\n')" \
  'outside Files: docs/ (line 8): add it to Files, or mark the line (reads) if the task only reads it'

# 11f. symbol rule: prose symbols are never checked, in any section
expect_task_warning_clean "symbols in Tasks are not checked" "$(mkplan tasksym '## Tasks\n1. Add `NoSuchThing()`.\n')"
expect_clean "symbols in Red commit are not checked" "$(mkplan redsym '## Red commit\n`Frob_Thing`\n')"
expect_clean "new line exempts a symbol in a backticked token" "$(mkplan newsym '## Rulings\nAdd new `src/x.rs::Brand_New`.\nCall `Brand_New`.\n')"

# 11g. read mark: a task path on a line with reads/read-only/fixture stays out of check 2, but must still resolve
expect_clean "reads mark exempts task paths from Files" "$(mkplan readsok '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Reads `docs/guide.md` for context.\n2. Uses `cfg/unique.toml` (READ-ONLY).\n3. Loads `src/lib.rs` as fixture.\n')"
expect_problems "read mark does not exempt a missing path" "$(mkplan readmissing '## Tasks\n1. Reads `src/nope.rs` for context.\n')" \
  'missing path: src/nope.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it'

# 11h. removed mark: like new, exempts missing paths; check 2 still applies
expect_clean "removed words exempt missing paths" "$(mkplan removedpaths '## Rulings\nRemoved `src/a.rs`.\nRemove `src/b.rs`.\nDeleted `src/c.rs`.\nDelete `src/d.rs`.\n')"
expect_problems "removed task path outside Files" "$(mkplan removedout '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Removed `src/brand.rs`.\n')" \
  'outside Files: src/brand.rs (line 8): add it to Files, or mark the line (reads) if the task only reads it'

# 11i. problem lines name the fix they accept
expect_problems "problem lines name the fix" "$(mkplan fixes '## Files\n- `src/lib.rs`\n\n## Rulings\nSee `src/nope.rs`.\nCall `Frob_Thing`.\n\n## Tasks\n1. Edit `docs/guide.md`.\n')" \
  'missing path: src/nope.rs (line 8): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it\noutside Files: docs/guide.md (line 12): add it to Files, or mark the line (reads) if the task only reads it'

# 10b. prose holds a camelCase token and a test name; a Files path still fails
expect_clean "camelCase and test names in prose pass" "$(mkplan prose101 '## Files\n- `src/lib.rs`\n\n## Rulings\nCall `parseHeader` with `test_handles_empty_files` on `Shape::Round`.\n')"
expect_problems "a bad path in Files still fails" "$(mkplan prose10b '## Files\n- `src/lib.rs`\n- `src/nope.rs`\n\n## Rulings\nCall `parseHeader` with `test_handles_empty_files` on `Shape::Round`.\n')" \
  'missing path: src/nope.rs (line 6): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it: add (new) to the line if this PR creates it'

# 11j. numbered file citations are rejected in prose, including comma lists.
expect_problems "comma list citation is rejected" "$(mkplan linelist '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Edit `src/lib.rs:1,2`.\n')" \
  'line-number citation: src/lib.rs:1,2 (line 8): cite `path::symbol` or a doc heading'
expect_problems "mixed range and number citation is rejected" "$(mkplan linemix '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Edit `src/lib.rs:1-2,5`.\n')" \
  'line-number citation: src/lib.rs:1-2,5 (line 8): cite `path::symbol` or a doc heading'
expect_problems "comma list citation on a missing path reports both findings" "$(mkplan linemissing '## Rulings\nSee `src/nope.rs:1,2`.\n')" \
  'missing path: src/nope.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it\nline-number citation: src/nope.rs:1,2 (line 5): cite `path::symbol` or a doc heading'

# 11k. Files directory and glob entries cover task paths (see #462)
expect_clean "Files directory covers a task path under it" "$(mkplan dircover '## Files\n- `src/`\n\n## Tasks\n1. Edit `src/lib.rs`.\n')"
expect_problems "Files directory does not cover a path outside it" "$(mkplan diroutside '## Files\n- `src/`\n\n## Tasks\n1. Edit `docs/guide.md`.\n')" \
  'outside Files: docs/guide.md (line 8): add it to Files, or mark the line (reads) if the task only reads it'
expect_clean "Files glob covers a matching task path" "$(mkplan globcover '## Files\n- `src/*.rs`\n\n## Tasks\n1. Edit `src/lib.rs`.\n')"
expect_problems "Files glob does not cover a non-matching path" "$(mkplan globoutside '## Files\n- `src/*.rs`\n\n## Tasks\n1. Edit `docs/guide.md`.\n')" \
  'outside Files: docs/guide.md (line 8): add it to Files, or mark the line (reads) if the task only reads it'

# 12. --base overrides the Base line: src/later.rs is absent at BASE1
later="$(mkplan later '## Files\n- `src/later.rs`\n')"
expect_clean "Base line resolves src/later.rs" "$later"
run "$later" --base "$BASE1" --cwd "$R"
[ "$code" = 1 ] || fail "--base BASE1 exits 1, got $code"
[ "$out" = 'missing path: src/later.rs (line 5): does not exist on the base; correct the path, or mark the line (new) if the plan creates it, or (removed) if it deletes it: add (new) to the line if this PR creates it' ] || fail "--base BASE1: got [$out]"

# 12a. each problem names the mark it needs: (new) for a missing path, (reads) for an outside Files task path
run "$(mkplan marknew_ '## Rulings\nSee `src/nope.rs`.\n')" --cwd "$R"
case "$out" in *"missing path: src/nope.rs"*"(new)"*) ;; *) fail "missing path names (new): got [$out]" ;; esac
run "$(mkplan markreads_ '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Edit `docs/guide.md`.\n')" --cwd "$R"
case "$out" in *"(reads)"*) ;; *) fail "outside Files names (reads): got [$out]" ;; esac

# 13. --cwd defaults to the current directory
out="$(cd "$R" && bash "$CHECK" "$clean")" || fail "default cwd exits 0"
[ -z "$out" ] || fail "default cwd prints nothing"

# 13b. without --cwd, a plan file inside a checkout uses that checkout,
# even when run from a directory that is not a git checkout (issue #1083)
cp "$clean" "$R/plan-in-repo.md"
out="$(cd "$T/empty" && bash "$CHECK" "$R/plan-in-repo.md" 2>"$T/err-13b.txt")"; code=$?
[ "$code" = 0 ] || fail "plan in a checkout without --cwd exits 0, got $code [$out]"
[ -z "$out" ] || fail "plan in a checkout without --cwd prints nothing"
[ ! -s "$T/err-13b.txt" ] || fail "plan in a checkout without --cwd: nothing on stderr"
# a plan file outside any checkout still fails naming --cwd
printf '# Plan: #1 test\nBase: %s\n\n## Files\n- `src/lib.rs`\n' "$BASE2" >"$T/empty-plan.md"
out="$(cd "$T/empty" && bash "$CHECK" "$T/empty-plan.md" 2>"$T/err-13c.txt")"; code=$?
[ "$code" = 2 ] || fail "plan outside a checkout exits 2, got $code"
grep -q -- "--cwd" "$T/err-13c.txt" || fail "plan outside a checkout names --cwd"
grep -Fq 'is not a git repository; pass --cwd <worktree>' "$T/err-13c.txt" || fail "plan outside a checkout identifies the missing --cwd"

# 14. exit 2: bad usage, unreadable plan, no Base line, bad REV, not a repo
expect_code "no args" 2
expect_code "-h" 2 -h
expect_code "--help" 2 --help
expect_code "two plan files" 2 "$clean" "$clean"
expect_code "--base without a value" 2 "$clean" --base
expect_code "unknown option" 2 "$clean" --bogus
expect_code "missing plan file" 2 "$T/does-not-exist.md" --cwd "$R"
noline="$T/noline.md"
printf '# Plan\n\n## Files\n- `src/lib.rs`\n' >"$noline"
expect_code "no Base line and no --base" 2 "$noline" --cwd "$R"
backtick="$T/backtick.md"
printf '# Plan: #1 test\nBase: `%s`\n\n## Files\n- `src/later.rs`\n' "$BASE2" >"$backtick"
expect_clean "backticked Base line resolves src/later.rs" "$backtick"
expect_code "--base is not a commit" 2 "$clean" --base nosuchrev --cwd "$R"
grep -q -- "--cwd DIR" "$T/err.txt" || fail "--base is not a commit: stderr names --cwd DIR"
expect_code "--cwd is not a repo" 2 "$clean" --cwd "$T/empty"

# 15. the shared lib is sourced from beside the script: a relative-path run
# from the repo root exits 0, and a copy with no lib/ beside it exits 2.
out="$(cd "$SCRIPT_DIR/.." && bash bin/plan-check "$clean" --cwd "$R" 2>"$T/err.txt")"; code=$?
[ "$code" = 0 ] || fail "relative path exits 0, got $code [$out]"
[ -z "$out" ] || fail "relative path prints nothing"
[ ! -s "$T/err.txt" ] || fail "relative path: nothing on stderr"
mkdir -p "$T/nolib"
cp "$SCRIPT_DIR/../bin/plan-check" "$T/nolib/plan-check"
out="$(bash "$T/nolib/plan-check" "$clean" --cwd "$R" 2>"$T/err.txt")"; code=$?
[ "$code" = 2 ] || fail "missing lib exits 2, got $code"
[ -z "$out" ] || fail "missing lib: nothing on stdout"
grep -q "lib/plan-tokens.sh" "$T/err.txt" || fail "missing lib: stderr names lib/plan-tokens.sh"

# 16. Outcome: measurement and Outcome: pr pass; any other value fails
printf '# Plan: #1 test\nBase: %s\nOutcome: measurement\n\n## Files\n- `src/lib.rs`\n' "$BASE2" >"$T/outcome-measure.md"
expect_clean "Outcome measurement passes" "$T/outcome-measure.md"
printf '# Plan: #1 test\nBase: %s\nOutcome: pr\n\n## Files\n- `src/lib.rs`\n' "$BASE2" >"$T/outcome-pr.md"
expect_clean "Outcome pr passes" "$T/outcome-pr.md"
printf '# Plan: #1 test\nBase: %s\nOutcome: other\n\n## Files\n- `src/lib.rs`\n' "$BASE2" >"$T/outcome-other.md"
expect_problems "Outcome other fails" "$T/outcome-other.md" \
  'bad Outcome: other (line 3): write Outcome: pr or Outcome: measurement'
printf '# Plan: #1 test\nBase: %s\nOutcome: \n\n## Files\n- `src/lib.rs`\n' "$BASE2" >"$T/outcome-blank.md"
expect_problems "blank Outcome fails" "$T/outcome-blank.md" \
  'bad Outcome:  (line 3): write Outcome: pr or Outcome: measurement'
printf '# Plan: #1 test\nBase: %s\nOutcome:\n\n## Files\n- `src/lib.rs`\n' "$BASE2" >"$T/outcome-bare.md"
expect_problems "bare Outcome fails" "$T/outcome-bare.md" \
  'bad Outcome:  (line 3): write Outcome: pr or Outcome: measurement'

# Task gates cannot rerun the full plan gate or the project's full check script.
expect_problems "task gate repeats the full gate after an env prefix" \
  "$(mkplan task_gate_equal '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `bash test/run`\n\n## Gate\n`CARGO_BUILD_JOBS=3 bash test/run`\n')" \
  'task 1 (line 9): repeats plan Gate command after environment assignments are removed: bash test/run'
expect_problems "task gate runs full check without configured narrowing" \
  "$(mkplan task_gate_full '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `bash test/run --verbose`\n\n## Gate\n`CARGO_BUILD_JOBS=3 bash test/run`\n')" \
  'task 1 (line 9): runs the project\x27s full check script without a configured narrowing argument: bash test/run --verbose'
expect_clean "task gate uses configured --since narrowing" \
  "$(mkplan task_gate_since '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `bash test/run --since abc`\n\n## Gate\n`CARGO_BUILD_JOBS=3 bash test/run`\n')"
expect_clean "task gate uses configured --rules-by-path narrowing" \
  "$(mkplan task_gate_rules '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `bash test/run --rules-by-path src/lib.rs`\n\n## Gate\n`CARGO_BUILD_JOBS=3 bash test/run`\n')"
expect_clean "task gate uses --since=REV narrowing" \
  "$(mkplan task_gate_since_eq '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `bash test/run --since=abc`\n\n## Gate\n`bash test/run`\n')"
expect_problems "task gate runs a path-named check script with prose after it" \
  "$(mkplan task_gate_path '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `scripts/check --quick` (the fast mode).\n\n## Gate\n`CARGO_BUILD_JOBS=3 scripts/check`\n')" \
  'task 1 (line 9): runs the project\x27s full check script without a configured narrowing argument: scripts/check --quick'
expect_clean "task gate sharing a tool with a tool-only Gate is not a full-script run" \
  "$(mkplan task_gate_tool '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `cargo nextest run -p main --test foo`\n\n## Gate\n`cargo fmt --check && cargo nextest run -p main`\n')"
expect_problems "chained task gate: an unnarrowed segment after a narrowed one is refused" \
  "$(mkplan task_gate_chain '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `bash test/run --since abc && FOO=1 bash test/run`\n\n## Gate\n`CARGO_BUILD_JOBS=3 bash test/run`\n')" \
  'task 1 (line 9): runs the project\x27s full check script without a configured narrowing argument: bash test/run'
expect_clean "chained task gate: every segment narrowed or another command" \
  "$(mkplan task_gate_chain_ok '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `bash test/run --since abc; bash test/plan-check.sh | tail -1`\n\n## Gate\n`bash test/run`\n')"
expect_problems "subshell-wrapped task gate is refused" \
  "$(mkplan task_gate_paren '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `(bash test/run)`\n\n## Gate\n`bash test/run`\n')" \
  'task 1 (line 9): runs the project\x27s full check script without a configured narrowing argument: bash test/run'
expect_problems "brace-group task gate is refused" \
  "$(mkplan task_gate_brace '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `{ bash test/run; }`\n\n## Gate\n`bash test/run`\n')" \
  'task 1 (line 9): runs the project\x27s full check script without a configured narrowing argument: bash test/run'

# A literal /tmp path in a gate or a fenced script is refused (#2339).
expect_problems "Gate with a literal /tmp path is refused" \
  "$(mkplan tmp_gate '## Files\n- `src/lib.rs`\n\n## Gate\n`bash test/run --out /tmp/x`\n')" \
  'Gate (line 8): names a literal /tmp path; use $TMPDIR instead: `bash test/run --out /tmp/x`'
expect_problems "task gate with a literal /tmp path is refused" \
  "$(mkplan tmp_task '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Add a test in `src/lib.rs`.\n   Gate: `cd /tmp && bash test/one.sh`\n\n## Gate\n`bash test/run`\n')" \
  'task 1 (line 9): gate names a literal /tmp path; use $TMPDIR instead: cd /tmp && bash test/one.sh'
expect_problems "fenced script with a literal /tmp path is refused" \
  "$(mkplan tmp_script '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Sweep `src/lib.rs`:\n```bash\nmkdir -p /tmp/sweep\n```\n')" \
  'script (line 10): names a literal /tmp path; use $TMPDIR instead: mkdir -p /tmp/sweep'
expect_problems "a Fix gate with a literal /tmp path is refused" \
  "$(mkplan tmp_fixgate '## Files\n- `src/lib.rs`\n\n## Fix gate\n`bash test/run --out /tmp/x`\n')" \
  'Fix gate (line 8): names a literal /tmp path; use $TMPDIR instead: `bash test/run --out /tmp/x`'
expect_problems "a /tmp fallback in a TMPDIR expansion is refused" \
  "$(mkplan tmp_fallback '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Sweep `src/lib.rs`:\n```bash\nmkdir -p ${TMPDIR:-/tmp}/y\n```\n')" \
  'script (line 10): names a literal /tmp path; use $TMPDIR instead: mkdir -p ${TMPDIR:-/tmp}/y'
expect_clean "TMPDIR expansions pass in gates and scripts" \
  "$(mkplan tmp_var '## Files\n- `src/lib.rs`\n\n## Tasks\n1. Sweep `src/lib.rs`.\n   Gate: `bash test/run --since abc --out ${TMPDIR}/x`\n```sh\nmkdir -p \"$TMPDIR/sweep\" /srv/lanes/tmp /tmpfoo\n```\n\n## Gate\n`bash test/run --out $TMPDIR/x`\n')"
expect_clean "/tmp in prose and a text fence passes" \
  "$(mkplan tmp_prose '## Files\n- `src/lib.rs`\n\n## Rulings\nThe box mounts /tmp as a tmpfs.\n```text\nDisk quota exceeded under /tmp/x\n```\n')"

echo "plan-check: all cases passed"
