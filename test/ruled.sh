#!/usr/bin/env bash
# A ruling waits for idle, then resends only when event history says it was not delivered.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
BIN="$here/../bin"
T=$(mktemp -d "${TMPDIR:-/tmp}/ruled.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/stub" "$T/home"

cat >"$T/stub/delegate" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-} ${2:-}" in
  "session list")
    if [ -n "${DELEGATE_CALLS:-}" ]; then printf '%s\n' "$*" >>"$DELEGATE_CALLS"; fi
    if [ "${LIST_RC:-0}" -ne 0 ]; then
      echo 'session list failed for test' >&2
      exit "$LIST_RC"
    fi
    printf '%s idle pi/model turns=1 /work\n' "$SESSION_ID"
    ;;
  "session watch")
    if [ -n "${DELEGATE_CALLS:-}" ]; then printf '%s\n' "$*" >>"$DELEGATE_CALLS"; fi
    printf 'watch\n' >>"$EVENTS"
    echo idle
    ;;
  "session send")
    if [ -n "${DELEGATE_CALLS:-}" ]; then printf '%s\n' "$*" >>"$DELEGATE_CALLS"; fi
    n=$(cat "$SEND_COUNT")
    n=$((n + 1))
    printf '%s\n' "$n" >"$SEND_COUNT"
    cat >"$T/send-$n"
    printf 'send-%s\n' "$n" >>"$EVENTS"
    if [ "$n" -eq 1 ]; then
      printf '{"ok":true,"disposition":"%s","commandId":"%s"}\n' \
        "$FIRST_DISPOSITION" "$COMMAND_ID"
    else
      echo '{"ok":true,"disposition":"started"}'
    fi
    ;;
  "session logs")
    if [ -n "${DELEGATE_CALLS:-}" ]; then printf '%s\n' "$*" >>"$DELEGATE_CALLS"; fi
    printf 'logs\n' >>"$EVENTS"
    case "$EVENT_OUTCOME" in
      consumed)
        printf '{"ok":true,"lines":[{"kind":"user","commandId":"%s"},{"kind":"steer.replayed","commandIds":["%s"]}]}\n' \
          "$COMMAND_ID" "$COMMAND_ID"
        ;;
      unconsumed)
        printf '{"ok":true,"lines":[{"kind":"steer.unconsumed","commandIds":["%s"]}]}\n' \
          "$COMMAND_ID"
        ;;
      missing) echo '{"ok":true,"lines":[]}' ;;
      *) echo "unexpected event outcome: $EVENT_OUTCOME" >&2; exit 2 ;;
    esac
    ;;
  *) echo "unexpected delegate call: $*" >&2; exit 2 ;;
esac
STUB
cat >"$T/stub/ssh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
command=${!#}
case "$command" in
  *'session watch '* )
    printf 'watch\n' >>"$EVENTS"
    echo idle
    ;;
  *'session send '* )
    n=$(cat "$SEND_COUNT")
    n=$((n + 1))
    printf '%s\n' "$n" >"$SEND_COUNT"
    cat >"$T/send-$n"
    printf 'send-%s\n' "$n" >>"$EVENTS"
    if [ "$n" -eq 1 ]; then
      printf '{"ok":true,"disposition":"%s","commandId":"%s"}\n' \
        "$FIRST_DISPOSITION" "$COMMAND_ID"
    else
      echo '{"ok":true,"disposition":"started"}'
    fi
    ;;
  *'session logs '* )
    printf 'logs\n' >>"$EVENTS"
    case "$EVENT_OUTCOME" in
      consumed)
        printf '{"ok":true,"lines":[{"kind":"user","commandId":"%s"},{"kind":"steer.replayed","commandIds":["%s"]}]}\n' \
          "$COMMAND_ID" "$COMMAND_ID"
        ;;
      unconsumed)
        printf '{"ok":true,"lines":[{"kind":"steer.unconsumed","commandIds":["%s"]}]}\n' \
          "$COMMAND_ID"
        ;;
      missing) echo '{"ok":true,"lines":[]}' ;;
      *) echo "unexpected event outcome: $EVENT_OUTCOME" >&2; exit 2 ;;
    esac
    ;;
  *) echo "unexpected ssh call: $*" >&2; exit 2 ;;
esac
STUB
chmod +x "$T/stub/delegate" "$T/stub/ssh"

case_number=0
failures=0
fail() { echo "FAIL $1" >&2; failures=$((failures + 1)); }

