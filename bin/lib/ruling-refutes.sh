#!/usr/bin/env bash
# Shared parsing, matching and row-marking for issue-comment refutations.
# Call after findings-history.sh, review-verdict.sh and verify-section.sh; callers map
# ruling_refutes_failure* and ruling_refutes_drift_* to their own refusal
# format, and initialize the arrays ruling_refute_{ids,urls,prefixes,bases};
# a bases entry is the newline-joined rows its refutes: line covers.
# Keep refusal/emit mapping in each caller, since their emit contracts differ;
# only the candidate-row printer is shared.

ruling_match_reset() {
  ruling_match_seen=()
  ruling_match_keys=()
  ruling_match_count=0
  ruling_match_base=""
  ruling_match_matched=()
}

ruling_match_begin() {
  ruling_match_reset
  # Entries are "<source><TAB><base>", in first-seen order.
  ruling_match_candidates=()
}

# Succeed when the first argument is a line of the newline-joined second one.
ruling_bases_have() { case $'\n'"$2"$'\n' in *$'\n'"$1"$'\n'*) return 0 ;; esac; return 1; }

# Succeed when the first argument equals any later one.
ruling_match_has() {
  local needle="$1" item
  shift
  for item in "$@"; do
    [ "$item" != "$needle" ] || return 0
  done
  return 1
}

# Succeed when the validated rulings refute every open row in the current
# findings file and posted findings history. The optional third argument
# limits priorities (default 123); no open rows returns false.
ruling_refutes_all_open_rows() {
  local findings_file="$1" history_file="$2" priorities="${3:-123}"
  local source_kind source row base status severity refuted_bases status_row
  refuted_bases="$(IFS=$'\n'; printf '%s' "${ruling_refute_bases[*]+${ruling_refute_bases[*]}}")"
  ruling_open_rows=0
  ruling_all_open_rows_refuted=1
  for source_kind in current history; do
    if [ "$source_kind" = current ]; then source="$findings_file"; else source="$history_file"; fi
    [ -n "$source" ] && [ -r "$source" ] || continue
    while IFS= read -r row; do
      base="$(findings_row_base "$row")"
      base="$(normalize_finding_line "$base")"
      case "$base" in
        P1\ *) severity=1 ;;
        P2\ *) severity=2 ;;
        P3\ *) severity=3 ;;
        *) continue ;;
      esac
      case "$priorities" in *"$severity"*) ;; *) continue ;; esac
      status=open
      if [ "$source_kind" = history ]; then
        status="$(findings_row_status "$row")"
        [ -n "$status" ] || status=open
      else
        status_row="$(printf '%s' "$row" | sed -e 's/[[:space:]]*$//')"
        finding_row_is_closed "" "$status_row" && status=closed
      fi
      [ "$status" = open ] || continue
      ruling_open_rows=$((ruling_open_rows + 1))
      if ! ruling_bases_have "$base" "$refuted_bases"; then
        ruling_all_open_rows_refuted=0
      fi
    done <"$source"
  done
  [ "$ruling_open_rows" -gt 0 ] && [ "$ruling_all_open_rows_refuted" -eq 1 ]
}

