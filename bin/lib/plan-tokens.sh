# plan-tokens: shared token reader, path resolver and Files cover rules,
# sourced by bin/plan-check, bin/plan-sweep, bin/tkt-build, bin/tkt-plan and bin/tkt-gate.
# Source it from beside the calling script, with script_dir resolved through
# symlinks as bin/fill-brief does (check-pack refuses a bare dirname "$0"):
#   lib="$script_dir/lib/plan-tokens.sh"
# Every function returns 0 unless stated, and is safe under `set -euo pipefail`.
# Globals, per function:
#   is_path: none. is_symbol: none. is_symbol_shape: none.
#   in_files: reads FILES (|a|b| form), GLOBS (newline list).
#   plan_base: reads PLAN from its argument only.
#   plan_outcome: reads PLAN from its argument only.
#   plan_records: reads PLAN and an optional Files-entry flag from its arguments.
#   expand_token: reads CUR_SEC, GLOBS, portre; appends to GLOBS; calls FN in
#     the current shell (FN must run in the caller's shell: no subshell here).
#   resolve_path: reads dir, rev, tree; sets RES, RES_KIND (found|ambiguous|none).
#   covered: reads FILES, GLOBS.
#   plan_files_pathspecs: reads PLAN and an optional mode from its arguments.
#   portre: a variable (not a function); expand_token reads it.

portre=':[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$'
_plan_file_extensions='rs|md|toml|lua|json|sh|yml|yaml|lock|txt|snap'

# is_path TOKEN: no spaces, and a `/` or a known extension
is_path() {
  case "$1" in
    *" "*) return 1 ;;
  esac
  [[ $1 == */* || $1 =~ \.($_plan_file_extensions)$ ]]
}

# is_symbol_shape TOKEN: true when TOKEN is an identifier or a `::` path of identifiers.
# A trailing `()` is accepted because plan tokens may name a call.
is_symbol_shape() {
  local s="$1" symre='^[A-Za-z_][A-Za-z0-9_]*(::[A-Za-z_][A-Za-z0-9_]*)*$'
  case "$s" in *"()") s="${s%??}" ;; esac
  [[ $s =~ $symre ]]
}

# is_symbol TOKEN: the plan-check symbol rule: an identifier with `_`, `::` or
# an uppercase letter after its first character.
is_symbol() {
  local s="$1"
  case "$s" in *"()") s="${s%??}" ;; esac
  case "$s" in *"{"*) return 1 ;; esac
  is_symbol_shape "$s" || return 1
  case "$s" in *_*|*::*) return 0 ;; esac
  [[ ${s:1} =~ [A-Z] ]]
}

# in_files PATH: true when a Files directory entry is a prefix of PATH,
# or a Files glob pattern matches it
in_files() {
  local f="$1" e g tmp
  tmp="${FILES#|}"
  while [ -n "$tmp" ]; do
    e="${tmp%%|*}"; tmp="${tmp#*|}"
    case "$e" in */) case "$f" in "$e"*) return 0 ;; esac ;; esac
  done
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    # Unquoted $g on purpose: the Files entry is a glob here, not a literal.
    case "$f" in $g) return 0 ;; esac
  done <<<"$GLOBS"
  return 1
}

# plan_base PLAN: the first token of the Base line with backticks stripped, so
# `Base: `abc`` reads as abc. Prints nothing when there is no Base line.
plan_base() {
  awk '/^Base:[[:space:]]/ { gsub(/`/, "", $2); print $2; exit }' "$1"
}

# plan_has_commits_beyond_base WORKTREE BASE: true when HEAD has commits
# beyond the known Base; an absent Base or an unreadable revision is false.
plan_has_commits_beyond_base() {
  local worktree="$1" base="${2:-}" count
  [ -n "$base" ] || return 1
  count="$(git -C "$worktree" rev-list --count "$base..HEAD" 2>/dev/null || printf 0)"
  [ "$count" -gt 0 ]
}

