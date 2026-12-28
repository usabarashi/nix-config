#!/bin/bash
# Installs Muse Glimmer's muse-inference into an isolated venv and downloads
# the model into an isolated HF cache. Nothing is installed in the global or
# user Python environment.
set -euo pipefail

UV="@uv@"
PYTHON313="@python313@"
MUSE_INFERENCE_HOME="${MUSE_INFERENCE_HOME:-$HOME/.local/share/muse-inference}"
case "$MUSE_INFERENCE_HOME" in
    "" | "/")
        echo "ERROR: invalid MUSE_INFERENCE_HOME: '$MUSE_INFERENCE_HOME'" >&2
        exit 1
        ;;
esac
VENV="$MUSE_INFERENCE_HOME/venv"
MODEL_FILE="$MUSE_INFERENCE_HOME/hf-cache/hub/models--meta-models--Muse-Glimmer-1.5-30B-ExecuTorch/snapshots/e290bb1556dce9ffc4d90b19ee819ea3b5ad89f9/metal-int4-text/model.pte"
EXPECTED_SIZE=16239454976
EXPECTED_SHA256=43fa4068d0709a7c430ebed4ed8ee642a3778fc69f6767c6a038d0581ac37a6c
export PYTHONNOUSERSITE=1

mkdir -p "$MUSE_INFERENCE_HOME/home/.cache" "$MUSE_INFERENCE_HOME/home/.local/share" \
    "$MUSE_INFERENCE_HOME/hf-cache" "$MUSE_INFERENCE_HOME/uv-cache"

installed_version=""
if [ -x "$VENV/bin/python" ] && [ -x "$VENV/bin/muse-inference" ]; then
    installed_version=$("$VENV/bin/python" -c \
        'import importlib.metadata as m; print(m.version("muse-inference"))' \
        2>/dev/null || true)
fi
if [ "$installed_version" != "0.1.0rc7" ]; then
    # Rebuild the dedicated venv when missing, broken (e.g. after GC), or stale.
    rm -rf "$VENV"
    UV_CACHE_DIR="$MUSE_INFERENCE_HOME/uv-cache" \
        "$UV" venv --python "$PYTHON313" "$VENV"
    UV_CACHE_DIR="$MUSE_INFERENCE_HOME/uv-cache" \
        "$UV" pip install --python "$VENV/bin/python" "muse-inference==0.1.0rc7"
fi

if [ ! -f "$MODEL_FILE" ] || [ "$(/usr/bin/stat -L -f%z "$MODEL_FILE")" != "$EXPECTED_SIZE" ]; then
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
    echo "ERROR: model was not downloaded to $MODEL_FILE" >&2
    exit 1
fi

actual_size=$(/usr/bin/stat -L -f%z "$MODEL_FILE")
if [ "$actual_size" != "$EXPECTED_SIZE" ]; then
    echo "ERROR: model size mismatch: got $actual_size, expected $EXPECTED_SIZE" >&2
    exit 1
fi

actual_sha=$(/usr/bin/shasum -a 256 "$MODEL_FILE" | awk '{print $1}')
if [ "$actual_sha" != "$EXPECTED_SHA256" ]; then
    echo "ERROR: model SHA256 mismatch: got $actual_sha, expected $EXPECTED_SHA256" >&2
    exit 1
fi

echo "muse-inference ready:"
echo "  binary: $VENV/bin/muse-inference"
echo "  model:  $MODEL_FILE"
