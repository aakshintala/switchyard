#!/usr/bin/env bash
# bin/pending.sh lists each lane's newest report: a split sub-lane (#2355) is its
# own row, keyed <n>-<label>, so its report never hides its parent's or a
# sibling's (#2360). A parent-only ticket prints exactly what it always did.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
BIN="$here/../bin"
T=$(mktemp -d "${TMPDIR:-/tmp}/pending.XXXXXX")
trap 'rm -rf "$T"' EXIT

fail() { echo "FAIL: $1" >&2; exit 1; }

# report RUN NAME AGE_SECONDS STATUS: write an inbox/read report that age old.
report() {
  mkdir -p "$1/inbox/read" "$1/rulings"
  printf 'some work\nSTATUS: %s\n' "$4" >"$1/inbox/read/$2"
  perl -e '$t = time - $ARGV[0]; utime $t, $t, $ARGV[1] or die' "$3" "$1/inbox/read/$2"
}

# Parent-only: the output is byte-identical to the format before splits.
P="$T/parent"
report "$P" box-box-2465-20261109T120000Z-11-1.md 1200 'BLOCKED on fixture'
report "$P" box-box-2465-20261109T121000Z-12-1.md 600 'REVIEWED head=abc'
report "$P" box-stop-report-502-tkt-build-20261109T120000Z-13-1.md 300 'READY to ship'
report "$P" box-flywheel-20261109T120000Z-14-1.md 60 'peer, no ticket'
out=$(FW_RUN="$P" bash "$BIN/pending.sh")
want=$(cat <<'EOF'
TICKET AGE     RULED     STATE
!502       5m  -         STATUS: READY to ship
 2465     10m  -         STATUS: REVIEWED head=abc

! = the report names a block, a wait or a question.
RULED = age of the newest ruling for that ticket; <- means it postdates the report.
So a '!' row with no '<-' is a lane genuinely waiting on you,
unless its ruling predates 2026-11-04 12:00Z: until then rulings were
often delivered by hand and never archived, so the column cannot tell
"never ruled" from "ruled off-archive". On 2026-11-04 #3696, #3890,
#3979 and #4155 all flagged that way while bin/lanecheck showed every one
of them LIVE and taking turns. For a ticket last ruled before that stamp,
confirm with bin/lanecheck before acting on this column.
EOF
)
[ "$out" = "$want" ] || fail "parent-only output changed:
--- want
$want
--- got
$out"
printf 'ok pending-parent-only-unchanged\n'

# Two splits of one ticket report a few seconds apart: both rows show, each
# with its own status, and the ticket's ruling archive feeds both RULED cells.
S="$T/splits"
report "$S" box-box-2465-ui-20261109T120000Z-21-1.md 125 'BLOCKED: which layout? ASKING: layout'
report "$S" box-box-2465-api.v2-20261109T120005Z-22-1.md 120 'READY for review'
report "$S" box-box-2465-ui-20261109T110000Z-23-1.md 3000 'old ui report'
printf 'ruling\n' >"$S/rulings/ruling-2465-1.md"
perl -e '$t = time - 1800; utime $t, $t, $ARGV[0] or die' "$S/rulings/ruling-2465-1.md"
out=$(FW_RUN="$S" bash "$BIN/pending.sh")
printf '%s\n' "$out" | grep -Fx '!2465-api.v2     2m  30m       STATUS: READY for review' >/dev/null \
  || fail "api.v2 split row missing: $out"
printf '%s\n' "$out" | grep -Fx '!2465-ui     2m  30m       STATUS: BLOCKED: which layout? ASKING: layout' >/dev/null \
  || fail "ui split row missing: $out"
[ "$(printf '%s\n' "$out" | grep -c '^[ !]2465')" = 2 ] || fail "want one row per split: $out"
printf 'ok pending-two-splits-both-shown\n'

# A split and its parent, the split newer: both rows show, the parent first.
B="$T/both"
report "$B" box-box-2465-20261109T120000Z-31-1.md 900 'BLOCKED: parent asks'
report "$B" box-2465-ui-20261109T121000Z-32-1.md 60 'REVIEWED head=def'
out=$(FW_RUN="$B" bash "$BIN/pending.sh")
rows=$(printf '%s\n' "$out" | grep '^[ !]2465')
want_rows=$(printf '%s\n' '!2465     15m  -         STATUS: BLOCKED: parent asks' \
  ' 2465-ui     1m  -         STATUS: REVIEWED head=def')
[ "$rows" = "$want_rows" ] || fail "split plus parent rows:
--- want
$want_rows
--- got
$rows"
printf 'ok pending-split-and-parent-both-shown\n'

# A label that fails fw_split_label_check is not a split: the name is read as
# the parent's, as before, so the newer of the two is the ticket's one row.
X="$T/badlabel"
report "$X" box-box-2465-20261109T120000Z-41-1.md 900 'BLOCKED: parent asks'
report "$X" box-box-2465-build-20261109T121000Z-42-1.md 60 'REVIEWED head=fed'
out=$(FW_RUN="$X" bash "$BIN/pending.sh")
rows=$(printf '%s\n' "$out" | grep '^[ !]2465')
[ "$rows" = ' 2465      1m  -         STATUS: REVIEWED head=fed' ] \
  || fail "a phase-named label must key as the parent: $rows"
printf 'ok pending-bad-label-keys-as-parent\n'
