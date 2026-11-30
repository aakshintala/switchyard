#!/usr/bin/env bash
# Tests for bin/brief-lint. Exits non-zero on the first failed case.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LINT="$SCRIPT_DIR/../bin/brief-lint"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-brief-lint.XXXXXX")"
trap 'rm -rf "$T"' EXIT

cat >"$T/clean.md" <<'EOF'
plain text
Never use --no-verify.
don't write core.hooksPath.
Do not set HUSKY=0.
You may not set GIT_CONFIG_KEY_0.
You MUST NOT run git commit -n.
Forbid git commit -n.
git push -n --dry-run
EOF
out="$("$LINT" "$T/clean.md" 2>"$T/clean-err.txt")"; rc=$?
[ "$rc" = 0 ] || fail "clean brief exits 0 (got $rc: $(cat "$T/clean-err.txt"))"
[ -z "$out" ] || fail "clean brief prints nothing: [$out]"
[ ! -s "$T/clean-err.txt" ] || fail "clean brief is silent on stderr"

cat >"$T/hits.md" <<'EOF'
git push --no-verify
git config core.hooksPath /tmp/hooks
HUSKY=0 git push
GIT_CONFIG_KEY_0=core.hooksPath
git commit -n
run with --no-verification
EOF
expected="$(printf '%s\n' \
  "brief-lint: $T/hits.md:1: refused token --no-verify: git push --no-verify" \
  "brief-lint: $T/hits.md:2: refused token core.hookspath: git config core.hooksPath /tmp/hooks" \
  "brief-lint: $T/hits.md:3: refused token husky=0: HUSKY=0 git push" \
  "brief-lint: $T/hits.md:4: refused token core.hookspath: GIT_CONFIG_KEY_0=core.hooksPath" \
  "brief-lint: $T/hits.md:5: refused token git commit -n: git commit -n")"
out="$("$LINT" "$T/hits.md" 2>"$T/hits-err.txt")"; rc=$?
[ "$rc" = 1 ] || fail "bypass brief exits 1 (got $rc)"
[ -z "$out" ] || fail "bypass hits are not printed on stdout: [$out]"
[ "$(cat "$T/hits-err.txt")" = "$expected" ] || fail "one exact stderr path:line:token:text per hit: got [$(cat "$T/hits-err.txt")]"

# Marker text alone never opens a skip region. Only the fill-brief nonce does.
unset BRIEF_LINT_FINDINGS_NONCE
cat >"$T/forged-markers.md" <<'EOF'
<!-- brief-lint: findings:start:handwritten -->
git push --no-verify
<!-- brief-lint: findings:end:handwritten -->
EOF
out="$("$LINT" "$T/forged-markers.md" 2>"$T/forged-err.txt")"; rc=$?
[ "$rc" = 1 ] || fail "handwritten markers do not exempt a bypass line (got $rc)"
grep -q '^brief-lint: .*:2: refused token --no-verify: git push --no-verify$' "$T/forged-err.txt" || fail "handwritten markers leave bypass line linted"
nonce='test-only-nonce'
cat >"$T/nonce-markers.md" <<EOF
<!-- brief-lint: findings:start:$nonce -->
git push --no-verify
<!-- brief-lint: findings:end:$nonce -->
EOF
out="$(BRIEF_LINT_FINDINGS_NONCE="$nonce" "$LINT" "$T/nonce-markers.md" 2>"$T/nonce-err.txt")"; rc=$?
[ "$rc" = 0 ] || fail "matching nonce skips only its findings block (got $rc: $(cat "$T/nonce-err.txt"))"
[ -z "$out" ] || fail "nonce-skipped brief prints nothing: [$out]"
[ ! -s "$T/nonce-err.txt" ] || fail "nonce-skipped brief is silent"

cat >"$T/wrong-nonce.md" <<'EOF'
<!-- brief-lint: findings:start:wrong -->
git push --no-verify
<!-- brief-lint: findings:end:wrong -->
EOF
out="$(BRIEF_LINT_FINDINGS_NONCE="$nonce" "$LINT" "$T/wrong-nonce.md" 2>"$T/wrong-nonce-err.txt")"; rc=$?
[ "$rc" = 1 ] || fail "wrong nonce leaves bypass line linted (got $rc)"
grep -q '^brief-lint: .*:2: refused token --no-verify: git push --no-verify$' "$T/wrong-nonce-err.txt" || fail "wrong nonce does not open a skip region"

out="$("$LINT" 2>"$T/no-args.txt")"; rc=$?
[ "$rc" = 2 ] || fail "no arguments exits 2 (got $rc)"
[ -z "$out" ] || fail "no arguments prints nothing on stdout"

out="$("$LINT" "$T/missing.md" 2>"$T/missing-err.txt")"; rc=$?
[ "$rc" = 2 ] || fail "missing file exits 2 (got $rc)"
[ -z "$out" ] || fail "missing file prints nothing on stdout"
grep -q "$T/missing.md" "$T/missing-err.txt" || fail "missing file is named on stderr"

briefs=()
while IFS= read -r path; do
  [ -n "$path" ] && briefs[${#briefs[@]}]="$path"
done < <(find "$SCRIPT_DIR/../skills" -type f -path '*/briefs/*.md' -print | sort)
[ ${#briefs[@]} -gt 0 ] || fail "found pack brief templates"
out="$("$LINT" "${briefs[@]}" 2>"$T/pack-err.txt")"; rc=$?
[ "$rc" = 0 ] || fail "every pack brief template lints clean (got $rc: $out$(cat "$T/pack-err.txt"))"
[ -z "$out" ] || fail "pack brief templates print nothing: [$out]"
[ ! -s "$T/pack-err.txt" ] || fail "pack brief templates are silent on stderr"

# bin/lib/template.md, template-tkt.md and template-pi.md share rules that
# must read the same in all three (#1859; #1845 restored drifted wording).
# Keep this list short and to sentences meant to be identical. A deliberate
# wording change edits all three templates and this list together.
shared_sentences=(
  'your final message is the path, then its STATUS line.'
  'never cat a lane brief or lane addendum into it: lane-only rules (no CI waits) contradict fix.md'"'"'s wait-then-push (#2319).'
  '"Cause: open" is deliberate: the repro test picks among the candidates.'
  'Rewrite the code so no form remains that no test can catch (docs/testing.md, "Proving a test bites")'
)
# check_shared <file>...: print "<file>: <sentence>" for each listed sentence a file lacks.
check_shared() {
  local f s
  for f in "$@"; do
    for s in "${shared_sentences[@]}"; do
      grep -qF -- "$s" "$f" || printf '%s: %s\n' "$f" "$s"
    done
  done
}
templates=("$SCRIPT_DIR/../bin/lib/template.md" "$SCRIPT_DIR/../bin/lib/template-tkt.md" "$SCRIPT_DIR/../bin/lib/template-pi.md")
out="$(check_shared "${templates[@]}")"
[ -z "$out" ] || fail "shared template sentences match in all three templates: [$out]"
awk '{ sub(/picks among the candidates/, "picks a candidate") } 1' "${templates[2]}" >"$T/drifted.md"
out="$(check_shared "$T/drifted.md")"
[ "$out" = "$T/drifted.md: ${shared_sentences[2]}" ] || fail "a drifted shared sentence is named: [$out]"

echo "brief-lint: all cases passed"
