#!/usr/bin/env bash
# mkbrief <issue> <branch> <notes-file>  -> $HOME/work/fiber-worktrees/flywheel/run/fiber-<issue>-orchestrator-brief.md
# PI=1 (with TKT=1): the pi/muse RPC lane template, template-pi.md in lib/. It needs
# LANE_MODEL, the model bin/lane-model printed: fiber/* gets detach + bounded-wait
# guidance (that shell kills a command at 600 s), any other model pi's (#2578).
# TKT=1: state-mode brief from template-tkt.md in lib/ plus run/fiber-<issue>-extra.md; CLOSING fills __CLOSING__ (default "Resolves #<n>").
# RUN_DIR and TPL_DIR override the run and template directories (tests).
# SPLIT=<label>: a split sub-lane's brief (tkt-start --split). Its Start line runs
# in <run>/fiber-<issue>-<label> with the parent's spec and --split <label>, so the
# launch record boxlaunch writes from it admits the split's tkt-* calls (#2348).
set -euo pipefail
script_path=$0
while [ -L "$script_path" ]; do
  script_dir=$(cd "$(dirname "$script_path")" && pwd)
  link=$(readlink "$script_path")
  case "$link" in /*) script_path=$link;; *) script_path=$script_dir/$link;; esac
done
script_dir=$(cd "$(dirname "$script_path")" && pwd)
T=${TPL_DIR:-$script_dir}; n=$1; br=$2
R=${FW_RUN:-${RUN_DIR:-$HOME/work/fiber-worktrees/flywheel/run}}
out=$R/fiber-${TAG:-$n}${SPLIT:+-$SPLIT}-orchestrator-brief.md
FW_REPO_VALUE=${FW_REPO:-aakshintala/fiber}
REPO=$FW_REPO_VALUE
CHECKOUT=${FW_CHECKOUT:-$HOME/work/fiber}
# Default text keeps the existing shorthand in template lines using a tilde;
# it expands to the same checkout as CHECKOUT and preserves default briefs.
CHECKOUT_FILL=${FW_CHECKOUT:-'~/work/fiber'}
case "$FW_REPO_VALUE" in
  /*)
# Old callers passed an absolute checkout path as FW_REPO. Use it for this
    # script's checkout reads; generated briefs still use FW_CHECKOUT or its
    # unchanged ~/work/fiber default.
    REPO=aakshintala/fiber
    CHECKOUT=${FW_CHECKOUT:-$FW_REPO_VALUE}
    CHECKOUT_FILL=${FW_CHECKOUT:-'~/work/fiber'}
    ;;
esac
WORKTREES=${FW_WORKTREE_ROOT:-$HOME/work/fiber-worktrees}
L=${FW_LIB:-$script_dir/lib/fw-lib.sh}
. "$L"
# The same label rule boxlaunch.sh applies at launch, so every split brief can launch.
if [ -n "${SPLIT+x}" ]; then fw_split_label_check mkbrief "$SPLIT" || exit 2; fi
# The model pool, from bin/lib/pool.md and nowhere else (switchyard #1065). Every
# template carries `__POOL__` instead of its own wording, so a pool swap is one
# edit. Refusing on a missing or empty file rather than falling back to a baked
# default: a default here would be a fourth place the pool can be set, which is
# the defect.
pool_f=${POOL_FILE:-$T/lib/pool.md}
pool=$(grep -v '^#' "$pool_f" 2>/dev/null | grep -v '^[[:space:]]*$' | head -1)
[ -n "$pool" ] || { echo "no model pool: $pool_f is missing or has no non-comment line" >&2; exit 2; }
pool_esc=$(printf '%s' "$pool" | sed 's/[\\&|]/\\&/g')
repo_esc=$(printf '%s' "$REPO" | sed 's/[\\&|]/\\&/g')
checkout_esc=$(printf '%s' "$CHECKOUT_FILL" | sed 's/[\\&|]/\\&/g')
home_esc=$(printf '%s' "$HOME" | sed 's/[\\&|]/\\&/g')
# The parent session a Mac --bg lane SendMessages its report to. bglaunch.sh
# refuses to launch without a real one; the bare name here keeps a box or pi
# brief (which reports by inbox, not SendMessage) buildable.
parent=$(FW_RUN=$R fw_parent || printf 'flywheel')
case $br in main/*|main) echo "branch $br: main/ cannot exist beside the main branch; use the crate name (bin/, provider/...)" >&2; exit 2;; esac
# A path is not a branch. #4111's plan-phase brief was built with
# `mkbrief.sh 4111 crates/main/tests/panel_look.rs <notes>`, which this script
# accepted: the brief then said `branch crates/main/tests/panel_look.rs` and
# every `cd` line in it pointed at a worktree that cannot exist. The arg order
# is <issue> <branch> <notes-file>, and a branch that names a tracked file is
# always the second argument landing in the first branch slot.
if git -C "$CHECKOUT" cat-file -e "origin/main:$br" 2>/dev/null; then
  echo "branch $br names a path tracked on origin/main; the args are <issue> <branch> <notes-file>" >&2
  exit 2
fi
other=$(git -C "$CHECKOUT" worktree list --porcelain | awk '/^worktree /{print $2}' | grep -E "/$n-[^/]*$" | grep -vx "$WORKTREES/$br" || true)
# A split runs beside its parent's worktree; only another worktree whose name
# is the label or ends in -<label> is a second worktree for this split, so
# SPLIT=red is not blocked by a red-first split's worktree.
[ -n "${SPLIT:-}" ] && other=$(printf '%s\n' "$other" | awk -F/ -v s="$SPLIT" 'NF && ($NF == s || substr($NF, length($NF) - length(s)) == "-" s)' || true)
[ -z "${TAG:-}" ] && [ -n "$other" ] && { echo "#$n already has a worktree at $other; pass its branch, or remove it first" >&2; exit 2; }
# Every path the notes name must exist on origin/main unless its line says it is new (SKIP_PATHS=1 skips; tests).
# Two greps, not one: the first takes a path with its WHOLE extension, the
# second keeps the extensions we check, anchored at the end. One grep with the
# extension list inline matched a prefix of an extension -- `seeded.jsonl` hit
# the `json` branch and was reported as a missing `seeded.json`, which blocked
# #4234's brief on a file that is on origin/main. Anchoring closes the class,
# not just that one extension.
if [ -z "${SKIP_PATHS:-}" ]; then
  bad=$(grep -vi 'new' "$3" | grep -oE '(crates|docs|scripts|research|xtask|\.github)/[A-Za-z0-9_./-]+\.[A-Za-z0-9]+' | grep -E '\.(rs|md|toml|yml|yaml|sh|lua|jsonl|json)$' | sort -u | while read -r p; do
    git -C "$CHECKOUT" cat-file -e "origin/main:$p" 2>/dev/null || echo "$p"; done) || true
  [ -n "$bad" ] && { printf 'notes name paths missing on origin/main (git fetch first, or mark the line "new"):\n%s\n' "$bad" >&2; exit 2; }
fi
if [ "${TKT:-}" = 1 ]; then
  tpl=$T/lib/template-tkt.md; wait_fill=""
  if [ "${PI:-}" = 1 ]; then
    tpl=$T/lib/template-pi.md
    # Wait guidance follows the harness the lane runs on (#2578): pi backgrounds
    # a command after 30 s and has a `jobs` tool; fiber/* kills any command at
    # 600 s and has neither. Refuse to guess: the wrong text got #6200's
    # foreground tkt-drive killed at 10 minutes.
    case "${LANE_MODEL:-}" in
      '') echo "PI=1 needs LANE_MODEL: the model the lane runs on, as bin/lane-model prints it first (e.g. fiber/codex/gpt-6-luna:medium); it picks the brief's wait guidance." >&2; exit 2 ;;
      fiber/*)
        wait_long='Long commands: this shell kills any command still running at 600 s (SIGTERM, exit 143), and there is no `jobs` tool. Start every command that can outlast that in the background with its own log: tkt-start, tkt-plan, tkt-build, tkt-fix, tkt-ship, tkt-drive, file-claim, gates, tests and cargo builds, as `detach __RUN__/fiber-__N__-<what>.log <cmd>` (bin/detach: a new process group, so the 600 s kill misses it; `nohup <cmd> &` dies with the shell call). It prints the pid and ends the log with `exit=<code>`; judge the command by that last line. Record the pid, then run `timeout 540 tail --pid=<pid> -f /dev/null` and read the log. A timed-out wait (exit 124) leaves the command running: repeat the wait, each in its own shell call, until the pid has exited. CI takes 30+ min, so tkt-ship needs several waits; never kill or restart it. Put bash `timeout` only on a wait, never on the command itself: it kills the command on expiry (exit 143).'
        wait_loop='Loop (`delegate watch <id> --timeout 540`, the pid wait above, or `timeout 540 gh-ci wait <pr>` in the foreground: it only polls, so a timeout (exit 124) is safe to repeat, and its own --timeout does not bound it), each a new shell call inside the 600 s kill; a timeout there leaves the work running; export the same TMPDIR as the job, and check `ps` for the supervisor if it says unknown job) until DONE/FAILED' ;;
      *)
        wait_long='Long commands: after 30 s, pi backgrounds any still-running bash command and gives a job ID and log path; it is still running, not failed. Wait with the `jobs` tool (`wait`, timeout 3600) and read its log. A timed-out `wait` leaves the job running; wait until it exits. CI takes 30+ min, so tkt-ship outlasts a 30-min wait. Never kill or restart it. Run tkt-start, tkt-plan, tkt-build, tkt-fix, tkt-ship, tkt-drive, file-claim, gh-ci wait, delegate watch, gates and tests without bash `timeout`: it kills on expiry (exit 143), even after the command became a job; `timeout: 30` kills tkt-start mid-run.'
        wait_loop='Loop (`delegate watch <id> --timeout 1700`; export the same TMPDIR as the job, and check `ps` for the supervisor if it says unknown job) until DONE/FAILED' ;;
    esac
    # First in the sed script, so the __RUN__ and __N__ they carry are filled after.
    # Each on its own script line: macOS sed misparses a script line that crosses
    # 2048 bytes (#2578: "unterminated substitute pattern" once the fill line grew).
    nl='
'
    wait_fill="s|__WAIT_LONG__|$(printf '%s' "$wait_long" | sed 's/[\\&|]/\\&/g')|$nl""s|__WAIT_LOOP__|$(printf '%s' "$wait_loop" | sed 's/[\\&|]/\\&/g')|$nl"
  fi
  # A bare CLOSING verb ("Part of") gets this ticket's number, as flywheel's retired copy did (#2581).
  closing=${CLOSING:-Resolves #$n}; case $closing in *"#"*) ;; *) closing="$closing #$n" ;; esac; closing_esc=$(printf '%s' "$closing" | sed 's/[\\&|]/\\&/g')
  # The extra file is an input, not an output: it holds the one project rule
  # this ticket turns on, written by whoever briefs the lane. Writing it with
  # `>` destroyed that (2026-11-04, #4152: a floors-are-measured rule was
  # replaced by the clock default, silently, between writing the notes and
  # launching). Seed it only when it is absent, so a hand-written rule stands
  # and a lane briefed without one still gets a real rule rather than a blank.
  [ -s "$R/fiber-$n-extra.md" ] || printf '%s\n' 'Time-dependent behaviour is tested under an injected clock; no test reads or sleeps on the real clock, and a test advances a fake clock only after a signal that the code under test is waiting on it (docs/testing.md "Waits and timeouts").' > "$R/fiber-$n-extra.md"
  printf '%s\n' "Ticket #$n. Read it with gh issue view $n. Closing line: $closing." > "$R/fiber-$n-spec.md"
  split_fill=""
  if [ -n "${SPLIT:-}" ]; then
    split_esc=$(printf '%s' "$SPLIT" | sed 's/[\\&|]/\\&/g')
    # Before the general fill: the split's run and state; the spec stays the parent's.
    split_fill="s|--run __RUN__ |--run __RUN__/fiber-__N__-$split_esc --split $split_esc |; s|State file __RUN__/fiber-__N__\.state|State file __RUN__/fiber-__N__-$split_esc/fiber-__N__.state|; "
  fi
  fill="${wait_fill}${split_fill}s|__HOME__|$home_esc|g; s|__RUN__|$R|g; s|__CLOSING__|$closing_esc|g; s|__N__|$n|g; s|__BR__|$br|g; s|__PARENT__|$parent|g; s|__POOL__|$pool_esc|g; s|__REPO__|$repo_esc|g; s|__CHECKOUT__|$checkout_esc|g"
else
  echo "no TKT=1: pass TKT=1 (with PI=1 for a muse lane)." >&2
  exit 2
fi
filled=$(sed -e "$fill" "$tpl")
# No placeholder reaches a launched brief. #4111 shipped a brief naming a
# worktree that could not exist, and switchyard #1065's pool swap shipped two
# briefs on the old pool; both were visible in the built file and nothing
# looked. This looks, for every placeholder at once, rather than one guard per
# placeholder added after each incident -- and it refuses before writing, so
# there is no half-built brief for a launcher to pick up.
#
# Only the filled template is checked, never the ticket notes: the notes are
# prose I write, and a ticket about a macro or an env var can name one of these
# legitimately.
left=$(printf '%s\n' "$filled" | grep -o '__[A-Z_]\{2,\}__' | sort -u | tr '\n' ' ') || true
[ -z "$left" ] || { echo "template $tpl still holds unfilled placeholders: $left" >&2; exit 2; }
{ printf '%s\n' "$filled"; echo "Ticket notes (#$n; the notes say whether the PR resolves #$n or is Part of it):"; cat "$3"; } > "$out"
st="If it exists (a stopped lane cut it), work in it; otherwise cut it first (see the worktree add line below)."
python3 - "$out" "$WORKTREES/$br" "$br" "$st" <<'PY'
import pathlib, sys
path, worktrees, branch, extra = sys.argv[1:]
text = pathlib.Path(path).read_text()
needle = f"- Worktree `{worktrees}` on branch `{branch}`, cut from origin/main."
text = text.replace(needle, needle + " " + extra)
pathlib.Path(path).write_text(text)
PY
echo "Read $out and follow it."