ruling_match_file() {
  local prefix="$1" path="$2" kind="$3" row base status entry candidate_source boundary_match key status_row
  # A ruling may copy the row's markup; compare both sides without it.
  prefix="$(normalize_finding_line "$prefix")"
  case "$kind" in history) candidate_source='posted round' ;; *) candidate_source='findings file' ;; esac
  [ -n "$path" ] && [ -r "$path" ] || return 0
  while IFS= read -r row; do
    base="$(findings_row_base "$row")"
    base="$(normalize_finding_line "$base")"
    # This follows findings_row_base/normalisation; keep its internal class separate from raw input rows.
    case "$base" in P1\ *|P2\ *|P3\ *) ;; *) continue;; esac
    status=open
    if [ "$kind" = history ]; then
      status="$(findings_row_status "$row")"
      [ -n "$status" ] || status=open
    else
      status_row="$(printf '%s' "$row" | sed -e 's/[[:space:]]*$//')"
      finding_row_is_closed "" "$status_row" && status=closed
    fi
    [ "$status" = open ] || continue

    entry="$candidate_source"$'\t'"$base"
    ruling_match_has "$entry" ${ruling_match_candidates[@]+"${ruling_match_candidates[@]}"} \
      || ruling_match_candidates+=("$entry")

    boundary_match=0
    case "$base" in
      # `:` may run into a line number (path:N); `,` `.` `;` end a token only
      # before a space or at the end, so a path prefix can't match a longer filename.
      "$prefix"|"$prefix "*|"$prefix":*|"$prefix",|"$prefix",\ *|"$prefix".|"$prefix".\ *|"$prefix"\;|"$prefix"\;\ *) boundary_match=1 ;;
    esac
    [ "$boundary_match" -eq 1 ] || continue
    ruling_match_has "$entry" ${ruling_match_matched[@]+"${ruling_match_matched[@]}"} \
      || ruling_match_matched+=("$entry")

    ! ruling_match_has "$base" ${ruling_match_seen[@]+"${ruling_match_seen[@]}"} || continue
    ruling_match_seen+=("$base")
    # Rows sharing severity and path:line are one finding reworded; the match keeps every base, newline-joined.
    ruling_match_base="${ruling_match_base:+$ruling_match_base$'\n'}$base"
    key="${base#* }"; key="${key%% *}"
    case "$key" in ?*:[0-9]*) key="${base%% *} $key" ;; *) key="$base" ;; esac
    ! ruling_match_has "$key" ${ruling_match_keys[@]+"${ruling_match_keys[@]}"} || continue
    ruling_match_keys+=("$key")
    ruling_match_count=$((ruling_match_count + 1))
  done <"$path"
}

