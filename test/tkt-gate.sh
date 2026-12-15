#!/usr/bin/env bash
# Tests for bin/tkt-gate: pre-push checks and the gate on the local tip.
# A stub plan-gate on a temp TKT_BIN prints the canned gate command; stub gate
# commands live there too. Real git on throwaway repos with a bare origin.
# Tests set HOME and TMPDIR to a temp dir and never read $HOME/.agents.
# GIT_CONFIG_NOSYSTEM keeps the cases off the host git config, and each case
# pins its own branch refs, so init.defaultBranch cannot break the clone.
# No test touches the network.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
GATE="$SCRIPT_DIR/../bin/tkt-gate"
SHIP="$SCRIPT_DIR/../bin/tkt-ship"
TKT_STATE="$SCRIPT_DIR/../bin/tkt-state"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

fixture_set() {
  local state="$1" key="$2" value="$3" tmp line
  tmp="$(mktemp "$(dirname "$state")/.fixture-state.XXXXXX")" || return 1
  if [ -f "$state" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in "$key"=*) continue ;; esac
      printf '%s\n' "$line" >>"$tmp"
    done <"$state"
  fi
  printf '%s=%s\n' "$key" "$value" >>"$tmp"
  mv "$tmp" "$state"
}

fixture_unset() {
  local state="$1" key="$2" tmp line
  tmp="$(mktemp "$(dirname "$state")/.fixture-state.XXXXXX")" || return 1
  if [ -f "$state" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in "$key"=*) continue ;; esac
      printf '%s\n' "$line" >>"$tmp"
    done <"$state"
  fi
  mv "$tmp" "$state"
}

T="$(mktemp -d "${TMPDIR:-/tmp}/test-tkt-gate.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/tmp" "$T/bin" "$T/cases"
export HOME="$T/home" TMPDIR="$T/tmp" TKT_BIN="$T/bin"
export PATH="$T/bin:$PATH" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null T
unset CARGO_SLOT_REAL
REAL_MKTEMP="$(command -v mktemp)"
cat >"$T/bin/mktemp" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    */tkt-gate-body.*)
      if [ -f "$T/fail-gate-body-mktemp" ]; then
        echo 'mktemp: synthetic informational body temp failure' >&2
        exit 1
      fi
      ;;
  esac
done
exec "$REAL_MKTEMP" "\$@"
EOF
chmod +x "$T/bin/mktemp"

# Stub plan-gate: print the canned gate command for the case.
cat >"$T/bin/plan-gate" <<EOF
#!/usr/bin/env bash
cat "$T/gate-cmd"
EOF
chmod +x "$T/bin/plan-gate"
printf 'gate-ok\n' >"$T/gate-cmd"

# Stub gates. gate-ok passes and marks its run; gate-bad echoes, then fails,
# so a writer judged by its trailing echo would report success.
cat >"$T/bin/gate-ok" <<EOF
#!/usr/bin/env bash
touch "$T/gate-ran"
echo "gate ok"
EOF
cat >"$T/bin/gate-bad" <<EOF
#!/usr/bin/env bash
touch "$T/gate-ran"
echo "gate log line 1"
echo "thread 'x' panicked at src/main.rs:9"
i=3
while [ "\$i" -le 30 ]; do
  echo "gate log line \$i"
  i=\$((i + 1))
done
echo "error: boom"
exit 3
EOF
cat >"$T/bin/gate-quiet" <<EOF
#!/usr/bin/env bash
touch "$T/gate-ran"
exit 4
EOF
cat >"$T/bin/gate-empty" <<EOF
#!/usr/bin/env bash
touch "$T/gate-ran"
echo "error: no tests to run"
EOF
chmod +x "$T/bin/gate-ok" "$T/bin/gate-bad" "$T/bin/gate-quiet" "$T/bin/gate-empty"

cat >"$T/bin/cargo" <<EOF
#!/usr/bin/env bash
printf 'held=%s\n' "\${CARGO_SLOT_HELD-unset}" >"$T/cargo-held"
printf 'threads=%s\n' "\${NEXTEST_TEST_THREADS-unset}" >"$T/cargo-threads"
printf 'args=%s\n' "\$*" >"$T/cargo-args"
EOF
chmod +x "$T/bin/cargo"

cat >"$T/bin/gh" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" pr list "*)
    [ ! -e "$T/gh-pr-list-fail" ] || exit 1
    if [ -f "$T/pr-list" ]; then cat "$T/pr-list"; else printf '[]\\n'; fi
    exit 0 ;;
  *" --json headRefOid "*) cat "$T/pr-head" 2>/dev/null; exit 0 ;;
  *" --json body "*) cat "$T/pr-body" 2>/dev/null; exit 0 ;;
  *" pr edit "*)
    previous=""
    for arg in "\$@"; do
      if [ "\$previous" = "--body-file" ]; then cat "\$arg" >"$T/pr-body"; fi
      previous="\$arg"
    done
    exit 0 ;;
esac
exit 0
EOF
cat >"$T/bin/ship-pr" <<'EOF'
#!/usr/bin/env bash
echo 'merged test-sha'
EOF
chmod +x "$T/bin/gh" "$T/bin/ship-pr"

# New case: a bare origin, a seed main pushed to it, and a clone worktree on
# branch tkt-517 with a base state file. Sets CDIR, WT, S.
setup_case() {
  CDIR="$T/cases/$1"
  mkdir -p "$CDIR/run"
  FW_RUN="$CDIR/run"
  export FW_RUN
  git init -q --bare "$CDIR/origin.git"
  git --git-dir="$CDIR/origin.git" symbolic-ref HEAD refs/heads/main
  git init -q "$CDIR/seed"
  git -C "$CDIR/seed" symbolic-ref HEAD refs/heads/main
  git -C "$CDIR/seed" config user.email t@t
  git -C "$CDIR/seed" config user.name t
  printf 'base\n' >"$CDIR/seed/base.txt"
  git -C "$CDIR/seed" add base.txt
  git -C "$CDIR/seed" commit -qm init
  git -C "$CDIR/seed" remote add origin "$CDIR/origin.git"
  git -C "$CDIR/seed" push -q origin main
  WT="$CDIR/wt"
  git clone -q "$CDIR/origin.git" "$WT"
  git -C "$WT" config user.email t@t
  git -C "$WT" config user.name t
  git -C "$WT" checkout -qb tkt-517
  S="$CDIR/tkt.state"
  {
    printf 'repo=%s\n' switchyard
    printf 'issue=%s\n' 517
    printf 'run=%s\n' "$CDIR/run"
    printf 'worktree=%s\n' "$WT"
    printf 'branch=%s\n' tkt-517
  } >"$S"
  DELEGATE_JOBS_DIR="$CDIR/jobs"
  export DELEGATE_JOBS_DIR
  printf 'gate-ok\n' >"$T/gate-cmd"
  rm -f "$T/gate-ran"
}

