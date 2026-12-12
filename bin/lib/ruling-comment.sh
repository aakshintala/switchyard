# Fetch and issue-check a GitHub issue comment used as a recorded ruling.
# Callers provide repo and issue. check_round_grant also reads state, pr,
# grant_comment_count and round_grant_limited; it sets grant_round and grant_url.
# The optional mode is "verify": that caller may accept a grant already
# recorded for the current round, while "fix" requires a fresh next-round grant.
# Failures are reported through ruling_comment_failure as fetch, issue or author.
fetch_issue_comment() {
  local comment_id="$1" comment_json="$2" comment_error="$3" alternate_issue="${4:-}"
  ruling_comment_failure=""
  ruling_comment_error=""
  ruling_comment_issue_number=""
  if ! gh api "repos/$repo/issues/comments/$comment_id" >"$comment_json" 2>"$comment_error"; then
    ruling_comment_error="$(head -n 1 "$comment_error" 2>/dev/null || true)"
    rm -f "$comment_json" "$comment_error"
    ruling_comment_failure=fetch
    return 1
  fi
  ruling_comment_issue_number="$(jq -r --arg repo "$repo" '
    if (.issue_url | type) == "string"
      and (.issue_url | contains("/repos/" + $repo + "/issues/"))
    then try (.issue_url | capture("/issues/(?<number>[0-9]+)$").number) catch ""
    else "" end
  ' "$comment_json" 2>/dev/null || true)"
  if ! jq -e --arg repo "$repo" --arg issue "$issue" --arg alternate_issue "$alternate_issue" '
    type == "object" and (.body | type == "string")
      and (.issue_url | type == "string")
      and (.issue_url | contains("/repos/" + $repo + "/"))
      and ((($issue != "") and (.issue_url | endswith("/issues/" + $issue)))
        or (($alternate_issue != "") and (.issue_url | endswith("/issues/" + $alternate_issue))))
  ' "$comment_json" >/dev/null 2>&1; then
    rm -f "$comment_json" "$comment_error"
    ruling_comment_failure=issue
    return 1
  fi
  if ! jq -e '
    .author_association == "OWNER"
      or .author_association == "MEMBER"
      or .author_association == "COLLABORATOR"
  ' "$comment_json" >/dev/null 2>&1; then
    rm -f "$comment_json" "$comment_error"
    ruling_comment_failure=author
    return 1
  fi
  return 0
}