# plan_push_only_hint BRANCH: the sentence tkt-job and tkt-build print when a
# lane resume only has to push, which plan_has_commits_beyond_base decides.
plan_push_only_hint() {
  local branch="${1:-}"
  [ -n "$branch" ] || branch='<branch>'
  printf 'the prompt asks for one push-only action: push %s to origin and open the PR' "$branch"
}

# plan_outcome PLAN: the first token of the Outcome line with backticks
# stripped, read the same way as plan_base. Prints nothing when there is no
# Outcome line.
plan_outcome() {
  awk '/^Outcome:[[:space:]]/ { gsub(/`/, "", $2); print $2; exit }' "$1"
}

# _plan_read_mark: awk regex source for the "(read)" mark, shared by
# plan_records and the Files entry reader so both spot the same mark in any
# case. plan_records also honours the whole words reads, read-only and
# fixture, which stay line-level task marks, not Files entry marks: prose
# after a Files token (such as "reads `other`") never flips the entry.
_plan_read_mark='\(read\)'
# The new mark plan-check reads: the word `new` or `new-confirmed` on the line
# outside backticks. plan_records and the Files reader share it.
_plan_new_word='(^|[^a-z0-9_])new(-confirmed)?([^a-z0-9_]|$)'
_plan_unresolved_new_hint='add (new) to the line if this PR creates it'

