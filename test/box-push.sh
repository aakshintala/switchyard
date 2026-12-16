#!/usr/bin/env bash
# box-push.sh test: fiber-<n>-extra.md is merged on the box, other files overwritten (#2582).
set -u

here="$(cd "$(dirname "$0")" && pwd)"
BIN="$here/../bin/box-push.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/box-push-XXXXXX")"
trap 'rm -rf "$T"' EXIT
rc=0
n=0

ok() {
  name="$1"
  shift
  n=$((n + 1))
  if "$@"; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    rc=1
  fi
}

# The ssh stub drops the host and runs the remote command locally.
cat >"$T/ssh" <<'STUB'
#!/usr/bin/env bash
shift
sh -c "$1"
STUB
chmod +x "$T/ssh"

MAC="$T/mac"
BOXRUN="$T/box-run"
mkdir -p "$MAC/run" "$BOXRUN"
push() {
  BOX_SSH="$T/ssh" FW_RUN="$MAC/run" FW_BOX_RUN="$BOXRUN" FW_MAC_HOME="$MAC" FW_BOX_HOME="$T/box" \
    bash "$BIN" 77 >/dev/null 2>&1
}
count() { grep -cxF -- "$1" "$2"; }
eq() { [ "$(cat "$1")" = "$2" ]; }

# A missing box file is created from the incoming one.
printf 'clock sentence\n' >"$MAC/run/fiber-77-extra.md"
printf 'mac notes\n' >"$MAC/run/fiber-77-notes.md"
push
ok 'missing box extra is created' eq "$BOXRUN/fiber-77-extra.md" 'clock sentence'

# The box orchestrator appends a requirement; a new Mac line arrives after it.
printf -- '--label mutants\n' >>"$BOXRUN/fiber-77-extra.md"
printf 'clock sentence\nnew mac line\n' >"$MAC/run/fiber-77-extra.md"
printf 'box notes\n' >"$BOXRUN/fiber-77-notes.md"
push
ok 'box line survives a push' test "$(count '--label mutants' "$BOXRUN/fiber-77-extra.md")" = 1
ok 'new Mac line appended once' test "$(count 'new mac line' "$BOXRUN/fiber-77-extra.md")" = 1
ok 'box order kept, then new lines' eq "$BOXRUN/fiber-77-extra.md" "clock sentence
--label mutants
new mac line"
push
ok 'second push adds no duplicates' eq "$BOXRUN/fiber-77-extra.md" "clock sentence
--label mutants
new mac line"
ok 'notes.md is overwritten' eq "$BOXRUN/fiber-77-notes.md" 'mac notes'
ok 'no temp files are left' test -z "$(find "$BOXRUN" -name '*.tmp' -o -name '*.in' -o -name '*.add')"

# A box file with no trailing newline keeps its last line apart from the new one.
printf 'no newline' >"$BOXRUN/fiber-77-extra.md"
printf 'fresh line\n' >"$MAC/run/fiber-77-extra.md"
push
ok 'box file without trailing newline: lines stay separate' eq "$BOXRUN/fiber-77-extra.md" 'no newline
fresh line'

# A blank line in the box file must not hide the incoming lines.
printf 'one\n\ntwo\n' >"$BOXRUN/fiber-77-extra.md"
printf 'one\nblank-safe line\n' >"$MAC/run/fiber-77-extra.md"
push
ok 'box file with a blank line: new line arrives once' eq "$BOXRUN/fiber-77-extra.md" 'one

two
blank-safe line'

if [ "$rc" = 0 ]; then
  echo "box-push: $n ok"
else
  echo "box-push: failures above ($n checks)"
fi
exit "$rc"
