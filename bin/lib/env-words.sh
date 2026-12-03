#!/usr/bin/env bash
# env-words: shared validation for state `env` values, sourced by bin/tkt-start,
# bin/tkt-state and bin/tkt-job (source it from beside the calling script, with
# script_dir resolved through symlinks as bin/fill-brief does).
# Every function returns 0 unless stated, and is safe under `set -euo pipefail`.

# env_word_printable WORD: return 0 when every byte of WORD is printable ASCII
# (0x21-0x7E). A case-pattern range cannot start with a space on the system
# shell, so compare byte by byte under the C locale instead.
env_word_printable() {
  local s="$1" i c
  local LC_ALL=C
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    if [[ "$c" < "!" || "$c" > "~" ]]; then
      return 1
    fi
  done
  return 0
}

# check_env_words VALUE: split VALUE on whitespace; every word must match
# NAME=VALUE with a shell name (^[A-Za-z_][A-Za-z0-9_]*=) and the whole word
# must be printable ASCII. Prints the first bad word to stdout and returns 1;
# returns 0 with no output when valid. An empty (or whitespace-only) value is
# valid: it means no env.
check_env_words() {
  local value="$1" word name result=0
  case "${value//[[:space:]]/}" in '') return 0 ;; esac
  # Word-splitting is the point, and a glob character in a word must not
  # expand against the caller's directory.
  set -f
  # shellcheck disable=SC2086
  for word in $value; do
    name=""
    case "$word" in *=*) name="${word%%=*}" ;; esac
    if [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && env_word_printable "$word"; then
      continue
    fi
    printf '%s\n' "$word"
    result=1
    break
  done
  set +f
  return "$result"
}
