#!/usr/bin/env bash
# Archive a ruling locally and deliver it to a box lane's inbox.
#
# Why this exists: a ruling written in a session's tmp dir and scp'd to the box
# leaves no durable local trace, so the next inbox check cannot tell a lane that
# is working on an answer from one still waiting for it. On 2026-11-03 that cost
# two ssh calls and a nearly-wasted ruling on #4086, whose BLOCKED report
# predated its answer by two minutes. The archive is also the only place a past
# ruling can be re-read once a job's tmp dir is gone.
#
# The host comes from the roster, not from a default. It used to default to the
# box unconditionally, which silently mis-delivered every mac lane's ruling:
# RULING-3954-34 and -35 both went to the box's lane-inbox/3954/ while the lane
# was a Mac Claude session with no such directory, so neither was ever read.
# A mac lane has no inbox at all — it is a Claude background session, reached
# with SendMessage — so this script archives the ruling and tells you that,
# rather than writing a file nothing reads.
#
# Usage: bash bin/ruled.sh <ticket> <ruling-file> [--split <label> | --all-splits]
#   bash bin/ruled.sh 4029 /abs/path/ruling-4029-1.md
# INBOX_HOST overrides the roster lookup.
#
# A ticket can run split sub-lanes beside its parent lane (SPLIT=<label>
# boxlaunch.sh, #2348). Each has its own session fiber-<n>-<label>..., inbox
# lane-inbox/<n>-<label> and report fiber-<n>-<label>-report.md, under the same
# roster ticket. A ruling is a steer addressed to one lane, so by default it goes
# to the parent lane only, as it did before splits existed. --split <label> sends
# it to that one split. --all-splits sends it to every live lane of the ticket:
# the parent and each split the roster has not retired. The two flags cannot be
# combined (#2355).

set -uo pipefail