# AWK helper shared by plan_records and the Files pathspec reader. The first
# token of an entry is unconditional; later tokens must look like relative paths.
_plan_files_path_awk='
  function files_path(t, p) {
    if (t ~ /^\// || t ~ /[ <>]/) return 0
    p = t
    sub(/:[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$/, "", p)
    return (p ~ /\// || p ~ /\.('"$_plan_file_extensions"')(::.*)?$/)
  }
'

# plan_records PLAN [files-entry-flag]: one record per backticked token outside
# fenced blocks and `## Gate`: section, line, new mark, read mark, token. The
# optional flag identifies the first token and every path-shaped token on a Files entry.
plan_records() {
  awk -v mark_files_entry="${2:-0}" "$_plan_files_path_awk"'
    /^[[:space:]]*```/ { infence = !infence; next }
    infence { next }
    /^## / {
      cur = "other"
      if ($0 ~ /^## Files([[:space:]]|$)/) cur = "files"
      else if ($0 ~ /^## Tasks([[:space:]]|$)/) cur = "tasks"
      else if ($0 ~ /^## Red commit([[:space:]]|$)/) cur = "red"
      else if ($0 ~ /^## Interfaces([[:space:]]|$)/) cur = "interfaces"
      else if ($0 ~ /^## Gate([[:space:]]|$)/) cur = "gate"
      next
    }
    cur == "gate" { next }
    {
      lower = tolower($0)
      gsub(/`[^`]*`/, "", lower)
      if (lower ~ /(^|[^a-z0-9_])new-confirmed([^a-z0-9_]|$)/) newmark = 2
      else if (lower ~ /'"$_plan_new_word"'/) newmark = 1
      else if (lower ~ /(^|[^a-z0-9_])(removed|remove|deleted|delete)([^a-z0-9_]|$)/) newmark = 3
      else newmark = 0
      isread = (tolower($0) ~ /(^|[^a-z0-9_])(reads|read-only|fixture)([^a-z0-9_]|$)/ || tolower($0) ~ /'"$_plan_read_mark"'/)
      file_entry_line = (cur == "files" && $0 ~ /^[[:space:]]*[-*|][[:space:]]+`[^`]*`/)
      n = split($0, parts, "`")
      for (i = 2; i <= n; i += 2)
        if (parts[i] != "") {
          if (mark_files_entry == "1")
            printf "%s\t%d\t%d\t%d\t%d\t%s\n", cur, NR, newmark, isread, (file_entry_line && (i == 2 || files_path(parts[i]))), parts[i]
          else
            printf "%s\t%d\t%d\t%d\t%s\n", cur, NR, newmark, isread, parts[i]
        }
    }
  ' "$1"
}

# _plan_plain TOKEN FN: the check_plain half of expand_token (no brace group left).
_plan_plain() {
  local p="$1" fn="$2"
  if [[ $p =~ $portre ]]; then p="${p%"${BASH_REMATCH[0]}"}"; fi
  if [ "$CUR_SEC" = files ] && [ "${CUR_FILES_ENTRY:-0}" != 1 ]; then
    case "$p" in /*) return 0 ;; esac
  fi
  if [[ $p =~ \.($_plan_file_extensions):: ]]; then
    "$fn" path "${p%%::*}"
    "$fn" symbol "${p#*::}"
    return 0
  fi
  if [ "$CUR_SEC" = files ] && [ "${CUR_FILES_ENTRY:-0}" = 1 ]; then
    "$fn" path "$p"
    return 0
  fi
  if is_path "$p"; then
    "$fn" path "$p"
  elif is_symbol "$p"; then
    "$fn" symbol "$p"
  fi
  return 0
}

# expand_token TOKEN FN: skip rules, then one `{a,b}` group, then _plan_plain.
# A Files-section token holding `*` is recorded as a cover pattern before the
# skip. FN is called as `FN glob T`, `FN path P` or `FN symbol S`, in the
# current shell. A symbol is passed as written (a trailing `()` kept).
expand_token() {
  local t="$1" fn="$2" tmp n pre rest inner suf item
  case "$t" in *"*"*)
    case "$t" in *"<"*|*">"*|*" "*) return 0 ;; esac
    case "$CUR_SEC" in files) GLOBS="$GLOBS$t"$'\n' ;; esac
    "$fn" glob "$t"
    return 0 ;;
  esac
  case "$t" in *"<"*|*">"*|*" "*) return 0 ;; esac
  case "$t" in
    /|.|..) return 0 ;;
    .*) case "$t" in */*) ;; *) return 0 ;; esac ;;
  esac
  case "$t" in
    *"{"*)
      case "$t" in *"}"*) ;; *) return 0 ;; esac
      tmp="${t//\{/}"
      n=$(( ${#t} - ${#tmp} ))
      [ "$n" -eq 1 ] || return 0
      pre="${t%%\{*}"
      rest="${t#*\{}"
      inner="${rest%%\}*}"
      suf="${rest#*\}}"
      while IFS= read -r item; do
        _plan_plain "$pre$item$suf" "$fn"
      done <<<"$(awk -v s="$inner" 'BEGIN { n = split(s, a, ","); for (i = 1; i <= n; i++) print a[i] }')"
      return 0 ;;
  esac
  _plan_plain "$t" "$fn"
  return 0
}

# resolve_path P: resolve P at REV by plan-check's check 1 rule. Sets RES to
# the resolved path (or empty) and RES_KIND to found, ambiguous or none.
resolve_path() {
  local p="$1" out cnt m
  RES=""
  RES_KIND="none"
  case "$p" in
    */) if git -C "$dir" cat-file -e "$rev:${p%/}" 2>/dev/null; then RES="$p"; RES_KIND="found"; return 0; fi ;;
    *) if git -C "$dir" cat-file -e "$rev:$p" 2>/dev/null; then RES="$p"; RES_KIND="found"; return 0; fi ;;
  esac
  out="$(awk -v t="$p" '{
    if ($0 == t || (length($0) > length(t) && substr($0, length($0) - length(t)) == "/" t)) { c++; m = $0 }
  } END { printf "%d\t%s\n", c, m }' <<<"$tree")"
  cnt="${out%%$'\t'*}"
  m="${out#*$'\t'}"
  if [ "$cnt" = 1 ]; then
    RES="$m"
    RES_KIND="found"
  elif [ "$cnt" -ge 2 ]; then
    RES_KIND="ambiguous"
  fi
  return 0
}

# covered P: true when P is a Files entry, a directory P whose P/ prefixes a
# Files entry, under a Files entry ending `/`, or matched by a Files glob.
covered() {
  local p="$1" d
  case "$p" in
    */)
      d="${p%/}"
      case "$FILES" in *"|$d/"*) return 0 ;; esac ;;
    *)
      case "$FILES" in *"|$p|"*) return 0 ;; esac ;;
  esac
  in_files "$p"
}

