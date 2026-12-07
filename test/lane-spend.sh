#!/usr/bin/env bash
# Tests for bin/lane-spend against a fixture ledger and fixture PR comments; no network.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LS="$SCRIPT_DIR/../bin/lane-spend"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-lane-spend.XXXXXX")"
trap 'rm -rf "$T"' EXIT
WT="$T/wt/fiber-7"
mkdir -p "$WT/sub"
export HOME="$T/home" XDG_CACHE_HOME="$T/cache" DELEGATE_COST_LEDGER="$T/ledger.jsonl"

# rec <cwd> <model> <finishedAtMs> <in> <out> <cacheRead> <cacheWrite> <usd>
rec() {
  jq -cn --arg cwd "$1" --arg m "$2" --argjson t "$3" --argjson i "$4" --argjson o "$5" \
    --argjson cr "$6" --argjson cw "$7" --argjson usd "$8" \
    '{jobId: "j", finishedAtMs: $t, model: $m, status: "DONE", cwd: $cwd, costUsd: $usd,
      usage: {inputTokens: $i, outputTokens: $o, cacheReadTokens: $cr, cacheWriteTokens: $cw}}'
}
# 2026-12-01T00:00:00Z is 1796083200000 ms.
{
  rec "$WT" fiber/codex/gpt-6-luna:xhigh 1796083200000 100 10 1000 0 0.5
  rec "$WT/sub" fiber/codex/gpt-6-luna:xhigh 1796083300000 200 20 2000 5 0.25
  rec "$WT" opencode-go/glm-5.3-flash 1796000000000 7 7 7 0 0.01
  rec "$WT-other" claude-haiku-5-5 1796083200000 9 9 9 9 9
  rec "$T/review-runs/review-pr.run.AbC123/wt-standards" fiber/opencode-go/glm-5.3-flash 1796083400000 50 5 0 0 0.02
  rec "$T/review-runs/review-pr.run.Other9/wt-spec" fiber/opencode-go/glm-5.3-flash 1796083400000 1 1 1 1 1
  echo 'not json'
  jq -cn --arg cwd "$WT" '{model: "bare/model", cwd: $cwd}'
} >"$DELEGATE_COST_LEDGER"

out="$(bash "$LS" "$WT" 2>&1)" || fail "worktree only exits 0: [$out]"
want="$(printf '%s\n' \
  'SPEND bare/model 1' \
  'SPEND fiber/codex/gpt-6-luna:xhigh 2 in=300 out=30 cache=3005 usd=0.7500' \
  'SPEND opencode-go/glm-5.3-flash 1 in=7 out=7 cache=7 usd=0.0100')"
[ "$out" = "$want" ] || fail "worktree rows: [$out]"

out="$(bash "$LS" "$WT/" --since 2026-12-01T00:00:00Z 2>&1)" || fail "--since exits 0: [$out]"
want='SPEND fiber/codex/gpt-6-luna:xhigh 2 in=300 out=30 cache=3005 usd=0.7500'
[ "$out" = "$want" ] || fail "--since drops older and unstamped rows: [$out]"

out="$(bash "$LS" "$T/nowhere" 2>&1)" || fail "no match exits 0"
[ "$out" = "SPEND none" ] || fail "no match prints SPEND none: [$out]"
out="$(DELEGATE_COST_LEDGER="$T/missing.jsonl" bash "$LS" "$WT" 2>&1)" || fail "missing ledger exits 0"
[ "$out" = "SPEND none" ] || fail "missing ledger prints SPEND none: [$out]"

# Fixture comments: one review-pr comment naming run AbC123, one unrelated comment
# with a lookalike header, and a review-pr comment whose overbuild section has no verdict.
jq -n --arg a "$(cat <<'EOF'
review-pr: patch-id abc, run review-pr.run.AbC123, head 1111111
dropped-body-findings=0


## standards (fiber/opencode-go/glm-5.3-flash, model-ruling https://example.invalid/r/1)

Looks fine.

VERDICT standards: APPROVE

## overbuild (fiber/opencode-go/glm-5.3-flash)

VERDICT: CHANGES
EOF
)" --arg b $'## spec (claude-haiku-5-5)\nVERDICT spec: APPROVE' \
   --arg c $'review-pr: patch-id def, run review-pr.run.Zzz, head 2222222\n\n## spec (codex/gpt-6)\n\nno verdict here' \
  '{comments: [{body: $a}, {body: $b}, {body: $c}]}' >"$T/comments.json"
cat >"$T/gh" <<EOF
#!/usr/bin/env bash
[ "\$*" = "pr view 42 --repo acme/widgets --json comments --jq [.comments[].body]" ] || { echo "bad gh args: \$*" >&2; exit 1; }
jq '[.comments[].body]' "$T/comments.json"
EOF
export LANE_SPEND_GH="bash $T/gh"

out="$(bash "$LS" "$WT" --since 2026-12-01T00:00:00Z --pr 42 --repo acme/widgets 2>&1)" || fail "--pr exits 0: [$out]"
want="$(printf '%s\n' \
  'SPEND fiber/codex/gpt-6-luna:xhigh 2 in=300 out=30 cache=3005 usd=0.7500' \
  'SPEND fiber/opencode-go/glm-5.3-flash 1 in=50 out=5 cache=0 usd=0.0200' \
  'REVIEW standards fiber/opencode-go/glm-5.3-flash APPROVE' \
  'REVIEW overbuild fiber/opencode-go/glm-5.3-flash CHANGES' \
  'REVIEW spec codex/gpt-6')"
[ "$out" = "$want" ] || fail "--pr adds review jobs and REVIEW lines: [$out]"

out="$(LANE_SPEND_GH=false bash "$LS" "$WT" --pr 42 --repo acme/widgets 2>&1)"; rc=$?
[ "$rc" = 2 ] || fail "gh failure exits 2 (got $rc): [$out]"
grep -q "cannot read the comments" <<<"$out" || fail "gh failure says so: [$out]"

for args in "" "--pr 1" "$WT --pr 1" "$WT --repo a/b" "$WT --pr x --repo a/b" "$WT --bogus"; do
  # shellcheck disable=SC2086
  out="$(bash "$LS" $args 2>&1)"; rc=$?
  [ "$rc" = 2 ] || fail "usage '$args' exits 2 (got $rc): [$out]"
done
out="$(bash "$LS" "$WT" --since yesterday 2>&1)"; rc=$?
[ "$rc" != 0 ] || fail "bad --since fails"
grep -q "not an ISO time" <<<"$out" || fail "bad --since says so: [$out]"

echo "lane-spend: all tests passed"
