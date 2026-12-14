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

# #6182, #6119, #6179: a refused job.* or head write names the pack command
# that writes it, so the lane runs that before stopping.
refuse_unchanged hint-job bash "$REAL_BIN/tkt-state" "$STATE" set job.lane hand-job
grep -Fq "run instead: tkt-job $STATE --slot lane --resume <job id> --prompt <file> --gate-from-plan --expect-commits" "$T/err" \
  || { echo "tkt-state guard: job.lane refusal omitted the tkt-job resume command: $(cat "$T/err")" >&2; exit 1; }
refuse_unchanged hint-head bash "$REAL_BIN/tkt-state" "$STATE" set head "$NEW_HEAD"
grep -Fq "rerun the phase command (tkt-build $STATE or tkt-fix $STATE)" "$T/err" \
  || { echo "tkt-state guard: head refusal omitted the rerun hint: $(cat "$T/err")" >&2; exit 1; }
refuse_unchanged no-hint-round bash "$REAL_BIN/tkt-state" "$STATE" set round 3
! grep -Fq 'if that refuses too' "$T/err" \
  || { echo "tkt-state guard: round refusal printed a hint: $(cat "$T/err")" >&2; exit 1; }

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

# A repair inside a delegate job is refused; plain reads and writes still work there.
JOB_STATE="$T/job.state"
JOB_JOURNAL="${JOB_STATE%.state}.journal"
printf 'head=%s\nround=1\n' "$OLD_HEAD" >"$JOB_STATE"
cp "$JOB_STATE" "$T/job-before.state"
rc=0
DELEGATE_JOB_ID=job-1 bash "$REAL_BIN/tkt-state" --repair "$URL" "$JOB_STATE" set head "$NEW_HEAD" >"$T/out" 2>"$T/err" || rc=$?
[ "$rc" -eq 2 ] || { echo "tkt-state guard: repair inside a job returned $rc, want 2" >&2; exit 1; }
grep -Fq 'refusing to run inside delegate job job-1' "$T/err" \
  || { echo "tkt-state guard: repair inside a job omitted the job refusal: $(cat "$T/err")" >&2; exit 1; }
grep -Fq 'stop: report this refusal to flywheel' "$T/err" \
  || { echo "tkt-state guard: repair inside a job omitted the stop line: $(cat "$T/err")" >&2; exit 1; }
cmp -s "$T/job-before.state" "$JOB_STATE" || { echo 'tkt-state guard: repair inside a job changed state' >&2; exit 1; }
[ ! -e "$JOB_JOURNAL" ] || { echo 'tkt-state guard: repair inside a job changed the journal' >&2; exit 1; }
[ "$(DELEGATE_JOB_ID=job-1 bash "$REAL_BIN/tkt-state" "$JOB_STATE" get round)" = 1 ] \
  || { echo 'tkt-state guard: plain read inside a job failed' >&2; exit 1; }

# A grant cited as a repair is refused; a grant authorises a round, not a provenance write.
GRANT_STATE="$T/grant.state"
GRANT_JOURNAL="${GRANT_STATE%.state}.journal"
GRANT_URL='https://github.com/aakshintala/fiber/pull/5907#issuecomment-7607466041'
printf 'head=%s\nround=1\ngrant.3=7607466041 %s\n' "$OLD_HEAD" "$GRANT_URL" >"$GRANT_STATE"
cp "$GRANT_STATE" "$T/grant-before.state"
rc=0
bash "$REAL_BIN/tkt-state" --repair "$GRANT_URL" "$GRANT_STATE" set head "$NEW_HEAD" >"$T/out" 2>"$T/err" || rc=$?
[ "$rc" -eq 2 ] || { echo "tkt-state guard: grant cited as repair returned $rc, want 2" >&2; exit 1; }
grep -Fq 'a grant authorises a round, not a provenance write' "$T/err" \
  || { echo "tkt-state guard: grant repair omitted the grant message: $(cat "$T/err")" >&2; exit 1; }
grep -Fq 'stop: report this refusal to flywheel; a role repairs it with tkt-state --repair <ruling URL> ...' "$T/err" \
  || { echo 'tkt-state guard: grant repair omitted the refusal guidance' >&2; exit 1; }
cmp -s "$T/grant-before.state" "$GRANT_STATE" || { echo 'tkt-state guard: grant repair changed state' >&2; exit 1; }
[ ! -e "$GRANT_JOURNAL" ] || { echo 'tkt-state guard: grant repair changed the journal' >&2; exit 1; }

# A different ruling comment outside a job still repairs and journals its URL.
OTHER_URL='https://github.com/aakshintala/fiber/issues/5907#issuecomment-5907001'
bash "$REAL_BIN/tkt-state" --repair "$OTHER_URL" "$GRANT_STATE" set head "$NEW_HEAD"
[ "$(bash "$REAL_BIN/tkt-state" "$GRANT_STATE" get head)" = "$NEW_HEAD" ]
grep -Fq "repair head $OLD_HEAD -> $NEW_HEAD by $OTHER_URL" "$GRANT_JOURNAL"

# Internal pack scripts pass without --repair only when their real script path
# is in the same real bin directory as the tkt-state they invoke.
mkdir -p "$T/bin/lib"
cp "$REAL_BIN/tkt-state" "$T/bin/"
cp "$REAL_BIN/lib/env-words.sh" "$REAL_BIN/lib/model-known.sh" "$REAL_BIN/lib/namebase.sh" "$REAL_BIN/lib/job-refusal.sh" "$T/bin/lib/"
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

# A plain write from a tkt-* parent still works with DELEGATE_JOB_ID set.
DELEGATE_JOB_ID=job-1 bash "$T/bin/tkt-trusted-writer" "$TRUSTED_STATE" set round 3
[ "$(bash "$T/bin/tkt-state" "$TRUSTED_STATE" get round)" = 3 ] \
  || { echo 'tkt-state guard: tool-parented write inside a job was refused' >&2; exit 1; }

echo 'tkt-state guard: ok'