# _plan_files_awk MODE: the `## Files` entry reader. A Files entry is a list item
# or table row whose first backticked token follows its marker directly; its
# later path-shaped tokens are also paths. Prose lines and prose before the token
# contribute nothing. An entry is a read when its line holds the shared "(read)"
# mark after the token, or when it sits under a Reads sub-heading of Files;
# anything else is a write, so a line that cannot be classified is claimed. MODE
# "lines" prints "N<TAB>token" (N the plan line), "entries" prints
# "token<TAB>read|write", "writes" skips read-marked paths, and other modes
# print every path.
_plan_files_awk="$_plan_files_path_awk"'
  /^## Files([[:space:]]|$)/ { f = 1; readsec = 0; next }
  f && /^## / { exit }
  f && tolower($0) ~ /^#+[[:space:]]*reads?([-[:space:]:()]|$)/ { readsec = 1; next }
  f && /^#+[[:space:]]/ { readsec = 0; next }
  f && match($0, /^[[:space:]]*([-*]|\|)[[:space:]]+`[^`]*`/) {
    rest = substr($0, RSTART + RLENGTH)
    read = (readsec || tolower(rest) ~ /'"$_plan_read_mark"'/)
    lower = tolower($0); gsub(/`[^`]*`/, "", lower)
    newmark = (lower ~ /'"$_plan_new_word"'/)
    n = split($0, parts, "`")
    for (i = 2; i <= n; i += 2) {
      t = parts[i]
      if (t == "" || (i != 2 && !files_path(t))) continue
      if (mode == "entries") print t "\t" (read ? "read" : "write")
      else if (mode == "lines") print NR "\t" t
      else if (mode == "new-conflicts") { if (read && newmark) print t; continue }
      else if (mode == "new") { if (newmark && !read) print t; continue }
      else if (mode == "writes" && read) continue
      else print t
    }
  }'

# plan_files_pathspecs PLAN [all|writes|new|lines|new-conflicts]: one path per line
# from the `## Files` entries. `new` selects writes carrying plan-check's new
# mark (`new` or `new-confirmed`); `new-conflicts`
# selects paths marked both read and new. Blank tokens are dropped. Ends with
# awk, so no pipe can fail under pipefail.
plan_files_pathspecs() { awk -v mode="${2:-all}" "$_plan_files_awk" "$1"; }

# _plan_task_pathspec KIND VALUE: expand_token's callback for task records.
# Resolve paths at the plan base so unique basename tokens become root-relative paths.
_plan_task_pathspec() {
  case "$1" in
    glob) printf '%s\n' "$2"; return 0 ;;
    path) ;;
    *) return 0 ;;
  esac
  resolve_path "$2"
  [ "$RES_KIND" = found ] || return 0
  printf '%s\n' "$RES"
}

# plan_task_pathspecs PLAN DIR REV: resolved paths from backticked tokens on
# ## Tasks lines. Uses the shared token expansion and path resolution so all
# callers agree on which task tokens resolve.
plan_task_pathspecs() {
  local plan="$1" dir="$2" rev="$3" tree CUR_SEC=tasks GLOBS="" tok
  tree="$(git -C "$dir" ls-tree -r --name-only "$rev")"
  while IFS= read -r tok; do
    [ -n "$tok" ] || continue
    expand_token "$tok" _plan_task_pathspec
  done < <(plan_records "$plan" | awk -F '\t' '$1 == "tasks" { print $5 }')
  return 0
}

# plan_bare_dirs PLAN WORKTREE: one "Files line N: ..." line per entry whose path
# has no slash and is a directory in WORKTREE: a git pathspec that covers the
# whole tree. Names the plan line, so the planner sees which entry to fix.
plan_bare_dirs() {
  local n t
  while IFS=$'\t' read -r n t; do
    case "$t" in */*) continue ;; esac
    [ -d "$2/$t" ] && printf 'Files line %s: `%s` is a bare directory, so it covers the whole tree\n' "$n" "$t"
  done < <(awk -v mode=lines "$_plan_files_awk" "$1")
  return 0
}
