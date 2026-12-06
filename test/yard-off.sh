#!/usr/bin/env bash
# Unit tests for bin/lib/yard-off.sh: yard_off_state maps one gh api read of the
# yard-off label to off, on, or a read error. A stub gh on PATH answers per mode;
# nothing touches the network.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB="$SCRIPT_DIR/../bin/lib/yard-off.sh"

fail() { echo "FAIL: $1" >&2; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/test-yard-off.XXXXXX")"
T="$(cd "$T" && pwd)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
printf 'off\n' >"$T/mode"
cat >"$T/bin/gh" <<EOF
#!/usr/bin/env bash
printf 'gh|%s\n' "\$*" >>"$T/calls.log"
case "\$(cat "$T/mode")" in
  off) printf '{"name":"yard-off"}\n'; exit 0 ;;
  on) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  http500) echo "gh: Server Error (HTTP 500)" >&2; exit 1 ;;
  net) echo "error connecting to api.github.com" >&2; exit 1 ;;
  silent) exit 4 ;;
  limited)
    case "\$*" in
      "api rate_limit"*) echo 1796564520; exit 0 ;;
    esac
    printf '{\n  "message": "API rate limit exceeded for user ID 1.",\n  "status": "403"\n}\n'
    echo "gh: API rate limit exceeded for user ID 1. (HTTP 403)" >&2; exit 1 ;;
  body403)
    printf '{\n  "message": "Resource not accessible",\n  "status": "403"\n}\n'
    echo "gh: Resource not accessible (HTTP 403)" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH"

# run_state REPO: sets RC, OUT (stdout) and ERR (stderr) from yard_off_state.
run_state() {
  ERR_FILE="$T/stderr.txt"
  OUT="$(bash -c '. "$1"; yard_off_state "$2"' _ "$LIB" "$1" 2>"$ERR_FILE")"; RC=$?
  ERR="$(cat "$ERR_FILE")"
}

: >"$T/calls.log"
run_state acme/widget
[ "$RC" -eq 0 ] || fail "off: exit $RC, want 0 (err=[$ERR])"
[ "$OUT" = off ] || fail "off: stdout [$OUT], want [off]"
[ -z "$ERR" ] || fail "off: stderr [$ERR], want empty"
grep -qx 'gh|api repos/acme/widget/labels/yard-off' "$T/calls.log" \
  || fail "off: gh not called with the label read: $(cat "$T/calls.log")"
[ "$(wc -l <"$T/calls.log" | tr -d ' ')" -eq 1 ] || fail "off: gh called more than once: $(cat "$T/calls.log")"

printf 'on\n' >"$T/mode"
run_state acme/widget
[ "$RC" -eq 0 ] || fail "on: exit $RC, want 0 (err=[$ERR])"
[ "$OUT" = on ] || fail "on: stdout [$OUT], want [on]"
[ -z "$ERR" ] || fail "on: stderr [$ERR], want empty"

printf 'http500\n' >"$T/mode"
run_state acme/widget
[ "$RC" -eq 1 ] || fail "http500: exit $RC, want 1"
[ -z "$OUT" ] || fail "http500: stdout [$OUT], want empty"
[ "$ERR" = 'gh: Server Error (HTTP 500)' ] || fail "http500: reason [$ERR]"

printf 'net\n' >"$T/mode"
run_state acme/widget
[ "$RC" -eq 1 ] || fail "network: exit $RC, want 1"
[ -z "$OUT" ] || fail "network: stdout [$OUT], want empty"
[ "$ERR" = 'error connecting to api.github.com' ] || fail "network: reason [$ERR]"

printf 'silent\n' >"$T/mode"
run_state acme/widget
[ "$RC" -eq 1 ] || fail "silent failure: exit $RC, want 1"
[ "$ERR" = 'gh api exited 4' ] || fail "silent failure: reason [$ERR]"

# A 403 prints a JSON body on stdout; the reason is gh's stderr line, not `{`.
printf 'body403\n' >"$T/mode"
run_state acme/widget
[ "$RC" -eq 1 ] || fail "403: exit $RC, want 1"
[ -z "$OUT" ] || fail "403: stdout [$OUT], want empty"
[ "$ERR" = 'gh: Resource not accessible (HTTP 403)' ] || fail "403: reason [$ERR]"

# A rate limit names the reset time so the caller reruns after it.
printf 'limited\n' >"$T/mode"
run_state acme/widget
[ "$RC" -eq 1 ] || fail "rate limit: exit $RC, want 1"
[ -z "$OUT" ] || fail "rate limit: stdout [$OUT], want empty"
[ "$ERR" = 'GitHub API rate limited until 13:42Z: rerun after the reset (gh: API rate limit exceeded for user ID 1. (HTTP 403))' ] \
  || fail "rate limit: reason [$ERR]"

# An empty repo argument refuses without calling gh.
: >"$T/calls.log"
printf 'off\n' >"$T/mode"
run_state ''
[ "$RC" -eq 1 ] || fail "empty repo: exit $RC, want 1"
[ -z "$OUT" ] || fail "empty repo: stdout [$OUT], want empty"
[ -n "$ERR" ] || fail "empty repo: no reason on stderr"
[ ! -s "$T/calls.log" ] || fail "empty repo: gh was called: $(cat "$T/calls.log")"

echo "yard-off: all cases passed"
