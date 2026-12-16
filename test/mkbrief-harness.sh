#!/usr/bin/env bash
# PI=1 mkbrief writes wait guidance for the lane's harness (#2578): pi's jobs-tool
# text for a pi model, detach plus waits under the 600 s shell kill for fiber/*,
# and a refusal when LANE_MODEL is unset rather than a guess.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
bin=$here/../bin
T=$(mktemp -d "${TMPDIR:-/tmp}/mkbrief-harness.XXXXXX")
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL $1" >&2; exit 1; }

mkdir -p "$T/home" "$T/run" "$T/repo"
T=$(cd "$T" && pwd -P)
git -C "$T/repo" init -q
git -C "$T/repo" config user.name test
git -C "$T/repo" config user.email test@example.invalid
printf 'fixture\n' > "$T/repo/README.md"
git -C "$T/repo" add README.md
git -C "$T/repo" commit -qm fixture
git -C "$T/repo" branch -M main
git -C "$T/repo" update-ref refs/remotes/origin/main HEAD
printf 'Harness notes.\n' > "$T/notes.md"
R=$T/run
brief=$R/fiber-6200-orchestrator-brief.md

mk() {
  rm -f "$brief"
  (cd "$T" && env HOME="$T/home" FW_RUN="$R" RUN_DIR="$R" FW_REPO="$T/repo" \
    FW_WORKTREE_ROOT="$T/home/work/fiber-worktrees" SKIP_PATHS=1 TKT=1 "$@" \
    bash "$bin/mkbrief.sh" 6200 feat/6200-harness "$T/notes.md")
}
has() { grep -Fq -- "$1" "$brief" || fail "$2 brief has: $1"; }
lacks() { ! grep -Fq -- "$1" "$brief" || fail "$2 brief lacks: $1"; }

pi_long='- Long commands: after 30 s, pi backgrounds any still-running bash command and gives a job ID and log path; it is still running, not failed. Wait with the `jobs` tool (`wait`, timeout 3600) and read its log.'
pi_loop='Loop (`delegate watch <id> --timeout 1700`; export the same TMPDIR as the job'

# A pi model keeps today's text.
mk PI=1 LANE_MODEL=muse/test >/dev/null 2>"$T/pi.err" || fail "pi brief builds: $(cat "$T/pi.err")"
has "$pi_long" pi
has "$pi_loop" pi
lacks '`detach ' pi
lacks 'nohup' pi
lacks '__WAIT' pi

# fiber/codex: no jobs tool, no foreground long command, every wait under 600 s.
mk PI=1 LANE_MODEL=fiber/codex/gpt-6-luna:medium >/dev/null 2>"$T/fiber.err" || fail "fiber brief builds: $(cat "$T/fiber.err")"
has 'this shell kills any command still running at 600 s' fiber
has "\`detach $R/fiber-6200-<what>.log <cmd>\`" fiber
has 'ends the log with `exit=<code>`; judge the command by that last line' fiber
lacks 'nohup <cmd> >' fiber
has '`timeout 540 tail --pid=<pid> -f /dev/null`' fiber
has '`delegate watch <id> --timeout 540`' fiber
has '`timeout 540 gh-ci wait <pr>` in the foreground' fiber
has '**Every wait ends inside the turn that started it**' fiber
lacks 'pi backgrounds' fiber
lacks 'timeout 3600' fiber
lacks '--timeout 1700' fiber
lacks '__WAIT' fiber
# No wait in the fiber brief asks for longer than the 600 s kill.
over=$(grep -oE -- '(--timeout|timeout) [0-9]+' "$brief" | awk '$2 >= 600' || true)
[ -z "$over" ] || fail "fiber brief has a wait at or over 600 s: $over"

# PI=1 without LANE_MODEL refuses, and writes no brief.
if mk PI=1 >/dev/null 2>"$T/none.err"; then fail "PI=1 without LANE_MODEL is refused"; fi
grep -Fq 'PI=1 needs LANE_MODEL' "$T/none.err" || fail "refusal names LANE_MODEL: $(cat "$T/none.err")"
[ ! -e "$brief" ] || fail "refusal writes no brief"

# The Claude template takes no LANE_MODEL.
mk >/dev/null 2>"$T/tkt.err" || fail "TKT brief builds without LANE_MODEL: $(cat "$T/tkt.err")"

# CLOSING: a bare verb gets this ticket's number; one carrying a number is kept (#2581).
mk CLOSING='Part of' >/dev/null 2>"$T/closing.err" || fail "CLOSING brief builds: $(cat "$T/closing.err")"
has "--closing 'Part of #6200'" closing
mk CLOSING='Part of #6100' >/dev/null 2>"$T/closing.err" || fail "CLOSING brief builds: $(cat "$T/closing.err")"
has "--closing 'Part of #6100'" closing
lacks '#6100 #6200' closing

printf 'ok mkbrief-harness\n'