run_case() {
  local route=$1 disposition=$2 outcome=$3 resend=$4 ticket run ruling sid output rc count expected_events expected_count
  case_number=$((case_number + 1))
  ticket=$((5100 + case_number))
  sid="session-$case_number"
  run="$T/run-$case_number"
  ruling="$T/ruling-$ticket.md"
  mkdir -p "$run" "$run/inbox" "$run/rulings"
  printf 'RULING-%s\n' "$ticket" >"$ruling"
  printf '2026-01-01T00:00:00Z\t%s\t%s\t%s\t%s\n' \
    "$ticket" "$route" "fiber-$ticket-build" "$sid" >"$run/roster"
  printf '0\n' >"$T/count-$case_number"
  : >"$T/events-$case_number"
  : >"$T/delegate-calls-$case_number"
  export T SESSION_ID="$sid" FIRST_DISPOSITION="$disposition" EVENT_OUTCOME="$outcome"
  COMMAND_ID="command-$case_number"
  export COMMAND_ID
  export SEND_COUNT="$T/count-$case_number" EVENTS="$T/events-$case_number"
  export DELEGATE_CALLS="$T/delegate-calls-$case_number" LIST_RC=0
  if [ "$route" = mac ]; then
    output=$(HOME="$T/home" FW_RUN="$run" FW_NO_BOX_PUSH=1 \
      FW_DELEGATE="$T/stub/delegate" INBOX_HOST=mac \
      bash "$BIN/ruled.sh" "$ticket" "$ruling" 2>&1) && rc=0 || rc=$?
  else
    output=$(HOME="$T/home" FW_RUN="$run" FW_NO_BOX_PUSH=1 \
      BOX_SSH="$T/stub/ssh" FW_BOX_HOST=fixture \
      bash "$BIN/ruled.sh" "$ticket" "$ruling" 2>&1) && rc=0 || rc=$?
  fi
  count=$(cat "$SEND_COUNT")
  if [ "$disposition" = unconfirmed ]; then
    if [ "$resend" = yes ]; then
      expected_count=2
      expected_events=$'send-1\nwatch\nlogs\nsend-2'
      if [ "$outcome" = unconsumed ]; then
        grep -q 'events confirm unconsumed commandId .*; resending once' <<<"$output" || fail "$route $disposition $outcome reports confirmed drop"
      else
        grep -q 'commandId is absent from delivery events; resending once' <<<"$output" || fail "$route $disposition $outcome reports missing event"
      fi
    else
      expected_count=1
      expected_events=$'send-1\nwatch\nlogs'
      grep -q 'delivery event confirms commandId .*; not resending' <<<"$output" || fail "$route $disposition $outcome reports no resend"
    fi
  else
    expected_count=2
    expected_events=$'send-1\nwatch\nsend-2'
    grep -q 'unconsumed; resending once as a fresh turn' <<<"$output" || fail "$route immediate unconsumed reports resend"
  fi
  if [ "$rc" -ne 0 ] || [ "$count" -ne "$expected_count" ] \
      || [ "$(cat "$EVENTS")" != "$expected_events" ] \
      || [ "$(cat "$T/send-1")" != "RULING-$ticket" ] \
      || { [ "$resend" = yes ] && [ "$(cat "$T/send-2")" != "RULING-$ticket" ]; }; then
    fail "$route $disposition $outcome resend=$resend (rc=$rc count=$count events=$(cat "$EVENTS") output=$output)"
  else
    echo "ok $route-$disposition-$outcome-resend-$resend"
  fi
}

for route in mac muse; do
  run_case "$route" unconfirmed consumed no
  run_case "$route" unconfirmed unconsumed yes
  run_case "$route" unconfirmed missing yes
  run_case "$route" unconsumed ignored yes
done

