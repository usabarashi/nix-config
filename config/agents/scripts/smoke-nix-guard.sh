#!/usr/bin/env bash
# nix-agent-guard smoke test: parser/policy harness (no Nix daemon required).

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
# Substring match without a pipe. Quiet grep on a pipe is racy under pipefail:
# grep exits on the first match and the writer can die with SIGPIPE.
contains() { [[ "$1" == *"$2"* ]]; }

cat > "$TMP/mock-nix" <<'MOCK'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "nix (Nix) 2.34.7"; exit 0; fi
printf 'argv='; printf '<%s>' "$@"; printf '\n'
printf 'env.NIX_CONFIG=%s\n' "${NIX_CONFIG-<unset>}"
printf 'env.NIX_CONFIG_HOME=%s\n' "${NIX_CONFIG_HOME-<unset>}"
printf 'env.NIX_REMOTE=%s\n' "${NIX_REMOTE-<unset>}"
MOCK
chmod +x "$TMP/mock-nix"

render_guard() { # <out> <real-path> <version-stamp>
    sed "s|@NIX_REAL_PATH@|$2|g; s|@NIX_VERSION_STAMP@|$3|g" "$GUARD" > "$1"
}
render_guard "$TMP/guard-rendered" "$TMP/mock-nix" "2.34.7"
RENDERED_GUARD="$TMP/guard-rendered"
chmod +x "$RENDERED_GUARD"

mkdir -p "$TMP/ws"
printf '{ outputs = { }; }\n' > "$TMP/ws/flake.nix"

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
    contains "$out" "$needle" || fail "$desc: output missing '$needle': $out"
    pass "$desc"
}

echo "== nix-agent-guard smoke =="

out="$(run_guard --version)"; pass "--version allowed"
expect_deny "--version with trailing operands" --version extra
expect_deny "REPL (no args)"
expect_deny "unknown global option before subcommand" --option
expect_deny "unknown subcommand (run)" run .#mac14-9
expect_deny "flake lock" flake lock
expect_deny "flake metadata" flake metadata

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

out="$(run_guard develop .#devShells.aarch64-darwin.default --command echo hi)"
contains "$out" 'argv=<develop><--no-update-lock-file><--no-write-lock-file><.#devShells.aarch64-darwin.default><--command><echo><hi>' \
    || fail "develop lock-flags/payload ordering wrong: $out"
pass "develop lock flags inserted before --command; payload verbatim"
contains "$out" 'env.NIX_CONFIG=<unset>' || fail "NIX_CONFIG not scrubbed: $out"
contains "$out" 'env.NIX_REMOTE=daemon' || fail "NIX_REMOTE not forced: $out"
contains "$out" "env.NIX_CONFIG_HOME=$AGENT_TMP_DIR/nix/config" \
    || fail "NIX_CONFIG_HOME not redirected: $out"
pass "env scrub + NIX_*_HOME redirection"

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

expect_allow "fmt with -- and a path" fmt -- ./flake.nix
expect_deny "fmt -- with outside path" fmt -- /etc/passwd

out="$(run_guard fmt)"
contains "$out" 'argv=<fmt><--no-update-lock-file><--no-write-lock-file>' \
    || fail "fmt does not receive lock flags: $out"
pass "fmt receives lock flags"

out="$(run_guard flake update)"
contains "$out" 'argv=<flake><update>' \
    || fail "flake update argv is not exactly <flake><update>: $out"
if contains "$out" '--no-write-lock-file'; then
    fail "flake update received lock-policy flags: $out"
fi
pass "flake update receives no lock-policy flags"
out="$(run_guard flake check)"
contains "$out" 'argv=<flake><check><--no-update-lock-file><--no-write-lock-file>' \
    || fail "flake check lock flags wrong: $out"
pass "flake check receives lock-policy flags"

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

expect_allow "flake check --impure" flake check --impure
expect_allow "flake show --impure" flake show --impure
expect_deny "build -- --help (dash operand after --)" build -- --help
expect_deny "develop -- --command payload (dash operand after --)" develop -- --command true
expect_deny "develop --set-env-var=name value (eq + extra token)" develop --set-env-var=A B --command true
expect_allow "develop --set-env-var A B --command true (space form)" develop --set-env-var A B --command true
expect_deny "flake check .#attr installable" flake check .#formatter
expect_deny "flake check two positionals" flake check . .
expect_deny "flake show two positionals after --" flake show -- . .

render_guard "$TMP/guard-badver" "$TMP/mock-nix" "9.9.9"
set +e
(cd "$TMP/ws" && bash "$TMP/guard-badver" --version) >/dev/null 2>&1
st=$?
set -e
[ "$st" -ne 0 ] || fail "version mismatch was not rejected"
pass "version-gate fails closed on stamp mismatch"

sed 's/2\.34\.7/2.34.70/' "$TMP/mock-nix" > "$TMP/mock-nix-70"
chmod +x "$TMP/mock-nix-70"
render_guard "$TMP/guard-prefixver" "$TMP/mock-nix-70" "2.34.7"
set +e
(cd "$TMP/ws" && bash "$TMP/guard-prefixver" --version) >/dev/null 2>&1
st=$?
set -e
[ "$st" -ne 0 ] || fail "version prefix match was not rejected"
pass "version-gate rejects prefix-only version match"

render_guard "$TMP/guard-badpath" "$TMP/no-such-nix" "2.34.7"
set +e
(cd "$TMP/ws" && bash "$TMP/guard-badpath" --version) >/dev/null 2>&1
st=$?
set -e
[ "$st" -ne 0 ] || fail "shim accepted a nonexistent pinned nix path"
pass "nonexistent pinned nix fails closed"

out="$(AGENT_NIX_REAL_BIN="$TMP/no-such-nix" run_guard build .#formatter --no-link)"
contains "$out" 'argv=<build><--no-update-lock-file><--no-write-lock-file><.#formatter><--no-link>' \
    || fail "env AGENT_NIX_REAL_BIN was not ignored: $out"
pass "embedded pin ignores AGENT_NIX_REAL_BIN env"

set +e
(cd "$TMP/ws" && AGENT_TARGET_DIR="$TMP/ws" AGENT_TMP_DIR="$TMP/xdg" bash "$GUARD" --version) >/dev/null 2>&1
st=$?
set -e
[ "$st" -ne 0 ] || fail "unrendered guard (raw placeholders) did not fail closed"
pass "unrendered placeholders fail closed"

echo "== all nix-agent-guard smoke cases passed =="
