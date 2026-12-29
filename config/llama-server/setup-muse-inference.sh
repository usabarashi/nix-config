#!/bin/bash
# Installs Muse Glimmer's muse-inference into an isolated venv and downloads
# the model into an isolated HF cache. Nothing is installed in the global or
# user Python environment.
set -euo pipefail

UV="@uv@"
PYTHON313="@python313@"
LOCK_FILE="$HOME/.cache/llama-server/switch-to.lock"

# Serialize setup with switch-to.sh (same flock file), so setup cannot race a
# model start and two setup runs cannot modify the venv concurrently.
if [ -z "${SWITCH_TO_LOCKED:-}" ]; then
    mkdir -p "$(dirname "$LOCK_FILE")"
    exec "$PYTHON313" -c '
import fcntl, os, sys
f = open(sys.argv[1], "w")
try:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    print("setup-muse-inference: another switch-to/setup instance is running", file=sys.stderr)
    sys.exit(1)
os.dup2(f.fileno(), 3)
os.set_inheritable(3, True)
os.environ["SWITCH_TO_LOCKED"] = "1"
os.execv(sys.argv[2], sys.argv[2:])
' "$LOCK_FILE" "$0" "$@"
fi

MUSE_INFERENCE_HOME="${MUSE_INFERENCE_HOME:-$HOME/.local/share/muse-inference}"
case "$MUSE_INFERENCE_HOME" in
    "" | "/")
        echo "ERROR: invalid MUSE_INFERENCE_HOME: '$MUSE_INFERENCE_HOME'" >&2
        exit 1
        ;;
esac
VENV="$MUSE_INFERENCE_HOME/venv"
MODEL_FILE="$MUSE_INFERENCE_HOME/hf-cache/hub/models--meta-models--Muse-Glimmer-1.5-30B-ExecuTorch/snapshots/e290bb1556dce9ffc4d90b19ee819ea3b5ad89f9/metal-int4-text/model.pte"
MODEL_VERIFIED="$MUSE_INFERENCE_HOME/model.verified"
EXPECTED_SIZE=16239454976
EXPECTED_SHA256=43fa4068d0709a7c430ebed4ed8ee642a3778fc69f6767c6a038d0581ac37a6c
EXPECTED_REVISION=e290bb1556dce9ffc4d90b19ee819ea3b5ad89f9
export PYTHONNOUSERSITE=1

mkdir -p "$MUSE_INFERENCE_HOME/home/.cache" "$MUSE_INFERENCE_HOME/home/.local/share" \
    "$MUSE_INFERENCE_HOME/hf-cache" "$MUSE_INFERENCE_HOME/uv-cache"