run_mac_lookup_case() {
  local name=$1 jid_mode=$2 list_rc=$3 delegate=$4 ticket run ruling sid jid
  local output rc count calls expected_calls
  case_number=$((case_number + 1))
  ticket=$((5100 + case_number))
  sid="session-$case_number"
  run="$T/run-$case_number"
  ruling="$T/ruling-$ticket.md"
  mkdir -p "$run" "$run/inbox" "$run/rulings"
  printf 'RULING-%s\n' "$ticket" >"$ruling"
  case "$jid_mode" in
    present) jid=$sid ;;
    claude) jid=0a1b2c3d ;;
    empty) jid= ;;
  esac
  if [ -n "$jid" ]; then
    printf '2026-01-01T00:00:00Z\t%s\tmac\t%s\t%s\n' \
      "$ticket" "fiber-$ticket-build" "$jid" >"$run/roster"
  else
    printf '2026-01-01T00:00:00Z\t%s\tmac\t%s\n' \
      "$ticket" "fiber-$ticket-build" >"$run/roster"
  fi
  printf '0\n' >"$T/count-$case_number"
  : >"$T/events-$case_number"
  : >"$T/delegate-calls-$case_number"
  export T SESSION_ID="$sid" FIRST_DISPOSITION=started EVENT_OUTCOME=missing
  export LIST_RC="$list_rc"
  export SEND_COUNT="$T/count-$case_number" EVENTS="$T/events-$case_number"
  export DELEGATE_CALLS="$T/delegate-calls-$case_number"
  output=$(HOME="$T/home" FW_RUN="$run" FW_NO_BOX_PUSH=1 \
    FW_DELEGATE="$delegate" INBOX_HOST=mac \
    bash "$BIN/ruled.sh" "$ticket" "$ruling" 2>&1) && rc=0 || rc=$?
  count=$(cat "$SEND_COUNT")
  calls=$(cat "$DELEGATE_CALLS")
  case "$name" in
    list-has-id)
      expected_calls=$(printf 'session list\nsession send %s - --json' "$sid")
      if [ "$rc" -ne 0 ] || [ "$count" -ne 1 ] \
          || [ "$calls" != "$expected_calls" ] \
          || ! grep -q 'delivered into the turn' <<<"$output"; then
        fail "$name (rc=$rc count=$count calls=$calls output=$output)"
      else
        echo "ok $name"
      fi
      ;;
    list-lacks-claude-id)
      if [ "$rc" -ne 3 ] || [ "$count" -ne 0 ] \
          || [ "$calls" != "session list" ] \
          || ! grep -q 'is a mac Claude session' <<<"$output" \
          || ! grep -q 'SendMessage to' <<<"$output" \
          || grep -q 'session send' <<<"$calls"; then
        fail "$name (rc=$rc count=$count calls=$calls output=$output)"
      else
        echo "ok $name"
      fi
      ;;
    list-fails)
      if [ "$rc" -ne 3 ] || [ "$count" -ne 0 ] \
          || [ "$calls" != "session list" ] \
          || ! grep -q 'delegate lookup failed: delegate session list failed (exit 1)' <<<"$output" \
          || ! grep -q 'session list failed for test' <<<"$output" \
          || ! grep -q 'archive copy above is the durable record' <<<"$output" \
          || ! grep -q 'resolve delivery manually' <<<"$output" \
          || grep -Eqi 'Claude session|SendMessage' <<<"$output"; then
        fail "$name (rc=$rc count=$count calls=$calls output=$output)"
      else
        echo "ok $name"
      fi
      ;;
    missing-binary)
      if [ "$rc" -ne 3 ] || [ "$count" -ne 0 ] || [ -n "$calls" ] \
          || ! grep -q 'delegate lookup failed: binary .* missing or not executable' <<<"$output" \
          || ! grep -q 'lookup could not run' <<<"$output" \
          || ! grep -q 'archive copy above is the durable record' <<<"$output" \
          || ! grep -q 'resolve delivery manually' <<<"$output" \
          || grep -Eqi 'Claude session|SendMessage' <<<"$output"; then
        fail "$name (rc=$rc count=$count calls=$calls output=$output)"
      else
        echo "ok $name"
      fi
      ;;
    no-delegate-id)
      if [ "$rc" -ne 3 ] || [ "$count" -ne 0 ] || [ -n "$calls" ] \
          || ! grep -q 'is a mac Claude session' <<<"$output" \
          || ! grep -q 'SendMessage to' <<<"$output"; then
        fail "$name (rc=$rc count=$count calls=$calls output=$output)"
      else
        echo "ok $name"
      fi
      ;;
  esac
}

run_mac_lookup_case list-has-id present 0 "$T/stub/delegate"
run_mac_lookup_case list-lacks-claude-id claude 0 "$T/stub/delegate"
run_mac_lookup_case list-fails present 1 "$T/stub/delegate"
run_mac_lookup_case missing-binary present 0 "$T/nonexistent/delegate"
run_mac_lookup_case no-delegate-id empty 0 "$T/stub/delegate"