# Match across every source before considering a line-drift fallback. If the
# line-numbered prefix misses everywhere, retry with severity and path only;
# the ordinary row-key count then preserves ambiguity for multiple lines.
ruling_match_sources() {
  local prefix="$1" source_index fallback_prefix
  local -a sources=("${@:2}")
  prefix="$(normalize_finding_line "$prefix")"
  for ((source_index = 0; source_index < ${#sources[@]}; source_index += 2)); do
    ruling_match_file "$prefix" \
      "${sources[$((source_index + 1))]}" \
      "${sources[$source_index]}"
  done
  [ "$ruling_match_count" -eq 0 ] || return 0
  [[ "$prefix" =~ ^(P[123] [^[:space:]]+):[0-9]+$ ]] || return 0
  fallback_prefix="${BASH_REMATCH[1]}"

  # Keep the candidates from the first pass for useful no-match diagnostics,
  # but discard its empty result before matching all sources by path.
  ruling_match_reset
  for ((source_index = 0; source_index < ${#sources[@]}; source_index += 2)); do
    ruling_match_file "$fallback_prefix" \
      "${sources[$((source_index + 1))]}" \
      "${sources[$source_index]}"
  done
}

# After a no-match or ambiguous ruling_refutes_validate_file failure, print the
# open rows it saw (no-match) or the rows the prefix matched (ambiguous) to
# stderr: at most 20, each cut to 100 characters, labelled by source. A row
# found in both sources prints once, with both labels.
ruling_refutes_print_candidates() {
  local failure="$1" label="${2:-review-pr}" entry row source total limit index found
  local -a entries=() rows=() sources=()
  case "$failure" in
    ambiguous) entries=(${ruling_match_matched[@]+"${ruling_match_matched[@]}"}) ;;
    no-match) entries=(${ruling_match_candidates[@]+"${ruling_match_candidates[@]}"}) ;;
    *) return 0 ;;
  esac
  for entry in ${entries[@]+"${entries[@]}"}; do
    source="${entry%%$'\t'*}"
    row="${entry#*$'\t'}"
    found=""
    for index in ${rows[@]+"${!rows[@]}"}; do
      [ "${rows[$index]}" != "$row" ] || { found="$index"; break; }
    done
    if [ -n "$found" ]; then
      sources[$found]="${sources[$found]}, $source"
    else
      rows+=("$row")
      sources+=("$source")
    fi
  done
  total="${#rows[@]}"
  if [ "$total" -eq 0 ]; then
    echo "$label: no open candidate rows" >&2
    return 0
  fi
  limit="$total"
  [ "$limit" -le 20 ] || limit=20
  for ((index = 0; index < limit; index++)); do
    row="${rows[$index]}"
    [ "${#row}" -le 100 ] || row="${row:0:100}..."
    echo "$label: open candidate [${sources[$index]}]: $row" >&2
  done
  [ "$total" -le "$limit" ] || echo "$label: ... $((total - limit)) more candidate rows" >&2
}

# Note, in ruling_refutes_notes, a refutes line that holds several row prefixes
# (#2545): a second ` P[123] <token with / or .ext>` after the first prefix.
# The line applies as written; callers print the notes.
ruling_refutes_note_multi() {
  local rest="${1:2}" count=1 re='[[:space:]]P[123][[:space:]]+[^[:space:]]*(/|\.[A-Za-z0-9])'
  while [[ "$rest" =~ $re ]]; do
    count=$((count + 1))
    rest="${rest#*"${BASH_REMATCH[0]}"}"
  done
  [ "$count" -le 1 ] || ruling_refutes_notes+=("refutes line holds $count prefixes; write one refutes: line per row: ${1:0:80}")
}

# Parse and validate every column-0 refutes: line in one ruling comment.
# Failure details are returned in ruling_refutes_failure{,_id,_prefix}; success
# appends the validated rows to the caller's ruling_refute_* arrays.
ruling_refutes_validate_file() {
  local comment_id="$1" comment_url="$2" refutes_file="$3"
  local ruling_line ruling_prefix full_prefix cut_prefix alt
  local -a match_sources=("${@:4}")
  local ruling_refutes_pattern='^P[123] ([^[:space:]]|[^[:space:]].*[^[:space:]])$'
  ruling_refutes_failure=""
  ruling_refutes_failure_id="$comment_id"
  ruling_refutes_failure_prefix=""
  ruling_refutes_hint=""
  ruling_refutes_notes=()
  while IFS= read -r ruling_line || [ -n "$ruling_line" ]; do
    ruling_line="${ruling_line%$'\r'}"
    case "$ruling_line" in
      'refutes: '*) ruling_prefix="${ruling_line#refutes: }" ;;
      *) ruling_prefix="${ruling_line#refutes:}" ;;
    esac
    if [[ ! "$(normalize_finding_line "$ruling_prefix")" =~ $ruling_refutes_pattern ]]; then
      ruling_refutes_failure=bad-refutes
      ruling_refutes_hint='line must start with P1, P2 or P3 followed by a space and the row text (for example, `refutes: P2 bin/x:12 ...`).'
      return 1
    fi
    ruling_match_begin
    ruling_match_sources "$ruling_prefix" "${match_sources[@]}"
    full_prefix="$ruling_prefix"
    if [ "$ruling_match_count" -eq 0 ]; then
      # A reason may follow the row prefix on the same line, after ", " or " — ".
      cut_prefix="${ruling_prefix%%, *}"
      alt="${ruling_prefix%% — *}"
      [ "${#alt}" -ge "${#cut_prefix}" ] || cut_prefix="$alt"
      if [ "$cut_prefix" != "$ruling_prefix" ] \
        && [[ "$(normalize_finding_line "$cut_prefix")" =~ $ruling_refutes_pattern ]]; then
        ruling_match_begin
        ruling_match_sources "$cut_prefix" "${match_sources[@]}"
        if [ "$ruling_match_count" -eq 0 ]; then
          ruling_match_begin
          ruling_match_sources "$ruling_prefix" "${match_sources[@]}"
        else
          ruling_prefix="$cut_prefix"
        fi
      fi
    fi
    if [ "$ruling_match_count" -eq 0 ]; then
      ruling_refutes_failure=no-match
      ruling_refutes_failure_prefix="$full_prefix"
      ruling_refutes_hint='Use a column-0 `refutes: <row prefix>` line; the prefix starts with `P<n> `, ends where the row has a space, a `:`, or a `,`, `.` or `;` followed by a space or the row'"'"'s end, and matches exactly one open row. Put any reason on the next line, or after `, ` or ` — ` on the same line. Omit `:<line>` from the prefix to avoid line drift.'
      return 1
    fi
    if [ "$ruling_match_count" -ne 1 ]; then
      ruling_refutes_failure=ambiguous
      ruling_refutes_failure_prefix="$ruling_prefix"
      return 1
    fi
    ruling_refutes_note_multi "$full_prefix"
    ruling_refute_ids+=("$comment_id")
    ruling_refute_urls+=("$comment_url")
    ruling_refute_prefixes+=("$ruling_prefix")
    ruling_refute_bases+=("$ruling_match_base")
  done <"$refutes_file"
}

# True when a refute prefix stops at the location: `P<n> <path>` or
# `P<n> <path>:<line>`, with any trailing space, punctuation or dash.
ruling_refute_prefix_is_location_only() {
  local prefix
  prefix="$(normalize_finding_line "$1")"
  while :; do
    case "$prefix" in
      *[[:space:][:punct:]]) prefix="${prefix%?}" ;;
      *—|*–) prefix="${prefix%?}" ;;
      *) break ;;
    esac
  done
  [[ "$prefix" =~ ^P[123][[:space:]]+[^[:space:]]+$ ]]
}

