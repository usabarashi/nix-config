#!/bin/bash
# Deny-check PreToolUse hook for Claude Code.
# Defense-in-depth only: not a security boundary or a shell parser.

set -euo pipefail

SETTINGS_FILE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --settings) [[ $# -ge 2 ]] || { echo "Error: --settings requires a value" >&2; exit 2; }
                    SETTINGS_FILE="$2"; shift 2 ;;
        *)          shift ;;
    esac
done

if [[ -z "$SETTINGS_FILE" ]]; then
    echo "Error: --settings argument is required" >&2
    exit 2
fi

if [[ ! -r "$SETTINGS_FILE" ]]; then
    echo "Error: deny-check: settings file is not readable" >&2
    exit 2
fi
if ! jq -e . "$SETTINGS_FILE" >/dev/null 2>&1; then
    echo "Error: deny-check: settings file is not valid JSON" >&2
    exit 2
fi
if ! jq -e '
  if (.permissions? | type) == "null" then true
  elif (.permissions | type) != "object" then false
  elif (.permissions | has("deny") | not) then true
  else (.permissions.deny | type == "array" and all(type == "string"))
  end
' "$SETTINGS_FILE" >/dev/null 2>&1; then
    echo "Error: deny-check: invalid permissions.deny schema" >&2
    exit 2
fi

input=$(cat)
if ! jq -e 'type == "object" and (.tool_name | type == "string")' >/dev/null 2>&1 <<<"$input"; then
    echo "Error: deny-check: invalid hook input" >&2
    exit 2
fi
tool_name=$(jq -r '.tool_name' <<<"$input")
if [ "$tool_name" != "Bash" ]; then
  exit 0
fi
if ! jq -e '.tool_input | type == "object" and (.command | type == "string")' >/dev/null 2>&1 <<<"$input"; then
  echo "Error: deny-check: Bash hook input is missing a string command" >&2
  exit 2
fi
command=$(jq -r '.tool_input.command' <<<"$input")

if ! deny_patterns=$(jq -r '.permissions.deny // [] | .[] | select(type == "string" and startswith("Bash(")) | gsub("^Bash\\("; "") | gsub("\\)$"; "")' "$SETTINGS_FILE" 2>/dev/null); then
  echo "Error: deny-check: could not read deny rules" >&2
  exit 2
fi

matches_deny_pattern() {
  local cmd="$1"
  local pattern="$2"
  cmd="${cmd#"${cmd%%[![:space:]]*}"}"
  cmd="${cmd%"${cmd##*[![:space:]]}"}"
  # Claude Code's Bash(prefix:*) syntax is a prefix rule, not a Bash glob.
  if [[ "$pattern" == *":*" ]]; then
    local prefix="${pattern%:\*}"
    [[ "$cmd" == "$prefix" || "$cmd" == "$prefix"[[:space:]]* ]]
    return
  fi
  [[ "$cmd" == $pattern ]]
}

reject() {
  echo "Error: command rejected by deny rule (pattern: '$1')" >&2
  exit 2
}

while IFS= read -r pattern; do
  [ -z "$pattern" ] && continue
  if matches_deny_pattern "$command" "$pattern"; then
    reject "$pattern"
  fi
done <<<"$deny_patterns"

temp_command="${command//&&/$'\n'}"
temp_command="${temp_command//||/$'\n'}"
temp_command="${temp_command//;/$'\n'}"
temp_command="${temp_command//|/$'\n'}"
temp_command="${temp_command//&/$'\n'}"

while IFS= read -r cmd_part; do
  [ -z "$(printf '%s' "$cmd_part" | tr -d '[:space:]')" ] && continue

  while IFS= read -r pattern; do
    [ -z "$pattern" ] && continue

    if matches_deny_pattern "$cmd_part" "$pattern"; then
      reject "$pattern"
    fi
  done <<<"$deny_patterns"
done <<<"$temp_command"

exit 0
