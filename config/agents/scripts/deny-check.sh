#!/bin/bash
# Deny-check script for LLM coding agents.
# Usage: bash deny-check.sh --settings <path-to-settings.json>
#
# Reads deny patterns from the given settings file and rejects
# Bash commands that match any pattern.
#
# This is defense-in-depth against ordinary agent mistakes, not a security
# boundary or a shell parser: quoting, substitutions, and other Bash syntax
# can still bypass string matching. Seatbelt and the agent's own permission
# system provide the actual enforcement.

set -euo pipefail

# --- Parse arguments ---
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

# Fail closed when the hook cannot evaluate its policy.
if [[ ! -r "$SETTINGS_FILE" ]]; then
    echo "Error: deny-check: settings file is not readable" >&2
    exit 2
fi
if ! jq -e . "$SETTINGS_FILE" >/dev/null 2>&1; then
    echo "Error: deny-check: settings file is not valid JSON" >&2
    exit 2
fi
if ! jq -e '(.permissions.deny // []) | (type == "array" and all(type == "string"))' "$SETTINGS_FILE" >/dev/null 2>&1; then
    echo "Error: deny-check: invalid permissions.deny schema" >&2
    exit 2
fi

input=$(cat)
if ! jq -e . >/dev/null 2>&1 <<<"$input"; then
    echo "Error: deny-check: invalid hook input" >&2
    exit 2
fi
command=$(jq -r '.tool_input.command // empty' <<<"$input")
tool_name=$(jq -r '.tool_name // empty' <<<"$input")
if [ "$tool_name" != "Bash" ]; then
  exit 0
fi
if ! jq -e '.tool_input.command | type == "string"' <<<"$input" >/dev/null 2>&1; then
  echo "Error: deny-check: Bash hook input is missing a string command" >&2
  exit 2
fi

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

# Split common shell command separators so chained commands are checked too.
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