# Default plan: Files covers base.txt. The Gate section is never read here
# because plan-gate is stubbed.
write_plan() {
  cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`

## Gate

`gate-ok`
EOF
  printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
}

commit_file() {
  printf '%s\n' "$2" >"$WT/$1"
  git -C "$WT" add "$1"
  git -C "$WT" commit -qm "$1"
}

push_branch() {
  git -C "$WT" push -q origin tkt-517
}

setup_from_job_case() {
  setup_case "$1"
  write_plan
  commit_file base.txt "base changed"
  push_branch
  H="$(git -C "$WT" rev-parse HEAD)"
  printf '%s\n' "$H" >"$T/pr-head"
  : >"$T/pr-body"
  rm -f "$T/pr-list" "$T/gh-pr-list-fail"
  if [ "${2:-}" != "no-pr" ]; then
    bash "$TKT_STATE" "$S" set pr 7 || fail "from-job set PR"
  fi
  mkdir -p "$DELEGATE_JOBS_DIR"
}

plant_job_record() {
  local id="$1" gate="$2" exit_code="$3" head="$4" dirty_after="$5"
  case "$gate" in
    none)
      jq -n --arg head "$head" --argjson dirty "$dirty_after" \
        '{result:{changeSet:{headAfter:$head,dirtyAfter:$dirty}}}' \
        >"$DELEGATE_JOBS_DIR/$id.json" || fail "plant model-reported record $id" ;;
    *)
      jq -n --arg head "$head" --argjson exit_code "$exit_code" --argjson dirty "$dirty_after" \
        '{result:{gateResult:{command:"bash gate-wrapper.sh",exitCode:$exit_code},
                  changeSet:{headAfter:$head,dirtyAfter:$dirty}}}' \
        >"$DELEGATE_JOBS_DIR/$id.json" || fail "plant delegate record $id" ;;
  esac
}

journal_env64() {
  printf '%s' "$(bash "$TKT_STATE" "$S" get env 2>/dev/null || true)" | jq -Rrs '@base64'
}

journal_job_gate() {
  bash "$TKT_STATE" "$S" journal "tkt-job gate slot=fix1 job=$1 cmd64=$(printf '%s' "$2" | jq -Rrs '@base64') env64=$(journal_env64)" || fail "journal delegate gate command"
  cp "$CDIR/tkt.journal" "$CDIR/journal-before"
}

expect_from_job_refusal() {
  local id="$1" check="$2"
  shift 2
  run_gate --from-job "$id" "$@"
  [ "$RC" -ne 0 ] || fail "--from-job $check refusal exits nonzero"
  grep -Fq -- "--from-job check failed: $check" "$CDIR/stderr.txt" || fail "--from-job refusal names $check: $(cat "$CDIR/stderr.txt")"
  cmp -s "$CDIR/journal-before" "$CDIR/tkt.journal" || fail "--from-job $check refusal writes no journal lines"
  ! grep -q 'tkt-gate PASS head=' "$CDIR/tkt.journal" || fail "--from-job $check refusal journals no PASS"
}

# Run tkt-gate on the current case state; sets OUT and RC, keeps stderr in file.
run_gate() {
  OUT="$(bash "$GATE" "$S" "$@" 2>"$CDIR/stderr.txt")"; RC=$?
}

first_line() {
  head -n 1 <<<"$OUT"
}

expect_verdict() {
  case "$(first_line)" in
    $1) ;;
    *) fail "$2: verdict $(first_line) (rc=$RC): $(cat "$CDIR/stderr.txt")" ;;
  esac
}

expect_stop_list_path() {
  local path="$1"
  grep -Fqx "$path — contract change: ask first" <<<"$OUT" \
    || fail "stop-list names $path with contract-change instruction: [$OUT]"
  [ "$(bash "$TKT_STATE" "$S" list outside_plan)" = "" ] \
    || fail "stop-list does not record refused paths in outside_plan"
  [ ! -f "$T/gate-ran" ] || fail "stop-list refusal runs no gate"
}

# --- PASS: a new branch can be gated before its first push ---
setup_case tip-new-branch
write_plan
commit_file base.txt "base changed"
H="$(git -C "$WT" rev-parse HEAD)"
run_gate --expect-head "$H"
[ "$RC" -eq 0 ] || fail "new-branch PASS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "new-branch PASS"
grep -Eq "tkt-gate PASS head=$H tip=new-branch$" "$CDIR/tkt.journal" || fail "new-branch PASS journals its tip case"
[ -f "$T/gate-ran" ] || fail "new-branch PASS runs the gate"

# --- PASS: tip matches, the fence covers the change, the gate passes ---
setup_case pass
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set env "FOO=bar" || fail "set env"
run_gate --expect-head "$H"
[ "$RC" -eq 0 ] || fail "PASS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "PASS"
grep -qx "commits=1 merges=0" <<<"$OUT" || fail "PASS digest counts the history"
grep -qx "gate=PASS" <<<"$OUT" || fail "PASS digest names the gate result"
[ -f "$T/gate-ran" ] || fail "PASS runs the gate"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$H" ] || fail "PASS sets state head"
grep -q "tkt-gate PASS" "$CDIR/tkt.journal" || fail "PASS journals the verdict"
grep -Eq "tkt-gate PASS head=$H tip=pushed$" "$CDIR/tkt.journal" || fail "PASS journals the pushed tip case"
! grep -q "tkt-gate PASS head=$H checks-only" "$CDIR/tkt.journal" || fail "PASS is not marked checks-only"
logpath="${OUT%%$'\n'*}"; logpath="${logpath##*log=}"
[ -f "$logpath" ] || fail "PASS writes its log file"
grep -q "PASS head=$H" "$logpath" || fail "PASS log holds the verdict"

# A tkt-gate command resolves cargo through cargo-slot and holds one slot.
setup_case cargo-slot
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
printf 'cargo nextest run\n' >"$T/gate-cmd"
export CARGO_SLOTS=1 CARGO_SLOT_DIR="$T/cargo-slots" CARGO_SLOT_TEST_CORES=12
run_gate --expect-head "$H"
unset CARGO_SLOTS CARGO_SLOT_DIR CARGO_SLOT_TEST_CORES
[ "$RC" -eq 0 ] || fail "cargo-slot PASS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(cat "$T/cargo-held")" = "held=1" ] || fail "tkt-gate cargo did not hold a slot"
[ "$(cat "$T/cargo-threads")" = "threads=12" ] || fail "tkt-gate nextest did not get the per-slot thread cap"

# The gate exports the cargo found before installing its shim. A gate command
# that adds a markerless cargo wrapper later on PATH still reaches that cargo.
cat >"$T/cargo-slot-gate.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "${CARGO_SLOT_REAL-unset}" >"$T/cargo-slot-real"
shim="$(command -v cargo)"
mkdir -p "$T/markerless"
cat >"$T/markerless/cargo" <<'STUB'
#!/usr/bin/env bash
: >"$T/markerless-ran"
exit 88
STUB
chmod +x "$T/markerless/cargo"
PATH="$T/markerless:$PATH" "$shim" build
EOF
chmod +x "$T/cargo-slot-gate.sh"
setup_case cargo-slot-real
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
printf 'bash %s\n' "$T/cargo-slot-gate.sh" >"$T/gate-cmd"
export CARGO_SLOTS=1 CARGO_SLOT_DIR="$T/cargo-slots"
run_gate --expect-head "$H"
unset CARGO_SLOTS CARGO_SLOT_DIR
[ "$RC" -eq 0 ] || fail "CARGO_SLOT_REAL integration exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(cat "$T/cargo-slot-real")" = "$T/bin/cargo" ] ||
  fail "tkt-gate exported [$(cat "$T/cargo-slot-real")], want pre-shim cargo $T/bin/cargo"
[ "$(cat "$T/cargo-args")" = "args=build" ] || fail "configured real cargo did not receive the build"
[ ! -e "$T/markerless-ran" ] || fail "markerless cargo wrapper ran before CARGO_SLOT_REAL"

# --- PASS with no new commits: an empty diff and an empty history ---
setup_case pass-empty
write_plan
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$H" || fail "set head"
run_gate
[ "$RC" -eq 0 ] || fail "empty PASS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "empty PASS"
grep -qx "commits=0 merges=0" <<<"$OUT" || fail "empty PASS counts zero commits"

# --- rerun logs: two runs on the same head keep two logs ---
setup_case rerun-logs
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
run_gate
[ "$RC" -eq 0 ] || fail "first rerun exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
log1="$(first_line)"; log1="${log1##*log=}"
run_gate
[ "$RC" -eq 0 ] || fail "second rerun exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
log2="$(first_line)"; log2="${log2##*log=}"
[ "$log1" != "$log2" ] || fail "reruns keep two logs"
[ -f "$log1" ] && [ -f "$log2" ] || fail "both rerun logs exist"

# --- PASS: a local-ahead branch can be gated before its latest push ---
setup_case tip-local-ahead
write_plan
commit_file base.txt "first local commit"
push_branch
commit_file base.txt "one more"
H="$(git -C "$WT" rev-parse HEAD)"
run_gate --expect-head "$H"
[ "$RC" -eq 0 ] || fail "local-ahead PASS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "local-ahead PASS"
grep -Eq "tkt-gate PASS head=$H tip=local-ahead$" "$CDIR/tkt.journal" || fail "local-ahead PASS journals its tip case"
[ -f "$T/gate-ran" ] || fail "local-ahead PASS runs the gate"

# --- TIP: the remote tip is ahead of the local HEAD ---
setup_case tip-remote-ahead
write_plan
commit_file base.txt "pushed commit"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" reset -q --hard HEAD^
run_gate
[ "$RC" -eq 1 ] || fail "remote-ahead TIP exits 1"
expect_verdict "TKT tkt-gate TIP * log=*" "remote-ahead TIP"
grep -q "remote-ahead" <<<"$OUT" || fail "remote-ahead TIP names the relation"
[ ! -f "$T/gate-ran" ] || fail "remote-ahead TIP runs no gate"

# --- TIP: local and remote tips have diverged ---
setup_case tip-diverged
write_plan
commit_file base.txt "remote-side commit"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" reset -q --hard HEAD^
commit_file base.txt "local-side commit"
run_gate
[ "$RC" -eq 1 ] || fail "diverged TIP exits 1"
expect_verdict "TKT tkt-gate TIP * log=*" "diverged TIP"
grep -q "diverged" <<<"$OUT" || fail "diverged TIP names the relation"
[ ! -f "$T/gate-ran" ] || fail "diverged TIP runs no gate"

# --- TIP: origin matches --expect-head but not the local HEAD ---
setup_case tip-expect-stale
write_plan
commit_file base.txt "base changed"
push_branch
PUSHED="$(git -C "$WT" rev-parse HEAD)"
commit_file base.txt "one more"
run_gate --expect-head "$PUSHED"
[ "$RC" -eq 1 ] || fail "stale expect TIP exits 1"
expect_verdict "TKT tkt-gate TIP * log=*" "stale expect TIP"
[ ! -f "$T/gate-ran" ] || fail "stale expect TIP runs no gate"

# --- TIP: --expect-head names another sha ---
setup_case tip-expect
write_plan
commit_file base.txt "base changed"
push_branch
run_gate --expect-head 0000000000000000000000000000000000000000
[ "$RC" -eq 1 ] || fail "expect TIP exits 1"
expect_verdict "TKT tkt-gate TIP * log=*" "expect TIP"
grep -q "0000000000000000000000000000000000000000" <<<"$OUT" || fail "expect TIP names the expected sha"

# --- Files alone cover planned changes; an unplanned path stays outside-plan ---
setup_case files-only-no-grant
write_plan
commit_file base.txt "planned change"
commit_file evil.txt "outside-plan change"
push_branch
[ ! -e "$FW_RUN/fiber-517-fence-grant-1.md" ] || fail "files-only case unexpectedly has a grant file"
run_gate
[ "$RC" -eq 0 ] || fail "Files without a grant file passes in-Files changes (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "Files-only coverage"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "Files-only coverage counts the outside path"
grep -qx "evil.txt" <<<"$OUT" || fail "Files-only coverage lists the outside path"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = evil.txt ] || fail "Files-only coverage records the outside path"
[ -f "$T/gate-ran" ] || fail "Files-only coverage runs the gate"

# --- OUTSIDE-PLAN: an uncovered file is reported and the gate runs ---
setup_case fence
write_plan
commit_file evil.txt "evil"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "OUTSIDE-PLAN exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "OUTSIDE-PLAN"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "outside-plan report counts the path"
grep -qx "evil.txt" <<<"$OUT" || fail "outside-plan report lists the path"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = evil.txt ] || fail "outside-plan path is recorded in state"
[ -f "$T/gate-ran" ] || fail "OUTSIDE-PLAN runs the gate"

# --- OUTSIDE-PLAN lists every changed path without truncation ---
setup_case fence-many
write_plan
i=1
while [ "$i" -le 32 ]; do
  printf 'x\n' >"$WT/f$i.txt"
  i=$((i + 1))
done
git -C "$WT" add -A
git -C "$WT" commit -qm many
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "many OUTSIDE-PLAN exits 0"
expect_verdict "TKT tkt-gate PASS head=* log=*" "many OUTSIDE-PLAN"
grep -qx "OUTSIDE-PLAN n=32" <<<"$OUT" || fail "many outside-plan report counts 32 paths"
[ "$(grep -c '^f[0-9]*\.txt$' <<<"$OUT")" -eq 32 ] || fail "many outside-plan report lists all 32 paths"
[ -f "$T/gate-ran" ] || fail "many outside-plan report runs the gate"

# --- OUTSIDE-PLAN lists all 30 paths without an extra count line ---
setup_case fence-thirty
write_plan
i=1
while [ "$i" -le 30 ]; do
  printf 'x\n' >"$WT/g$i.txt"
  i=$((i + 1))
done
git -C "$WT" add -A
git -C "$WT" commit -qm thirty
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "thirty OUTSIDE-PLAN exits 0"
expect_verdict "TKT tkt-gate PASS head=* log=*" "thirty OUTSIDE-PLAN"
grep -qx "OUTSIDE-PLAN n=30" <<<"$OUT" || fail "thirty outside-plan report counts 30 paths"
[ "$(grep -c '^g[0-9]*\.txt$' <<<"$OUT")" -eq 30 ] || fail "thirty outside-plan report lists every path"
grep -q "more" <<<"$OUT" && fail "thirty outside-plan report has no rest line"
[ -f "$T/gate-ran" ] || fail "thirty outside-plan report runs the gate"

# --- OUTSIDE-PLAN: an unplanned rename is reported under its old path ---
setup_case rename
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `moved.txt`

## Gate

`gate-ok`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
git -C "$WT" mv base.txt moved.txt
git -C "$WT" commit -qm rename
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "rename exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "rename"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "rename reports one outside-plan path"
grep -qx "base.txt" <<<"$OUT" || fail "rename report lists the old path"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = base.txt ] || fail "rename records the old path"
[ -f "$T/gate-ran" ] || fail "rename runs the gate"

# --- stop-list: unplanned documentation, including root and nested paths ---
setup_case stop-docs
write_plan
mkdir -p "$WT/docs/guide/nested" "$WT/docs/adr" "$WT/docs/testing"
commit_file GLOSSARY.md "unplanned glossary"
commit_file docs/guide/nested/guide.md "unplanned nested docs"
commit_file docs/adr/decision.md "unplanned ADR"
commit_file docs/testing/x.md "nested testing guide"
push_branch
run_gate
[ "$RC" -eq 1 ] || fail "docs stop-list exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=4 log=*" "docs stop-list"
expect_stop_list_path GLOSSARY.md
expect_stop_list_path docs/guide/nested/guide.md
expect_stop_list_path docs/adr/decision.md
expect_stop_list_path docs/testing/x.md

# --- stop-list beats additive-only for an existing unplanned docs file ---
setup_case stop-additive-doc
mkdir -p "$CDIR/seed/docs"
printf '# Guide\n\nExisting guide.\n' >"$CDIR/seed/docs/guide.md"
git -C "$CDIR/seed" add docs/guide.md
git -C "$CDIR/seed" commit -qm "add guide on main"
git -C "$CDIR/seed" push -q origin main
git -C "$WT" fetch -q origin
git -C "$WT" reset -q --hard origin/main
write_plan
printf '\n## New section\n\nAdded guidance.\n' >>"$WT/docs/guide.md"
git -C "$WT" add docs/guide.md
git -C "$WT" commit -qm "append to unplanned guide"
push_branch
run_gate
[ "$RC" -eq 1 ] || fail "additive docs stop-list exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "additive docs stop-list"
expect_stop_list_path docs/guide.md

# --- stop-list: unplanned GitHub workflows ---
setup_case stop-workflows
write_plan
mkdir -p "$WT/.github/workflows"
commit_file .github/workflows/ci.yml "unplanned workflow"
push_branch
run_gate
[ "$RC" -eq 1 ] || fail "workflow stop-list exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "workflow stop-list"
expect_stop_list_path .github/workflows/ci.yml

# --- stop-list: scripts/check ---
setup_case stop-check-script
write_plan
mkdir -p "$WT/scripts"
commit_file scripts/check "unplanned check script"
push_branch
run_gate
[ "$RC" -eq 1 ] || fail "scripts/check stop-list exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "scripts/check stop-list"
expect_stop_list_path scripts/check

# --- a `*` cover in Files ---
setup_case glob
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `bin/*`

## Gate

`gate-ok`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
mkdir -p "$WT/bin"
commit_file bin/new.sh "#!/bin/sh"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "glob exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "glob"

# --- a `/` cover in Files ---
setup_case dir
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `test/`

## Gate

`gate-ok`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
mkdir -p "$WT/test"
commit_file test/new.sh "# test"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "dir exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "dir"

# --- FAIL: the gate echoes, then fails; the exit code survives ---
setup_case fail
write_plan
commit_file base.txt "base changed"
push_branch
printf 'gate-bad\n' >"$T/gate-cmd"
run_gate
[ "$RC" -eq 1 ] || fail "FAIL exits 1"
expect_verdict "TKT tkt-gate FAIL rc=3 log=*" "FAIL"
grep -qx "error: boom" <<<"$OUT" || fail "FAIL digest holds the error line"
grep -q "panicked" <<<"$OUT" || fail "FAIL digest holds the panicked line"
grep -qx "gate log line 12" <<<"$OUT" || fail "FAIL digest holds the last 20 lines"
grep -qx "gate log line 11" <<<"$OUT" && fail "FAIL digest drops older lines"
gatelog="$(grep '^gatelog=' <<<"$OUT" | head -n 1)"; gatelog="${gatelog#gatelog=}"
[ -f "$gatelog" ] || fail "FAIL digest names the gate log"
if bash "$TKT_STATE" "$S" get head >/dev/null 2>&1; then
  fail "FAIL sets no state head"
fi

# --- FAIL with no error lines: the digest is just the tail ---
setup_case fail-quiet
write_plan
commit_file base.txt "base changed"
push_branch
printf 'gate-quiet\n' >"$T/gate-cmd"
run_gate
[ "$RC" -eq 1 ] || fail "quiet FAIL exits 1"
expect_verdict "TKT tkt-gate FAIL rc=4 log=*" "quiet FAIL"
grep -qx "commits=1 merges=0" <<<"$OUT" || fail "quiet FAIL digest counts the history"
grep -q "^gatelog=" <<<"$OUT" || fail "quiet FAIL digest names the gate log"

# --- RETRY: a gate that exits 75 tested nothing; no FAIL, the earlier PASS stands ---
setup_case retry-75
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
run_gate --expect-head "$H"
[ "$RC" -eq 0 ] || fail "retry-75 setup PASS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
printf "echo 'cargo-slot: no slot within 540 s: all slots are busy (contention, not a failure; nothing ran). Run the same command again in a new shell call: cargo test; do not report BLOCKED for this.'; exit 75\n" >"$T/gate-cmd"
run_gate --expect-head "$H"
[ "$RC" -eq 75 ] || fail "RETRY exits 75 (rc=$RC)"
expect_verdict "TKT tkt-gate RETRY rc=75 log=*" "RETRY"
grep -Fqx "rerun: tkt-gate $S --expect-head $H" <<<"$OUT" || fail "RETRY names the tkt-gate rerun: [$OUT]"
grep -Fqx "cargo-slot: no slot within 540 s: all slots are busy (contention, not a failure; nothing ran). Run the same command again in a new shell call: cargo test; do not report BLOCKED for this." <<<"$OUT" || fail "RETRY digest holds the gate tail"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$H" ] || fail "RETRY keeps the state head"
grep -q "tkt-gate FAIL" "$CDIR/tkt.journal" && fail "RETRY journals no FAIL"
grep -q "tkt-gate RETRY rc=75$" "$CDIR/tkt.journal" || fail "RETRY journals its verdict"
grep -Eq "tkt-gate PASS head=$H tip=pushed$" "$CDIR/tkt.journal" || fail "RETRY keeps the earlier PASS"
printf 'gate-ok\n' >"$T/gate-cmd"

# --- FAIL with a nextest block: the digest carries the failing test's block ---
setup_case fail-nextest
write_plan
commit_file base.txt "base changed"
push_branch
{
  for i in $(seq 1 30); do echo "        PASS [   0.010s] x::t$i"; done
  echo "        FAIL [   0.120s] x y::tests::broken"
  echo "stderr ─── y::tests::broken"
  echo "thread 'y::tests::broken' panicked at crates/x/tests/y.rs:335:9:"
  echo "expected 3 got 4"
  for i in $(seq 1 25); do echo "        PASS [   0.010s] x::u$i"; done
  echo "────────────"
  echo "     Summary [   0.200s] 56 tests run: 55 passed, 1 failed"
  echo "        FAIL [   0.120s] x y::tests::broken"
} >"$T/nextest.log"
printf "cat '%s'; exit 100\n" "$T/nextest.log" >"$T/gate-cmd"
run_gate
[ "$RC" -eq 1 ] || fail "nextest FAIL exits 1"
expect_verdict "TKT tkt-gate FAIL rc=100 log=*" "nextest FAIL"
grep -qx "stderr ─── y::tests::broken" <<<"$OUT" || fail "nextest FAIL digest holds the block's stderr line"
grep -qx "expected 3 got 4" <<<"$OUT" || fail "nextest FAIL digest holds the panic message line"

# --- a gate that runs zero tests fails even at exit 0 ---
setup_case zero-tests
write_plan
commit_file base.txt "base changed"
push_branch
printf 'gate-empty\n' >"$T/gate-cmd"
run_gate
[ "$RC" -eq 1 ] || fail "zero tests exits 1"
expect_verdict "TKT tkt-gate FAIL rc=4 log=*" "zero tests"
grep -q "no tests to run" <<<"$OUT" || fail "zero tests digest holds the marker"

# --- FAIL then echo: a gate that fails before its trailing echo still fails ---
setup_case fail-echo
write_plan
commit_file base.txt "base changed"
push_branch
printf 'false; echo gate-ended\n' >"$T/gate-cmd"
run_gate
[ "$RC" -eq 1 ] || fail "fail-echo exits 1"
expect_verdict "TKT tkt-gate FAIL rc=1 log=*" "fail-echo"
grep -q "gate-ended" <<<"$OUT" && fail "fail-echo never runs the trailing echo"

# --- an && chain that passes still passes ---
setup_case chain
write_plan
commit_file base.txt "base changed"
push_branch
printf 'true && echo chain-ok\n' >"$T/gate-cmd"
run_gate
[ "$RC" -eq 0 ] || fail "chain exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "chain"

# --- --checks-only runs no gate, even a failing one ---
setup_case checks-only
write_plan
commit_file base.txt "base changed"
push_branch
printf 'gate-bad\n' >"$T/gate-cmd"
H="$(git -C "$WT" rev-parse HEAD)"
run_gate --checks-only
[ "$RC" -eq 0 ] || fail "--checks-only exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "--checks-only"
grep -qx "gate=skipped" <<<"$OUT" || fail "--checks-only digest marks the gate skipped"
grep -Eq "tkt-gate PASS head=$H checks-only tip=pushed$" "$CDIR/tkt.journal" || fail "--checks-only journals its distinct verdict and tip case"
! grep -Eq "tkt-gate PASS head=$H$" "$CDIR/tkt.journal" || fail "--checks-only does not journal a full-gate verdict"
[ ! -f "$T/gate-ran" ] || fail "--checks-only runs no gate"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$H" ] || fail "--checks-only sets state head"

# --- the state fence list covers the change with no plan key ---
setup_case fence-list
printf 'fence=%s\n' 'base.txt' >>"$S"
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
run_gate --checks-only
[ "$RC" -eq 0 ] || fail "fence list exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "fence list"

# --- bare takeover plans and takeovers without a state gate are refused ---
setup_case takeover-bare
printf 'plan=takeover\ngate=gate-ok\n' >>"$S"
run_gate
[ "$RC" -eq 2 ] || fail "bare takeover exits 2 (rc=$RC)"
[ -z "$OUT" ] || fail "bare takeover writes no verdict: [$OUT]"
grep -Fxq "tkt-gate: invalid takeover plan value: expected 'takeover <pr-or-branch>'" "$CDIR/stderr.txt" \
  || fail "bare takeover refusal message changed: $(cat "$CDIR/stderr.txt")"

setup_case takeover-no-gate
printf 'plan=takeover #123\n' >>"$S"
run_gate
[ "$RC" -eq 2 ] || fail "takeover without gate exits 2 (rc=$RC)"
[ -z "$OUT" ] || fail "takeover without gate writes no verdict: [$OUT]"
grep -Fxq 'tkt-gate: takeover #123 has no gate command in state (key: gate)' "$CDIR/stderr.txt" \
  || fail "takeover without gate refusal message changed: $(cat "$CDIR/stderr.txt")"

# --- takeover state uses its stored fence and gate without a plan file ---
setup_case takeover
printf 'plan=takeover #123\ngate=gate-ok\nfence=base.txt\n' >>"$S"
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
run_gate --checks-only
[ "$RC" -eq 0 ] || fail "takeover checks-only exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "takeover checks-only"
[ ! -f "$T/gate-ran" ] || fail "takeover checks-only runs no gate"

setup_case takeover-full
printf 'plan=takeover branch-123\ngate=gate-ok\nfence=base.txt\n' >>"$S"
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
run_gate
[ "$RC" -eq 0 ] || fail "takeover full gate exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "takeover full gate"
[ -f "$T/gate-ran" ] || fail "takeover full gate did not run the state gate"

# --- a gate with no plan key exits 2 naming plan ---
setup_case gate-no-plan
printf 'fence=%s\n' 'base.txt' >>"$S"
commit_file base.txt "base changed"
push_branch
run_gate
[ "$RC" -eq 2 ] || fail "gate without plan exits 2"
grep -q "plan" "$CDIR/stderr.txt" || fail "gate without plan names plan"
[ ! -f "$T/gate-ran" ] || fail "gate without plan runs no gate"

# --- history: the digest counts commits and merges ---
setup_case merges
write_plan
commit_file base.txt "one"
git -C "$WT" checkout -qb side
commit_file base.txt "two"
git -C "$WT" checkout -q tkt-517
git -C "$WT" merge -q --no-ff side -m merge-side
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "merges exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "merges"
grep -qx "commits=3 merges=1" <<<"$OUT" || fail "merges digest counts commits and merges"

# --- a missing state key exits 2 naming it ---
setup_case missing-key
write_plan
grep -v '^branch=' "$S" >"$CDIR/nobranch.state"
S="$CDIR/nobranch.state"
run_gate
[ "$RC" -eq 2 ] || fail "missing key exits 2"
grep -q "branch" "$CDIR/stderr.txt" || fail "missing key names branch"
[ ! -f "$T/gate-ran" ] || fail "missing key runs no gate"

# --- neither plan nor fence exits 2 naming plan ---
setup_case no-fence-source
run_gate
[ "$RC" -eq 2 ] || fail "no fence source exits 2"
grep -q "plan" "$CDIR/stderr.txt" || fail "no fence source names plan"

# --- head drift exits 3 naming the stored head and the worktree HEAD ---
setup_case drift
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head 0000000000000000000000000000000000000000 || fail "set fake head"
run_gate
[ "$RC" -eq 3 ] || fail "drift exits 3"
grep -q "0000000000000000000000000000000000000000" "$CDIR/stderr.txt" || fail "drift names the stored head"
grep -q "$H" "$CDIR/stderr.txt" || fail "drift names the worktree HEAD"
[ ! -f "$T/gate-ran" ] || fail "drift runs no gate"

# Stub gh: answers `pr view <n> --json headRefOid` from the canned head file,
# as test/ship-pr.sh does.
gh() {
  echo "gh $*" >>"$T/gh.log"
  if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
    case "$*" in
      *"--json body"*) cat "$T/pr-body" 2>/dev/null || printf ''; return 0 ;;
    esac
    h="$(cat "$T/pr-head")"
    case "$*" in
      *--jq*) printf '%s\n' "$h" ;;
      *) printf '{"headRefOid":"%s"}\n' "$h" ;;
    esac
    return 0
  fi
  if [ "$1" = "pr" ] && [ "$2" = "edit" ]; then
    if [ -f "$T/gh-edit-fail" ]; then
      echo "fake gh: edit failed" >&2
      return 1
    fi
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--body-file" ]; then cat "$a" >"$T/pr-body"; fi
      prev="$a"
    done
    return 0
  fi
  echo "fake gh: unsupported: gh $*" >&2
  return 2
}
export -f gh

# --- PR drift: state head, the worktree HEAD and the PR head agree ---
setup_case pr-ok
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$H" || fail "set head"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
printf '%s\n' "$H" >"$T/pr-head"
run_gate
[ "$RC" -eq 0 ] || fail "pr match exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "pr match"

# --- PR drift: a PR head the state never saw exits 3 naming every head ---
setup_case pr-drift
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$H" || fail "set head"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
printf '0000000000000000000000000000000000000000\n' >"$T/pr-head"
run_gate
[ "$RC" -eq 3 ] || fail "pr drift exits 3"
grep -q "$H" "$CDIR/stderr.txt" || fail "pr drift names the worktree HEAD"
grep -q "0000000000000000000000000000000000000000" "$CDIR/stderr.txt" || fail "pr drift names the PR head"
[ ! -f "$T/gate-ran" ] || fail "pr drift runs no gate"

# --- a pushed worktree head descended from state and matching the PR is accepted ---
setup_case pr-pushed-head
write_plan
commit_file base.txt "state head"
push_branch
OLD_HEAD="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$OLD_HEAD" || fail "set old head"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
printf 'stray\n' >"$WT/stray.txt"
git -C "$WT" add stray.txt
git -C "$WT" commit -qm "pushed head"
push_branch
NEW_HEAD="$(git -C "$WT" rev-parse HEAD)"
printf '%s\n' "$NEW_HEAD" >"$T/pr-head"
run_gate
[ "$RC" -eq 0 ] || fail "pushed head drift reports outside-plan path (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "pushed head drift"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "pushed head drift reports one outside-plan path"
grep -qx "stray.txt" <<<"$OUT" || fail "pushed head drift reports stray.txt"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = stray.txt ] || fail "pushed head drift records stray.txt"
[ -f "$T/gate-ran" ] || fail "pushed head drift runs the gate"
drift_line="$(grep 'accepted pushed head drift' "$CDIR/stderr.txt")"
case "$drift_line" in
  *"$OLD_HEAD"*"$NEW_HEAD"*) ;;
  *) fail "pushed head acceptance names the old and new heads: [$drift_line]" ;;
esac
[ "$(grep -c 'accepted pushed head drift' "$CDIR/stderr.txt")" -eq 1 ] || fail "pushed head acceptance prints one line"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$NEW_HEAD" ] || fail "pushed head acceptance updates state head before later checks"

# --- a non-ancestor state head remains drift ---
setup_case pr-non-ancestor
write_plan
BASE_HEAD="$(git -C "$WT" rev-parse HEAD)"
commit_file base.txt "state sibling"
OLD_HEAD="$(git -C "$WT" rev-parse HEAD)"
git -C "$WT" reset -q --hard "$BASE_HEAD"
commit_file base.txt "PR sibling"
push_branch
NEW_HEAD="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$OLD_HEAD" || fail "set sibling state head"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
printf '%s\n' "$NEW_HEAD" >"$T/pr-head"
run_gate
[ "$RC" -eq 3 ] || fail "non-ancestor head drift exits 3"
grep -q "$OLD_HEAD" "$CDIR/stderr.txt" || fail "non-ancestor drift names the stored head"
grep -q "$NEW_HEAD" "$CDIR/stderr.txt" || fail "non-ancestor drift names the PR/worktree head"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD_HEAD" ] || fail "non-ancestor drift leaves state head unchanged"
[ ! -f "$T/gate-ran" ] || fail "non-ancestor drift runs no gate"

# --- a worktree ahead of the PR head remains drift ---
setup_case pr-worktree-ahead
write_plan
commit_file base.txt "PR head"
push_branch
OLD_HEAD="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$OLD_HEAD" || fail "set PR head"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
printf '%s\n' "$OLD_HEAD" >"$T/pr-head"
commit_file base.txt "worktree ahead"
run_gate
[ "$RC" -eq 3 ] || fail "worktree ahead of PR drift exits 3"
grep -q "$OLD_HEAD" "$CDIR/stderr.txt" || fail "worktree-ahead drift names the stored/PR head"
grep -q "$(git -C "$WT" rev-parse HEAD)" "$CDIR/stderr.txt" || fail "worktree-ahead drift names the worktree HEAD"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$OLD_HEAD" ] || fail "worktree-ahead drift leaves state head unchanged"
[ ! -f "$T/gate-ran" ] || fail "worktree-ahead drift runs no gate"

# --- DECISION-2575-1: an unpushed clean merge of origin/main on the state and
# PR head is not drift (fiber #6101), nor is the same merge once a repair has
# set the state head to it while the PR still has its first parent ---
mom_setup() {
  setup_case "$1"
  write_plan
  commit_file base.txt "PR head"
  push_branch
  MOM_A="$(git -C "$WT" rev-parse HEAD)"
  printf 'main side\n' >"$CDIR/seed/other.txt"
  git -C "$CDIR/seed" add other.txt
  git -C "$CDIR/seed" commit -qm "main side"
  git -C "$CDIR/seed" push -q origin main
  git -C "$WT" fetch -q origin
  git -C "$WT" merge -q --no-edit origin/main || fail "$1: merge main"
  MOM_M="$(git -C "$WT" rev-parse HEAD)"
  bash "$TKT_STATE" "$S" set pr 518 || fail "$1: set pr"
  printf '%s\n' "$MOM_A" >"$T/pr-head"
}
mom_check() {
  [ "$RC" -eq 0 ] || fail "$1 exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
  expect_verdict "TKT tkt-gate PASS head=$MOM_M log=*" "$1"
  [ -f "$T/gate-ran" ] || fail "$1 runs the gate"
  [ "$(bash "$TKT_STATE" "$S" get head)" = "$MOM_M" ] || fail "$1: state head is the merge"
  grep -q "merge-of-main head $MOM_A -> $MOM_M" "$CDIR/tkt.journal" || fail "$1: journal lacks merge-of-main"
  grep -q "accepted owned head" "$CDIR/stderr.txt" || fail "$1: no acceptance line"
}
mom_setup pr-main-merge-unpushed
fixture_set "$S" head "$MOM_A" || fail "set state head"
run_gate
mom_check pr-main-merge-unpushed

mom_setup pr-main-merge-repaired
fixture_set "$S" head "$MOM_M" || fail "set repaired state head"
run_gate
mom_check pr-main-merge-repaired

# --- an unowned commit on top of that merge still drifts ---
mom_setup pr-main-merge-unowned
fixture_set "$S" head "$MOM_A" || fail "set state head"
commit_file base.txt "unowned"
run_gate
[ "$RC" -eq 3 ] || fail "unowned commit after a main merge exits 3 (rc=$RC)"
grep -q "head drift" "$CDIR/stderr.txt" || fail "unowned commit after a main merge names head drift"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$MOM_A" ] || fail "unowned commit leaves state head unchanged"
[ ! -f "$T/gate-ran" ] || fail "unowned commit runs no gate"

# --- fiber #6182: a recorded resolve job's conflicted merge of origin/main,
# resolved and committed, unpushed; the state head was set to it while the PR
# head is its first parent. The job's headBefore..headAfter owns it, so the
# head check accepts it and the gate runs (red, as on the lane) ---
setup_case pr-conflict-merge-owned
write_plan
commit_file clash.txt "ours"
push_branch
CMO_PR="$(git -C "$WT" rev-parse HEAD)"
printf 'theirs\n' >"$CDIR/seed/clash.txt"
git -C "$CDIR/seed" add clash.txt
git -C "$CDIR/seed" commit -qm "main clash"
git -C "$CDIR/seed" push -q origin main
git -C "$WT" fetch -q origin
git -C "$WT" merge -q --no-edit origin/main >/dev/null 2>&1 && fail "pr-conflict-merge-owned: expected a conflict"
printf 'resolved\n' >"$WT/clash.txt"
git -C "$WT" add clash.txt
git -C "$WT" commit -q --no-edit || fail "pr-conflict-merge-owned: commit resolution"
CMO_M="$(git -C "$WT" rev-parse HEAD)"
mkdir -p "$DELEGATE_JOBS_DIR"
jq -n --arg hb "$CMO_PR" --arg ha "$CMO_M" --arg main "$(git -C "$WT" rev-parse origin/main)" \
  '{status:"DONE",result:{status:"DONE",gateResult:{command:"gate-bad",exitCode:1,passed:false},
    changeSet:{headBefore:$hb,headAfter:$ha,newCommits:[$main,$ha],dirtyAfter:false}}}' \
  >"$DELEGATE_JOBS_DIR/jr1.json" || fail "pr-conflict-merge-owned: job record"
fixture_set "$S" job.resolve1 jr1 || fail "pr-conflict-merge-owned: set job"
bash "$TKT_STATE" "$S" set pr 518 || fail "pr-conflict-merge-owned: set pr"
fixture_set "$S" head "$CMO_M" || fail "pr-conflict-merge-owned: set state head"
printf '%s\n' "$CMO_PR" >"$T/pr-head"
printf 'gate-bad\n' >"$T/gate-cmd"
run_gate
[ "$RC" -ne 3 ] || fail "pr-conflict-merge-owned drifted: $(cat "$CDIR/stderr.txt")"
grep -q "accepted owned head" "$CDIR/stderr.txt" || fail "pr-conflict-merge-owned: no acceptance line: $(cat "$CDIR/stderr.txt")"
[ "$RC" -eq 1 ] || fail "pr-conflict-merge-owned: red gate exits 1 (rc=$RC)"
expect_verdict "TKT tkt-gate FAIL rc=3 log=*" "pr-conflict-merge-owned"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$CMO_M" ] || fail "pr-conflict-merge-owned: state head is the merge"
grep -Fq "job-commits head $CMO_PR -> $CMO_M jobs=jr1 commits=$CMO_M:jr1" "$CDIR/tkt.journal" || fail "pr-conflict-merge-owned: journal: $(cat "$CDIR/tkt.journal")"

# --- the PR lookup names the worktree's repo even from another directory ---
setup_case pr-repo
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$H" || fail "set head"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
printf '%s\n' "$H" >"$T/pr-head"
: >"$T/gh.log"
mkdir -p "$T/elsewhere"
OUT="$(cd "$T/elsewhere" && bash "$GATE" "$S" 2>"$CDIR/stderr.txt")"; RC=$?
[ "$RC" -eq 0 ] || fail "pr repo exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "pr repo"
origin_url="$(git -C "$WT" config --get remote.origin.url)"
grep -q -- "$origin_url" "$T/gh.log" || fail "pr lookup names the worktree's repo"

# --- a held lock exits 2 naming the pid, and runs no gate ---
setup_case locked
write_plan
mkdir "$S.phase"
printf '424242\n' >"$S.phase/pid"
run_gate
[ "$RC" -eq 2 ] || fail "a held lock exits 2"
grep -q "tkt-gate: state locked by pid 424242" "$CDIR/stderr.txt" || fail "a held lock names the pid"
[ ! -f "$T/gate-ran" ] || fail "a held lock runs no gate"
[ "$(cat "$S.phase/pid" 2>/dev/null)" = "424242" ] || fail "a refused run leaves the holder's lock in place"
rm -rf "$S.phase"

# --- repo as owner/name still lands logs and scripts directly in run ---
setup_case repo-slash
write_plan
bash "$TKT_STATE" "$S" set repo owner/name || fail "set repo owner/name"
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
run_gate
[ "$RC" -eq 0 ] || fail "owner/name repo exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "owner/name repo"
ls "$CDIR"/run/name-517-tkt-gate-*.log >/dev/null 2>&1 || fail "owner/name repo writes log directly in run"
set -- "$CDIR"/run/name-517-tkt-gate-*.sh
[ "$#" -eq 1 ] && [ -f "$1" ] || fail "owner/name repo writes gate script directly in run"
[ -z "$(find "$CDIR/run" -mindepth 1 -type d)" ] || fail "owner/name repo creates no subdirectory"

# --- two gate runs for one ticket write two gate scripts, each its own gate ---
setup_case two-gate-scripts
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
run_gate --expect-head "$H"
[ "$RC" -eq 0 ] || fail "first gate run exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
printf 'gate-bad\n' >"$T/gate-cmd"
run_gate --expect-head "$H"
set -- "$CDIR"/run/switchyard-517-tkt-gate-*.sh
[ "$#" -eq 2 ] || fail "two gate runs write two gate scripts (found $#)"
passes=0
fails=0
for f in "$@"; do
  if (cd "$WT" && bash "$f") >/dev/null 2>&1; then passes=$((passes + 1)); else fails=$((fails + 1)); fi
done
[ "$passes" -eq 1 ] && [ "$fails" -eq 1 ] || fail "each gate script runs its own gate command (pass=$passes fail=$fails)"

# Add reg.txt (two lines) to main, then move the branch onto origin/main so the
# branch's own commits are the only change. Sets up the additive-fence cases.
add_main_file() {
  printf 'one\ntwo\n' >"$CDIR/seed/reg.txt"
  git -C "$CDIR/seed" add reg.txt
  git -C "$CDIR/seed" commit -qm reg
  git -C "$CDIR/seed" push -q origin main
  git -C "$WT" fetch -q origin && git -C "$WT" reset -q --hard origin/main
}

# --- additive: an appended line to a file on origin/main passes the fence ---
setup_case additive-append
write_plan
add_main_file
printf 'three\n' >>"$WT/reg.txt"
git -C "$WT" commit -qam "append reg"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "additive append exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "additive append"

# --- OUTSIDE-PLAN: a rewrite of an origin/main file is reported ---
setup_case additive-rewrite
write_plan
add_main_file
printf 'ONE\ntwo\n' >"$WT/reg.txt"
git -C "$WT" commit -qam "rewrite reg"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "outside-plan rewrite exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "outside-plan rewrite"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "outside-plan rewrite reports one path"
grep -qx "reg.txt" <<<"$OUT" || fail "outside-plan rewrite reports reg.txt"
[ -f "$T/gate-ran" ] || fail "outside-plan rewrite runs the gate"

# --- OUTSIDE-PLAN: a new file is reported ---
setup_case additive-new
write_plan
commit_file new.txt "new"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "outside-plan new file exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "outside-plan new file"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "outside-plan new file reports one path"
grep -qx "new.txt" <<<"$OUT" || fail "outside-plan new file reports new.txt"
[ -f "$T/gate-ran" ] || fail "outside-plan new file runs the gate"

# --- OUTSIDE-PLAN: a binary rewrite is reported ---
setup_case additive-binary
write_plan
printf '\0\1\2' >"$CDIR/seed/bin.dat"
git -C "$CDIR/seed" add bin.dat
git -C "$CDIR/seed" commit -qm bin
git -C "$CDIR/seed" push -q origin main
git -C "$WT" fetch -q origin && git -C "$WT" reset -q --hard origin/main
printf '\0\1\2\3' >"$WT/bin.dat"
git -C "$WT" commit -qam "change binary"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "outside-plan binary exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "outside-plan binary"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "outside-plan binary reports one path"
grep -qx "bin.dat" <<<"$OUT" || fail "outside-plan binary reports bin.dat"
[ -f "$T/gate-ran" ] || fail "outside-plan binary runs the gate"

# --- OUTSIDE-PLAN: the additive exception and covered files stay covered ---
setup_case additive-mix
write_plan
add_main_file
printf 'base changed\n' >"$WT/base.txt"
printf 'three\n' >>"$WT/reg.txt"
git -C "$WT" commit -qam "covered and additive"
commit_file new.txt "new"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "outside-plan mix exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "outside-plan mix"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "outside-plan mix reports only the uncovered path"
grep -qx "new.txt" <<<"$OUT" || fail "outside-plan mix reports new.txt"
grep -qx "reg.txt" <<<"$OUT" && fail "outside-plan mix omits additive reg.txt"
grep -qx "base.txt" <<<"$OUT" && fail "outside-plan mix omits covered base.txt"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = new.txt ] || fail "outside-plan mix records only new.txt"
[ -f "$T/gate-ran" ] || fail "outside-plan mix runs the gate"

# --- a new file the plan marks new in Tasks is covered; an unmarked one is reported ---
setup_case new-marked
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`

## Tasks

1. Add `made.txt` (new) with the table.
2. Touch `stray.txt` for the helper.

## Gate

`gate-ok`
EOF
printf 'plan=%s\n' "$CDIR/plan.md" >>"$S"
commit_file made.txt "made"
commit_file stray.txt "stray"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "new-marked exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "new-marked"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "new-marked reports one outside-plan path"
grep -qx "stray.txt" <<<"$OUT" || fail "new-marked reports stray.txt"
grep -qx "made.txt" <<<"$OUT" && fail "new-marked report drops made.txt"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = stray.txt ] || fail "new-marked records only stray.txt"
[ -f "$T/gate-ran" ] || fail "new-marked runs the gate"

prepare_cargo_case() {
  setup_case "$1"
  cat >"$CDIR/seed/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[workspace]
members = []

[dependencies]
alpha = "1"

[dev-dependencies]
fixture-test = "1"

[workspace.dependencies]
shared-fixture = "1"
EOF
  git -C "$CDIR/seed" add -- Cargo.toml
  git -C "$CDIR/seed" commit -qm "add Cargo manifest"
  git -C "$CDIR/seed" push -q origin main
  git -C "$WT" fetch -q origin && git -C "$WT" reset -q --hard origin/main
  write_plan
}

# --- stop-list: new dependencies in [dependencies] refuse ---
prepare_cargo_case new-dependency
cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[workspace]
members = []

[dependencies]
alpha = "1"
beta = "2"

[dev-dependencies]
fixture-test = "1"

[workspace.dependencies]
shared-fixture = "1"
EOF
git -C "$WT" add -- Cargo.toml
git -C "$WT" commit -qm "add runtime dependency"
push_branch
run_gate
[ "$RC" -eq 1 ] || fail "new [dependencies] entry exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "new [dependencies] entry"
expect_stop_list_path Cargo.toml

# --- stop-list: new dependencies in [dev-dependencies] refuse ---
prepare_cargo_case new-dev-dependency
cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[workspace]
members = []

[dependencies]
alpha = "1"

[dev-dependencies]
fixture-test = "1"
new-test = "2"

[workspace.dependencies]
shared-fixture = "1"
EOF
git -C "$WT" add -- Cargo.toml
git -C "$WT" commit -qm "add dev dependency"
push_branch
run_gate
[ "$RC" -eq 1 ] || fail "new [dev-dependencies] entry exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "new [dev-dependencies] entry"
expect_stop_list_path Cargo.toml

# --- stop-list: new dependencies in [workspace.dependencies] refuse ---
prepare_cargo_case new-workspace-dependency
cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[workspace]
members = []

[dependencies]
alpha = "1"

[dev-dependencies]
fixture-test = "1"

[workspace.dependencies]
shared-fixture = "1"
new-shared = "2"
EOF
git -C "$WT" add -- Cargo.toml
git -C "$WT" commit -qm "add workspace dependency"
push_branch
run_gate
[ "$RC" -eq 1 ] || fail "new [workspace.dependencies] entry exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "new [workspace.dependencies] entry"
expect_stop_list_path Cargo.toml

expect_new_cargo_table() {
  local name="$1" table="$2" form="$3" dependency="$4"
  prepare_cargo_case "$name"
  cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[workspace]
members = []
EOF
  printf '[%s]\n' "$table" >>"$WT/Cargo.toml"
  if [ "$form" = entry ]; then
    printf '%s = "1"\n' "$dependency" >>"$WT/Cargo.toml"
  else
    printf 'version = "1"\n' >>"$WT/Cargo.toml"
  fi
  git -C "$WT" add -- Cargo.toml
  git -C "$WT" commit -qm "add $dependency dependency"
  push_branch
  run_gate
  [ "$RC" -eq 1 ] || fail "new dependency in [$table] exits 1"
  expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "new dependency in [$table]"
  expect_stop_list_path Cargo.toml
}

# --- stop-list: each Cargo dependency table form detects a new crate ---
expect_new_cargo_table new-build-table build-dependencies entry build-tool
expect_new_cargo_table new-target-dependencies "target.'cfg(unix)'.dependencies" entry target-runtime
expect_new_cargo_table new-target-dev-dependencies "target.'cfg(unix)'.dev-dependencies" entry target-test
expect_new_cargo_table new-target-build-dependencies "target.'cfg(unix)'.build-dependencies" entry target-build-tool
expect_new_cargo_table new-dependency-header dependencies.direct-header header direct-header
expect_new_cargo_table new-dev-dependency-header dev-dependencies.direct-dev-header header direct-dev-header
expect_new_cargo_table new-build-dependency-header build-dependencies.direct-build-header header direct-build-header
expect_new_cargo_table new-workspace-dependency-header workspace.dependencies.direct-workspace-header header direct-workspace-header
expect_new_cargo_table new-target-dependency-header "target.'cfg(unix)'.dependencies.target-header" header target-header
expect_new_cargo_table new-target-dev-dependency-header "target.'cfg(unix)'.dev-dependencies.target-dev-header" header target-dev-header
expect_new_cargo_table new-target-build-dependency-header "target.'cfg(unix)'.build-dependencies.target-build-header" header target-build-header

# --- a covered Cargo.toml still cannot add a dependency ---
prepare_cargo_case covered-new-dependency
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `Cargo.toml`

## Gate

`gate-ok`
EOF
cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[dependencies]
covered-new = "1"
EOF
git -C "$WT" add -- Cargo.toml
git -C "$WT" commit -qm "add dependency to covered manifest"
push_branch
run_gate
[ "$RC" -eq 1 ] || fail "covered Cargo.toml new dependency exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "covered Cargo.toml new dependency"
expect_stop_list_path Cargo.toml

# --- a covered Cargo.toml may add a dependency named in Files or Tasks ---
prepare_cargo_case covered-named-dependency
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `Cargo.toml` (adds `ring`)

## Gate

`gate-ok`
EOF
cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[dependencies]
ring = "1"
EOF
git -C "$WT" add -- Cargo.toml
git -C "$WT" commit -qm "add planned ring dependency"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "named dependency in covered Cargo.toml exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "named dependency in covered Cargo.toml"
grep -q '^OUTSIDE-PLAN ' <<<"$OUT" && fail "named dependency is not outside-plan"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = "" ] || fail "named dependency is not recorded outside-plan"
[ -f "$T/gate-ran" ] || fail "named dependency runs the gate"

# --- a dotted key names its first segment: serde.workspace is serde ---
dotted_dependency_case() {
  prepare_cargo_case "$1"
  cat >"$CDIR/plan.md" <<EOF
# Plan

## Files

- \`base.txt\`
- \`Cargo.toml\`$2

## Gate

\`gate-ok\`
EOF
  cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[dependencies]
serde.workspace = true
serde.features = ["derive"]
"quoted.name".version = "1"
EOF
  git -C "$WT" add -- Cargo.toml
  git -C "$WT" commit -qm "add dotted dependencies"
  push_branch
  run_gate
}
dotted_dependency_case dotted-named-dependency ' (adds `serde` and `quoted.name`)'
[ "$RC" -eq 0 ] || fail "named dotted dependencies exit 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "named dotted dependencies"
dotted_dependency_case dotted-unnamed-dependency ' (adds `serde`)'
[ "$RC" -eq 1 ] || fail "unnamed quoted dotted dependency exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "unnamed quoted dotted dependency"
expect_stop_list_path Cargo.toml

# --- Tasks can name the crate for a covered manifest too ---
prepare_cargo_case covered-task-named-dependency
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`
- `Cargo.toml`

## Tasks

1. Add the `ring` crate.

## Gate

`gate-ok`
EOF
cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[dependencies]
ring = "1"
EOF
git -C "$WT" add -- Cargo.toml
git -C "$WT" commit -qm "add task-named ring dependency"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "task-named dependency in covered Cargo.toml exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "task-named dependency in covered Cargo.toml"
grep -q '^OUTSIDE-PLAN ' <<<"$OUT" && fail "task-named dependency is not outside-plan"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = "" ] || fail "task-named dependency is not recorded outside-plan"
[ -f "$T/gate-ran" ] || fail "task-named dependency runs the gate"

# --- an uncovered Cargo.toml stops even when the plan names the crate ---
prepare_cargo_case uncovered-named-dependency
cat >"$CDIR/plan.md" <<'EOF'
# Plan

## Files

- `base.txt`

## Tasks

1. Add the `ring` crate.

## Gate

`gate-ok`
EOF
cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[dependencies]
ring = "1"
EOF
git -C "$WT" add -- Cargo.toml
git -C "$WT" commit -qm "add unplanned ring dependency"
push_branch
run_gate
[ "$RC" -eq 1 ] || fail "uncovered Cargo.toml dependency exits 1"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "uncovered Cargo.toml dependency"
expect_stop_list_path Cargo.toml

# --- a version bump of an existing dependency is not a stop-list change ---
prepare_cargo_case dependency-version-bump
cat >"$WT/Cargo.toml" <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[workspace]
members = []

[dependencies]
alpha = "2"

[dev-dependencies]
fixture-test = "1"

[workspace.dependencies]
shared-fixture = "1"
EOF
git -C "$WT" add -- Cargo.toml
git -C "$WT" commit -qm "bump dependency version"
push_branch
run_gate
[ "$RC" -eq 0 ] || fail "dependency version bump exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "dependency version bump"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "dependency version bump is reported as ordinary outside-plan work"
grep -qx "Cargo.toml" <<<"$OUT" || fail "dependency version bump lists Cargo.toml"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = Cargo.toml ] || fail "version bump is recorded outside-plan"
[ -f "$T/gate-ran" ] || fail "dependency version bump runs the gate"

# --- PASS appends a Local gate line as informational text ---
setup_case gate-body
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$H" || fail "set head"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
printf '%s\n' "$H" >"$T/pr-head"
printf 'Title\n\nSome text.\nImplemented by: m/a\nCo-authored with Claude Code.\n' >"$T/pr-body"
: >"$T/gh.log"
run_gate
[ "$RC" -eq 0 ] || fail "gate body exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "gate body"
grep -qx "Local gate: pass at $H (gate-ok)" "$T/pr-body" || fail "gate body writes the Local gate line: [$(cat "$T/pr-body")]"
[ "$(grep -c '^Local gate:' "$T/pr-body")" -eq 1 ] || fail "gate body writes one Local gate line"
[ "$(tail -n 1 "$T/pr-body")" = "Local gate: pass at $H (gate-ok)" ] || fail "gate body appends the informational line: [$(cat "$T/pr-body")]"

# --- a second PASS replaces the earlier Local gate line ---
{ printf 'Local gate: pass at 0000000000000000000000000000000000000000 (old-cmd)\n'; cat "$T/pr-body"; } >"$T/pr-body.tmp" && mv "$T/pr-body.tmp" "$T/pr-body"
run_gate
[ "$RC" -eq 0 ] || fail "gate body replace exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
[ "$(grep -c '^Local gate:' "$T/pr-body")" -eq 1 ] || fail "second PASS keeps one Local gate line: [$(cat "$T/pr-body")]"
grep -qx "Local gate: pass at $H (gate-ok)" "$T/pr-body" || fail "second PASS replaces the sha"
grep -q "0000000000000000000000000000000000000000" "$T/pr-body" && fail "second PASS drops the old sha"

# --- a posted gate body redacts home and lane worktree paths
setup_case gate-body-redact
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$H" || fail "set redaction head"
bash "$TKT_STATE" "$S" set pr 518 || fail "set redaction PR"
printf '%s\n' "$H" >"$T/pr-head"
mac_top=Users
mac_home="/$mac_top/fixture"
printf 'Title\n\nHost: %s/project/file and /srv/lanes/sample-worktrees/lane-a/src/file\nImplemented by: m/a\n' \
  "$mac_home" >"$T/pr-body"
run_gate
[ "$RC" -eq 0 ] || fail "gate body path redaction exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -Fq 'Host: ~/project/file and <lane worktree>/src/file' "$T/pr-body" \
  || fail "posted gate body redacts both host path kinds"
! grep -Fq "/$mac_top/" "$T/pr-body" || fail "posted gate body has no home prefix"
! grep -Fq '/srv/lanes' "$T/pr-body" || fail "posted gate body has no lane prefix"

# --- --from-job journals a local-check PASS for tkt-ship's informational body line ---
setup_from_job_case from-job-pass
bash "$TKT_STATE" "$S" set reviewed 1111111111111111111111111111111111111111 || fail "from-job set reviewed"
plant_job_record job-from-job present 0 "$H" false
journal_job_gate job-from-job gate-ok
run_gate --from-job job-from-job
[ "$RC" -eq 0 ] || fail "--from-job PASS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "--from-job PASS"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$H" ] || fail "--from-job PASS sets state head"
grep -q " tkt-gate from-job id=job-from-job head=$H$" "$CDIR/tkt.journal" || fail "--from-job records its source"
[ "$(tail -n 2 "$CDIR/tkt.journal" | head -n 1 | cut -d' ' -f2-)" = "tkt-gate from-job id=job-from-job head=$H" ] || fail "source line immediately precedes PASS"
[ "$(tail -n 1 "$CDIR/tkt.journal" | cut -d' ' -f2-)" = "tkt-gate PASS head=$H tip=pushed" ] || fail "--from-job journals the pushed tip case"
OUT="$(bash "$SHIP" "$S" 2>"$CDIR/ship-stderr.txt")"; RC=$?
[ "$RC" -eq 0 ] || fail "tkt-ship accepts --from-job PASS (rc=$RC): $(cat "$CDIR/ship-stderr.txt")"
case "$(head -n 1 <<<"$OUT")" in "TKT tkt-ship MERGED "*) ;; *) fail "tkt-ship accepts the --from-job local-check PASS: $(head -n 1 <<<"$OUT")" ;; esac

# --- --from-job with no state PR and no branch PR validates the local/tip head ---
setup_from_job_case from-job-no-pr no-pr
plant_job_record job-no-pr present 0 "$H" false
journal_job_gate job-no-pr gate-ok
run_gate --from-job job-no-pr
[ "$RC" -eq 0 ] || fail "--from-job without PR PASS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "--from-job without PR"
! grep -q '^pr=' "$S" || fail "--from-job without PR does not add a PR to state"
grep -q " tkt-gate from-job id=job-no-pr head=$H pr=none$" "$CDIR/tkt.journal" || fail "--from-job records that no PR head was checked"
[ "$(tail -n 1 "$CDIR/tkt.journal" | cut -d' ' -f2-)" = "tkt-gate PASS head=$H tip=pushed" ] || fail "no-PR --from-job keeps the PASS tip format"

# --- --from-job without a PR still refuses a job head different from HEAD ---
setup_from_job_case from-job-no-pr-head no-pr
wrong_head=0000000000000000000000000000000000000000
plant_job_record job-no-pr-head present 0 "$wrong_head" false
journal_job_gate job-no-pr-head gate-ok
expect_from_job_refusal job-no-pr-head "head check failed: job head=$wrong_head worktree HEAD=$H"

# --- --from-job --expect-head accepts matching evidence ---
setup_from_job_case from-job-expect-match no-pr
plant_job_record job-expect-match present 0 "$H" false
journal_job_gate job-expect-match gate-ok
run_gate --from-job job-expect-match --expect-head "$H"
[ "$RC" -eq 0 ] || fail "--from-job --expect-head match exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "--from-job --expect-head match"

# --- --from-job cannot be combined with --checks-only ---
setup_from_job_case from-job-checks-only no-pr
plant_job_record job-checks-only present 0 "$H" false
journal_job_gate job-checks-only gate-ok
run_gate --from-job job-checks-only --checks-only
[ "$RC" -eq 2 ] || fail "--from-job --checks-only is refused with usage (rc=$RC)"
grep -Fq 'usage: tkt-gate ' "$CDIR/stderr.txt" || fail "--from-job --checks-only refusal prints usage"
cmp -s "$CDIR/journal-before" "$CDIR/tkt.journal" || fail "--from-job --checks-only refusal writes no journal lines"

# --- --from-job --expect-head requires headAfter to match the expected SHA ---
setup_from_job_case from-job-expect-mismatch no-pr
wrong_head=0000000000000000000000000000000000000000
plant_job_record job-expect-mismatch present 0 "$wrong_head" false
journal_job_gate job-expect-mismatch gate-ok
expect_from_job_refusal job-expect-mismatch "head check failed: job head=$wrong_head expect=$H" --expect-head "$H"

# --- a branch PR is checked when state has no PR key ---
setup_from_job_case from-job-branch-pr no-pr
printf '[{"number":42,"headRefOid":"%s"}]\n' "$H" >"$T/pr-list"
plant_job_record job-branch-pr present 0 "$H" false
journal_job_gate job-branch-pr gate-ok
run_gate --from-job job-branch-pr
[ "$RC" -eq 0 ] || fail "--from-job branch PR match exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "--from-job branch PR match"

# --- a branch PR whose head differs from the job head is refused ---
setup_from_job_case from-job-branch-pr-head no-pr
branch_pr_head=0000000000000000000000000000000000000001
printf '[{"number":42,"headRefOid":"%s"}]\n' "$branch_pr_head" >"$T/pr-list"
plant_job_record job-branch-pr-head present 0 "$H" false
journal_job_gate job-branch-pr-head gate-ok
expect_from_job_refusal job-branch-pr-head "head check failed: job head=$H worktree HEAD=$H PR head=$branch_pr_head"

# --- a failed or malformed branch-PR lookup cannot fall through to no-PR ---
setup_from_job_case from-job-branch-pr-failed no-pr
touch "$T/gh-pr-list-fail"
plant_job_record job-branch-pr-failed present 0 "$H" false
journal_job_gate job-branch-pr-failed gate-ok
expect_from_job_refusal job-branch-pr-failed 'PR head check failed: cannot look up branch PR'
setup_from_job_case from-job-branch-pr-invalid no-pr
printf 'not-json\n' >"$T/pr-list"
plant_job_record job-branch-pr-invalid present 0 "$H" false
journal_job_gate job-branch-pr-invalid gate-ok
expect_from_job_refusal job-branch-pr-invalid 'PR head check failed: branch PR lookup returned invalid JSON'

# --- --from-job refuses a model-reported gate result without journaling ---
setup_from_job_case from-job-model-reported
plant_job_record job-model none none "$H" false
journal_job_gate job-model gate-ok
expect_from_job_refusal job-model 'delegate gateResult'

# --- --from-job rejects a string-valued exit code ---
setup_from_job_case from-job-noninteger
plant_job_record job-noninteger present 0 "$H" false
jq '.result.gateResult.exitCode = "0"' "$DELEGATE_JOBS_DIR/job-noninteger.json" >"$CDIR/record.tmp" \
  && mv "$CDIR/record.tmp" "$DELEGATE_JOBS_DIR/job-noninteger.json" || fail "make exitCode non-integer"
journal_job_gate job-noninteger gate-ok
expect_from_job_refusal job-noninteger 'delegate gateResult'

# --- --from-job refuses a passing record when no gate journal row exists ---
setup_from_job_case from-job-no-gate-row
plant_job_record job-no-gate-row present 0 "$H" false
: >"$CDIR/tkt.journal"
cp "$CDIR/tkt.journal" "$CDIR/journal-before"
expect_from_job_refusal job-no-gate-row 'gate command/environment check failed: newest job journal line does not match'

# --- --from-job requires the gate command to match the current plan exactly ---
setup_from_job_case from-job-command
plant_job_record job-command present 0 "$H" false
journal_job_gate job-command 'gate-wrong'
expect_from_job_refusal job-command 'gate command'

# --- --from-job refuses when the current ticket environment differs ---
setup_from_job_case from-job-env
bash "$TKT_STATE" "$S" set env 'FOO=dispatch' || fail "set original from-job env"
plant_job_record job-env-old present 0 "$H" false
jq '.supersededBy = "job-env"' "$DELEGATE_JOBS_DIR/job-env-old.json" >"$CDIR/record.tmp" \
  && mv "$CDIR/record.tmp" "$DELEGATE_JOBS_DIR/job-env-old.json" || fail "link resumed job"
plant_job_record job-env present 0 "$H" false
journal_job_gate job-env-old gate-ok
journal_job_gate job-env gate-ok
bash "$TKT_STATE" "$S" set env 'FOO=changed' || fail "change from-job env"
expect_from_job_refusal job-env-old 'gate command/environment'

# --- --from-job passes with a long ticket environment encoded on one line ---
setup_from_job_case from-job-long-env
long_ticket_env='FOO=LZSQks5W03TsZ2IkZYmBQaX5sL4gmbQpD61j3JP6ZsYvVv1VVwhwX8qgF6LkcNbnEbDQzAyrfRnbJRjC'
bash "$TKT_STATE" "$S" set env "$long_ticket_env" || fail "set long from-job env"
plant_job_record job-long-env present 0 "$H" false
journal_job_gate job-long-env gate-ok
encoded_env="$(printf '%s' "$long_ticket_env" | jq -Rrs '@base64')"
case "$encoded_env" in *n*) ;; *) fail "long env fixture encoding contains n" ;; esac
[ "${#encoded_env}" -gt 76 ] || fail "long env fixture encoding exceeds base64 wrap width"
run_gate --from-job job-long-env
[ "$RC" -eq 0 ] || fail "--from-job passes long env (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "--from-job long env"

# --- --from-job refuses a nonzero delegate gate exit ---
setup_from_job_case from-job-nonzero
plant_job_record job-nonzero present 3 "$H" false
journal_job_gate job-nonzero gate-ok
expect_from_job_refusal job-nonzero 'gate exit code'

# --- --from-job refuses when the record's head differs from the worktree ---
setup_from_job_case from-job-head
plant_job_record job-head present 0 0000000000000000000000000000000000000000 false
journal_job_gate job-head gate-ok
expect_from_job_refusal job-head 'head check'

# --- --from-job also requires the PR head to match the delegate head ---
setup_from_job_case from-job-pr-head
plant_job_record job-pr-head present 0 "$H" false
journal_job_gate job-pr-head gate-ok
printf '%040d\n' 1 >"$T/pr-head"
expect_from_job_refusal job-pr-head 'head check'

# --- --from-job requires changeSet.dirtyAfter=false ---
setup_from_job_case from-job-dirty-after
plant_job_record job-dirty-after present 0 "$H" true
journal_job_gate job-dirty-after gate-ok
expect_from_job_refusal job-dirty-after 'dirty tree'

# --- --from-job refuses when dirtyAfter is missing ---
setup_from_job_case from-job-missing-dirty-after
plant_job_record job-missing-dirty-after present 0 "$H" false
jq 'del(.result.changeSet.dirtyAfter)' "$DELEGATE_JOBS_DIR/job-missing-dirty-after.json" >"$CDIR/record.tmp" \
  && mv "$CDIR/record.tmp" "$DELEGATE_JOBS_DIR/job-missing-dirty-after.json" || fail "remove dirtyAfter"
journal_job_gate job-missing-dirty-after gate-ok
expect_from_job_refusal job-missing-dirty-after 'dirty tree'

# --- --from-job requires the worktree to be clean now ---
setup_from_job_case from-job-dirty-now
plant_job_record job-dirty-now present 0 "$H" false
journal_job_gate job-dirty-now gate-ok
printf 'uncommitted\n' >"$WT/untracked.txt"
expect_from_job_refusal job-dirty-now 'dirty tree'

# --- --from-job requires the record to capture headAfter ---
setup_from_job_case from-job-missing-head
plant_job_record job-missing-head present 0 "$H" false
jq 'del(.result.changeSet.headAfter)' "$DELEGATE_JOBS_DIR/job-missing-head.json" >"$CDIR/record.tmp" \
  && mv "$CDIR/record.tmp" "$DELEGATE_JOBS_DIR/job-missing-head.json" || fail "remove headAfter"
journal_job_gate job-missing-head gate-ok
expect_from_job_refusal job-missing-head 'head check'

# --- --from-job refuses a matching job when the plan Files fence is exceeded ---
setup_from_job_case from-job-fence
commit_file outside.txt "outside"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
printf '%s\n' "$H" >"$T/pr-head"
plant_job_record job-fence present 0 "$H" false
journal_job_gate job-fence gate-ok
run_gate --from-job job-fence
[ "$RC" -eq 0 ] || fail "--from-job outside-plan report exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "--from-job outside-plan report"
grep -qx "OUTSIDE-PLAN n=1" <<<"$OUT" || fail "--from-job reports one outside-plan path"
grep -qx "outside.txt" <<<"$OUT" || fail "--from-job reports outside.txt"
[ "$(bash "$TKT_STATE" "$S" list outside_plan)" = outside.txt ] || fail "--from-job records outside.txt"
grep -q 'tkt-gate PASS head=' "$CDIR/tkt.journal" || fail "--from-job outside-plan report journals PASS"
! [ -f "$T/gate-ran" ] || fail "--from-job validates stored gate evidence without rerunning the gate"

# --- --from-job passes an unpushed local-ahead tip and journals the case ---
setup_from_job_case from-job-local-ahead
commit_file base.txt "unpushed change"
H="$(git -C "$WT" rev-parse HEAD)"
printf '%s\n' "$H" >"$T/pr-head"
plant_job_record job-local-ahead present 0 "$H" false
journal_job_gate job-local-ahead gate-ok
run_gate --from-job job-local-ahead
[ "$RC" -eq 0 ] || fail "--from-job local-ahead PASS exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "--from-job local-ahead"
grep -Eq "tkt-gate PASS head=$H tip=local-ahead$" "$CDIR/tkt.journal" || fail "--from-job local-ahead journals its tip case"
! [ -f "$T/gate-ran" ] || fail "--from-job validates stored gate evidence without rerunning the gate"

# --- --from-job refuses a remote-ahead tip before accepting job evidence ---
setup_from_job_case from-job-remote-ahead
H="$(git -C "$WT" rev-parse HEAD)"
commit_file base.txt "remote-ahead commit"
push_branch
git -C "$WT" reset -q --hard "$H"
printf '%s\n' "$H" >"$T/pr-head"
plant_job_record job-remote-ahead present 0 "$H" false
journal_job_gate job-remote-ahead gate-ok
run_gate --from-job job-remote-ahead
[ "$RC" -eq 1 ] || fail "--from-job remote-ahead TIP exits 1"
expect_verdict "TKT tkt-gate TIP * log=*" "--from-job remote-ahead TIP"
! grep -q 'tkt-gate PASS head=' "$CDIR/tkt.journal" || fail "--from-job remote-ahead refusal journals no PASS"
! [ -f "$T/gate-ran" ] || fail "--from-job remote-ahead refusal runs no gate"

# --- newest resumed job's own explicit gate line overrides the dispatch line ---
setup_from_job_case from-job-resumed-explicit-gate
plant_job_record old-9 present 0 "$H" false
jq '.supersededBy = "stub-1"' "$DELEGATE_JOBS_DIR/old-9.json" >"$CDIR/record.tmp" \
  && mv "$CDIR/record.tmp" "$DELEGATE_JOBS_DIR/old-9.json" || fail "link resumed explicit-gate job"
plant_job_record stub-1 present 0 "$H" false
journal_job_gate old-9 gate-ok
journal_job_gate stub-1 gate-x
expect_from_job_refusal old-9 'gate command/environment'

# --- a newest old-format journal line cannot fall back to an older valid line ---
setup_from_job_case from-job-old-format-newest
plant_job_record old-9 present 0 "$H" false
jq '.supersededBy = "stub-1"' "$DELEGATE_JOBS_DIR/old-9.json" >"$CDIR/record.tmp" \
  && mv "$CDIR/record.tmp" "$DELEGATE_JOBS_DIR/old-9.json" || fail "link old-format resumed job"
plant_job_record stub-1 present 0 "$H" false
journal_job_gate old-9 gate-ok
bash "$TKT_STATE" "$S" journal 'tkt-job gate slot=fix1 job=stub-1 cmd=gate-ok env64=' || fail "journal old-format newest line"
cp "$CDIR/tkt.journal" "$CDIR/journal-before"
expect_from_job_refusal old-9 'gate command/environment'

# --- a newest resumed job cannot borrow an older job's gate journal row ---
setup_from_job_case from-job-no-newest-row
plant_job_record job-old present 0 "$H" false
jq '.supersededBy = "job-new"' "$DELEGATE_JOBS_DIR/job-old.json" >"$CDIR/record.tmp" || fail "link resumed job without own gate row"
mv "$CDIR/record.tmp" "$DELEGATE_JOBS_DIR/job-old.json" || fail "link resumed job without own gate row"
plant_job_record job-new present 0 "$H" false
jq '. + {resume:{gate:"cargo test -p x"}}' "$DELEGATE_JOBS_DIR/job-new.json" >"$CDIR/record.tmp" || fail "record narrower resumed gate"
mv "$CDIR/record.tmp" "$DELEGATE_JOBS_DIR/job-new.json" || fail "record narrower resumed gate"
journal_job_gate job-old gate-ok
expect_from_job_refusal job-old 'gate command check failed: newest job has no gate journal line of its own: job-new (newest row is for job-old)'

# --- --from-job journals the newest job in a superseded chain ---
setup_from_job_case from-job-superseded
plant_job_record job-old present 0 "$H" false
jq '.supersededBy = "job-new"' "$DELEGATE_JOBS_DIR/job-old.json" >"$CDIR/record.tmp" \
  && mv "$CDIR/record.tmp" "$DELEGATE_JOBS_DIR/job-old.json" || fail "link superseded job"
plant_job_record job-new present 0 "$H" false
journal_job_gate job-new gate-ok
run_gate --from-job job-old
[ "$RC" -eq 0 ] || fail "--from-job follows supersededBy (rc=$RC): $(cat "$CDIR/stderr.txt")"
grep -q " tkt-gate from-job id=job-new head=$H$" "$CDIR/tkt.journal" || fail "--from-job marks the newest job id"
[ "$(tail -n 1 "$CDIR/tkt.journal" | cut -d' ' -f2-)" = "tkt-gate PASS head=$H tip=pushed" ] || fail "superseded job journals the pushed tip case"

# --- PASS ignores legacy body_has placement hints and appends the line ---
setup_case gate-body-has
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
fixture_set "$S" head "$H" || fail "set head"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
bash "$TKT_STATE" "$S" add body_has "Co-authored-by: Claude" || fail "add body_has"
printf '%s\n' "$H" >"$T/pr-head"
printf 'Title\n\nSome text.\nCo-authored-by: Claude <noreply@example.com>\n' >"$T/pr-body"
run_gate
[ "$RC" -eq 0 ] || fail "gate body-has exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "gate body-has"
grep -qx "Local gate: pass at $H (gate-ok)" "$T/pr-body" || fail "gate body-has writes the Local gate line: [$(cat "$T/pr-body")]"
[ "$(grep -c '^Local gate:' "$T/pr-body")" -eq 1 ] || fail "gate body-has writes one Local gate line"
[ "$(tail -n 1 "$T/pr-body")" = "Local gate: pass at $H (gate-ok)" ] || fail "gate body-has appends the informational line: [$(cat "$T/pr-body")]"

# --- FAIL leaves the PR body alone ---
setup_case gate-body-fail
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
printf '%s\n' "$H" >"$T/pr-head"
printf 'Title\n\nImplemented by: m/a\n' >"$T/pr-body"
cp "$T/pr-body" "$T/pr-body.before"
printf 'gate-bad\n' >"$T/gate-cmd"
run_gate
[ "$RC" -eq 1 ] || fail "gate body FAIL exits 1"
expect_verdict "TKT tkt-gate FAIL rc=3 log=*" "gate body FAIL"
cmp "$T/pr-body.before" "$T/pr-body" || fail "FAIL leaves the body alone"

# --- a body-write failure only warns: PASS still exits 0 ---
setup_case gate-body-writefail
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set pr 518 || fail "set pr"
printf '%s\n' "$H" >"$T/pr-head"
printf 'Title\n' >"$T/pr-body"
: >"$T/gh-edit-fail"
run_gate
[ "$RC" -eq 0 ] || fail "write-fail exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "write-fail"
grep -qi "warning" "$CDIR/stderr.txt" || fail "write-fail warns: [$(cat "$CDIR/stderr.txt")]"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$H" ] || fail "write-fail still sets state head"
rm -f "$T/gh-edit-fail"

# --- a failed informational-body temp-file write warns without failing the gate ---
setup_case gate-body-tempfail
write_plan
commit_file base.txt "base changed"
push_branch
H="$(git -C "$WT" rev-parse HEAD)"
bash "$TKT_STATE" "$S" set pr 518 || fail "temp-write-fail set pr"
printf '%s\n' "$H" >"$T/pr-head"
printf 'Title\n' >"$T/pr-body"
: >"$T/fail-gate-body-mktemp"
run_gate
[ "$RC" -eq 0 ] || fail "temp-write-fail exits 0 (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=$H log=*" "temp-write-fail"
grep -qi "warning" "$CDIR/stderr.txt" || fail "temp-write-fail warns: [$(cat "$CDIR/stderr.txt")]"
[ "$(bash "$TKT_STATE" "$S" get head)" = "$H" ] || fail "temp-write-fail still sets state head"
[ "$(cat "$T/pr-body")" = "Title" ] || fail "temp-write-fail leaves the PR body unchanged"
rm -f "$T/fail-gate-body-mktemp"

# --- stop-ok: a recorded ruling on a stop-list path, pinned to its content ---
# gh api answers a comment fetch from $T/comment-<id>.json; other calls fail.
gh() {
  echo "gh $*" >>"$T/gh.log"
  if [ "$1" = "api" ]; then
    case "$2" in
      repos/o/r/issues/comments/*)
        f="$T/comment-${2##*/}.json"
        [ -f "$f" ] && { cat "$f"; return 0; }
        echo "fake gh: HTTP 404" >&2; return 1 ;;
    esac
  fi
  echo "fake gh: unsupported: gh $*" >&2
  return 2
}
export -f gh
plant_comment() {
  jq -n --arg id "$1" --arg issue "$2" --arg assoc "${3:-OWNER}" \
    '{id: ($id | tonumber), body: "RULING-517-1: the edge stands",
      issue_url: ("https://api.github.com/repos/o/r/issues/" + $issue),
      html_url: ("https://github.com/o/r/issues/" + $issue + "#issuecomment-" + $id),
      author_association: $assoc, created_at: "2026-12-01T00:00:00Z"}' \
    >"$T/comment-$1.json" || fail "plant comment $1"
}
plant_comment 901 517
plant_comment 902 999
plant_comment 903 517 NONE
plant_comment 904 517
RULING_URL="https://github.com/o/r/issues/517#issuecomment-901"
run_stop_ok() {
  OUT="$(bash "$GATE" "$S" stop-ok "$@" 2>"$CDIR/stderr.txt")"; RC=$?
}

