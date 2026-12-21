#!/usr/bin/env bash
# Regression tests for deny-check.sh.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd -P)"
CHECK="$DIR/deny-check.sh"
SETTINGS="${SETTINGS:-$(cd "$DIR/../.." && pwd -P)/claude/settings.json}"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }

run_case() {
    local expected="$1" input="$2" desc="$3" out st
    set +e
    out="$(printf '%s' "$input" | bash "$CHECK" --settings "$SETTINGS" 2>&1)"
    st=$?
    set -e
    [ "$st" -eq "$expected" ] || fail "$desc (exit $st, expected $expected): $out"
    pass "$desc"
}

run_case 0 '{"tool_name":"Read","tool_input":{"file_path":"/tmp/x"}}' "non-Bash tool allowed"
run_case 0 '{"tool_name":"Bash","tool_input":{"command":"git status"}}' "safe git command allowed"
run_case 2 '{"tool_name":"Bash","tool_input":{"command":"git commit"}}' "exact git commit denied"
run_case 2 '{"tool_name":"Bash","tool_input":{"command":"git commit -m test"}}' "git commit with args denied"
run_case 2 '{"tool_name":"Bash","tool_input":{"command":"gh pr create --title x"}}' "gh pr create with args denied"
run_case 2 '{"tool_name":"Bash","tool_input":{"command":"git status && git commit -m test"}}' "chained git commit denied"
run_case 2 '{"tool_name":"Bash","tool_input":{"command":"echo ok | git commit -m x"}}' "pipelined git commit denied"
run_case 2 'not-json' "invalid hook input fails closed"
run_case 2 '{"tool_name":"Bash","tool_input":{}}' "Bash without string command fails closed"
run_case 2 '{"tool_name":"Bash","tool_input":42}' "non-object tool_input fails closed"
run_case 2 '42' "non-object hook input fails closed"
run_case 2 '{"tool_name":"Bash","tool_input":{"command":42}}' "non-string command fails closed"

set +e
out="$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"git commit -m supersecret-value"}}' | bash "$CHECK" --settings "$SETTINGS" 2>&1)"
st=$?
set -e
[ "$st" -eq 2 ] || fail "secret command not denied"
case "$out" in
    *supersecret-value*) fail "deny output leaked the command line" ;;
esac
pass "denied command text is not logged"

set +e
printf '%s' '{"tool_name":"Bash","tool_input":{"command":"git status"}}' | bash "$CHECK" --settings "/nonexistent/settings.json" >/dev/null 2>&1
st=$?
set -e
[ "$st" -eq 2 ] || fail "missing settings did not fail closed (exit $st)"
pass "missing settings fails closed"

BAD_SETTINGS="$(mktemp "${TMPDIR:-/tmp}/deny-check-settings.XXXXXX")"
trap 'rm -f "$BAD_SETTINGS"' EXIT
printf '%s\n' '{"permissions":{"deny":"not-an-array"}}' > "$BAD_SETTINGS"
set +e
printf '%s' '{"tool_name":"Bash","tool_input":{"command":"git status"}}' | bash "$CHECK" --settings "$BAD_SETTINGS" >/dev/null 2>&1
st=$?
set -e
[ "$st" -eq 2 ] || fail "invalid deny schema did not fail closed (exit $st)"
pass "invalid deny schema fails closed"
printf '%s\n' '{"permissions":{"deny":false}}' > "$BAD_SETTINGS"
set +e
printf '%s' '{"tool_name":"Bash","tool_input":{"command":"git status"}}' | bash "$CHECK" --settings "$BAD_SETTINGS" >/dev/null 2>&1
st=$?
set -e
[ "$st" -eq 2 ] || fail "false deny list did not fail closed (exit $st)"
pass "false deny list fails closed"
printf '%s\n' '{}' > "$BAD_SETTINGS"
set +e
printf '%s' '{"tool_name":"Bash","tool_input":{"command":"git status"}}' | bash "$CHECK" --settings "$BAD_SETTINGS" >/dev/null 2>&1
st=$?
set -e
[ "$st" -eq 0 ] || fail "omitted deny list was rejected (exit $st)"
pass "omitted deny list allowed"

echo "== all deny-check smoke cases passed =="