# True when the journal ($1) holds a `ruling <url> refutes <prefix>` line.
ruling_refutes_journaled() { [ -r "$1" ] && grep -q ' ruling [^ ]* refutes ' "$1"; }

# Re-establish a journaled refute from GitHub (#2532): the journal is writable
# by a lane, so its text alone is never trusted. Succeeds when comment <url>
# fetches through fetch_issue_comment (same issue/PR and author checks as
# --ruling; $2 is the alternate PR number) and one of its column-0 refutes:
# lines gives prefix $3, whole or cut at ", " / " — ". Each comment is fetched
# once per run, cached under $tmp.
# shellcheck disable=SC2154 # callers set tmp
ruling_carry_comment_ok() {
  local url="$1" alt_pr="$2" prefix="$3" id line rest cut alt want json
  id="${url##*issuecomment-}"
  case "$id" in ''|*[!0-9]*) return 1 ;; esac
  json="$tmp/carry-$id.json"
  if [ ! -e "$tmp/carry-$id.refutes" ] && [ ! -e "$tmp/carry-$id.bad" ]; then
    if fetch_issue_comment "$id" "$json" "$tmp/carry-$id.err" "$alt_pr" \
      && jq -r '.body' "$json" >"$tmp/carry-$id.body" 2>/dev/null; then
      : >"$tmp/carry-$id.refutes"
      while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        case "$line" in
          'refutes: '*) rest="${line#refutes: }" ;;
          'refutes:'*) rest="${line#refutes:}" ;;
          *) continue ;;
        esac
        if declare -F tkt_is_pr_body_finding >/dev/null && tkt_is_pr_body_finding "$rest"; then continue; fi
        printf '%s\n' "$rest" >>"$tmp/carry-$id.refutes"
      done <"$tmp/carry-$id.body"
    else
      : >"$tmp/carry-$id.bad"
    fi
  fi
  [ ! -e "$tmp/carry-$id.bad" ] || return 1
  while IFS= read -r rest; do
    cut="${rest%%, *}"
    alt="${rest%% — *}"
    want="$(normalize_finding_line "$prefix")"
    [ "$(normalize_finding_line "$rest")" != "$want" ] \
      && [ "$(normalize_finding_line "$cut")" != "$want" ] \
      && [ "$(normalize_finding_line "$alt")" != "$want" ] || return 0
  done <"$tmp/carry-$id.refutes"
  return 1
}

# Map line $2 of path $1 from commit $3 to commit $4 through the diff (#2541).
# Prints "<new path> <new line>" and succeeds only when the diff left that line
# untouched: a line inside a changed old range, a path missing at the new
# commit or an unreadable commit gives no mapping. Uses ruling_carry_worktree.
ruling_map_line() {
  local path="$1" line="$2" since_sha="$3" now="$4" wt="${ruling_carry_worktree:-}" status old new newpath diff
  [ -n "$wt" ] && [ -n "$since_sha" ] && [ -n "$now" ] || return 1
  git -C "$wt" rev-parse --verify -q "$since_sha^{commit}" >/dev/null 2>&1 || return 1
  git -C "$wt" rev-parse --verify -q "$now^{commit}" >/dev/null 2>&1 || return 1
  newpath="$path"
  while IFS=$'\t' read -r status old new; do
    case "$status" in
      D*) [ "$old" != "$path" ] || return 1 ;;
      R*) [ "$old" != "$path" ] || newpath="$new" ;;
    esac
  done < <(git -C "$wt" -c core.quotepath=off diff --name-status -M "$since_sha" "$now" 2>/dev/null)
  diff="$(git -C "$wt" -c core.quotepath=off diff -U0 -M "$since_sha" "$now" -- "$path" "$newpath" 2>/dev/null)" || return 1
  printf '%s\n' "$diff" | awk -v path="$newpath" -v line="$line" '
    /^@@ / {
      split($2, o, ","); split($3, n, ",")
      a = substr(o[1], 2) + 0; b = (o[2] == "" ? 1 : o[2] + 0); d = (n[2] == "" ? 1 : n[2] + 0)
      if (b > 0 && line >= a && line <= a + b - 1) { bad = 1; exit }
      end = (b > 0 ? a + b - 1 : a)
      if (end < line) offset += d - b
    }
    END { if (bad) exit 1; printf "%s %d\n", path, line + offset }'
}