script_path=${BASH_SOURCE[0]}
while [ -L "$script_path" ]; do
    script_dir=$(cd "$(dirname "$script_path")" && pwd)
    link=$(readlink "$script_path")
    case "$link" in /*) script_path=$link;; *) script_path=$script_dir/$link;; esac
done
script_dir=$(cd "$(dirname "$script_path")" && pwd)
root=$(cd "$script_dir/.." && pwd)
R=${FW_RUN:-${RUN_DIR:-$HOME/work/fiber-worktrees/flywheel/run}}
archive="$R/rulings"
. "$script_dir/lib/fw-lib.sh"

usage="usage: bash bin/ruled.sh <ticket> <ruling-file> [--split <label> | --all-splits]"
split=""
split_set=0
all_splits=0
args=()
while [ $# -gt 0 ]; do
    case "$1" in
        --split)
            [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
            split=$2; split_set=1; shift 2 ;;
        --split=*) split=${1#--split=}; split_set=1; shift ;;
        --all-splits) all_splits=1; shift ;;
        *) args+=("$1"); shift ;;
    esac
done
[ "${#args[@]}" -le 2 ] || { echo "$usage" >&2; exit 2; }
ticket="${args[0]:-}"
src="${args[1]:-}"

case "$ticket" in
    ''|*[!0-9]*) echo "$usage" >&2; exit 2 ;;
esac
if [ "$split_set" = 1 ] && [ "$all_splits" = 1 ]; then
    echo "ruled.sh: --split and --all-splits cannot be combined" >&2
    echo "$usage" >&2
    exit 2
fi
if [ "$split_set" = 1 ]; then
    fw_split_label_check ruled.sh "$split" || exit 2
fi
[ -s "$src" ] || { echo "no such ruling file, or empty: $src" >&2; exit 2; }

# Parse the stable session-send JSON response rather than guessing from human output.
send_json_field() {
    local field=$1
    python3 -I -c 'import json,sys; value=json.load(sys.stdin).get(sys.argv[1]); print(value if isinstance(value,str) else "")' "$field" <<<"$2"
}

# Return unconsumed, delivered, or missing for one command id in `logs --json`.
steer_event_outcome() {
    python3 -I -c '
import json,sys
command_id=sys.argv[1]
payload=json.load(sys.stdin)
delivered=False
for event in payload.get("lines", []):
    kind=event.get("kind")
    ids=event.get("commandIds", [])
    if kind == "steer.unconsumed" and command_id in ids:
        print("unconsumed")
        raise SystemExit(0)
    if ((kind == "user" and event.get("commandId") == command_id) or
        (kind == "steer.replayed" and command_id in ids)):
        delivered=True
print("delivered" if delivered else "missing")
' "$1" <<<"$2"
}

session_command() {
    local route=$1 host=$2 session_id=$3 verb=$4 flag=${5:-}
    if [ "$route" = mac ]; then
        if [ -n "$flag" ]; then
            "${FW_DELEGATE:-$HOME/.local/bin/delegate}" session "$verb" "$session_id" "$flag"
        else
            "${FW_DELEGATE:-$HOME/.local/bin/delegate}" session "$verb" "$session_id"
        fi
    else
        if [ -n "$flag" ]; then
            fw_box_ssh -o BatchMode=yes "$host" \
                "TMPDIR=/srv/lanes/tmp ~/.local/bin/delegate session $verb $session_id $flag"
        else
            fw_box_ssh -o BatchMode=yes "$host" \
                "TMPDIR=/srv/lanes/tmp ~/.local/bin/delegate session $verb $session_id"
        fi
    fi
}

session_send_ruling() {
    local route=$1 host=$2 session_id=$3 ruling_file=$4
    if [ "$route" = mac ]; then
        "${FW_DELEGATE:-$HOME/.local/bin/delegate}" session send "$session_id" - --json <"$ruling_file"
    else
        fw_box_ssh -o BatchMode=yes "$host" \
            "cat | TMPDIR=/srv/lanes/tmp ~/.local/bin/delegate session send $session_id - --json" \
            <"$ruling_file"
    fi
}

# Share the wait/reconcile/resend policy across local and SSH delegate routes.
# Return 0 when resolved, 1 when the initial send failed (Muse may file-fallback),
# and 2 when delivery remains uncertain (do not use a second delivery route).
deliver_session_ruling() {
    local route=$1 host=$2 session_id=$3 ruling_file=$4 lane_name=$5
    local send sendrc disposition command_id watch watchrc logs logsrc outcome resend

    send=$(session_send_ruling "$route" "$host" "$session_id" "$ruling_file" 2>&1)
    sendrc=$?
    if [ "$sendrc" -ne 0 ]; then
        echo "SEND FAILED for #$ticket ($session_id, exit $sendrc): $send" >&2
        return 1
    fi
    disposition=$(send_json_field disposition "$send") || {
        echo "SEND RESPONSE UNREADABLE for #$ticket ($session_id): $send" >&2
        return 2
    }
    command_id=$(send_json_field commandId "$send") || {
        echo "SEND RESPONSE UNREADABLE for #$ticket ($session_id): $send" >&2
        return 2
    }

    case "$disposition" in
        unconsumed|unconfirmed) ;;
        started|steered)
            echo "delivered into the turn: $lane_name ($session_id) — $disposition"
            return 0
            ;;
        *)
            echo "unrecognized send disposition for #$ticket ($session_id): ${disposition:-missing}" >&2
            return 2
            ;;
    esac
    echo "send returned $disposition for $session_id; waiting for the lane to go idle"
    watch=$(session_command "$route" "$host" "$session_id" watch 2>&1)
    watchrc=$?
    if [ "$watchrc" -ne 0 ]; then
        echo "WAIT FAILED for #$ticket ($session_id, exit $watchrc): $watch" >&2
        echo "delivery is uncertain; not sending through another route" >&2
        return 2
    fi
    echo "lane is idle ($session_id)"

    if [ "$disposition" = unconfirmed ]; then
        if [ -z "$command_id" ]; then
            echo "unconfirmed reply had no commandId; delivery is uncertain, not resending" >&2
            return 2
        fi
        logs=$(session_command "$route" "$host" "$session_id" logs --json 2>&1)
        logsrc=$?
        if [ "$logsrc" -ne 0 ]; then
            echo "LOG LOOKUP FAILED for #$ticket ($session_id, exit $logsrc): $logs" >&2
            echo "delivery is uncertain; not sending through another route" >&2
            return 2
        fi
        outcome=$(steer_event_outcome "$command_id" "$logs") || {
            echo "LOG RESPONSE UNREADABLE for #$ticket ($session_id): $logs" >&2
            echo "delivery is uncertain; not sending through another route" >&2
            return 2
        }
        case "$outcome" in
            delivered)
                echo "delivery event confirms commandId $command_id; not resending"
                return 0
                ;;
            unconsumed)
                echo "events confirm unconsumed commandId $command_id; resending once as a fresh turn"
                ;;
            missing)
                echo "commandId is absent from delivery events; resending once as a fresh turn"
                ;;
            *)
                echo "unknown delivery evidence for $command_id; not resending" >&2
                return 2
                ;;
        esac
    else
        echo "unconsumed; resending once as a fresh turn"
    fi

    resend=$(session_send_ruling "$route" "$host" "$session_id" "$ruling_file" 2>&1)
    sendrc=$?
    if [ "$sendrc" -ne 0 ]; then
        echo "RESEND FAILED for #$ticket ($session_id, exit $sendrc): $resend" >&2
        echo "not sending through another route because the resend may have been accepted" >&2
        return 2
    fi
    disposition=$(send_json_field disposition "$resend") || disposition=unknown
    echo "resent once after idle: $lane_name ($session_id) — ${disposition:-unknown}"
    return 0
}

# The selftest refusal guard is deliberately not included in this moved slice.
# The archive has exactly one name shape, `ruling-<ticket>-<rest>.md`, because a
# reader globs for it: bin/lanecheck's NEEDS-RULING probe finds a lane's answers
# with `rulings/ruling-*.md` and reads the ticket out of the name. A ruling
# delivered from a file named anything else archived fine and was invisible to
# that glob, so the probe would call an answered lane unanswered. GRANT-4140-1
# (2026-11-04) was the first: delivered from run/fiber-4140-build-grant.md, it
# landed in the archive under that name and answered nothing as far as the probe
# could see. The name is derived here rather than left to whoever writes the
# file, because a convention I have to remember is the thing that just failed.
#
# A source already in the shape keeps its name — that is what the backfilled
# rulings have. Anything else is prefixed, dropping a leading `fiber-<ticket>-`
# so the ticket is not spelled twice.
mkdir -p "$archive" || exit 1
base="$(basename "$src")"
case "$base" in
    ruling-"$ticket"-*) ;;
    fiber-"$ticket"-*)  base="ruling-$ticket-${base#fiber-"$ticket"-}" ;;
    *)                  base="ruling-$ticket-$base" ;;
esac
dest="$archive/$base"
# A ruling written straight into the archive is already in place; cp would exit
# non-zero on "are identical" and report a failure that did not happen.
# -ef and not a string compare: the same file reached by a relative path and by
# an absolute one is still the same file, and that is how it is usually spelled.
if [ ! "$src" -ef "$dest" ]; then
    cp -p "$src" "$dest" || exit 1
fi
echo "archived: $dest"

# Which lanes get this ruling. The roster's last line per lane is that lane: a
# relaunch appends, never rewrites, so reading the last one and not the first is
# what keeps a ruling off a retired session. A split's lines carry the parent's
# ticket in column 2 and differ only in the session name, so fw_session_split
# tells the lanes apart. The parent's line is read as it always was, retired or
# not; a split counts only while roster-done has not retired it, the same
# time-ordered rule bin/lanecheck applies, so a finished split gets nothing.
lane_lines=""
if [ -f "$R/roster" ]; then
    while IFS=$'\t' read -r l_ts l_t l_host l_sess l_jid _; do
        [ "$l_t" = "$ticket" ] || continue
        l_key=$(fw_session_split "$ticket" "$l_host" "$l_sess")
        lane_lines+="$l_key"$'\t'"$l_host"$'\t'"$l_sess"$'\t'"$l_jid"$'\t'"$l_ts"$'\n'
    done <"$R/roster"
fi
# lane_last KEY: the last roster line of one lane, as host<TAB>session<TAB>jid<TAB>ts.
lane_last() {
    printf '%s' "$lane_lines" | awk -F'\t' -v k="$1" '$1 == k { l = $2 "\t" $3 "\t" $4 "\t" $5 } END { print l }'
}
# split_retired SESSION JID TS: whether roster-done retires that roster line.
split_retired() {
    [ -f "$R/roster-done" ] || return 1
    awk -F'\t' -v t="$ticket" -v s="$1" -v j="$2" -v ts="${3%% *}" '
        $2 != t { next }
        $3 == "" || $3 == s || $3 == j ||
        (j != "" && j != "?" && j != "-" && (index(j, $3) == 1 || index($3, j) == 1)) {
            if ($1 > cut) cut = $1
        }
        END { exit !(cut != "" && ts <= cut) }' "$R/roster-done"
}
t_keys=(); live_splits=()
if [ "$split_set" = 1 ]; then
    t_keys+=("$split")
elif [ "$all_splits" = 0 ]; then
    # The default: the parent lane only, as before splits existed.
    t_keys+=("")
else
    for l_key in $(printf '%s' "$lane_lines" | awk -F'\t' '$1 != "" && !seen[$1]++ { print $1 }'); do
        l_line=$(lane_last "$l_key")
        split_retired "$(printf '%s' "$l_line" | cut -f2)" "$(printf '%s' "$l_line" | cut -f3)" \
            "$(printf '%s' "$l_line" | cut -f4)" && continue
        live_splits+=("$l_key")
    done
    # The parent is a target whenever it has a roster line, and also when no
    # split is live, so a ticket with no roster line still takes the box
    # route below exactly as before.
    parent_line=$(lane_last "")
    if [ -n "$parent_line" ] || [ "${#live_splits[@]}" -eq 0 ]; then
        t_keys+=("")
    fi
    for l_key in ${live_splits[@]+"${live_splits[@]}"}; do
        t_keys+=("$l_key")
    done
fi

# Stamp which report this ruling answers, so lanecheck can tell an answered ask
# from a newer, still-open one. Before this, lanecheck read "a ruling is newer
# than the report" as "the ask is answered" — a time proxy for identity. On
# 2026-11-05 #4131 reported at 16:04:33Z and RULING-4131-3 was archived at
# 16:08:37Z, four minutes later, answering an *earlier* question: the live ask
# read as settled and sat unseen while it held up PR #4205, and #3891 behind it.
#
# The newest report for the ticket at archive time is the one being answered.
# The race: a report landing between writing the ruling and running this script
# gets named instead, and the real ask reads as answered. That fails in the same
# direction as the time rule it replaces, no worse, and only inside that window.
#
# Session-named reports are excluded, because the glob cannot tell a ticket
# number from four hex digits inside a UUID -- and the group it collides with is
# the version field, which on a v4 UUID always starts with `4`. So every ticket
# numbered 4xxx matches names like
# `box-session-d0955307-c0d6-4272-9900-1da6643d3fc0-...`, which is the whole
# current range. Found on 2026-11-06 delivering RULING-4272-6: #4272's lane is a
# mac lane with no inbox file at all, and six Nov-3 session reports claimed the
# match, so the stamp would have named a report from another ticket entirely and
# lanecheck would have gone on calling the lane unanswered.
#
# A session-named report carries no ticket number by design -- the name is the
# delegate session id -- so dropping the whole shape loses nothing. There are 157
# of them here and not one names a ticket.
#
# A ruling and a grant are excluded for the same reason by a different route:
# they name the ticket on purpose, so the glob matches them exactly, and they
# are not reports. On 2026-11-06 RULING-4272-7 stamped
# `surveyor-20261106-ruling-4272-6.md` -- a relay of my own earlier ruling --
# as the report it answered, while the lane's real report sat in
# run/fiber-4272-report.md. lanecheck compares the stamp against the report it
# read, so a stamp naming a ruling never matches and the ask stays open
# forever: the exact failure the stamp was added to end.
#
# And run/fiber-<n>-report.md is a third source, because that is where a Mac
# lane's report lands -- it has no inbox to send to. lanecheck has scanned all
# three since #4040 cost nine hours; this one scanned two, so a Mac lane's
# ruling could not stamp the file lanecheck had just pointed me at.
#
# A split's reports are its own: inbox-send names them <sender>-<stamp>-..., with
# sender box-<n>-<label>, and its report file is fiber-<n>-<label>-report.md. A
# ruling for one split answers only that split's newest report. A ruling with
# no flag answers the ticket's newest, as before.
#
# With --all-splits the ruling reaches several lanes, and lanecheck checks each
# lane's own report against the markers, so each target lane gets a marker for
# its own newest report. The parent's search then skips the splits' inbox
# files, which the ticket-wide pattern would otherwise match.
#
# lane_srcs KEY: set report_srcs to the report files of one lane (empty KEY for
# the ticket-wide search a single parent ruling has always used).
lane_srcs() {
    if [ -n "$1" ]; then
        report_srcs=("$R"/inbox/*-"$ticket"-"$1"-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T*.md
                     "$R"/inbox/read/*-"$ticket"-"$1"-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T*.md
                     "$R"/fiber-"$ticket"-"$1"-report.md)
    else
        report_srcs=("$R"/inbox/*-"$ticket"-*.md
                     "$R"/inbox/read/*-"$ticket"-*.md
                     "$R"/fiber-"$ticket"-report.md)
    fi
}
# stamp_answered SKIP_RE: mark the newest of report_srcs as answered, skipping
# paths that match the extended regex SKIP_RE (empty skips nothing).
stamp_answered() {
    local skip=${1:-'^$'} answered
    answered=$(ls -t "${report_srcs[@]}" 2>/dev/null \
                 | grep -v '/[a-z-]*session-[0-9a-f]\{8\}-' \
                 | grep -v -e '-ruling-' -e '-grant-' | grep -Ev -e "$skip" | head -1)
    if [ -n "$answered" ]; then
        printf '\n<!-- answers-report: %s -->\n' "$(basename "$answered")" >> "$dest"
        echo "answers: $(basename "$answered")"
        # And move it out of the unread pile, because nothing else ever did. By
        # 2026-11-06 run/inbox/ held 49 files, 26 of them long answered, so the
        # count meant nothing and the live asks were invisible inside it -- which
        # is how #4250 sat blocked for five hours with its report in plain sight.
        # The glob above already searches read/, so a moved report still stamps.
        #
        # Only an inbox file moves. run/fiber-<n>-report.md is the path a Mac lane
        # writes its report to and rewrites on its next report, so it is the lane's
        # file, not a message in my pile -- filing it would move a file out from
        # under its writer to clear a pile it was never in.
        case "$answered" in
          */inbox/read/*) : ;;
          */inbox/*) mkdir -p "$R/inbox/read" && mv "$answered" "$R/inbox/read/" \
               && echo "filed: $(basename "$answered") -> run/inbox/read/" ;;
          *) : ;;
        esac
    else
        echo "answers: no report found for $2 — lanecheck falls back to mtime" >&2
    fi
}
if [ "$all_splits" = 0 ]; then
    lane_srcs "$split"
    stamp_answered "" "$ticket"
else
    split_re=$(printf '%s' "$lane_lines" | awk -F'\t' '$1 != "" && !seen[$1]++ { print $1 }' \
                 | sed 's/\./\\./g' | paste -sd'|' -)
    for l_key in "${t_keys[@]}"; do
        lane_srcs "$l_key"
        if [ -n "$l_key" ]; then
            stamp_answered "" "$ticket-$l_key"
        elif [ -n "$split_re" ]; then
            stamp_answered "-$ticket-($split_re)-[0-9]{8}T[^/]*\$" "$ticket"
        else
            stamp_answered "" "$ticket"
        fi
    done
fi

# deliver_lane KEY LINE: deliver the archived ruling to one lane. KEY is a split
# label, or empty for the parent; LINE is that lane's last roster line as
# host<TAB>session<TAB>jid. Returns what the script used to exit with for it.
deliver_lane() {
    local key=$1 inbox_name=$ticket
    [ -z "$key" ] || inbox_name=$ticket-$key
    lanehost=$(printf '%s' "$2" | cut -f1)
    lanesess=$(printf '%s' "$2" | cut -f2)
    # Column 5 is the delegate session id, which is how a muse lane is woken (see
    # the muse branch of the BLIND advice below). Lines written before that column
    # existed leave it empty, so the advice checks before printing a command.
    lanejid=$(printf '%s' "$2" | cut -f3)


    case "${INBOX_HOST:-$lanehost}" in
        mac)
            # Column 5 holds a delegate id for a muse/maclaunch lane and a Claude
            # --bg id for a bglaunch lane, so only the store's list tells them
            # apart. A failed list is loud (switchyard #1865), not read as "not a
            # delegate session"; treating every mac lane as Claude sent #4272 and
            # #4273's rulings to a SendMessage address that does not exist (#1069).
            if [ -n "$lanejid" ]; then
                delegate_bin=${FW_DELEGATE:-$HOME/.local/bin/delegate}
                delegate_command=$delegate_bin
                case "$delegate_bin" in
                    */*) : ;;
                    *) delegate_command=$(command -v "$delegate_bin" 2>/dev/null || true) ;;
                esac
                if [ -z "$delegate_command" ] || [ ! -x "$delegate_command" ]; then
                    echo "delegate lookup failed: binary '$delegate_bin' is missing or not executable; delegate session list lookup could not run." >&2
                    echo "  the archive copy above is the durable record; resolve delivery manually." >&2
                    return 3
                fi

                lookup_output=$("$delegate_bin" session list 2>&1)
                lookup_rc=$?
                if [ "$lookup_rc" -ne 0 ]; then
                    echo "delegate lookup failed: delegate session list failed (exit $lookup_rc): $lookup_output" >&2
                    echo "  the archive copy above is the durable record; resolve delivery manually." >&2
                    return 3
                fi

                if printf '%s\n' "$lookup_output" | awk -v id="$lanejid" 'index($0, id " ") == 1 { found = 1 } END { exit !found }'; then
                    deliver_session_ruling mac "" "$lanejid" "$dest" "$lanesess"
                    delivery_rc=$?
                    if [ "$delivery_rc" -eq 0 ]; then
                        return 0
                    fi
                    echo "  a mac lane has no lane-inbox to fall back to. Resolve delivery manually and say so." >&2
                    return 3
                fi
            fi
            echo "lane $inbox_name is a mac Claude session ($lanesess), which has no inbox file to deliver to." >&2
            echo "  send it yourself: SendMessage to '$lanesess' with the ruling's text." >&2
            echo "  the archive copy above is the durable record." >&2
            return 3
            ;;
        ''|box|muse)
            host=roundhouse-7010-plus-1.local
            ;;
        *)
            host="${INBOX_HOST:-$lanehost}"
            ;;
    esac

    if [ -z "$lanehost" ]; then
        echo "no roster line for #$inbox_name — assuming the box. Check bin/lanecheck." >&2
    fi

    # Push the ticket's run/ files to the box before the ruling that tells the lane
    # to read them. A grant, an admit or an extra written after boxlaunch.sh ran
    # exists only on this Mac, and the lane's own checks read the box: fence-grant
    # --require resolves run/ on the box (fence-grant:49, :263-272), so a granted
    # fence and an ungranted one are indistinguishable there. On 2026-11-06 that
    # cost #4250 two round-trips and ~25 minutes idle after RULING-7 granted its
    # fence -- the same failure box-push.sh's own header records against #4201.
    # Remembering to run it by hand is what failed twice, so the script runs it.
    # Advisory: a push failure is not a reason to withhold the ruling, and
    # box-push.sh exits 1 when a ticket simply has no run/ files yet. It pushes
    # the whole ticket's files, splits' included, so it runs once per ruling.
    if [ "${FW_NO_BOX_PUSH:-}" = "" ] && [ "$pushed" = 0 ]; then
        pushed=1
        push=$(bash "${FW_BOX_PUSH:-$script_dir/box-push.sh}" "$ticket" 2>&1)
        pushrc=$?
        if [ "$pushrc" -eq 0 ]; then
            echo "box-push: $(printf '%s' "$push" | tail -1)"
        else
            echo "box-push did not run clean for #$ticket (exit $pushrc): $push" >&2
            echo "  delivering the ruling anyway; check the lane can see any file it names." >&2
        fi
    fi

    # A muse lane is delivered to by `delegate session send`, not by scp into
    # lane-inbox/. The file route below is read only if a watcher happens to be
    # armed, which is why it ends in a BLIND verdict more often than a delivery;
    # a send puts the ruling in the lane's own turn and returns a disposition that
    # says so. Confirmed live on #4091 and again on #4089 (2026-11-04).
    #
    # This branch exists because its absence was emptying the archive. Delivering a
    # muse lane's ruling by hand was strictly better than this script's scp, so the
    # script got bypassed -- and with it the `cp` above, which is the only thing that
    # populates run/rulings/. On 2026-11-04 #4089 had rulings=0 in the archive with
    # four rulings actually delivered, so pending.sh's RULED column, whose whole job
    # is telling a lane working on an answer from one still waiting, read `-` for
    # every ticket I had answered. The fix is to make the tool's delivery as good as
    # the hand route rather than to resolve to stop using the hand route.
    #
    # One route, not both: the lane brief has lanes act on an in-turn message and
    # drain lane-inbox/ at turn start, so delivering twice makes a lane act on one
    # ruling twice. The scp is the fallback for when the send fails.
    if [ "$lanehost" = muse ] && [ -n "$lanejid" ]; then
        deliver_session_ruling muse "$host" "$lanejid" "$dest" "$lanesess"
        delivery_rc=$?
        if [ "$delivery_rc" -eq 0 ]; then
            return 0
        elif [ "$delivery_rc" -eq 2 ]; then
            return 3
        fi
        echo "  falling back to the lane-inbox file route after the initial send failed; its BLIND verdict below is the real one." >&2
    fi

    if fw_box_is_local; then
        box_inbox="$HOME/lane-inbox/$inbox_name"
        mkdir -p "$box_inbox/read"
        copied="$box_inbox/$base"
        if cp -p -- "$dest" "$copied"; then copy_ok=1; else copy_ok=0; fi
    else
        if scp -q "$dest" "$host:lane-inbox/$inbox_name/$base"; then copy_ok=1; else copy_ok=0; fi
    fi
    if [ "$copy_ok" = 1 ]; then
        # A file in place is read only while the lane has an inbox-wait armed, and
        # lanes forget to re-arm: RULING-4086-7 sat unread for an hour behind a
        # "delivered". Ask inbox-watchers; an unknown answer counts as blind, since
        # a false all-clear is the failure being fixed.
        if fw_box_is_local; then
            watch=$("${FW_INBOX_WATCHERS:-$HOME/.agents/bin/inbox-watchers}" "$box_inbox" 2>/dev/null)
        else
            watch=$("${FW_INBOX_WATCHERS:-$HOME/.agents/bin/inbox-watchers}" --host "$host" "~/lane-inbox/$inbox_name" 2>/dev/null)
        fi
        watchrc=$?
        # Empty output only means "watched" when the check itself ran clean.
        [ "$watchrc" -ne 0 ] && [ -z "$watch" ] && watch="WATCH-ERROR inbox-watchers exit $watchrc"
        # An armed inbox-wait exits the moment it sees the file (it polls every
        # 2 s on the box), so by the time inbox-watchers runs, a lane that read the
        # ruling shows no watcher (switchyard, 2026-11-08: 4301, 4187, 4261 all
        # read theirs behind a BLIND). A lane that read it moved the file out of
        # the inbox, so the file gone within a few seconds is a delivery. Only a
        # clean "not there" (test exit 1) counts; an ssh failure stays blind.
        if [ -n "$watch" ]; then
            for _ in 1 2 3 4; do
                sleep 2
                fw_box_ssh -o BatchMode=yes "$host" "test -e ~/lane-inbox/$inbox_name/$base" 2>/dev/null
                if [ $? -eq 1 ]; then
                    watch=''
                    break
                fi
            done
        fi
        case "$watch" in
            '')
                echo "delivered: $host:lane-inbox/$inbox_name/$base"
                ;;
            *)
                echo "BLIND $inbox_name — the file is in place but NOTHING IS WATCHING $host:lane-inbox/$inbox_name/, so the lane has NOT read this ruling." >&2
                case "$watch" in
                    *WATCH-ERROR*) echo "  watcher state is unknown ($watch); treated as blind." >&2 ;;
                    *) echo "  $watch" >&2 ;;
                esac
                # No armed watcher has two causes that want opposite actions: a lane
                # mid-turn drains its inbox at turn start and re-arms at the end, so
                # it has no watcher while it works and will read this at its next
                # turn start; a lane that stopped without re-arming never will. The
                # drain age separates them cheaply, and the verdict stays BLIND
                # either way, because a false all-clear is the failure being fixed.
                #
                # A muse lane is not a Claude session, so it never appears in
                # `claude agents --json` and that probe called every one of them
                # unknown-so-stopped. Its state lives in `delegate session list`,
                # which also separates a case the Claude probe cannot see: `dead`
                # wants a relaunch, where `idle` wants a send.
                if [ "$lanehost" = muse ] && [ -n "$lanejid" ]; then
                    sess_status=$(fw_box_ssh -o BatchMode=yes "$host" "delegate session list --json" 2>/dev/null </dev/null | python3 -I -c 'import json,sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for s in (data.get("sessions") or []) if isinstance(data, dict) else []:
    if isinstance(s, dict) and s.get("id") == sys.argv[1]:
        st = s.get("status", "")
        print("busy" if st == "running" else st)
        break' "$lanejid" 2>/dev/null)
                else
                    claude_agents_ssh=${BOX_SSH:-${FW_SSH:-}}
                    if [ -z "$claude_agents_ssh" ]; then
                        if [ "$(uname -s)" = Darwin ]; then
                            claude_agents_ssh=ssh
                        else
                            claude_agents_ssh=${FW_BOX_LOCAL:-$script_dir/box-local.sh}
                        fi
                    fi
                    if sess_json=$(bash "$script_dir/claude-agents-timeout" \
                        "${FW_CLAUDE_AGENTS_TIMEOUT:-30}" "$claude_agents_ssh" \
                        -o BatchMode=yes "$host" "claude agents --json" </dev/null 2>/dev/null); then
                        sess_status=$(printf '%s\n' "$sess_json" | python3 -I -c 'import json,sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if not isinstance(data, list):
    sys.exit(0)
for a in data:
    if isinstance(a, dict) and a.get("name") == sys.argv[1]:
        print(a.get("status", ""))
        break' "$lanesess" 2>/dev/null)
                    else
                        sess_status=''
                    fi
                fi
                case "$sess_status" in
                    busy)
                        echo "  MID-TURN: $lanesess is busy, so it is working and drains its inbox at the start of its next turn. Wake it only if it must act before that turn ends." >&2 ;;
                    idle)
                        echo "  STOPPED: $lanesess is idle with nothing armed, so this file sits unread until you wake it." >&2 ;;
                    dead)
                        echo "  DEAD: delegate session $lanejid is dead, so no send reaches it. Relaunch the lane and fold this ruling into the brief; a send would fail silently." >&2 ;;
                    *)
                        echo "  session status unknown ($lanesess not in \`claude agents --json\`): treat it as stopped and wake it." >&2 ;;
                esac
                # A muse lane holds no SendMessage tool and its session name is not a
                # reachable agent, so the advice that works there is the one that
                # wakes it: `delegate session send`, run on the box. Confirmed live
                # on #4091 (session 0be7d5ba, 2026-11-03): piping the ruling in
                # returned disposition "started" and the lane took a fresh turn with
                # its context intact.
                if [ "$sess_status" = busy ]; then
                    : # a busy lane needs no wake route: it reads the file itself
                elif [ "$sess_status" = dead ]; then
                    : # the DEAD line above already says what to do; a send is not it
                elif [ "$lanehost" = muse ] && [ -n "$lanejid" ]; then
                    if fw_box_is_local; then
                        echo "  wake it: delegate session send $lanejid - --json < $dest" >&2
                    else
                        echo "  wake it: ssh -o BatchMode=yes $host \"delegate session send $lanejid - --json\" < $dest" >&2
                    fi
                    echo "  (a muse lane has no SendMessage. Do not relaunch: that starts a second session on the ticket.)" >&2
                else
                    echo "  deliver it by SendMessage to '$lanesess' with the ruling's text. The archive copy above stands." >&2
                fi
                return 4
                ;;
        esac
    else
        echo "DELIVERY FAILED to $host:lane-inbox/$inbox_name/ — the archive copy stands" >&2
        return 1
    fi
}

# Each lane is delivered on its own, and the exit is the worst of them, so a
# split that went BLIND is not hidden behind a parent that was delivered. With
# one lane the exit is that lane's, as it always was.
pushed=0
final_rc=0
for i in "${!t_keys[@]}"; do
    [ -z "${t_keys[$i]}" ] || echo "lane: $ticket-${t_keys[$i]} (split)"
    deliver_lane "${t_keys[$i]}" "$(lane_last "${t_keys[$i]}")"
    lane_rc=$?
    [ "$lane_rc" -le "$final_rc" ] || final_rc=$lane_rc
done
exit "$final_rc"
