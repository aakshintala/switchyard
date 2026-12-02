#!/usr/bin/env bash
# Scale test for bin/file-claim (#2260): a claim of 700 hunk-level paths
# against 700 claims rows finishes within a time bound, with the same output
# rules as the small cases in test/file-claim.sh. FILE_CLAIM_BIN may name
# another file-claim to time, such as an older copy.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FC="${FILE_CLAIM_BIN:-$SCRIPT_DIR/../bin/file-claim}"
N="${FILE_CLAIM_SCALE_N:-700}"
BOUND="${FILE_CLAIM_SCALE_BOUND:-30}"
LANE=fiber-4222

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-file-claim-scale.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/tmp" "$T/run" "$T/stubbin"
export HOME="$T/home" TMPDIR="$T/tmp" FW_RUN="$T/run"

# gh: no open PRs, a full rate budget, and every ticket open.
cat >"$T/stubbin/gh" <<'STUB_EOF'
#!/usr/bin/env bash
if [ "$1" = api ] && [ "${2:-}" = rate_limit ]; then echo '4000 0'; exit 0; fi
if [ "$1" = api ] && [ "${2:-}" = graphql ]; then
  query=""
  for arg in "$@"; do case "$arg" in query=*) query="${arg#query=}";; esac; done
  printf '%s' "$query" | grep -oE '[A-Za-z0-9_]+: *issueOrPullRequest' | sed 's/:.*//' |
    awk 'BEGIN { printf "{\"data\":{\"repository\":{" } { printf "%s\"%s\":{\"state\":\"OPEN\"}", (NR > 1 ? "," : ""), $0 } END { print "}}}" }'
  exit 0
fi
printf '[]'
STUB_EOF
cat >"$T/stubbin/lanecheck" <<'STUB_EOF'
#!/usr/bin/env bash
[ "${1:-}" = retired ] || exit 2
STUB_EOF
chmod +x "$T/stubbin/gh" "$T/stubbin/lanecheck"
export PATH="$T/stubbin:$PATH" FW_GH="$T/stubbin/gh" FW_LANECHECK="$T/stubbin/lanecheck"

# Remote: main holds src/f0..f24 (files f25..f49 are new) and docs/guide.md.
R="$T/remote.git"
S="$T/seed"
git init -q --bare "$R" || fail "init bare remote"
git -c init.defaultBranch=main init -q "$S" || fail "init seed"
git -C "$S" config user.email t@t.t && git -C "$S" config user.name t || fail "seed config"
mkdir -p "$S/src" "$S/docs"
for ((f = 0; f < 25; f++)); do printf 'f\n' >"$S/src/f$f.txt"; done
printf 'g\n' >"$S/docs/guide.md"
git -C "$S" add -A && git -C "$S" commit -qm seed && git -C "$S" push -q "$R" main || fail "seed main"

# Requested path i is src/f(i%50).txt:(10i)-(10i+3). Claims row j holds
# src/f(j%50).txt:(10j+2)-(10j+8), so path i overlaps row i alone: rows on the
# same file with other ranges must not count. Every 7th row is this lane's.
# A dir/ row and a whole-file row are each overlapped by one requested path.
at="2026-12-01T00:00:00Z"
claims="$T/claims"
: >"$claims"
paths=()
expected="$T/expected"
: >"$expected"
for ((i = 1; i <= N; i++)); do
  f="src/f$((i % 50)).txt"
  if [ "$((i % 7))" = 0 ]; then holder="$LANE"; else holder="fiber-$((5000 + i % 3))"; fi
  printf '%s:%s-%s\t%s\tplan\t%s\tt:%s\t\n' "$f" "$((10 * i + 2))" "$((10 * i + 8))" "$holder" "$at" "$holder" >>"$claims"
  p="$f:$((10 * i))-$((10 * i + 3))"
  paths+=("$p")
  if [ "$((i % 50))" -lt 25 ]; then reason=exists; else reason=new; fi
  [ "$holder" = "$LANE" ] || printf 'OVERLAP %s lane:%s\n' "$p" "$holder" >>"$expected"
  printf 'GRANT %s %s\n' "$p" "$reason" >>"$expected"
done
printf 'docs/\tfiber-6000\tplan\t%s\tt:6000\t\n' "$at" >>"$claims"
printf 'whole.txt\tfiber-6001\tplan\t%s\tt:6001\t\n' "$at" >>"$claims"
paths+=("docs/guide.md:1-4" "whole.txt:5-6")
printf '%s\n' "OVERLAP docs/guide.md:1-4 lane:fiber-6000" "GRANT docs/guide.md:1-4 exists" \
  "OVERLAP whole.txt:5-6 lane:fiber-6001" "GRANT whole.txt:5-6 new" \
  "file-claim: $((N + 2)) granted, 0 refused" >>"$expected"

C="$T/claims-work"
git -c init.defaultBranch=main init -q "$C" || fail "init claims work"
git -C "$C" config user.email t@t.t && git -C "$C" config user.name t || fail "claims config"
cp "$claims" "$C/claims"
git -C "$C" add claims && git -C "$C" commit -qm claims && git -C "$C" push -q "$R" HEAD:refs/claims/live || fail "seed claims ref"

start="$(date +%s)"
out="$(FILE_CLAIM_REMOTE="$R" bash "$FC" claim --lane "$LANE" --paths --worktree t:d1 --repo test/repo "${paths[@]}" 2>"$T/err")" \
  || fail "scale claim exits 0: $(cat "$T/err")"
elapsed=$(($(date +%s) - start))
printf '%s\n' "$out" >"$T/out"
diff -u "$expected" "$T/out" >"$T/diff" || fail "scale claim output differs: $(head -20 "$T/diff")"
rows="$(git -C "$R" cat-file -p refs/claims/live:claims | awk 'END { print NR }')"
# Each path not already this lane's adds a row: N rows plus 2, plus the new ones.
[ "$rows" = "$((N + 2 + N + 2 - N / 7))" ] || fail "claims ref holds $rows rows"
[ "$elapsed" -le "$BOUND" ] || fail "scale claim took ${elapsed}s, over the ${BOUND}s bound"
echo "file-claim scale test passed: $((N + 2)) paths against $((N + 2)) rows in ${elapsed}s"
