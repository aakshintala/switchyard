#!/usr/bin/env bash
# Tests bin/lane-launch-record: Start argv validation, --print and the local record.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RECORD="$ROOT/bin/lane-launch-record"
ALLOW="$ROOT/bin/lane-allow"
T="$(mktemp -d "${TMPDIR:-/tmp}/test-lane-launch-record.XXXXXX")"
trap 'rm -rf "$T"' EXIT

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

export HOME="$T/home"
mkdir -p "$HOME/.agents/bin" "$T/lanes" "$T/outside"
printf '#!/bin/sh\nexit 0\n' >"$HOME/.agents/bin/tkt-start"
chmod 755 "$HOME/.agents/bin/tkt-start"
export PATH="$HOME/.agents/bin:$PATH"
export LANE_ALLOW_ROOTS="$T/lanes"
WT="$T/lanes/feature-2465"
KEY=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$WT")
DIR="$HOME/.cache/agents/lane-launch"
START=(tkt-start --run "$T/run" --repo owner/repo --issue 2465 --branch feature-2465
  --worktree "$WT" --closing 'Resolves #2465')

refused() {
  local label="$1" rc
  shift
  rc=0
  python3 "$RECORD" "$@" >"$T/out" 2>"$T/err" || rc=$?
  [ "$rc" -eq 2 ] || fail "$label: exit $rc, want 2"
  [ ! -s "$T/out" ] || fail "$label: printed stdout"
  [ -s "$T/err" ] || fail "$label: no reason on stderr"
  [ ! -e "$DIR" ] || fail "$label: wrote a record"
}

# --print writes nothing and prints the key, then the record of the argv after tkt-start.
out=$(python3 "$RECORD" --print --issue 2465 -- "${START[@]}") || fail '--print refused a valid argv'
[ ! -e "$DIR" ] || fail '--print wrote a record'
[ "$(printf '%s\n' "$out" | sed -n 1p)" = "$KEY" ] || fail '--print key is not sha256 of the worktree'
python3 - "$(printf '%s\n' "$out" | sed -n 2p)" "$T" <<'PY' || fail '--print record differs'
import json, sys
t = sys.argv[2]
assert json.loads(sys.argv[1]) == {"argv": [
    "--run", t + "/run", "--repo", "owner/repo", "--issue", "2465",
    "--branch", "feature-2465", "--worktree", t + "/lanes/feature-2465",
    "--closing", "Resolves #2465"]}
PY
[ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 2 ] || fail '--print printed more than two lines'
lanedo=$(python3 "$RECORD" --issue 2465 --print -- lane-do "${START[@]}") || fail 'lane-do prefix refused'
[ "$lanedo" = "$out" ] || fail 'lane-do prefix recorded a different argv'

# Unsafe Start argv and usage errors are refused without writing.
refused 'no tkt-start' --issue 2465 -- tkt-plan --issue 2465 --branch b --worktree "$WT"
refused 'other command' --issue 2465 -- bash tkt-start --issue 2465 --branch b --worktree "$WT"
refused 'issue mismatch' --issue 2466 -- "${START[@]}"
refused 'two issues' --issue 2465 -- "${START[@]}" --issue 2465
refused 'two branches' --issue 2465 -- "${START[@]}" --branch other
refused 'two worktrees' --issue 2465 -- "${START[@]}" --worktree "$WT"
refused 'no branch' --issue 2465 -- tkt-start --issue 2465 --worktree "$WT"
refused 'no worktree' --issue 2465 -- tkt-start --issue 2465 --branch b
refused 'empty value' --issue 2465 -- tkt-start --issue 2465 --branch '' --worktree "$WT"
refused 'trailing flag' --issue 2465 -- tkt-start --issue 2465 --branch b --worktree
refused 'relative worktree' --issue 2465 -- tkt-start --issue 2465 --branch b --worktree lanes/x
refused 'main branch' --issue 2465 -- tkt-start --issue 2465 --branch main --worktree "$WT"
refused 'master branch' --issue 2465 -- tkt-start --issue 2465 --branch master --worktree "$WT"
refused 'non-numeric issue' --issue x -- tkt-start --issue x --branch b --worktree "$WT"
refused 'no --issue' -- "${START[@]}"
refused 'no --' --issue 2465 "${START[@]}"
refused 'unknown option' --issue 2465 --force -- "${START[@]}"
refused 'no argv' --issue 2465 --

# Without --print it writes the record locally, mode 600 in a 700 directory,
# and lane-allow then allows exactly that tkt-start argv.
start_cmd="$HOME/.agents/bin/tkt-start --run $T/run --repo owner/repo --issue 2465 --branch feature-2465 --worktree $WT --closing 'Resolves #2465'"
"$ALLOW" "$start_cmd" "$T/outside" 2>/dev/null && fail 'lane-allow allowed tkt-start before the record'
python3 "$RECORD" --issue 2465 -- "${START[@]}" || fail 'write refused a valid argv'
[ -f "$DIR/$KEY.json" ] || fail 'record not written at the key'
[ "$(cat "$DIR/$KEY.json")" = "$(printf '%s\n' "$out" | sed -n 2p)" ] || fail 'written record differs from --print'
mode=$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$DIR/$KEY.json")
[ "$mode" = 0o600 ] || fail "record mode $mode, want 0o600"
mode=$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$DIR")
[ "$mode" = 0o700 ] || fail "record directory mode $mode, want 0o700"
[ "$(find "$DIR" -name '*.tmp' | wc -l | tr -d ' ')" = 0 ] || fail 'tmp file left behind'
"$ALLOW" "$start_cmd" "$T/outside" || fail 'lane-allow refused the recorded tkt-start'
"$ALLOW" "$start_cmd --model lane=x" "$T/outside" || fail 'lane-allow refused trailing --model pairs'
"$ALLOW" "$start_cmd --env X=1" "$T/outside" 2>/dev/null && fail 'lane-allow allowed a changed argv'

# A second write replaces the record.
python3 "$RECORD" --issue 2465 -- "${START[@]}" --env X=1 || fail 'rewrite refused'
"$ALLOW" "$start_cmd --env X=1" "$T/outside" || fail 'lane-allow refused the rewritten record'
"$ALLOW" "$start_cmd" "$T/outside" 2>/dev/null && fail 'lane-allow still allowed the replaced argv'

# An existing permissive directory is tightened to 700.
chmod 755 "$DIR"
python3 "$RECORD" --issue 2465 -- "${START[@]}" || fail 'write into a 755 directory refused'
mode=$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode)))' "$DIR")
[ "$mode" = 0o700 ] || fail "existing record directory left at $mode, want 0o700"

echo 'lane-launch-record: all cases passed'
