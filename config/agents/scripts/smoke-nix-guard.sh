#!/usr/bin/env bash
# nix-agent-guard smoke test: parser/policy harness (no Nix daemon required).
#
# Validates the PATH `nix` guard shim (config/agents/scripts/nix-agent-guard.sh)
# against a mock nix binary so the accepted/denied grammar can be exercised
# anywhere, including CI or a machine without Nix. The seatbelt-side and
# daemon-side verification is host-level and covered separately:
#   * socket grant + /etc/nix read  -> two-host live seatbelt probe
#   * pinned vs installed nix       -> compare "${pkgs.nix}" --version with
#                                      the installed daemon client
#
# Usage: smoke-nix-guard.sh            (no credentials, no network)

set -euo pipefail

GUARD="${GUARD:-$(cd "$(dirname "$0")" && pwd -P)/nix-agent-guard.sh}"
if [ ! -f "$GUARD" ]; then
    echo "FAIL: guard script not found: $GUARD" >&2
    exit 1
fi

TMP_BASE="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
TMP="$(mktemp -d "$TMP_BASE/nix-guard-smoke.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok: $*"; }

# --- mock nix ---------------------------------------------------------------
cat > "$TMP/mock-nix" <<'MOCK'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "nix (Nix) 2.34.7"; exit 0; fi
printf 'argv='; printf '<%s>' "$@"; printf '\n'
printf 'env.NIX_CONFIG=%s\n' "${NIX_CONFIG-<unset>}"
printf 'env.NIX_CONFIG_HOME=%s\n' "${NIX_CONFIG_HOME-<unset>}"
printf 'env.NIX_REMOTE=%s\n' "${NIX_REMOTE-<unset>}"
MOCK
chmod +x "$TMP/mock-nix"

# --- render the guard like home-manager does --------------------------------
# Test exactly what gets deployed: placeholders @NIX_REAL_PATH@ /
# @NIX_VERSION_STAMP@ are substituted with the pinned values (here: the mock).
render_guard() { # <out> <real-path> <version-stamp>
    sed "s|@NIX_REAL_PATH@|$2|g; s|@NIX_VERSION_STAMP@|$3|g" "$GUARD" > "$1"
}
render_guard "$TMP/guard-rendered" "$TMP/mock-nix" "2.34.7"
RENDERED_GUARD="$TMP/guard-rendered"
chmod +x "$RENDERED_GUARD"

# --- fake workspace flake ----------------------------------------------------
mkdir -p "$TMP/ws"
printf '{ outputs = { }; }\n' > "$TMP/ws/flake.nix"

# The pinned nix values are NOT wrapper/env inputs anymore; only the
# per-invocation dynamic values are supplied here.
export AGENT_TARGET_DIR="$TMP/ws"
export AGENT_TMP_DIR="$TMP/xdg"
mkdir -p "$AGENT_TMP_DIR"

run_guard() { (cd "$TMP/ws" && bash "$RENDERED_GUARD" "$@") 2>"$TMP/err"; }
expect_allow() {
    local desc="$1"; shift
    set +e
    out="$(run_guard "$@")"
    st=$?
    set -e
    [ "$st" -eq 0 ] || fail "$desc (exit $st): $(cat "$TMP/err")"
    pass "$desc"
}
expect_deny() {
    local desc="$1"; shift
    set +e
    out="$(run_guard "$@")"
    st=$?
    set -e
    [ "$st" -ne 0 ] || fail "$desc unexpectedly allowed: $out"
    pass "$desc (denied)"
}
expect_contains() {
    local desc="$1" needle="$2"; shift 2
    set +e
    out="$(run_guard "$@")"
    st=$?
    set -e
    [ "$st" -eq 0 ] || fail "$desc (exit $st): $(cat "$TMP/err")"
    echo "$out" | grep -qF "$needle" || fail "$desc: output missing '$needle': $out"
    pass "$desc"
}

echo "== nix-agent-guard smoke =="

# Informational
out="$(run_guard --version)"; pass "--version allowed"
expect_deny "--version with trailing operands" --version extra
expect_deny "REPL (no args)"
expect_deny "unknown global option before subcommand" --option
expect_deny "unknown subcommand (run)" run .#mac14-9
expect_deny "flake lock" flake lock
expect_deny "flake metadata" flake metadata

