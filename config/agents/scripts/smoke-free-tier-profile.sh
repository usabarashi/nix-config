#!/usr/bin/env bash
# Verify free-tier.sb keeps auth.json/mcp.json immutable while allowing
# settings.json and state writes. Run on macOS (uses sandbox-exec).
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd -P)"
PROFILE="$(cd "$DIR/.." && pwd -P)/free-tier.sb"
BASE="$(mktemp -d /private/tmp/free-tier-smoke.XXXXXX)"
trap 'rm -rf "$BASE"' EXIT

ROOT="$BASE/root"; AGENT="$ROOT/agent"; DATA="$ROOT/data"; CACHE="$ROOT/cache"; TARGET="$BASE/target"; TMPD="$BASE/tmp"
mkdir -p "$AGENT" "$DATA" "$CACHE" "$TARGET" "$TMPD"
printf '{}' > "$AGENT/settings.json"
printf '{}' > "$AGENT/mcp.json"
printf '{}' > "$AGENT/auth.json"
chmod 700 "$ROOT" "$AGENT" "$DATA" "$CACHE" "$TMPD"

run_sandboxed() {
    local script="$1"; shift
    /usr/bin/sandbox-exec -f "$PROFILE" \
      -D TARGET_DIR="$TARGET" -D HOME_DIR="$HOME" \
      -D AGENT_CONFIG_DIR="$AGENT" -D AGENT_CONFIG_FILE="$AGENT/settings.json" \
      -D AGENT_MCP_FILE="$AGENT/mcp.json" \
      -D AGENT_COMMANDS_DIR="$AGENT/prompts" -D AGENT_TOOLS_DIR="$AGENT/extensions" \
      -D AGENT_SKILLS_DIR="$AGENT/skills" \
      -D AGENT_DATA_DIR="$DATA" -D AGENT_STATE_DIR="$AGENT" -D AGENT_AUX_STATE_DIR="$AGENT" \
      -D AGENT_CACHE_DIR="$CACHE" -D AGENT_AUTH_FILE="$AGENT/auth.json" \
      -D AGENT_TMP_DIR="$TMPD" \
      /bin/bash -c "$script" _ "$@" 2>/dev/null
}

expect_deny() { # <desc> <script> [args...]
    local desc="$1"; shift
    if run_sandboxed "$@"; then
        echo "FAIL: $desc unexpectedly succeeded" >&2
        exit 1
    fi
    echo "ok: $desc denied"
}

expect_allow() { # <desc> <script> [args...]
    local desc="$1"; shift
    if ! run_sandboxed "$@"; then
        echo "FAIL: $desc unexpectedly failed" >&2
        exit 1
    fi
    echo "ok: $desc allowed"
}

expect_deny "mcp.json write" 'printf x >> "$1"' "$AGENT/mcp.json"
expect_deny "mcp.json unlink" 'rm -f "$1"' "$AGENT/mcp.json"
printf '{}' > "$TARGET/new"
expect_deny "mcp.json rename-over" 'mv -f "$1" "$2"' "$TARGET/new" "$AGENT/mcp.json"
expect_deny "auth.json write" 'printf x >> "$1"' "$AGENT/auth.json"
expect_deny "auth.json unlink" 'rm -f "$1"' "$AGENT/auth.json"
printf '{}' > "$TARGET/new-auth"
expect_deny "auth.json rename-over" 'mv -f "$1" "$2"' "$TARGET/new-auth" "$AGENT/auth.json"
expect_allow "settings.json write" 'printf x > "$1"' "$AGENT/settings.json"
expect_allow "state file create" 'printf x > "$1"' "$AGENT/statefile"

echo "== all free-tier profile smoke cases passed =="
