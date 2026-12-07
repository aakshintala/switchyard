# Shared parsing of posted review-pr verdict comments. Callers source verify-section.sh first.

review_comment_rows() {
  local repo="$1" pr="$2" comments rows tab
  comments="$(gh api --paginate "repos/$repo/issues/$pr/comments")" || return 1
  rows="$(printf '%s\n' "$comments" | jq -r '
    .[] |
    select((.body // "") | startswith("review-pr: patch-id")) |
    # Only a trusted author can post a verdict; the repo is public (#1790).
    select(.author_association == "OWNER" or .author_association == "MEMBER"
      or .author_association == "COLLABORATOR") |
    [.created_at, (.id | tostring), (.body | split("\n")[0]), (.body | @base64)] | @tsv
  ')" || return 1
  [ -n "$rows" ] || return 0
  tab="$(printf '\t')"
  printf '%s\n' "$rows" | sort -t "$tab" -k1,1 -k2,2n
}

review_header_value() {
  local field="$1" header="$2"
  # Review-mode headers carry the collect run id between the patch-id and
  # the head (review-pr: patch-id <p>, run <r>, head <h>[, ...]); headers
  # without one predate run ids and still parse. Verify-mode headers never
  # carry a run id, so verify pooling reads exactly as before.
  case "$field" in
    patch-id) printf '%s' "$header" | sed -n 's/^review-pr: patch-id \([^,]*\), .*/\1/p' ;;
    head) printf '%s' "$header" | sed -n \
      -e 's/^review-pr: patch-id [^,]*, run [^,]*, head \([0-9a-f]\{40\}\).*/\1/p' \
      -e 's/^review-pr: patch-id [^,]*, head \([0-9a-f]\{40\}\).*/\1/p' ;;
    run) printf '%s' "$header" | sed -n 's/^review-pr: patch-id [^,]*, run \([^,]*\), head .*/\1/p' ;;
    since) printf '%s' "$header" | sed -n 's/.*,[[:space:]]since[[:space:]]\([0-9a-f]\{40\}\)\(,.*\)\{0,1\}$/\1/p' ;;
    # A part review (review-pr --base) names its range base right after the
    # head and since fields, before any free-text full-rereview reason.
    base) printf '%s' "$header" | sed -n -E \
      's/^review-pr: patch-id [^,]*, (run [^,]*, )?head [0-9a-f]{40}(, since [0-9a-f]{40})?, base ([0-9a-f]{40})(, .*)?$/\3/p' ;;
    *) return 2 ;;
  esac
}

# review_rows_for_base ROWS BASE: print the review_comment_rows rows whose
# header base is BASE. An empty BASE keeps only rows with no base, so a
# whole-PR review never reads a part review's rows, nor a part another part's.
review_rows_for_base() {
  local rows="$1" base="$2" row created id header body64
  [ -n "$rows" ] || return 0
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS=$'\t' read -r created id header body64 <<<"$row"
    [ "$(review_header_value base "$header")" = "$base" ] || continue
    printf '%s\n' "$row"
  done <<<"$rows"
}