# A ruled new Cargo dependency skips the stop; a changed dependency set stops
# again and names the stale ruling.
prepare_cargo_case stop-ok-cargo
bash "$TKT_STATE" "$S" set repo o/r || fail "stop-ok set repo"
printf '[dependencies]\nalpha = "1"\nbeta = "2"\n' >>"$WT/Cargo.toml"
git -C "$WT" add -- Cargo.toml
git -C "$WT" commit -qm "add beta"
push_branch
run_stop_ok Cargo.toml "$RULING_URL"
[ "$RC" -eq 0 ] || fail "stop-ok records a valid ruling (rc=$RC): $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate STOP-OK path=Cargo.toml *" "stop-ok record"
value="$(bash "$TKT_STATE" "$S" get stop_ok.Cargo.toml)" || fail "stop-ok writes stop_ok.Cargo.toml"
[ "${value%% *}" = "$RULING_URL" ] || fail "stop_ok value starts with the ruling URL: [$value]"
[[ "${value##* }" =~ ^[0-9a-f]{64}$ ]] || fail "stop_ok value ends with a sha256: [$value]"
run_gate
[ "$RC" -eq 0 ] || fail "ruled Cargo dependency passes (rc=$RC): $OUT $(cat "$CDIR/stderr.txt")"
expect_verdict "TKT tkt-gate PASS head=* log=*" "ruled Cargo dependency"
grep -Fq "tkt-gate stop-ok path=Cargo.toml ruling=$RULING_URL" "$CDIR/tkt.journal" \
  || fail "ruled skip journals the path and ruling: $(cat "$CDIR/tkt.journal")"
