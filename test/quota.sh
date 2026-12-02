#!/usr/bin/env bash
# Tests for bin/quota --route, against fixture feeds (never the live feed).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BIN="$SCRIPT_DIR/../bin/quota"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-quota.XXXXXX")"
trap 'rm -rf "$T"' EXIT

# route FIXTURE: run quota --route against a fixture feed file; sets OUT and RC.
route() {
  OUT="$(QUOTA_FEED="file://$1" bash "$BIN" --route 2>"$T/err")"
  RC=$?
  [ ! -s "$T/err" ] || fail "stderr not empty: [$(cat "$T/err")]"
}

# Muse is never picked (its subscription ended, #2248): even healthy, it
# loses to a warning codex on every tier.
cat >"$T/tier-winners.json" <<'FIXTURE'
{"providers":[
  {"id":"muse","status":"healthy","quotas":[{"key":"weekly","label":"Weekly","percentRemaining":80,"resetText":"Resets in 4d"}]},
  {"id":"codex","status":"warning","quotas":[{"key":"session","label":"Session","percentRemaining":40,"resetText":"Resets in 6d"}]},
  {"id":"cursor","status":"critical","quotas":[{"key":"time:Monthly","label":"Monthly","percentRemaining":2,"resetText":"Resets in 25d"}]}
]}
FIXTURE
route "$T/tier-winners.json"
[ "$RC" = 0 ] || fail "tier winners: exit $RC, want 0"
[ "$OUT" = "tier standard: codex (warning)
tier strong: codex (warning)
tier frontier: codex (warning)" ] || fail "tier winners output was:
$OUT"

# opencode-go (muse-spark at $0.20) carries standard and strong and ranks ahead of
# codex ($0.50) on a tie, even when the feed lists codex first.
cat >"$T/opencode-tie.json" <<'FIXTURE'
{"providers":[
  {"id":"codex","status":"healthy","quotas":[{"key":"session","label":"Session","percentRemaining":40,"resetText":"Resets in 6d"}]},
  {"id":"opencode-go","status":"healthy","quotas":[{"key":"weekly","label":"Weekly","percentRemaining":90,"resetText":"Resets in 4d"}]}
]}
FIXTURE
route "$T/opencode-tie.json"
[ "$RC" = 0 ] || fail "opencode tie: exit $RC, want 0"
[ "$OUT" = "tier standard: opencode-go (healthy)
tier strong: opencode-go (healthy)
tier frontier: codex (healthy)" ] || fail "opencode tie output was:
$OUT"

# The same tie under every rotation of opencode-go, claude and codex.
og='{"id":"opencode-go","status":"healthy","quotas":[{"key":"weekly","label":"Weekly","percentRemaining":90,"resetText":"Resets in 4d"}]}'
cl='{"id":"claude","status":"healthy","quotas":[{"key":"weekly","label":"Weekly","percentRemaining":70,"resetText":"Resets in 3d"}]}'
cx='{"id":"codex","status":"healthy","quotas":[{"key":"session","label":"Session","percentRemaining":40,"resetText":"Resets in 6d"}]}'
for order in "$og,$cl,$cx" "$cl,$cx,$og" "$cx,$og,$cl" "$cx,$cl,$og"; do
  printf '{"providers":[%s]}\n' "$order" >"$T/perm.json"
  route "$T/perm.json"
  [ "$RC" = 0 ] || fail "permutation: exit $RC, want 0"
  [ "$OUT" = "tier standard: opencode-go (healthy)
tier strong: opencode-go (healthy)
tier frontier: codex (healthy)" ] || fail "permutation [$order] output was:
$OUT"
done

# Tie: codex and cursor are healthy, so the tier list wins over feed order:
# codex leads cursor on standard and strong, cursor leads the frontier list.
# A healthy muse in the feed is skipped. Permuting the feed must not change
# the output.
cat >"$T/tie-codex-first.json" <<'FIXTURE'
{"providers":[
  {"id":"codex","status":"healthy","quotas":[{"key":"session","label":"Session","percentRemaining":40,"resetText":"Resets in 6d"}]},
  {"id":"muse","status":"healthy","quotas":[{"key":"weekly","label":"Weekly","percentRemaining":80,"resetText":"Resets in 4d"}]},
  {"id":"cursor","status":"healthy","quotas":[{"key":"time:Monthly","label":"Monthly","percentRemaining":90,"resetText":"Resets in 25d"}]}
]}
FIXTURE
route "$T/tie-codex-first.json"
[ "$RC" = 0 ] || fail "tie: exit $RC, want 0"
[ "$OUT" = "tier standard: codex (healthy)
tier strong: codex (healthy)
tier frontier: cursor (healthy)" ] || fail "tie output was:
$OUT"
cat >"$T/tie-muse-first.json" <<'FIXTURE'
{"providers":[
  {"id":"muse","status":"healthy","quotas":[{"key":"weekly","label":"Weekly","percentRemaining":80,"resetText":"Resets in 4d"}]},
  {"id":"codex","status":"healthy","quotas":[{"key":"session","label":"Session","percentRemaining":40,"resetText":"Resets in 6d"}]},
  {"id":"cursor","status":"healthy","quotas":[{"key":"time:Monthly","label":"Monthly","percentRemaining":90,"resetText":"Resets in 25d"}]}
]}
FIXTURE
route "$T/tie-muse-first.json"
[ "$RC" = 0 ] || fail "tie permuted: exit $RC, want 0"
[ "$OUT" = "tier standard: codex (healthy)
tier strong: codex (healthy)
tier frontier: cursor (healthy)" ] || fail "tie permuted output was:
$OUT"

# A depleted muse is skipped like any provider not in the lists: standard
# and strong go to claude (healthy, ahead of codex in their lists).
cat >"$T/depleted-first.json" <<'FIXTURE'
{"providers":[
  {"id":"muse","status":"depleted","quotas":[{"key":"weekly","label":"Weekly","percentRemaining":0,"resetText":"Resets in 14h"}]},
  {"id":"claude","status":"healthy","quotas":[{"key":"weekly","label":"Weekly","percentRemaining":70,"resetText":"Resets in 4d"}]},
  {"id":"codex","status":"healthy","quotas":[{"key":"session","label":"Session","percentRemaining":93,"resetText":"Resets in 6d"}]}
]}
FIXTURE
route "$T/depleted-first.json"
[ "$RC" = 0 ] || fail "depleted first choice: exit $RC, want 0"
[ "$OUT" = "tier standard: claude (healthy)
tier strong: claude (healthy)
tier frontier: codex (healthy)" ] || fail "depleted first choice output was:
$OUT"

# Every provider depleted: every tier is none, exit 1.
cat >"$T/all-depleted.json" <<'FIXTURE'
{"providers":[
  {"id":"muse","status":"depleted","quotas":[]},
  {"id":"claude","status":"depleted","quotas":[]},
  {"id":"codex","status":"depleted","quotas":[]},
  {"id":"cursor","status":"depleted","quotas":[]}
]}
FIXTURE
route "$T/all-depleted.json"
[ "$RC" = 1 ] || fail "all depleted: exit $RC, want 1"
[ "$OUT" = "tier standard: none
tier strong: none
tier frontier: none" ] || fail "all depleted output was:
$OUT"

# The script's tiers stay in step with the ladder in skills/delegate: each
# tier name is a rung there, and muse is in no tier list (#2248).
TIERS="$(grep -E '^[[:space:]]*TIERS=' "$BIN" | sed -E 's/^[[:space:]]*TIERS="//; s/"$//')" || fail "no TIERS list in $BIN"
[ -n "$TIERS" ] || fail "empty TIERS list in $BIN"
for tier in $TIERS; do
  grep -qF '`'"$tier"'`:' "$SCRIPT_DIR/../skills/delegate/SKILL.md" \
    || fail "tier $tier is not a rung in skills/delegate/SKILL.md"
done
for list in STANDARD STRONG FRONTIER; do
  IDS="$(grep -E "^[[:space:]]*$list=" "$BIN" | sed -E "s/^[[:space:]]*$list=\"//; s/\"\$//")" || fail "no $list list in $BIN"
  [ -n "$IDS" ] || fail "empty $list list in $BIN"
  case " $IDS " in
    *" muse "*) fail "muse must not be in the $list list (#2248)" ;;
  esac
done

# The plain listing prints no muse line, even when the feed carries one.
OUT="$(QUOTA_FEED="file://$T/tie-muse-first.json" bash "$BIN" 2>"$T/err")"
RC=$?
[ "$RC" = 0 ] || fail "listing: exit $RC, want 0"
[ ! -s "$T/err" ] || fail "listing stderr not empty: [$(cat "$T/err")]"
[ "$OUT" = "codex [healthy]: Session 40% (Resets in 6d)
cursor [healthy]: Monthly 90% (Resets in 25d)" ] || fail "listing output was:
$OUT"

echo "quota: ok"