# Allowed core commands
expect_allow "build .#formatter --no-link" build .#formatter --no-link
expect_allow "build darwinConfigurations" build .#darwinConfigurations.aarch64-darwin.mac14-9.system --no-link
expect_allow "eval --json" eval .#formatter --json
expect_allow "fmt (bare)" fmt
expect_allow "fmt ./flake.nix" fmt ./flake.nix
expect_allow "flake check" flake check
expect_allow "flake show --json" flake show --json
expect_allow "flake update (all inputs)" flake update
expect_allow "flake update single input" flake update nixpkgs
expect_allow "flake update multiple inputs" flake update nixpkgs home-manager
expect_allow "flake update nested input path" flake update dep/child
expect_allow "flake update deep nested input path" flake update a/b/c
expect_allow "flake update --impure" flake update --impure
expect_allow "develop with --command payload" develop .#devShells.aarch64-darwin.default --command true
expect_allow "build --impure (workspace root only)" build --impure .#formatter --no-link
expect_allow "--no-link only" build .#formatter --no-link

# Lock flags are injected in the Nix-option region, BEFORE --command payload.
out="$(run_guard develop .#devShells.aarch64-darwin.default --command echo hi)"
echo "$out" | grep -qF 'argv=<develop><--no-update-lock-file><--no-write-lock-file><.#devShells.aarch64-darwin.default><--command><echo><hi>' \
    || fail "develop lock-flags/payload ordering wrong: $out"
pass "develop lock flags inserted before --command; payload verbatim"
echo "$out" | grep -qF 'env.NIX_CONFIG=<unset>' || fail "NIX_CONFIG not scrubbed: $out"
echo "$out" | grep -qF 'env.NIX_REMOTE=daemon' || fail "NIX_REMOTE not forced: $out"
echo "$out" | grep -qF "env.NIX_CONFIG_HOME=$AGENT_TMP_DIR/nix/config" \
    || fail "NIX_CONFIG_HOME not redirected: $out"
pass "env scrub + NIX_*_HOME redirection"

# Denied shapes
expect_deny "external installable nixpkgs#hello" build nixpkgs#hello
expect_deny "path: installable" build path:/tmp/evil
expect_deny "store-path installable" build /nix/store/foo
expect_deny "nested ./subdir# flake" build ./subdir#formatter
expect_deny "--expr eval" eval --expr '1+1'
expect_deny "--apply eval" eval .#a --apply 'x: x'
expect_deny "--file" build -f default.nix
expect_deny "--option" build --option allow-import-from-derivation true .#x
expect_deny "--store" build --store /tmp/evil .#x
expect_deny "--override-input" build --override-input nixpkgs /tmp/x .#x
expect_deny "--inputs-from" eval --inputs-from /tmp/x .#a
expect_deny "--update-input" flake check --update-input nixpkgs
expect_deny "--recreate-lock-file" build --recreate-lock-file .#x
expect_deny "--output-lock-file" build --output-lock-file /tmp/lock .#x
expect_deny "two eval installables" eval .#a .#b
expect_deny "two develop installables" develop .#a .#b --command true
expect_deny "fmt path outside workspace" fmt /etc/passwd
expect_deny "orphaned --command for build" build --command true
expect_deny "global -v verbose" -v build .#x
expect_deny "unknown short option" build -x .#x
expect_deny "profile install" profile install
expect_deny "nix flake subcommand garbage" flake garbage

# fmt value-form and -- boundary
expect_allow "fmt with -- and a path" fmt -- ./flake.nix
expect_deny "fmt -- with outside path" fmt -- /etc/passwd

# fmt receives the same lock-policy flags as every other flake command
out="$(run_guard fmt)"
echo "$out" | grep -qF 'argv=<fmt><--no-update-lock-file><--no-write-lock-file>' \
    || fail "fmt does not receive lock flags: $out"
pass "fmt receives lock flags"

# `flake update` exists to WRITE the lock file, so it must NOT receive the
# lock-policy flags; `flake check` keeps them.
out="$(run_guard flake update)"
echo "$out" | grep -qF 'argv=<flake><update>' \
    || fail "flake update argv is not exactly <flake><update>: $out"
if echo "$out" | grep -qF -- '--no-write-lock-file'; then
    fail "flake update received lock-policy flags: $out"
fi
pass "flake update receives no lock-policy flags"
out="$(run_guard flake check)"
echo "$out" | grep -qF 'argv=<flake><check><--no-update-lock-file><--no-write-lock-file>' \
    || fail "flake check lock flags wrong: $out"
pass "flake check receives lock-policy flags"