# A version bump leaves the dependency names alone, so the ruling still holds.
perl -pi -e 's/^beta = "2"/beta = "3"/' "$WT/Cargo.toml"
git -C "$WT" commit -qam "bump beta"
push_branch
fixture_unset "$S" head || fail "stop-ok unset head"
run_gate
[ "$RC" -eq 0 ] || fail "version bump keeps the ruling (rc=$RC): $OUT"
printf 'gamma = "1"\n' >>"$WT/Cargo.toml"
git -C "$WT" commit -qam "add gamma"
push_branch
fixture_unset "$S" head || fail "stop-ok unset head"
run_gate
[ "$RC" -eq 1 ] || fail "changed dependencies stop again (rc=$RC)"
expect_verdict "TKT tkt-gate STOP-LIST n=1 log=*" "stale Cargo ruling"
grep -Fqx "Cargo.toml — contract change: ask first (stop_ok ruling $RULING_URL is stale: content changed)" <<<"$OUT" \
  || fail "stale ruling is named on the path's digest line: [$OUT]"

# A ruled docs file skips the stop until its bytes change.
setup_case stop-ok-docs
bash "$TKT_STATE" "$S" set repo o/r || fail "stop-ok docs set repo"
write_plan
mkdir -p "$WT/docs"
commit_file docs/x.md "ruled docs"
push_branch
committed_sha="$(shasum -a 256 <"$WT/docs/x.md" | awk '{print $1}')"
# An uncommitted edit is not what the gate judges: the ruling pins HEAD's blob.
printf 'uncommitted edit\n' >"$WT/docs/x.md"
run_stop_ok docs/x.md "$RULING_URL"
git -C "$WT" checkout -q -- docs/x.md
[ "$RC" -eq 0 ] || fail "stop-ok records a docs ruling (rc=$RC): $(cat "$CDIR/stderr.txt")"
value="$(bash "$TKT_STATE" "$S" get stop_ok.docs/x.md)" || fail "stop-ok writes stop_ok.docs/x.md"
[ "${value##* }" = "$committed_sha" ] \
  || fail "docs stop_ok hash covers the committed HEAD bytes, not an uncommitted edit: [$value]"
