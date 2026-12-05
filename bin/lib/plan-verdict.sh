# Shared plan-verdict reads, writes and checks for tkt-plan, tkt-build and tkt-ship,
# and the plan's open-question readers, parked questions included.

plan_verdict_read() {
  local state_tool="$1" state="$2" plan="$3" worktree="$4"
  plan_verdict="$("$state_tool" "$state" get plan_verdict 2>/dev/null || true)"
  plan_verdict_base="$("$state_tool" "$state" get plan_verdict_base 2>/dev/null || true)"
  plan_verdict_hash="$("$state_tool" "$state" get plan_verdict_hash 2>/dev/null || true)"
  plan_verdict_file_hash=""
  if [ -n "$plan" ]; then
    plan_verdict_file_hash="$(git -C "$worktree" hash-object "$plan" 2>/dev/null || true)"
  fi
  if [ -n "$plan_verdict_hash" ] && [ "$plan_verdict_hash" != "$plan_verdict_file_hash" ]; then
    plan_verdict=""
    plan_verdict_base=""
    plan_verdict_hash=""
  fi
}

plan_verdict_write() {
  local state_tool="$1" state="$2" verdict="$3" base="$4" plan="$5" worktree="$6" hash verdict_at
  hash="$(git -C "$worktree" hash-object -w "$plan" 2>/dev/null)" || return 1
  if [ "$verdict" != skipped ]; then verdict_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"; fi
  "$state_tool" "$state" set plan_verdict "$verdict"
  "$state_tool" "$state" set plan_verdict_base "$base"
  "$state_tool" "$state" set plan_verdict_hash "$hash"
  [ "$verdict" = skipped ] || "$state_tool" "$state" set plan_verdict_at "$verdict_at"
}

plan_verdict_check() {
  local policy="$1" state_tool="$2" state="$3" no_verifier="$4"
  local plan="$5" base="$6" worktree="$7" p verdict_ok=0
  shift 7
  local -a files=("$@")

  plan_verdict_read "$state_tool" "$state" "$plan" "$worktree"
  verdict_refusal="none"
  verdict_digest="plan_verdict=${plan_verdict:-none} plan_verdict_base=${plan_verdict_base:-none} plan_base=${base:-none}"

  if [ "$no_verifier" -eq 1 ] && { [ -z "$plan_verdict" ] || [ "$plan_verdict" = skipped ]; }; then
    plan_verdict_write "$state_tool" "$state" skipped "$base" "$plan" "$worktree" || return 1
    plan_verdict_read "$state_tool" "$state" "$plan" "$worktree"
  fi

  if [ "$plan_verdict" = ok ]; then
    if [ "$plan_verdict_base" = "$base" ]; then
      verdict_ok=1
    elif git -C "$worktree" merge-base --is-ancestor "$plan_verdict_base" "$base" 2>/dev/null &&
      { [ "${#files[@]}" -eq 0 ] || git -C "$worktree" diff --quiet "$plan_verdict_base..$base" -- "${files[@]}" 2>/dev/null; }; then
      verdict_ok=1
    fi
  elif { [ "$plan_verdict" = skipped ] || [ "$plan_verdict" = lines ]; } && [ "$plan_verdict_base" = "$base" ]; then
    verdict_ok=1
  fi
  [ "$verdict_ok" -eq 1 ] && return 0

  case "$plan_verdict" in
    "") verdict_refusal=none ;;
    ok|skipped|lines) verdict_refusal=stale ;;
    *) verdict_refusal="$plan_verdict" ;;
  esac
  verdict_digest="plan_verdict=${plan_verdict:-none} plan_verdict_base=${plan_verdict_base:-none} plan_base=${base:-none}"
  return 1
}

# plan_open_questions PLAN: each non-empty line under `## Open questions` that
# is not a "none" answer, trimmed.
plan_open_questions() {
  awk '
    /^## Open questions[[:space:]]*$/ { in_questions=1; next }
    /^## / && in_questions { in_questions=0 }
    in_questions {
      line=$0
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      answer=line
      sub(/^([-*+][[:space:]]+|[0-9]+[.)][[:space:]]+)/, "", answer)
      sub(/^[[:space:]]+/, "", answer)
      sub(/[[:space:]]+$/, "", answer)
      sub(/[.]+$/, "", answer)
      sub(/[[:space:]]+$/, "", answer)
      answer=tolower(answer)
      if (answer != "" && answer !~ /^(nothing|none|n\/a|no|-)$/) print line
    }
  ' "$1"
}

# A question is parked for a role's ruling when its line holds the literal
# `Parked for: surveyor` or `Parked for: flywheel` (#2385). The role is
# case-sensitive and ends at a non-word character; any other role leaves the
# line an ordinary open question.
# plan_question_role LINE: print the parked role and return 0, or return 1.
plan_question_role() {
  [[ "$1" =~ Parked\ for:\ (surveyor|flywheel)([^[:alnum:]_-]|$) ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# plan_parked_questions PLAN: one "<n>\t<role>\t<question>" line per parked
# question, numbered from 1 in plan order.
plan_parked_questions() {
  local line role n=0
  while IFS= read -r line; do
    role="$(plan_question_role "$line")" || continue
    n=$((n + 1))
    printf '%s\t%s\t%s\n' "$n" "$role" "$line"
  done < <(plan_open_questions "$1")
}

# plan_unparked_questions PLAN: each open question with no parked marker.
plan_unparked_questions() {
  local line
  while IFS= read -r line; do
    plan_question_role "$line" >/dev/null || printf '%s\n' "$line"
  done < <(plan_open_questions "$1")
}

# plan_question_hash LINE: the sha256 a park_ok.<n> ruling is pinned to.
plan_question_hash() {
  printf '%s\n' "$1" | shasum -a 256 | awk '{print $1}'
}

# plan_parked_unruled STATE_TOOL STATE PLAN: each parked question line
# ("<n>\t<role>\t<question>") whose ruling is missing. State key park_ok.<n>
# holds "<ruling comment URL> <sha256 of the question line>"; a ruling pinned
# to other question text does not count.
plan_parked_unruled() {
  local state_tool="$1" state="$2" plan="$3" n role question ruled
  while IFS=$'\t' read -r n role question; do
    ruled="$("$state_tool" "$state" get "park_ok.$n" 2>/dev/null || true)"
    if [ -n "$ruled" ] && [ "${ruled##* }" = "$(plan_question_hash "$question")" ]; then continue; fi
    printf '%s\t%s\t%s\n' "$n" "$role" "$question"
  done < <(plan_parked_questions "$plan")
}

# plan_parked_digest PLAN: one "PARKED n=<n> for=<role> question=<question>"
# line per parked question.
plan_parked_digest() {
  local n role question
  while IFS=$'\t' read -r n role question; do
    printf 'PARKED n=%s for=%s question=%s\n' "$n" "$role" "$question"
  done < <(plan_parked_questions "$1")
}
