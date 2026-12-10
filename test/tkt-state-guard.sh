#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
REAL_BIN="$ROOT/bin"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
STATE="$T/ticket.state"
JOURNAL="${STATE%.state}.journal"
URL='https://github.com/switchyard/switchyard/issues/2474#issuecomment-2474001'
OLD_HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
NEW_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
printf 'head=%s\nround=1\njob.fix1=old-job\nfix_round.1.findings=old.md\ngrant.1=940 old-url\n' "$OLD_HEAD" >"$STATE"
cp "$STATE" "$T/before.state"

refuse_unchanged() {
  local label="$1" rc=0; shift
  "$@" >"$T/out" 2>"$T/err" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "tkt-state guard: $label unexpectedly succeeded" >&2
    exit 1
  fi
  [ "$rc" -eq 2 ] || { echo "tkt-state guard: $label returned $rc, want 2" >&2; exit 1; }
  grep -Fq 'stop: report this refusal to flywheel; a role repairs it with tkt-state --repair <ruling URL> ...' "$T/err" \
    || { echo "tkt-state guard: $label omitted the refusal guidance: $(cat "$T/err")" >&2; exit 1; }
  cmp -s "$T/before.state" "$STATE" \
    || { echo "tkt-state guard: $label changed state" >&2; exit 1; }
  [ ! -e "$JOURNAL" ] \
    || { echo "tkt-state guard: $label changed the journal" >&2; exit 1; }
}

# No shell environment flag can grant a lane permission to write provenance.
TKT_STATE_ALLOW_PROVENANCE=1 refuse_unchanged direct-set bash "$REAL_BIN/tkt-state" "$STATE" set round 2
refuse_unchanged direct-add bash "$REAL_BIN/tkt-state" "$STATE" add job.fix2 second-job
refuse_unchanged direct-unset-head bash "$REAL_BIN/tkt-state" "$STATE" unset head
refuse_unchanged direct-unset-grants bash "$REAL_BIN/tkt-state" "$STATE" unset grants

rc=0
bash "$REAL_BIN/tkt-state" --repair 'https://github.com/switchyard/switchyard/issues/2474' "$STATE" set round 2 >"$T/out" 2>"$T/err" || rc=$?
[ "$rc" -eq 2 ] || { echo "tkt-state guard: malformed repair URL returned $rc, want 2" >&2; exit 1; }
grep -Fq 'stop: report this refusal to flywheel; a role repairs it with tkt-state --repair <ruling URL> ...' "$T/err" \
  || { echo 'tkt-state guard: malformed repair URL omitted the refusal guidance' >&2; exit 1; }
cmp -s "$T/before.state" "$STATE" || { echo 'tkt-state guard: malformed URL changed state' >&2; exit 1; }
[ ! -e "$JOURNAL" ] || { echo 'tkt-state guard: malformed URL changed the journal' >&2; exit 1; }

# A repair needs a real ruling-comment URL and records the old/new values.
bash "$REAL_BIN/tkt-state" --repair "$URL" "$STATE" set head "$NEW_HEAD"
bash "$REAL_BIN/tkt-state" --repair "$URL" "$STATE" add fix_round.2.findings new.md
bash "$REAL_BIN/tkt-state" --repair "$URL" "$STATE" unset grants
[ "$(bash "$REAL_BIN/tkt-state" "$STATE" get head)" = "$NEW_HEAD" ]
[ "$(bash "$REAL_BIN/tkt-state" "$STATE" get fix_round.2.findings)" = new.md ]
! bash "$REAL_BIN/tkt-state" "$STATE" get grant.1 >/dev/null 2>&1
grep -Fq "repair head $OLD_HEAD -> $NEW_HEAD by $URL" "$JOURNAL"
grep -Fq "repair fix_round.2.findings <none> -> new.md by $URL" "$JOURNAL"
grep -Fq "repair grant.1 940 old-url -> <none> by $URL" "$JOURNAL"

# Internal pack scripts pass without --repair only when their real script path
# is in the same real bin directory as the tkt-state they invoke.
mkdir -p "$T/bin/lib"
cp "$REAL_BIN/tkt-state" "$T/bin/"
cp "$REAL_BIN/lib/env-words.sh" "$REAL_BIN/lib/model-known.sh" "$REAL_BIN/lib/namebase.sh" "$T/bin/lib/"
cat >"$T/bin/tkt-trusted-writer" <<'EOF'
#!/usr/bin/env bash
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
"$here/tkt-state" "$@"
EOF
chmod +x "$T/bin/tkt-trusted-writer"
TRUSTED_STATE="$T/internal.state"
printf 'round=1\n' >"$TRUSTED_STATE"
bash "$T/bin/tkt-trusted-writer" "$TRUSTED_STATE" set round 2
[ "$(bash "$T/bin/tkt-state" "$TRUSTED_STATE" get round)" = 2 ] \
  || { echo 'tkt-state guard: same-bin tkt-* parent was refused' >&2; exit 1; }
[ ! -e "$TRUSTED_STATE.journal" ] || { echo 'tkt-state guard: internal write unexpectedly used repair journal format' >&2; exit 1; }

echo 'tkt-state guard: ok'