# Carry refutes journaled earlier forward (#2532). Reads the `ruling <url>
# refutes <prefix>` lines of the journal ($1) and re-matches each prefix against
# the sources given after it (the same <kind> <file> pairs the passed refutes
# used). A prefix that matches exactly one open row is appended to the
# ruling_refute_* arrays and its index to ruling_refute_carried; none drops it
# silently; several rows skip it with a line in ruling_carry_notes. A
# location-only prefix, or one the arrays already hold, is skipped.
# A `P<n> <path>:<line> <text>` prefix that matches no row is retried with the
# line mapped through the diff from the commit it was journaled at (its
# trailing ` at=<sha>`, else the verify head of the nearest earlier `tkt-fix
# verify round=<n> ... head=<sha>` journal line) to ruling_carry_head, in
# ruling_carry_worktree (#2541). The comment re-check keeps the original prefix.
# ruling_carry_lines gets the journal-form line of each carried refute.
ruling_refutes_carry() {
  local journal="$1" line rest url prefix index seen at since_sha vhead="" mapped new_prefix old_line
  local mapped_path mapped_line carried_suffix check_prefix
  shift
  ruling_carry_lines=()
  ruling_carry_notes=()
  [ -r "$journal" ] || return 0
  local -a done_keys=()
  while IFS= read -r line; do
    case "$line" in
      *" tkt-fix verify round="*" head="*)
        vhead="${line##* head=}"; vhead="${vhead%% *}"; continue ;;
    esac
    case "$line" in *" ruling "*" refutes "*) ;; *) continue ;; esac
    rest="${line#* ruling }"
    url="${rest%% refutes *}"
    prefix="${rest#* refutes }"
    # A mapped carry is journaled with its old line; the original line carries it again.
    case "$prefix" in *" (carried, "*) continue ;; esac
    prefix="${prefix% (carried)}"
    at=""
    if [[ "$prefix" =~ ^(.*)\ at=([0-9a-f]{7,40})$ ]]; then prefix="${BASH_REMATCH[1]}"; at="${BASH_REMATCH[2]}"; fi
    case "$url" in *[[:space:]]*|'') continue ;; esac
    ruling_refute_prefix_is_location_only "$prefix" && continue
    ruling_match_has "$url $prefix" ${done_keys[@]+"${done_keys[@]}"} && continue
    done_keys+=("$url $prefix")
    seen=0
    for ((index = 0; index < ${#ruling_refute_ids[@]}; index++)); do
      if [ "${ruling_refute_urls[$index]}" = "$url" ] && [ "${ruling_refute_prefixes[$index]}" = "$prefix" ]; then
        seen=1
      fi
    done
    [ "$seen" -eq 0 ] || continue
    ruling_match_begin
    ruling_match_sources "$prefix" "$@"
    check_prefix="$prefix"
    carried_suffix=" (carried)"
    if [ "$ruling_match_count" -eq 0 ]; then
      since_sha="${at:-$vhead}"
      if [[ "$prefix" =~ ^(P[123][[:space:]]+)([^[:space:]]+):([0-9]+)(.*)$ ]] \
        && mapped="$(ruling_map_line "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "$since_sha" "${ruling_carry_head:-}")"; then
        mapped_path="${mapped% *}"; mapped_line="${mapped##* }"
        new_prefix="${BASH_REMATCH[1]}$mapped_path:$mapped_line${BASH_REMATCH[4]}"
        old_line="${BASH_REMATCH[3]}"
        [ "$new_prefix" != "$prefix" ] || continue
        for ((index = 0; index < ${#ruling_refute_ids[@]}; index++)); do
          if [ "${ruling_refute_urls[$index]}" = "$url" ] && [ "${ruling_refute_prefixes[$index]}" = "$new_prefix" ]; then
            seen=1
          fi
        done
        [ "$seen" -eq 0 ] || continue
        ruling_match_begin
        ruling_match_sources "$new_prefix" "$@"
        carried_suffix=" (carried, $old_line->$mapped_line at $(git -C "$ruling_carry_worktree" rev-parse "$since_sha")..$(git -C "$ruling_carry_worktree" rev-parse "${ruling_carry_head}"))"
        prefix="$new_prefix"
      fi
    fi
    [ "$ruling_match_count" -ne 0 ] || continue
    if [ "$ruling_match_count" -ne 1 ]; then
      ruling_carry_notes+=("carried refute not applied, it now matches $ruling_match_count rows: $prefix")
      continue
    fi
    if ! ruling_carry_comment_ok "$url" "${ruling_carry_alt_pr:-}" "$check_prefix"; then
      ruling_carry_notes+=("carried refute not applied: comment ${url##*issuecomment-} could not be re-verified")
      continue
    fi
    ruling_refute_ids+=("${url##*issuecomment-}")
    ruling_refute_urls+=("$url")
    ruling_refute_prefixes+=("$prefix")
    ruling_refute_bases+=("$ruling_match_base")
    ruling_refute_carried+=("$((${#ruling_refute_ids[@]} - 1))")
    # shellcheck disable=SC2034 # read by the caller
    ruling_refute_suffix[${#ruling_refute_ids[@]} - 1]="$carried_suffix"
    ruling_carry_lines+=("ruling $url refutes $prefix$carried_suffix")
  done <"$journal"
}

# True when refute index $1 was carried by ruling_refutes_carry.
ruling_refute_is_carried() { ruling_match_has "$1" ${ruling_refute_carried[@]+"${ruling_refute_carried[@]}"}; }

# Copy a source file, mark its refuted rows, then replace the copy with the
# marked output. Failure details are returned in
# ruling_refutes_prepare_failure and ruling_refutes_drift_{id,prefix}.
ruling_refutes_prepare() {
  local source_file="$1" output_file="$2" marked_file="$3"
  ruling_refutes_prepare_failure=""
  ruling_refutes_drift_id=""
  ruling_refutes_drift_prefix=""
  cp "$source_file" "$output_file" || {
    ruling_refutes_prepare_failure=copy
    return 1
  }
  if ! ruling_refutes_mark_rows "$output_file" "$marked_file"; then
    ruling_refutes_prepare_failure=drift
    return 1
  fi
  mv "$marked_file" "$output_file" || {
    ruling_refutes_prepare_failure=prepare
    return 1
  }
}

# Recheck the captured match against the actual verification input, then write
# refuted: annotations under the matching open P1-P3 rows to output_file.
# On drift, return non-zero with ruling_refutes_drift_{id,prefix} set.
ruling_refutes_mark_rows() {
  local source_file="$1" output_file="$2"
  local ruling_index row row_base row_status
  ruling_refutes_drift_id=""
  ruling_refutes_drift_prefix=""
  for ruling_index in "${!ruling_refute_ids[@]}"; do
    ruling_match_begin
    ruling_match_sources "${ruling_refute_prefixes[$ruling_index]}" history "$source_file"
    row_status=0
    for row_base in ${ruling_match_seen[@]+"${ruling_match_seen[@]}"}; do
      ruling_bases_have "$row_base" "${ruling_refute_bases[$ruling_index]}" || row_status=1
    done
    if [ "$ruling_match_count" -ne 1 ] || [ "$row_status" -ne 0 ]; then
      ruling_refutes_drift_id="${ruling_refute_ids[$ruling_index]}"
      ruling_refutes_drift_prefix="${ruling_refute_prefixes[$ruling_index]}"
      return 1
    fi
  done
  {
    while IFS= read -r row; do
      printf '%s\n' "$row"
      row_base="$(findings_row_base "$row")"
      row_base="$(normalize_finding_line "$row_base")"
      # This follows findings_row_base/normalisation; it is a history class, not raw input validation.
      case "$row_base" in P1\ *|P2\ *|P3\ *) ;; *) continue;; esac
      row_status="$(findings_row_status "$row")"
      [ -n "$row_status" ] || row_status=open
      [ "$row_status" = open ] || continue
      for ruling_index in "${!ruling_refute_ids[@]}"; do
        if ruling_bases_have "$row_base" "${ruling_refute_bases[$ruling_index]}"; then
          printf 'refuted: recorded ruling %s (refutes: %s); text in .review-context/ruling-%s.md\n' \
            "${ruling_refute_urls[$ruling_index]}" \
            "${ruling_refute_prefixes[$ruling_index]}" \
            "${ruling_refute_ids[$ruling_index]}"
        fi
      done
    done <"$source_file"
  } >"$output_file"
}