run_gate
[ "$RC" -eq 0 ] || fail "ruled docs passes (rc=$RC): $OUT"
expect_verdict "TKT tkt-gate PASS head=* log=*" "ruled docs"
grep -Fq "tkt-gate stop-ok path=docs/x.md ruling=$RULING_URL" "$CDIR/tkt.journal" \
  || fail "ruled docs skip journals the path and ruling"
commit_file docs/x.md "edited docs"
push_branch
fixture_unset "$S" head || fail "stop-ok unset head"
run_gate
[ "$RC" -eq 1 ] || fail "edited ruled docs stops (rc=$RC)"
grep -Fqx "docs/x.md — contract change: ask first (stop_ok ruling $RULING_URL is stale: content changed)" <<<"$OUT" \
  || fail "edited docs names the stale ruling: [$OUT]"

# A bad ruling URL is refused and writes no key.
expect_stop_ok_refused() {
  local label="$1"
  shift
  run_stop_ok "$@"
  [ "$RC" -eq 2 ] || fail "stop-ok refuses $label (rc=$RC)"
  grep -q 'tkt-gate: stop-ok' "$CDIR/stderr.txt" || fail "stop-ok $label refusal names stop-ok: $(cat "$CDIR/stderr.txt")"
  ! bash "$TKT_STATE" "$S" get stop_ok.docs/y.md >/dev/null 2>&1 || fail "stop-ok $label writes no key"
}
setup_case stop-ok-bad-url
bash "$TKT_STATE" "$S" set repo o/r || fail "stop-ok bad-url set repo"
write_plan
mkdir -p "$WT/docs"
commit_file docs/y.md "docs"
expect_stop_ok_refused "a non-comment URL" docs/y.md "https://github.com/o/r/issues/517"
expect_stop_ok_refused "another repo" docs/y.md "https://github.com/x/r/issues/517#issuecomment-901"
expect_stop_ok_refused "another issue" docs/y.md "https://github.com/o/r/issues/999#issuecomment-902"
expect_stop_ok_refused "a comment on another issue" docs/y.md "https://github.com/o/r/issues/517#issuecomment-902"
expect_stop_ok_refused "a URL naming another issue" docs/y.md "https://github.com/o/r/issues/999#issuecomment-904"
expect_stop_ok_refused "a non-member author" docs/y.md "https://github.com/o/r/issues/517#issuecomment-903"
expect_stop_ok_refused "a missing path" docs/none.md "$RULING_URL"
for args in "docs/y.md" "docs/y.md $RULING_URL extra"; do
  # shellcheck disable=SC2086
  run_stop_ok $args
  [ "$RC" -eq 2 ] || fail "stop-ok refuses a wrong argument count [$args] (rc=$RC)"
  grep -Fq "tkt-gate <state> stop-ok <path> <ruling comment URL>" "$CDIR/stderr.txt" \
    || fail "stop-ok argument refusal prints usage: $(cat "$CDIR/stderr.txt")"
done
! bash "$TKT_STATE" "$S" get stop_ok.docs/y.md >/dev/null 2>&1 || fail "stop-ok argument refusal writes no key"

echo "tkt-gate: all cases passed"