# review_verdict REPO PR PATCH_ID [BASE]: print the newest trusted review-pr verdict for
# the patch-id. On FIX-INCOMPLETE, return readable P3 findings from that comment.
# With BASE, read only the rows carrying that part base (a part review's own
# range, from its `, base <sha>` header); without it, read exactly as before.
review_verdict() {
  local repo="$1" pr="$2" reviewed_pid="$3" want_base="${4-unset}" rows tab last created id header verdicts axes axis body64 latest_body64 findings_file parsed row_created row_id row_header row_body64 latest_head latest_since latest_run
  local row_run run_axes carries_standards carries_spec run_index run_position i latest_standards_run latest_spec_run latest_standards_position latest_spec_position standards_body64 spec_body64 parse_body64 parse_axis parsed_verdicts parsed_axes axis_entry parse_index
  local -a axis_list=() run_ids=() run_standards_position=() run_specs_position=() parse_body_list=() parse_axis_list=() parsed_verdict_list=()
  rows="$(review_comment_rows "$repo" "$pr")" || return 1
  if [ "$want_base" != unset ]; then
    rows="$(review_rows_for_base "$rows" "$want_base")"
  fi
  tab="$(printf '\t')"
  last="$(printf '%s\n' "$rows" \
    | { grep -E "^.*${tab}review-pr: patch-id ${reviewed_pid}, (run [^,]*, )?head [0-9a-f]{40}(,.*)?${tab}" || true; } \
    | tail -n 1)"
  [ -n "$last" ] || { printf 'missing'; return 0; }
  IFS=$'\t' read -r created id header latest_body64 <<<"$last"
  latest_head="$(review_header_value head "$header")"
  latest_since="$(review_header_value since "$header")"
  latest_run="$(review_header_value run "$header")"
  if [ -z "$latest_run" ]; then
    body64="$(printf '%s\n' "$rows" | while IFS="$tab" read -r row_created row_id row_header row_body64; do
      # A header with no run id predates run ids: pool exactly as before,
      # by the whole header line.
      if [ "$row_header" = "$header" ]; then printf '%s\n' "$row_body64"; fi
    done)"
  else
    # Record each run's newest comment that carries each gating axis; this
    # orders the runs independently by relevant review content.
    run_position=0
    while IFS="$tab" read -r row_created row_id row_header row_body64; do
      [ "$(review_header_value patch-id "$row_header")" = "$reviewed_pid" ] || continue
      [ "$(review_header_value head "$row_header")" = "$latest_head" ] || continue
      [ "$(review_header_value since "$row_header")" = "$latest_since" ] || continue
      row_run="$(review_header_value run "$row_header")"
      [ -n "$row_run" ] || continue
      run_position=$((run_position + 1))
      run_index=-1
      for ((i = 0; i < ${#run_ids[@]}; i++)); do
        if [ "${run_ids[$i]}" = "$row_run" ]; then run_index="$i"; break; fi
      done
      if [ "$run_index" -lt 0 ]; then
        run_index="${#run_ids[@]}"
        run_ids+=("$row_run")
        run_standards_position+=(-1)
        run_specs_position+=(-1)
      fi
      run_axes="$(jq -nr --arg body64 "$row_body64" '
        ($body64 | @base64d | split("\n") |
          map(gsub("[*`]"; "") | gsub("^\\s+|\\s+$"; ""))) as $lines |
        [
          ($lines | map(test("^## standards([[:space:]]|$)") or test("^VERDICT standards:")) | any),
          ($lines | map(test("^## spec([[:space:]]|$)") or test("^VERDICT spec:")) | any)
        ] | @tsv
      ')" || return 1
      IFS=$'\t' read -r carries_standards carries_spec <<<"$run_axes"
      [ "$carries_standards" != true ] || run_standards_position[$run_index]="$run_position"
      [ "$carries_spec" != true ] || run_specs_position[$run_index]="$run_position"
    done <<<"$rows"

    latest_standards_run=""
    latest_spec_run=""
    latest_standards_position=-1
    latest_spec_position=-1
    for ((i = 0; i < ${#run_ids[@]}; i++)); do
      if [ "${run_standards_position[$i]}" -gt "$latest_standards_position" ]; then
        latest_standards_run="${run_ids[$i]}"
        latest_standards_position="${run_standards_position[$i]}"
      fi
      if [ "${run_specs_position[$i]}" -gt "$latest_spec_position" ]; then
        latest_spec_run="${run_ids[$i]}"
        latest_spec_position="${run_specs_position[$i]}"
      fi
    done

    # Pool each selected run separately by gating axis, including all of its
    # split comments. A run selected for both axes is parsed once per axis so
    # an older run's verdict for the other axis cannot leak through.
    standards_body64=""
    spec_body64=""
    while IFS="$tab" read -r row_created row_id row_header row_body64; do
      [ "$(review_header_value patch-id "$row_header")" = "$reviewed_pid" ] || continue
      [ "$(review_header_value head "$row_header")" = "$latest_head" ] || continue
      [ "$(review_header_value since "$row_header")" = "$latest_since" ] || continue
      row_run="$(review_header_value run "$row_header")"
      [ -n "$row_run" ] || continue
      if [ -n "$latest_standards_run" ] && [ "$row_run" = "$latest_standards_run" ]; then
        standards_body64="${standards_body64}${standards_body64:+$'\n'}$row_body64"
      fi
      if [ -n "$latest_spec_run" ] && [ "$row_run" = "$latest_spec_run" ]; then
        spec_body64="${spec_body64}${spec_body64:+$'\n'}$row_body64"
      fi
    done <<<"$rows"
  fi
  if [ -n "$latest_run" ]; then
    for axis in standards spec; do
      if [ "$axis" = standards ]; then parse_body64="$standards_body64"; else parse_body64="$spec_body64"; fi
      [ -n "$parse_body64" ] || continue
      parse_body_list+=("$parse_body64")
      parse_axis_list+=("$axis")
    done
  else
    parse_body_list+=("$body64")
    parse_axis_list+=("")
  fi
  verdicts=""
  axes=""
  for ((parse_index = 0; parse_index < ${#parse_body_list[@]}; parse_index++)); do
    body64="${parse_body_list[$parse_index]}"
    parsed="$(jq -nr --arg body64 "$body64" '
    ($body64 | split("\n") | map(@base64d) | join("\n") | split("\n")) as $lines |
    ($lines[1:] | reduce .[] as $raw (
      {section:"", axes:[], verdicts:[]};
      ($raw | gsub("[*`]"; "") | gsub("^\\s+|\\s+$"; "")) as $line |
      if ($line | test("^review-pr: patch-id")) then
        if .section == "verify" then .verdicts = [] else . end |
        .section = ""
      elif ($line | test("^## (standards|spec|overbuild|verify)([[:space:]]|$)")) then
        ($line | capture("^## (?<section>standards|spec|overbuild|verify)").section) as $section |
        .section = $section |
        if ($section == "standards" or $section == "spec") then .axes += [$section] else . end
      elif ($line | test("^VERDICT overbuild:")) or (.section == "overbuild" and ($line | test("^(VERDICT|FIX-)"))) then .
      elif ($line | test("^VERDICT standards: APPROVE\\.?$")) then .verdicts += ["standards:APPROVE"]
      elif ($line | test("^VERDICT standards: CHANGES\\.?$")) then .verdicts += ["standards:CHANGES"]
      elif ($line | test("^VERDICT spec: APPROVE\\.?$")) then .verdicts += ["spec:APPROVE"]
      elif ($line | test("^VERDICT spec: CHANGES\\.?$")) then .verdicts += ["spec:CHANGES"]
      elif .section == "verify" and ($line | test("^(VERDICT:\\s*)?FIX-OK([.:;,]($|\\s)|$|\\s)")) then .verdicts += ["verify:FIX-OK"]
      elif .section == "verify" and ($line | test("^(VERDICT:\\s*)?FIX-INCOMPLETE([.:;,]($|\\s)|$|\\s)")) then .verdicts += ["verify:FIX-INCOMPLETE"]
      elif ($line | test("^(VERDICT|FIX-)")) and .section != "overbuild" then
        # Tag a malformed line with its axis so a later run for that axis supersedes it.
        .verdicts += ["INVALID" + ((($line | capture("^VERDICT (?<a>standards|spec):")?) | ":" + .a)
          // (if .section == "standards" or .section == "spec" then ":" + .section else "" end))]
      else . end
    )) as $parsed |
    [
      ($parsed.verdicts | if length == 0 then "-" else join(",") end),
      ($parsed.axes | unique | if length == 0 then "-" else join(",") end)
    ] | @tsv
  ')" || return 1
    IFS=$'\t' read -r parsed_verdicts parsed_axes <<<"$parsed"
    parse_axis="${parse_axis_list[$parse_index]}"
    if [ -z "$parse_axis" ]; then
      verdicts="$parsed_verdicts"
      axes="$parsed_axes"
      continue
    fi
    IFS=',' read -r -a parsed_verdict_list <<<"$parsed_verdicts"
    for axis_entry in "${parsed_verdict_list[@]}"; do
      case "$axis_entry" in
        "$parse_axis":*|INVALID|INVALID:"$parse_axis") verdicts="${verdicts}${verdicts:+,}$axis_entry" ;;
      esac
    done
    case ",$parsed_axes," in *",$parse_axis,"*) axes="${axes}${axes:+,}$parse_axis" ;; esac
  done
  [ -n "$verdicts" ] || verdicts="-"
  [ -n "$axes" ] || axes="-"
  case ",$verdicts," in *,INVALID,*|*,INVALID:*) printf 'invalid'; return 0 ;; esac
  if [[ ",$verdicts," == *,verify:FIX-OK,* ]]; then
    # A verify may repeat its FIX-OK line; any other entry beside it is invalid.
    local rest="${verdicts},"
    rest="${rest//verify:FIX-OK,/}"
    [ -z "$rest" ] && printf 'approved' || printf 'invalid'
    return 0
  fi
  case ",$verdicts," in *,verify:FIX-INCOMPLETE,*)
    if [ -n "${unverified:-}" ]; then
      printf 'unverified'
    else
      findings_file="$(mktemp "${TMPDIR:-/tmp}/ship-pr-${pr}-findings.XXXXXX")" || { printf 'incomplete'; return 0; }
      if parse_p3_verify_findings "$latest_body64" "$findings_file"; then
        printf 'incomplete-p3\n'
        cat "$findings_file"
      else
        printf 'incomplete'
      fi
      rm -f "$findings_file"
    fi
    return 0 ;;
  esac
  [ "$axes" != "-" ] || { printf 'missing'; return 0; }
  IFS=',' read -r -a axis_list <<<"$axes"
  for axis in "${axis_list[@]}"; do
    case ",$verdicts," in *",$axis:APPROVE,"*|*",$axis:CHANGES,"*) ;; *) printf 'invalid'; return 0 ;; esac
  done
  case ",$verdicts," in
    *",standards:CHANGES,"*|*",spec:CHANGES,"*)
      # The documented no-real-bug path ships a reviewed CHANGES round without
      # re-review, but only when the caller supplies --unverified-fixes.
      [ -n "${unverified:-}" ] && printf 'unverified' || printf 'changes';;
    *",standards:APPROVE,"*|*",spec:APPROVE,"*) printf 'approved';;
    *) printf 'missing';;
  esac
}

finding_section_heading() {
  local line="$1" heading
  line="$(normalize_finding_line "$line")"
  heading="$(printf '%s' "$line" | sed -E -e 's/^#+[[:space:]]*//' -e 's/:[[:space:]]*$//')"
  case "$heading" in
    Fixed|Open|New|"Not judged") printf '%s' "$heading" ;;
    # The revision form is a single ref token, optionally in a heading or
    # followed by a colon; additional words are prose, even when colon-ended.
    "Fixed at "*|"Not judged at "*)
      if [[ "$heading" =~ ^(Fixed|Not\ judged)\ at\ [^[:space:]]+$ ]]; then
        case "$line" in
          \#*|*:) printf '%s' "${heading%% at *}" ;;
          *) return 1 ;;
        esac
      else
        return 1
      fi ;;
    *) return 1 ;;
  esac
}

