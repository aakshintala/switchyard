# model-known: refuse model IDs no row in the model table knows, before any
# state is written. Callers source this beside their other bin/lib helpers
# and refuse with exit 2, naming the role, the bad id and the nearest valid
# id when one differs only by a provider prefix.
# The table is ${TKT_MODELS_FILE:-<repo>/delegate/config/models.json}; tests
# point it at a fixture holding their fake ids. Uses jq like the other
# tkt-* scripts. Safe under `set -euo pipefail`.

model_known_src="${BASH_SOURCE[0]:-$0}"
case "$model_known_src" in */*) ;; *) model_known_src="$(command -v "$model_known_src")" ;; esac
model_known_dir="$(cd "$(dirname "$model_known_src")" && pwd)"
model_known_default="$model_known_dir/../../delegate/config/models.json"
if [ -d "$model_known_dir/../../delegate/config" ]; then
  model_known_default="$(cd "$model_known_dir/../../delegate/config" && pwd)/models.json"
fi
if ! command -v tkt_normalize_model_id >/dev/null 2>&1; then
  # shellcheck disable=SC1090
  . "$model_known_dir/namebase.sh"
fi

# tkt_model_known ID: return 0 when ID names a row in the model table. A
# `fiber/` prefix on a Claude id is stripped before the lookup, matching
# tkt_normalize_model_id. An id ending in :<level> is accepted when the full
# id is itself a row, or when the id without the suffix is a claude-backend
# row (delegate accepts claude-sonnet-5-5:high that way). Otherwise print the
# nearest valid id reached by stripping leading `/`-separated segments one at
# a time; when no stripped form is known, print the sorted `<base>:*` rows
# for the first candidate (the id itself, then each stripped form) of the
# form `<base>:<suffix>`, joined with ` or ` (print nothing when none is
# found) and return 1. An unreadable table prints a diagnostic and returns
# 2, never accepting. The allowed pool and rulings are not consulted here.
tkt_model_known() {
  local raw_id="$1" id table suffix base backend rest nearest=""
  table="${TKT_MODELS_FILE:-$model_known_default}"
  if [ ! -r "$table" ] || ! jq -e '.models | type == "object"' "$table" >/dev/null 2>&1; then
    echo "model-known: cannot read models file: $table" >&2
    return 2
  fi
  id="$(tkt_normalize_model_id "$raw_id")"
  if jq -e --arg id "$id" '.models | has($id)' "$table" >/dev/null 2>&1; then
    return 0
  fi
  case "$id" in
    *:*)
      suffix="${id##*:}"
      base="${id%:*}"
      case "$suffix" in
        low|medium|high|xhigh|max)
          backend="$(jq -r --arg id "$base" '.models[$id].backend // empty' "$table" 2>/dev/null)"
          if [ "$backend" = claude ]; then
            return 0
          fi
          ;;
      esac
      ;;
  esac
  rest="$id"
  while [[ "$rest" == */* ]]; do
    rest="${rest#*/}"
    if jq -e --arg id "$rest" '.models | has($id)' "$table" >/dev/null 2>&1; then
      nearest="$rest"
      break
    fi
  done
  if [ -n "$nearest" ]; then
    printf '%s\n' "$nearest"
    return 1
  fi
  rest="$id"
  while :; do
    case "$rest" in
      *:*)
        base="${rest%:*}"
        nearest="$(jq -r --arg base "$base" '.models | keys[] | select(startswith($base + ":"))' "$table" 2>/dev/null | sort | awk '{printf "%s%s", (NR>1 ? " or " : ""), $0} END {if (NR) printf "\n"}')"
        if [ -n "$nearest" ]; then
          printf '%s\n' "$nearest"
          return 1
        fi
        ;;
    esac
    case "$rest" in
      */*) rest="${rest#*/}" ;;
      *) break ;;
    esac
  done
  return 1
}
