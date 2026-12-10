# plan-gate-args: the --script argument every tkt tool passes to plan-gate, so a
# Gate line is checked against the repo's gate.script on every read, not only
# at tkt-plan set. Bare full-gate commands are mapped to their local subset.
# Sourced by bin/tkt-build, tkt-fix, tkt-gate, tkt-job, tkt-ship and tkt-start.
# Source it from beside the calling script, with script_dir resolved through
# symlinks as bin/fill-brief does (check-pack refuses a bare dirname "$0"):
#   plan_gate_lib="$script_dir/lib/plan-gate-args.sh"
# Safe under `set -euo pipefail`.

# plan_gate_map_command SCRIPT CMD [SECTION]: validate that CMD runs SCRIPT,
# allowing the existing leading environment assignments and optional bash
# prefix. An optional ` && bash <path> [args]` suffix is allowed for a proof
# step; its path and args must be plain words matching [A-Za-z0-9_./:@%+,=~-].
# Add --rules-by-path immediately after SCRIPT when it is absent, print a notice
# to stderr, and print the resulting command to stdout. A command that does not
# run SCRIPT keeps the hand-expanded-steps refusal.
plan_gate_map_command() {
  local script="$1" cmd="$2" section="${3:-Gate}"
  local allowed_vars='CARGO_BUILD_JOBS CARGO_INCREMENTAL CARGO_TARGET_DIR FIBER_OLDER_BIN NEXTEST_TEST_THREADS RUSTC_WRAPPER SCCACHE_* KACHE_* TMPDIR'
  local rest="$cmd" head="$cmd" suffix="" suffix_re='^bash[[:space:]]+[A-Za-z0-9_./:@%+,=~-]+([[:space:]]+[A-Za-z0-9_./:@%+,=~-]+)*$' has_suffix=0
  local first name prefix="" invocation_prefix="" script_word="" args=""
  case "$cmd" in
    *' && '*)
      head="${cmd%% && *}"
      suffix="${cmd#* && }"
      has_suffix=1 ;;
  esac
  rest="$head"
  case "$head" in
    *';'*|*'||'*|*'&&'*)
      echo "plan-gate: the $section line must run the gate script $script as the workflow doc writes it, not its steps by hand: $cmd" >&2
      return 1 ;;
  esac
  while :; do
    first="${rest%%[[:space:]]*}"
    case "$first" in
      [A-Za-z_]*=*) ;;
      *) break ;;
    esac
    name=${first%%=*}
    case " $allowed_vars " in
      *" $name "*|*" ${name%%_*}_* "*) ;;
      *)
        echo "plan-gate: the $section line sets $name, which is not in the allowed variable list ($allowed_vars): $cmd" >&2
        return 1 ;;
    esac
    case "${first#*=}" in
      *[!A-Za-z0-9_./:@%+,=-]*)
        echo "plan-gate: the $section line must run the gate script $script as the workflow doc writes it, not its steps by hand: $cmd" >&2
        return 1 ;;
    esac
    prefix+="$first "
    rest="${rest#"$first"}"
    rest="${rest#"${rest%%[![:space:]]*}"}"
  done

  case "$rest" in
    bash[[:space:]]*)
      invocation_prefix="bash "
      rest="${rest#bash}"
      rest="${rest#"${rest%%[![:space:]]*}"}" ;;
  esac
  case "$rest" in
    "$script"|"$script"[[:space:]]*) script_word="$script" ;;
    "./$script"|"./$script"[[:space:]]*) script_word="./$script" ;;
    *)
      echo "plan-gate: the $section line must run the gate script $script as the workflow doc writes it, not its steps by hand: $cmd" >&2
      return 1 ;;
  esac
  args="${rest#"$script_word"}"
  args="${args#"${args%%[![:space:]]*}"}"
  args="${args%"${args##*[![:space:]]}"}"
  local remaining="$args" arg first_arg="" has_rules=0
  if [ -n "$args" ]; then
    first_arg="${args%%[[:space:]]*}"
  fi
  while [ -n "$remaining" ]; do
    arg="${remaining%%[[:space:]]*}"
    [ -n "$arg" ] || break
    [ "$arg" != --rules-by-path ] || has_rules=1
    remaining="${remaining#"$arg"}"
    remaining="${remaining#"${remaining%%[![:space:]]*}"}"
  done
  if [ "$first_arg" != --rules-by-path ] && [ "$has_rules" -eq 1 ]; then
    echo "plan-gate: the $section line must put --rules-by-path immediately after $script: $cmd" >&2
    return 1
  fi
  if [ "$has_suffix" -eq 1 ] && [[ ! "$suffix" =~ $suffix_re ]]; then
    echo "plan-gate: the $section line suffix must use allowed form: && bash <path> [args] (path and args are plain words matching [A-Za-z0-9_./:@%+,=~-]): $cmd" >&2
    return 1
  fi
  if [ "$first_arg" = --rules-by-path ]; then
    printf '%s' "$head"
    [ "$has_suffix" -eq 0 ] || printf ' && %s' "$suffix"
    printf '\n'
    return 0
  fi

  printf "plan-gate: NOTICE mapped full gate '%s' to '%s --rules-by-path' (#2204)\n" "$script" "$script" >&2
  printf '%s%s%s --rules-by-path' "$prefix" "$invocation_prefix" "$script_word"
  [ -z "$args" ] || printf ' %s' "$args"
  [ "$has_suffix" -eq 0 ] || printf ' && %s' "$suffix"
  printf '\n'
}

# plan_gate_args READER: set the array plan_gate_argv to (--script SCRIPT) when
# the state key gate.script is set and non-empty, else to an empty array. READER
# is the caller's state function (tkt or t), called as READER get gate.script. A
# missing key is not an error. Expand the array as
#   ${plan_gate_argv[@]+"${plan_gate_argv[@]}"}
# so an empty array passes nothing under `set -u` on bash 3.2.
plan_gate_args() {
  local script
  script="$("$1" get gate.script 2>/dev/null || true)"
  plan_gate_argv=()
  [ -z "$script" ] || plan_gate_argv=(--script "$script")
}