section_is_closed() {
  local section="$1"
  [ "$section" = Fixed ] || [ "$section" = "Not judged" ]
}

finding_row_is_closed() {
  local section="$1" line="$2"
  section_is_closed "$section" || [[ "$line" == *": fixed." ]]
}

# review_incomplete_rows FILE: populate the bare P0-P3 rows and whether an
# open P0-P2 row remains. The input is review-pr's digest, which need not have
# a ## verify heading, so inspect the whole file while matching rows raw.
# Only a row's own `: fixed.` suffix closes it here: no brief defines Fixed or
# Not judged headings, and a section rule would let a missing heading hide an
# open P0-P2 row from the reviewed gate.
review_incomplete_rows() {
  local file="$1" line
  REVIEW_INCOMPLETE_ROWS="$(finding_rows verify-output "$file" | head -n 30 || true)"
  REVIEW_INCOMPLETE_HAS_OPEN_P12=0
  [ -n "$REVIEW_INCOMPLETE_ROWS" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="$(printf '%s' "$line" | sed -e 's/[[:space:]]*$//')"
    [[ "$line" == *": fixed." ]] && continue
    if [[ "$line" == P[012]\ * ]]; then REVIEW_INCOMPLETE_HAS_OPEN_P12=1; fi
  done <"$file"
}

parse_p3_verify_findings() {
  local encoded="$1" output="$2" decoded="${2}.comment" line raw_line heading section="" count=0 decoded_ok=1 valid=1 result=1 previous_list_item=0 current_list_item wrapped_continuation
  if ! printf '%s' "$encoded" | base64 -D >"$decoded" 2>/dev/null; then
    if ! printf '%s' "$encoded" | base64 -d >"$decoded" 2>/dev/null; then
      decoded_ok=0
    fi
  fi
  if [ "$decoded_ok" = 1 ]; then
    : >"$output"
    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
      # A closed section ends at prose. Blank lines and list items preserve it,
      # as does an indented non-marker continuation directly under a list item.
      line="$(normalize_finding_line "$raw_line")"
      if heading="$(finding_section_heading "$line")"; then
        section="$heading"
        previous_list_item=0
        continue
      fi
      current_list_item=0
      if printf '%s' "$raw_line" | grep -Eq '^[[:space:]]*(-|[+*]|[0-9]+[.)])[[:space:]]'; then
        current_list_item=1
      fi
      wrapped_continuation=0
      if [ "$previous_list_item" = 1 ] && [ "$current_list_item" = 0 ] \
        && [[ "$raw_line" =~ ^[[:space:]]+[^[:space:]] ]] \
        && ! [[ "$line" =~ ^P[0-9]([^[:alnum:]_]|$) ]]; then
        # An indented priority row is never a continuation: it ends the
        # closed section and is read as a finding (fail closed).
        wrapped_continuation=1
      fi
      if section_is_closed "$section" \
        && [ -n "$(printf '%s' "$raw_line" | tr -d '[:space:]')" ] \
        && [ "$current_list_item" = 0 ] \
        && [ "$wrapped_continuation" = 0 ]; then
        section=""
      fi
      if finding_row_is_closed "$section" "$line"; then
        # A continuation line keeps the list item open for the next wrapped line.
        previous_list_item=$((current_list_item | wrapped_continuation))
        continue
      fi
      if [[ "$line" =~ ^P[0-9]([^[:alnum:]_]|$) ]]; then
        if [[ "$line" =~ ^P3[[:space:]]+[^[:space:]] ]]; then
          printf '%s\n' "$line" >>"$output"
          count=$((count + 1))
        else
          valid=0
          break
        fi
      fi
      previous_list_item="$current_list_item"
    done < <(verify_section_lines <"$decoded")
    [ "$valid" = 1 ] && [ "$count" -gt 0 ] && result=0
  fi
  rm -f "$decoded"
  [ "$result" = 0 ]
}