# Split sub-lanes (#2355). A split's roster line keeps the parent's ticket and
# differs only in its session name, fiber-<n>-<label>[-<phase>]-<hex8>; its
# inbox is lane-inbox/<n>-<label>. scp records where each ruling went, and an
# inbox-watchers stub that prints nothing reads as an armed watcher.
mkdir -p "$T/boxstub"
cat >"$T/boxstub/scp" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${!#}" >>"$SCP_LOG"
STUB
cat >"$T/boxstub/watchers" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$T/boxstub/scp" "$T/boxstub/watchers"

run_box_case() { # name ticket [ruled.sh args...]; roster and reports set up by the caller in $box_run
  local name=$1 ticket=$2
  shift 2
  : >"$T/scp-$name"
  printf 'RULING-%s\n' "$ticket" >"$T/ruling-$ticket-$name.md"
  box_out=$(HOME="$T/home" FW_RUN="$box_run" FW_NO_BOX_PUSH=1 \
    BOX_SSH="$T/stub/ssh" SCP_LOG="$T/scp-$name" \
    FW_INBOX_WATCHERS="$T/boxstub/watchers" PATH="$T/boxstub:$PATH" \
    bash "$BIN/ruled.sh" "$ticket" "$T/ruling-$ticket-$name.md" "$@" 2>&1) && box_rc=0 || box_rc=$?
  box_scp=$(cat "$T/scp-$name")
}
new_box_run() {
  box_run="$T/box-run-$1"
  mkdir -p "$box_run/inbox/read" "$box_run/rulings"
  : >"$box_run/roster-done"
}
box_line() { # ticket session
  printf '2026-01-01T00:00:00Z\t%s\tbox\t%s\t-\n' "$1" "$2" >>"$box_run/roster"
}
host=roundhouse-7010-plus-1.local

# A ticket with no split keeps its one delivery to lane-inbox/<n>, with the
# same output as before: no per-lane header, and the ticket's report stamped.
new_box_run parent-only
box_line 5201 fiber-5201-build-0123abcd
printf 'STATUS: BLOCKED parent\n' >"$box_run/inbox/box-box-5201-20260101T000000Z-1-1.md"
run_box_case parent-only 5201
if [ "$box_rc" -eq 0 ] && [ "$box_scp" = "$host:lane-inbox/5201/ruling-5201-parent-only.md" ] \
    && grep -q "delivered: $host:lane-inbox/5201/ruling-5201-parent-only.md" <<<"$box_out" \
    && grep -q 'answers: box-box-5201-20260101T000000Z-1-1.md' <<<"$box_out" \
    && ! grep -q '^lane: ' <<<"$box_out"; then
  echo "ok split-parent-only-ticket-is-unchanged"
else
  fail "split-parent-only-ticket-is-unchanged (rc=$box_rc scp=$box_scp output=$box_out)"
fi

# By default a ruling is a steer for the parent alone, even with a live split
# whose roster line is the ticket's last.
new_box_run default-parent
box_line 5202 fiber-5202-build-0123abcd
box_line 5202 fiber-5202-ui-build-89abcdef
run_box_case default-parent 5202
if [ "$box_rc" -eq 0 ] && [ "$box_scp" = "$host:lane-inbox/5202/ruling-5202-default-parent.md" ] \
    && ! grep -q '^lane: ' <<<"$box_out"; then
  echo "ok split-default-reaches-the-parent-only"
else
  fail "split-default-reaches-the-parent-only (rc=$box_rc scp=$box_scp output=$box_out)"
fi

# --all-splits reaches the parent and each live split.
new_box_run all-lanes
box_line 5206 fiber-5206-build-0123abcd
box_line 5206 fiber-5206-ui-build-89abcdef
run_box_case all-lanes 5206 --all-splits
if [ "$box_rc" -eq 0 ] \
    && [ "$box_scp" = "$(printf '%s\n%s' "$host:lane-inbox/5206/ruling-5206-all-lanes.md" \
                          "$host:lane-inbox/5206-ui/ruling-5206-all-lanes.md")" ] \
    && grep -q '^lane: 5206-ui (split)' <<<"$box_out" \
    && grep -q "delivered: $host:lane-inbox/5206-ui/" <<<"$box_out"; then
  echo "ok split-all-splits-reaches-every-live-lane"
else
  fail "split-all-splits-reaches-every-live-lane (rc=$box_rc scp=$box_scp output=$box_out)"
fi

# With --all-splits, a split that roster-done has retired gets nothing; the
# parent still does.
new_box_run retired-split
box_line 5203 fiber-5203-build-0123abcd
box_line 5203 fiber-5203-ui-build-89abcdef
printf '2026-01-02T00:00:00Z\t5203\tfiber-5203-ui-build-89abcdef\n' >"$box_run/roster-done"
run_box_case retired-split 5203 --all-splits
if [ "$box_rc" -eq 0 ] && [ "$box_scp" = "$host:lane-inbox/5203/ruling-5203-retired-split.md" ]; then
  echo "ok split-retired-split-gets-no-ruling"
else
  fail "split-retired-split-gets-no-ruling (rc=$box_rc scp=$box_scp output=$box_out)"
fi

# --split <label> reaches that split's inbox alone, and stamps that split's
# newest report even when the parent's is newer.
new_box_run one-split
box_line 5204 fiber-5204-build-0123abcd
box_line 5204 fiber-5204-ui-build-89abcdef
box_line 5204 fiber-5204-api-89abcdef
printf 'STATUS: BLOCKED split\n' >"$box_run/inbox/box-box-5204-ui-20260101T000000Z-1-1.md"
touch -t 202601010000 "$box_run/inbox/box-box-5204-ui-20260101T000000Z-1-1.md"
printf 'STATUS: BLOCKED parent\n' >"$box_run/inbox/box-box-5204-20260101T010000Z-1-1.md"
run_box_case one-split 5204 --split ui
if [ "$box_rc" -eq 0 ] && [ "$box_scp" = "$host:lane-inbox/5204-ui/ruling-5204-one-split.md" ] \
    && grep -q 'answers: box-box-5204-ui-20260101T000000Z-1-1.md' <<<"$box_out" \
    && [ -e "$box_run/inbox/box-box-5204-20260101T010000Z-1-1.md" ]; then
  echo "ok split-flag-targets-one-split"
else
  fail "split-flag-targets-one-split (rc=$box_rc scp=$box_scp output=$box_out)"
fi

# A label boxlaunch could not have launched is refused before anything is archived.
new_box_run bad-label
box_line 5205 fiber-5205-build-0123abcd
run_box_case bad-label 5205 --split plan
if [ "$box_rc" -eq 2 ] && [ -z "$box_scp" ] && grep -q "SPLIT label 'plan'" <<<"$box_out" \
    && [ -z "$(ls "$box_run/rulings")" ]; then
  echo "ok split-flag-refuses-a-bad-label"
else
  fail "split-flag-refuses-a-bad-label (rc=$box_rc scp=$box_scp output=$box_out)"
fi

# --all-splits stamps each target lane's own newest report, in the
# answers-report form lanecheck reads, so no lane's ask stays open behind
# another's. The parent's own report is the oldest here, so its search must
# skip the splits' inbox files that the ticket-wide pattern also matches.
new_box_run all-asks
box_line 5208 fiber-5208-build-0123abcd
box_line 5208 fiber-5208-ui-build-89abcdef
box_line 5208 fiber-5208-api-89abcdef
printf 'STATUS: BLOCKED parent\n' >"$box_run/inbox/box-box-5208-20260101T000000Z-1-1.md"
touch -t 202601010000 "$box_run/inbox/box-box-5208-20260101T000000Z-1-1.md"
printf 'STATUS: BLOCKED ui\n' >"$box_run/inbox/box-box-5208-ui-20260101T010000Z-1-1.md"
touch -t 202601010100 "$box_run/inbox/box-box-5208-ui-20260101T010000Z-1-1.md"
printf 'STATUS: BLOCKED api\n' >"$box_run/fiber-5208-api-report.md"
touch -t 202601010200 "$box_run/fiber-5208-api-report.md"
run_box_case all-asks 5208 --all-splits
markers=$(grep -o 'answers-report: [^ ]*' "$box_run"/rulings/* 2>/dev/null | sed 's/^answers-report: //' | sort)
want=$(printf '%s\n' box-box-5208-20260101T000000Z-1-1.md box-box-5208-ui-20260101T010000Z-1-1.md \
         fiber-5208-api-report.md | sort)
if [ "$box_rc" -eq 0 ] && [ "$markers" = "$want" ] \
    && [ -e "$box_run/inbox/read/box-box-5208-20260101T000000Z-1-1.md" ] \
    && [ -e "$box_run/inbox/read/box-box-5208-ui-20260101T010000Z-1-1.md" ]; then
  echo "ok split-all-splits-answers-each-lanes-report"
else
  fail "split-all-splits-answers-each-lanes-report (rc=$box_rc markers=$markers output=$box_out)"
fi

# --split and --all-splits together are refused before anything is archived.
new_box_run both-flags
box_line 5207 fiber-5207-build-0123abcd
box_line 5207 fiber-5207-ui-build-89abcdef
run_box_case both-flags 5207 --split ui --all-splits
if [ "$box_rc" -eq 2 ] && [ -z "$box_scp" ] && grep -q 'cannot be combined' <<<"$box_out" \
    && [ -z "$(ls "$box_run/rulings")" ]; then
  echo "ok split-flag-with-all-splits-is-refused"
else
  fail "split-flag-with-all-splits-is-refused (rc=$box_rc scp=$box_scp output=$box_out)"
fi

[ "$failures" -eq 0 ]