had_old=0
old_venv_backup=""
rebuild_started=0
verified_tmp=""
cleanup() {
    local rc=$?
    trap - EXIT
    if [ "$rebuild_started" -eq 1 ]; then
        if [ -n "$old_venv_backup" ] && { [ -e "$old_venv_backup" ] || [ -L "$old_venv_backup" ]; }; then
            # Old venv was moved aside: discard the partial new one and restore it.
            rm -rf "$VENV"
            mv "$old_venv_backup" "$VENV" || true
        elif [ "$had_old" -eq 0 ]; then
            # No old venv existed: remove a partially created new one.
            rm -rf "$VENV"
        fi
    fi
    if [ -n "$verified_tmp" ]; then
        rm -f "$verified_tmp"
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

installed_version=""
if [ -x "$VENV/bin/python" ] && [ -x "$VENV/bin/muse-inference" ]; then
    installed_version=$("$VENV/bin/python" -c \
        'import importlib.metadata as m; print(m.version("muse-inference"))' \
        2>/dev/null || true)
fi
if [ "$installed_version" != "0.1.0rc7" ]; then
    if pgrep -f "$VENV/bin/" >/dev/null 2>&1; then
        echo "ERROR: muse-inference is running from $VENV; stop it before reinstalling" >&2
        exit 1
    fi
    # Build directly at the final path so console-script shebangs point at the
    # stable venv path. Keep the previous venv aside until the new one works and
    # restore it if any step fails or is interrupted.
    if [ -e "$VENV" ] || [ -L "$VENV" ]; then
        had_old=1
        old_venv_backup="${VENV}.old.$$"
        rm -rf "$old_venv_backup"
    fi
    rebuild_started=1
    if [ "$had_old" -eq 1 ]; then
        mv "$VENV" "$old_venv_backup"
    fi
    UV_CACHE_DIR="$MUSE_INFERENCE_HOME/uv-cache" \
        "$UV" venv --python "$PYTHON313" "$VENV"
    UV_CACHE_DIR="$MUSE_INFERENCE_HOME/uv-cache" \
        "$UV" pip install --python "$VENV/bin/python" "muse-inference==0.1.0rc7"
    new_version=$("$VENV/bin/python" -c \
        'import importlib.metadata as m; print(m.version("muse-inference"))' \
        2>/dev/null || true)
    if [ "$new_version" != "0.1.0rc7" ] || [ ! -x "$VENV/bin/muse-inference" ]; then
        echo "ERROR: failed to install muse-inference 0.1.0rc7 in $VENV" >&2
        exit 1
    fi
    "$VENV/bin/muse-inference" --help >/dev/null
    rebuild_started=0
    if [ -n "$old_venv_backup" ]; then
        rm -rf "$old_venv_backup"
        old_venv_backup=""
        had_old=0
    fi
fi

if [ ! -f "$MODEL_FILE" ] || [ "$(/usr/bin/stat -L -f%z "$MODEL_FILE" 2>/dev/null || echo 0)" != "$EXPECTED_SIZE" ]; then
    rm -f "$MODEL_VERIFIED"
    env \
        HOME="$MUSE_INFERENCE_HOME/home" \
        XDG_CACHE_HOME="$MUSE_INFERENCE_HOME/home/.cache" \
        XDG_DATA_HOME="$MUSE_INFERENCE_HOME/home/.local/share" \
        HF_HOME="$MUSE_INFERENCE_HOME/hf-cache" \
        HF_HUB_CACHE="$MUSE_INFERENCE_HOME/hf-cache/hub" \
        HF_HUB_DISABLE_TELEMETRY=1 \
        HF_HUB_OFFLINE=0 \
        PYTHONNOUSERSITE=1 \
        "$VENV/bin/muse-inference" pull glimmer_1_5
fi

if [ ! -f "$MODEL_FILE" ]; then
    rm -f "$MODEL_VERIFIED"
    echo "ERROR: model was not downloaded to $MODEL_FILE" >&2
    exit 1
fi

actual_size=$(/usr/bin/stat -L -f%z "$MODEL_FILE" 2>/dev/null || echo 0)
if [ "$actual_size" != "$EXPECTED_SIZE" ]; then
    rm -f "$MODEL_VERIFIED"
    echo "ERROR: model size mismatch: got $actual_size, expected $EXPECTED_SIZE" >&2
    exit 1
fi

actual_sha=$(/usr/bin/shasum -a 256 "$MODEL_FILE" | awk '{print $1}')
if [ "$actual_sha" != "$EXPECTED_SHA256" ]; then
    rm -f "$MODEL_VERIFIED"
    echo "ERROR: model SHA256 mismatch: got $actual_sha, expected $EXPECTED_SHA256" >&2
    exit 1
fi

verified_tmp=$(mktemp "${MODEL_VERIFIED}.XXXXXX")
printf 'size=%s\nsha256=%s\nrevision=%s\n' "$EXPECTED_SIZE" "$EXPECTED_SHA256" "$EXPECTED_REVISION" > "$verified_tmp"
"$PYTHON313" -c '
import os, sys
os.replace(sys.argv[1], sys.argv[2])
' "$verified_tmp" "$MODEL_VERIFIED"
verified_tmp=""

echo "muse-inference ready:"
echo "  binary: $VENV/bin/muse-inference"
echo "  model:  $MODEL_FILE"