# Validate a single round grant after any caller-specific fetch has populated
# the comment JSON. State access is supplied as a function taking get <key>.
check_round_grant() {
  local comment_json="$1" comment_id="$2" round="$3" state_fn="$4"
  local comment_error="${comment_json%.json}.err" next_round grant_value grant_id key_round
  local grant_mode="${5:-fix}" fix_round_verified="${6:-}" grant_round_expected exempt_key=0 current_round_grant
  local created_at verdict_at journal_path journal_line journal_stamp journal_stamp_candidate journal_event
  local grant_count grant_number body_row existing_grant_id existing_comment_json existing_comment_error existing_created_at stale_grant
  grant_round=""
  grant_url=""
  ruling_comment_failure=""
  ruling_comment_hint=""
  case "$comment_id" in
    ''|*[!0-9]*) ruling_comment_failure=bad-id; return 1 ;;
  esac
  if [ ! -s "$comment_json" ]; then
    if ! fetch_issue_comment "$comment_id" "$comment_json" "$comment_error" "${pr:-}"; then
      return 1
    fi
  fi
  next_round=$((round + 1))
  grant_round_expected="$next_round"
  if [ "$grant_mode" = verify ] && [ "$round" -gt 0 ]; then
    current_round_grant="$("$state_fn" get "grant.$round" 2>/dev/null || true)"
    if [ "${current_round_grant%% *}" = "$comment_id" ]; then
      # tkt-fix already consumed this grant to dispatch the round now being
      # verified. It is valid here, but only for this exact recorded round.
      exempt_key="$round"
    elif [[ "$fix_round_verified" =~ ^[0-9]+$ ]] \
      && [ "$("$state_fn" get "fix_round.$fix_round_verified.grant" 2>/dev/null || true)" = "$comment_id" ]; then
      # Fix-round and grant numbering can drift apart after a reset: the grant
      # tkt-fix recorded for the fix round being verified sits under the
      # grant.<k> key that holds its id, not necessarily grant.$round.
      key_round=1
      while [ "$key_round" -le "$round" ]; do
        grant_value="$("$state_fn" get "grant.$key_round" 2>/dev/null || true)"
        if [ -n "$grant_value" ] && [ "${grant_value%% *}" = "$comment_id" ]; then
          exempt_key="$key_round"
        fi
        key_round=$((key_round + 1))
      done
    fi
    [ "$exempt_key" -eq 0 ] || grant_round_expected="$exempt_key"
  fi
  key_round=1
  while [ "$key_round" -le "$round" ]; do
    grant_value="$("$state_fn" get "grant.$key_round" 2>/dev/null || true)"
    grant_id="${grant_value%% *}"
    if [ -n "$grant_value" ] && [ "$grant_id" = "$comment_id" ] \
      && [ "$key_round" -ne "$exempt_key" ]; then
      ruling_comment_failure=reused
      ruling_comment_hint="grant comment $comment_id has already been consumed; post a new ruling comment with \`grants: round $next_round\` and retry with --ruling <comment id>"
      return 1
    fi
    key_round=$((key_round + 1))
  done
  verdict_at="$("$state_fn" get verdict_at 2>/dev/null || true)"
  if [ -z "$verdict_at" ]; then
    journal_path="${state%.state}.journal"
    journal_stamp=""
    if [ -r "$journal_path" ]; then
      while IFS= read -r journal_line; do
        journal_stamp_candidate="${journal_line%% *}"
        journal_event="${journal_line#* }"
        case "$journal_event" in
          'tkt-fix FIX-'*|'tkt-fix PUSHED'|'tkt-fix PUSHED '*|'tkt-build APPROVE'|'tkt-build APPROVE '*|'tkt-build CHANGES'|'tkt-build CHANGES '*|'tkt-verify FIX-OK'|'tkt-verify FIX-OK '*)
            journal_stamp="$journal_stamp_candidate" ;;
        esac
      done <"$journal_path"
    fi
    verdict_at="$journal_stamp"
    # A legacy tkt-verify FIX-INCOMPLETE was not journaled. The grants: round <n>
    # form is new, so no comment that predates this change can carry it.
  fi

  grant_value="$("$state_fn" get "grant.$next_round" 2>/dev/null || true)"
  if [ -n "$grant_value" ] && [ "${grant_value%% *}" != "$comment_id" ]; then
    # The round grant.<next_round> covers is still open: no verify has advanced
    # round since that grant was recorded (every fix attempt ended BLOCKED).
    existing_grant_id="${grant_value%% *}"
    stale_grant=0
    if [[ "$existing_grant_id" =~ ^[0-9]+$ ]] \
      && [[ "$verdict_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
      existing_comment_json="${comment_json%.json}.grant-${existing_grant_id}.json"
      existing_comment_error="${comment_json%.json}.grant-${existing_grant_id}.err"
      if fetch_issue_comment "$existing_grant_id" "$existing_comment_json" "$existing_comment_error" "${pr:-}"; then
        existing_created_at="$(jq -r 'if (.created_at | type) == "string" then .created_at else "" end' "$existing_comment_json" 2>/dev/null || true)"
        if [[ "$existing_created_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
          && ! (LC_ALL=C; [[ "$existing_created_at" > "$verdict_at" ]]); then
          stale_grant=1
        fi
      fi
      rm -f "$existing_comment_json" "$existing_comment_error"
    fi
    if [ "$stale_grant" -ne 1 ]; then
      ruling_comment_failure=round-open
      ruling_comment_hint="round $next_round is still open under grant.$next_round ($existing_grant_id); resume the blocked fix job with tkt-fix <state> --verify --resume <job id> --prompt <file>, or rerun with --ruling $existing_grant_id"
      return 1
    fi
  fi

  created_at="$(jq -r 'if (.created_at | type) == "string" then .created_at else "" end' "$comment_json" 2>/dev/null || true)"
  if [[ ! "$created_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || [[ ! "$verdict_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    ruling_comment_failure=stale
    ruling_comment_hint="grant comment is stale for the current round; post a new ruling comment with \`grants: round $grant_round_expected\` and pass its id with --ruling"
    return 1
  fi
  if ! (LC_ALL=C; [[ "$created_at" > "$verdict_at" ]]); then
    ruling_comment_failure=stale
    ruling_comment_hint="grant comment is stale for the current round; post a new ruling comment with \`grants: round $grant_round_expected\` and pass its id with --ruling"
    return 1
  fi

  grant_count=0
  grant_number=""
  while IFS= read -r body_row || [ -n "$body_row" ]; do
    body_row="${body_row%$'\r'}"
    case "$body_row" in
      grants:*)
        grant_count=$((grant_count + 1))
        if [[ "$body_row" =~ ^grants:\ round\ ([0-9]+)$ ]]; then
          grant_number="${BASH_REMATCH[1]}"
        else
          grant_number="invalid"
        fi
        ;;
    esac
  done < <(jq -r '.body' "$comment_json")
  if [ "$grant_count" -ne 1 ] || [ "$grant_number" != "$grant_round_expected" ] \
    || [ "${grant_comment_count:-1}" -gt 1 ]; then
    ruling_comment_failure=bad-grant
    if [ "${grant_comment_count:-1}" -gt 1 ]; then
      ruling_comment_hint="state round=$round; only one grants-bearing ruling per run; use one --ruling comment with \`grants: round $grant_round_expected\` (other --ruling comments may carry refutes:)"
    else
      ruling_comment_hint="state round=$round; this grant must read \`grants: round $grant_round_expected\` on a single line"
    fi
    return 1
  fi
  if [ "${round_grant_limited:-0}" -ne 1 ]; then
    ruling_comment_failure=not-limited
    return 1
  fi
  grant_round="$grant_round_expected"
  grant_url="$(jq -r '.html_url // ""' "$comment_json" 2>/dev/null || true)"
  return 0
}

record_round_grant() {
  local comment_id="$1" url="$2" round="$3" state_fn="$4" existing
  existing="$("$state_fn" get "grant.$round" 2>/dev/null || true)"
  if [ "${existing%% *}" != "$comment_id" ]; then
    "$state_fn" set "grant.$round" "$comment_id $url"
    "$state_fn" journal "ruling $url grants round $round"
  fi
}

# Append the first stderr line captured by fetch_issue_comment to its caller's
# refusal detail. Keep this formatting shared across all ruling-comment paths.
ruling_comment_fetch_detail() {
  local detail="$1"
  [ -z "${ruling_comment_error:-}" ] || detail="$detail: $ruling_comment_error"
  printf '%s' "$detail"
}
