#!/usr/bin/env bash
# SPLIT=<label> mkbrief builds a split sub-lane's brief (#2348): its Start line
# runs in the split's run with the parent's spec and --split, the launch record
# made from it admits a state in the split run, and the parent's brief stands.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
bin=$here/../bin
T=$(mktemp -d "${TMPDIR:-/tmp}/mkbrief-split.XXXXXX")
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
WT=$T/home/work/fiber-worktrees
mkdir -p "$WT/feat"
# The parent lane's worktree already exists.
git -C "$T/repo" worktree add -q -b feat/5398-parent "$WT/feat/5398-parent"
printf 'Split notes.\n' > "$T/notes.md"
R=$T/run

mk() {
  (cd "$T" && env HOME="$T/home" FW_RUN="$R" RUN_DIR="$R" FW_REPO="$T/repo" \
    FW_WORKTREE_ROOT="$WT" SKIP_PATHS=1 TKT=1 "$@" "$T/notes.md")
}

mk bash "$bin/mkbrief.sh" 5398 feat/5398-parent >/dev/null || fail "parent brief builds"
parent_brief=$R/fiber-5398-orchestrator-brief.md
cp "$parent_brief" "$T/parent.before"

# Without SPLIT, a second worktree for the ticket is still refused.
if mk bash "$bin/mkbrief.sh" 5398 feat/5398-red-first >/dev/null 2>&1; then
  fail "a second worktree without SPLIT is refused"
fi
# The shared label rule (fw_split_label_check) refuses at build time what
# boxlaunch.sh would refuse at launch; test/boxlaunch-reuse.sh runs the same list.
for bad in '' 'red first' 'red;x' -red red/x plan red-build 0123abcd red-0123abcd; do
  if mk SPLIT="$bad" bash "$bin/mkbrief.sh" 5398 feat/5398-red-first >/dev/null 2>"$T/bad.err"; then
    fail "SPLIT='$bad' is refused"
  fi
  grep -Fq "mkbrief: SPLIT label '$bad'" "$T/bad.err" || fail "SPLIT='$bad' is refused by the label rule: $(cat "$T/bad.err")"
done

mk SPLIT=red-first bash "$bin/mkbrief.sh" 5398 feat/5398-red-first >/dev/null || fail "split brief builds beside the parent's worktree"
split_brief=$R/fiber-5398-red-first-orchestrator-brief.md
[ -s "$split_brief" ] || fail "split brief is named by the split"
cmp -s "$parent_brief" "$T/parent.before" || fail "split brief leaves the parent's brief alone"
grep -qF -- "- State file $R/fiber-5398-red-first/fiber-5398.state," "$split_brief" || fail "split brief names the split's state file"

split_run=$R/fiber-5398-red-first
split_wt=$WT/feat/5398-red-first
# Extract the Start argv as bin/boxlaunch.sh does and check it, then the
# record lane-launch-record prints for it.
python3 - "$split_brief" "$bin/lane-launch-record" "$R" "$split_wt" > "$T/meta" <<'PY' || fail "Start argv and its launch record"
import json, shlex, subprocess, sys
path, recorder, run, worktree = sys.argv[1:]
starts = [l for l in open(path, encoding="utf-8").read().splitlines() if l.startswith("- Start: `")]
assert len(starts) == 1, starts
args = shlex.split(starts[0].split("`", 2)[1])
assert args[:2] == ["lane-do", "tkt-start"], args
def value(flag):
    hits = [i for i, a in enumerate(args) if a == flag]
    assert len(hits) == 1, (flag, args)
    return args[hits[0] + 1]
assert value("--run") == f"{run}/fiber-5398-red-first", value("--run")
assert value("--spec") == f"{run}/fiber-5398-spec.md", value("--spec")
assert value("--split") == "red-first", value("--split")
assert value("--worktree") == worktree, value("--worktree")
assert value("--branch") == "feat/5398-red-first", value("--branch")
out = subprocess.run([sys.executable, recorder, "--print", "--issue", "5398", "--"] + args,
                     capture_output=True, text=True, check=True).stdout.splitlines()
assert len(out) == 2, out
assert json.loads(out[1]) == {"argv": args[2:]}, out[1]
print(out[0])
PY

# A record written from that argv admits a state in the split run through
# lane-allow's launch_run, and not the parent's state.
HOME="$T/home" python3 - "$split_brief" "$bin/lane-launch-record" <<'PY' || fail "launch record is written"
import shlex, subprocess, sys
path, recorder = sys.argv[1:]
line = [l for l in open(path, encoding="utf-8").read().splitlines() if l.startswith("- Start: `")][0]
args = shlex.split(line.split("`", 2)[1])
subprocess.run([sys.executable, recorder, "--issue", "5398", "--"] + args, check=True)
PY
[ -s "$T/home/.cache/agents/lane-launch/$(head -1 "$T/meta").json" ] || fail "record is keyed by the split worktree"
mkdir -p "$split_run"
printf 'run=%s\nworktree=%s\nsplit=red-first\n' "$split_run" "$split_wt" > "$split_run/fiber-5398.state"
printf 'run=%s\nworktree=%s\n' "$R" "$split_wt" > "$R/fiber-5398.state"
HOME="$T/home" python3 - "$bin/lane-allow" "$split_run" "$R" <<'PY' || fail "launch_run admits the split state"
import importlib.machinery, importlib.util, os, sys
src, split_run, parent_run = sys.argv[1:]
loader = importlib.machinery.SourceFileLoader("lane_allow", src)
spec = importlib.util.spec_from_loader("lane_allow", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
got = mod.launch_run(split_run, os.path.join(split_run, "fiber-5398.state"))
assert got == os.path.realpath(split_run), got
assert mod.launch_run(parent_run, os.path.join(parent_run, "fiber-5398.state")) is None
PY

# A second worktree for the same split is refused.
mkdir -p "$WT/fix"
git -C "$T/repo" worktree add -q -b fix/5398-red-first "$WT/fix/5398-red-first"
if mk SPLIT=red-first bash "$bin/mkbrief.sh" 5398 feat/5398-red-first >/dev/null 2>&1; then
  fail "a second worktree for the same split is refused"
fi
# The label matches whole, at its -<label> boundary: red is allowed beside a
# red-first worktree, and refused beside another red worktree.
mk SPLIT=red bash "$bin/mkbrief.sh" 5398 feat/5398-red >/dev/null 2>&1 || fail "SPLIT=red is allowed beside a red-first worktree"
git -C "$T/repo" worktree add -q -b fix/5398-red "$WT/fix/5398-red"
if mk SPLIT=red bash "$bin/mkbrief.sh" 5398 feat/5398-red >/dev/null 2>&1; then
  fail "a second worktree for split red is refused"
fi
printf 'ok mkbrief-split\n'