# flake update input-name validation and lock-redirection denial
expect_deny "flake update path operand" flake update /tmp/x
expect_deny "flake update attrpath operand" flake update '.#x'
expect_deny "flake update absolute input path" flake update /etc/passwd
expect_deny "flake update parent traversal" flake update ../dep
expect_deny "flake update dot segment" flake update dep/./child
expect_deny "flake update trailing slash" flake update dep/
expect_deny "flake update doubled slash" flake update dep//child
expect_deny "flake update --flake" flake update --flake .
expect_deny "flake update --commit-lock-file" flake update --commit-lock-file
expect_deny "flake update --output-lock-file" flake update --output-lock-file /tmp/lock
expect_deny "flake update --reference-lock-file" flake update --reference-lock-file /tmp/lock
expect_deny "flake update --override-input" flake update --override-input nixpkgs /tmp/x
expect_deny "flake update --inputs-from" flake update --inputs-from /tmp/x
expect_deny "flake update --recreate-lock-file" flake update --recreate-lock-file
expect_deny "flake update --no-write-lock-file" flake update --no-write-lock-file
expect_deny "flake update -v" flake update -v

# --impure for flake check/show (the repository's documented workflow)
expect_allow "flake check --impure" flake check --impure
expect_allow "flake show --impure" flake show --impure
# `--` really ends option parsing: dash tokens after `--` are operands
expect_deny "build -- --help (dash operand after --)" build -- --help
expect_deny "develop -- --command payload (dash operand after --)" develop -- --command true
# =form of a value-taking option is rejected
expect_deny "develop --set-env-var=name value (eq + extra token)" develop --set-env-var=A B --command true
expect_allow "develop --set-env-var A B --command true (space form)" develop --set-env-var A B --command true
# flake check/show accept only '.' (or omitted) as positional
expect_deny "flake check .#attr installable" flake check .#formatter
expect_deny "flake check two positionals" flake check . .
expect_deny "flake show two positionals after --" flake show -- . .

# The pinned values are embedded at render time, not env inputs.
render_guard "$TMP/guard-badver" "$TMP/mock-nix" "9.9.9"
set +e
(cd "$TMP/ws" && bash "$TMP/guard-badver" --version) >/dev/null 2>&1
st=$?
set -e
[ "$st" -ne 0 ] || fail "version mismatch was not rejected"
pass "version-gate fails closed on stamp mismatch"

# A prefix-only match (2.34.70 vs stamp 2.34.7) must not be accepted.
sed 's/2\.34\.7/2.34.70/' "$TMP/mock-nix" > "$TMP/mock-nix-70"
chmod +x "$TMP/mock-nix-70"
render_guard "$TMP/guard-prefixver" "$TMP/mock-nix-70" "2.34.7"
set +e
(cd "$TMP/ws" && bash "$TMP/guard-prefixver" --version) >/dev/null 2>&1
st=$?
set -e
[ "$st" -ne 0 ] || fail "version prefix match was not rejected"
pass "version-gate rejects prefix-only version match"

# A rendered pin that is missing at runtime fails closed.
render_guard "$TMP/guard-badpath" "$TMP/no-such-nix" "2.34.7"
set +e
(cd "$TMP/ws" && bash "$TMP/guard-badpath" --version) >/dev/null 2>&1
st=$?
set -e
[ "$st" -ne 0 ] || fail "shim accepted a nonexistent pinned nix path"
pass "nonexistent pinned nix fails closed"

# The embedded pin is immutable: env AGENT_NIX_REAL_BIN is ignored. Use a
# value distinct from the embedded pin so the case genuinely proves the env
# was discarded (if the env were honored, the run would fail on a bad path).
out="$(AGENT_NIX_REAL_BIN="$TMP/no-such-nix" run_guard build .#formatter --no-link)"
echo "$out" | grep -qF 'argv=<build><--no-update-lock-file><--no-write-lock-file><.#formatter><--no-link>' \
    || fail "env AGENT_NIX_REAL_BIN was not ignored: $out"
pass "embedded pin ignores AGENT_NIX_REAL_BIN env"

# An unrendered copy (placeholders intact) refuses to run.
set +e
(cd "$TMP/ws" && AGENT_TARGET_DIR="$TMP/ws" AGENT_TMP_DIR="$TMP/xdg" bash "$GUARD" --version) >/dev/null 2>&1
st=$?
set -e
[ "$st" -ne 0 ] || fail "unrendered guard (raw placeholders) did not fail closed"
pass "unrendered placeholders fail closed"

echo "== all nix-agent-guard smoke cases passed =="