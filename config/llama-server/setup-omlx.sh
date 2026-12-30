#!/bin/bash
set -euo pipefail

UV="@uv@"
PYTHON313="@python313@"
LOCK_FILE="$HOME/.cache/llama-server/switch-to.lock"
LLAMA_PID_FILE="$HOME/.cache/llama-server/llama-server.pid"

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
    print("setup-omlx: another switch-to/setup instance is running", file=sys.stderr)
    sys.exit(1)
os.dup2(f.fileno(), 3)
os.set_inheritable(3, True)
os.environ["SWITCH_TO_LOCKED"] = "1"
os.execv(sys.argv[2], sys.argv[2:])
' "$LOCK_FILE" "$0" "$@"
fi

OMLX_HOME="${OMLX_HOME:-$HOME/.local/share/omlx}"
case "$OMLX_HOME" in
    "" | "/")
        echo "ERROR: invalid OMLX_HOME: '$OMLX_HOME'" >&2
        exit 1
        ;;
esac

setup_target="${1:-all}"
case "$setup_target" in
    all | muse | qwen4 | gemma4) ;;
    *)
        echo "ERROR: unknown target '$setup_target' (expected: all, muse, qwen4, gemma4)" >&2
        exit 1
        ;;
esac

VENV="$OMLX_HOME/venv"
MODELS_DIR="$OMLX_HOME/models"
ADAPTERS_DIR="$OMLX_HOME/adapters"
TARGET_DIR="$MODELS_DIR/glimmer_1_5"
DRAFT_DIR="$MODELS_DIR/dflash-glimmer-1.5-fp16"
GLIMMER_VERIFIED="$OMLX_HOME/glimmer_1_5.verified"

QWEN4_DIR="$MODELS_DIR/qwen4_35b_a3b"
QWEN4_REPO="mlx-community/Qwen4-35B-A3B-oQ4e-mtp"
QWEN4_REV="d1223e32c3fcd2bcd984824c7ec2f5d7bd55921e"
QWEN4_LORA_DIR="$ADAPTERS_DIR/qwen4-multilingual-fix"
QWEN4_LORA_REPO="LPFchan/Qwen4-35B-A3B-Multilingual-Fix-LoRA"
QWEN4_LORA_REV="7aa8b663942e660f6b672b4584799778d4dac50c"
QWEN4_VERIFIED="$OMLX_HOME/qwen4_35b_a3b.verified"

GEMMA4_DIR="$MODELS_DIR/gemma4_26b_a4b"
GEMMA4_REPO="lmstudio-community/gemma-4-26B-A4B-it-QAT-MLX-4bit"
GEMMA4_REV="aa5e2e50376f54254d503276ca2222ea8569b95e"
GEMMA4_DRAFT_DIR="$MODELS_DIR/assistant-gemma4-26b-a4b-qat-4bit"
GEMMA4_DRAFT_REPO="mlx-community/gemma-4-26B-A4B-it-qat-assistant-4bit"
GEMMA4_DRAFT_REV="bb94eae1b70a80dac16cbf959bb4b7d56bd1fb8c"
GEMMA4_VERIFIED="$OMLX_HOME/gemma4_26b_a4b.verified"

OMLX_VERSION="0.8.9"
OMLX_WHL_URL="https://github.com/jundot/omlx/releases/download/v0.8.9/omlx-0.8.9-cp313-cp313-macosx_15_0_universal2.whl"

TARGET_REPO="seudonym/Muse-Glimmer-1.5-30B-QAD-INT4-MLX-4bit"
TARGET_REV="c69d46b202adc7ce898d53d08f655c4f5a378141"
TARGET_CONFIG_SHA256="fa121cf88fe889b8dc44084063ba0437f71f6489fbd606b0113c002e691b28ec"

DRAFT_REPO="seudonym/Muse-Glimmer-1.5-30B-QAT-INT4-DFlash2-MLX-4bit-FP16"
DRAFT_REV="6b006962ffcd7450aa53bb72d9fdc7c214f5506c"
DRAFT_MODEL_SHA256="2cd5607510426aaf5838dcca3011e48c3630548001f38f3f8b7d4be3a9c5ce9e"

export PYTHONNOUSERSITE=1

mkdir -p "$MODELS_DIR" "$ADAPTERS_DIR" "$OMLX_HOME/base" "$OMLX_HOME/uv-cache" "$OMLX_HOME/hf-cache"

had_old=0
old_venv_backup=""
rebuild_started=0
verified_tmp=""
cleanup() {
    local rc=$?
    trap - EXIT
    if [ "$rebuild_started" -eq 1 ]; then
        if [ -n "$old_venv_backup" ] && { [ -e "$old_venv_backup" ] || [ -L "$old_venv_backup" ]; }; then
            rm -rf "$VENV"
            mv "$old_venv_backup" "$VENV" || true
        elif [ "$had_old" -eq 0 ]; then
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
if [ -x "$VENV/bin/python" ] && [ -x "$VENV/bin/omlx" ]; then
    installed_version=$("$VENV/bin/python" -c \
        'import importlib.metadata as m; print(m.version("omlx"))' \
        2>/dev/null || true)
fi
# Check switch-to.sh's PID file with UTC lstart because oMLX calls
# setproctitle("omlx-server") and stops matching the venv path in pgrep -f.
omlx_pid_running() {
    local pid expected kind actual
    [ -r "$LLAMA_PID_FILE" ] || return 1
    pid=$(head -1 "$LLAMA_PID_FILE" 2>/dev/null || true)
    expected=$(sed -n '2p' "$LLAMA_PID_FILE" 2>/dev/null || true)
    kind=$(sed -n '3p' "$LLAMA_PID_FILE" 2>/dev/null || true)
    [ "$kind" = "omlx" ] || return 1
    case "$pid" in
        '' | 0* | *[!0-9]*) return 1 ;;
    esac
    [ -n "$expected" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    actual=$(LC_ALL=C TZ=UTC ps -p "$pid" -o lstart= 2>/dev/null | sed 's/^ *//' || true)
    [ "$actual" = "$expected" ]
}

if [ "$installed_version" != "$OMLX_VERSION" ]; then
    if omlx_pid_running || pgrep -f "$VENV/bin/" >/dev/null 2>&1; then
        echo "ERROR: omlx is running from $VENV; stop it before reinstalling" >&2
        exit 1
    fi
    if [ -e "$VENV" ] || [ -L "$VENV" ]; then
        had_old=1
        old_venv_backup="${VENV}.old.$$"
        rm -rf "$old_venv_backup"
    fi
    rebuild_started=1
    if [ "$had_old" -eq 1 ]; then
        mv "$VENV" "$old_venv_backup"
    fi
    UV_CACHE_DIR="$OMLX_HOME/uv-cache" \
        "$UV" venv --python "$PYTHON313" "$VENV"
    UV_CACHE_DIR="$OMLX_HOME/uv-cache" \
        "$UV" pip install --python "$VENV/bin/python" "$OMLX_WHL_URL"
    new_version=$("$VENV/bin/python" -c \
        'import importlib.metadata as m; print(m.version("omlx"))' \
        2>/dev/null || true)
    if [ "$new_version" != "$OMLX_VERSION" ] || [ ! -x "$VENV/bin/omlx" ]; then
        echo "ERROR: failed to install omlx $OMLX_VERSION in $VENV" >&2
        exit 1
    fi
    "$VENV/bin/python" -c 'import omlx, mlx.core' >/dev/null
    rebuild_started=0
    if [ -n "$old_venv_backup" ]; then
        rm -rf "$old_venv_backup"
        old_venv_backup=""
        had_old=0
    fi
fi

verify_sha256sums() {
    local prune=0
    if [ "${1:-}" = "--prune" ]; then
        prune=1
        shift
    fi
    local dir=$1
    shift
    "$PYTHON313" - "$prune" "$dir" "$@" <<'PY'
import hashlib, pathlib, sys

prune = sys.argv[1] == "1"
root = pathlib.Path(sys.argv[2])
required = sys.argv[3:]
sums_file = root / "SHA256SUMS"
if not sums_file.is_file():
    print(f"missing {sums_file}", file=sys.stderr)
    sys.exit(1)

def remove_file(path: pathlib.Path) -> None:
    try:
        path.unlink(missing_ok=True)
    except OSError as e:
        print(f"failed to remove {path}: {e}", file=sys.stderr)

try:
    raw_text = sums_file.read_text(encoding="utf-8")
except (OSError, UnicodeDecodeError) as e:
    print(f"unreadable {sums_file}: {e}", file=sys.stderr)
    if prune:
        remove_file(sums_file)
    sys.exit(1)

entries = {}
for raw in raw_text.splitlines():
    line = raw.strip()
    if not line:
        continue
    parts = line.split(None, 1)
    if len(parts) != 2:
        print(f"invalid SHA256SUMS line: {raw}", file=sys.stderr)
        if prune:
            remove_file(sums_file)
        sys.exit(1)
    digest, rel = parts[0].lower(), parts[1].lstrip("*")
    entries[rel] = digest

failed = False
for req in required:
    if not (root / req).is_file():
        print(f"missing required file: {root / req}", file=sys.stderr)
        failed = True

def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(16 * 1024 * 1024):
            h.update(chunk)
    return h.hexdigest()

for rel, expected in entries.items():
    # Upstream repos occasionally edit README.md without regenerating SHA256SUMS.
    if rel == "README.md":
        continue
    target = root / rel
    if not target.is_file():
        print(f"missing file listed in SHA256SUMS: {target}", file=sys.stderr)
        failed = True
        continue
    actual = sha256_file(target)
    if actual != expected:
        print(f"SHA256 mismatch for {target}: got {actual}, expected {expected}", file=sys.stderr)
        if prune:
            remove_file(target)
        failed = True

if failed:
    sys.exit(1)
PY
}

verify_pinned_sha256() {
    local prune=0
    if [ "${1:-}" = "--prune" ]; then
        prune=1
        shift
    fi
    local dir=$1
    shift
    "$PYTHON313" - "$prune" "$dir" "$@" <<'PY'
import hashlib, pathlib, sys

prune = sys.argv[1] == "1"
root = pathlib.Path(sys.argv[2])
pairs = sys.argv[3:]
if not pairs:
    print("no pinned SHA256 entries provided", file=sys.stderr)
    sys.exit(1)

def remove_file(path: pathlib.Path) -> None:
    try:
        path.unlink(missing_ok=True)
    except OSError as e:
        print(f"failed to remove {path}: {e}", file=sys.stderr)

def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(16 * 1024 * 1024):
            h.update(chunk)
    return h.hexdigest()

failed = False
for item in pairs:
    expected, rel = item.split(":", 1)
    expected = expected.lower()
    target = root / rel
    if not target.is_file():
        print(f"missing required file: {target}", file=sys.stderr)
        failed = True
        continue
    actual = sha256_file(target)
    if actual != expected:
        print(f"SHA256 mismatch for {target}: got {actual}, expected {expected}", file=sys.stderr)
        if prune:
            remove_file(target)
        failed = True

if failed:
    sys.exit(1)
PY
}

download_repo() {
    local repo=$1 rev=$2 dest=$3 verified_file=$4
    shift 4
    rm -f "$verified_file"
    mkdir -p "$dest"
    env \
        HF_HOME="$OMLX_HOME/hf-cache" \
        HF_HUB_CACHE="$OMLX_HOME/hf-cache/hub" \
        HF_HUB_DISABLE_TELEMETRY=1 \
        HF_HUB_OFFLINE=0 \
        PYTHONNOUSERSITE=1 \
        "$VENV/bin/python" - "$repo" "$rev" "$dest" "$@" <<'PY'
import sys
from huggingface_hub import snapshot_download

repo, rev, dest = sys.argv[1:4]
allow_patterns = sys.argv[4:] or None
kwargs = {
    "repo_id": repo,
    "revision": rev,
    "local_dir": dest,
    "max_workers": 8,
}
if allow_patterns is not None:
    kwargs["allow_patterns"] = allow_patterns
snapshot_download(**kwargs)
PY
}

write_verified() {
    local path=$1 content=$2
    verified_tmp=$(mktemp "${path}.XXXXXX")
    printf '%s' "$content" > "$verified_tmp"
    "$PYTHON313" -c '
import os, sys
os.replace(sys.argv[1], sys.argv[2])
' "$verified_tmp" "$path"
    verified_tmp=""
}

setup_glimmer() {
    local target_required=(
        "config.json"
        "chat_template.jinja"
        "model.safetensors.index.json"
        "model-00001-of-00004.safetensors"
        "model-00002-of-00004.safetensors"
        "model-00003-of-00004.safetensors"
        "model-00004-of-00004.safetensors"
    )
    local draft_required=(
        "config.json"
        "model.safetensors"
    )

    local target_pins=(
        "$TARGET_CONFIG_SHA256:config.json"
    )
    local draft_pins=(
        "$DRAFT_MODEL_SHA256:model.safetensors"
    )

    local target_ok=1
    if ! verify_sha256sums --prune "$TARGET_DIR" "${target_required[@]}" >/dev/null 2>&1; then
        target_ok=0
    fi
    if ! verify_pinned_sha256 --prune "$TARGET_DIR" "${target_pins[@]}" >/dev/null 2>&1; then
        rm -f "$TARGET_DIR/SHA256SUMS"
        target_ok=0
    fi
    if [ "$target_ok" -eq 0 ]; then
        echo "Downloading $TARGET_REPO@$TARGET_REV -> $TARGET_DIR"
        download_repo "$TARGET_REPO" "$TARGET_REV" "$TARGET_DIR" "$GLIMMER_VERIFIED"
    fi
    if ! verify_sha256sums "$TARGET_DIR" "${target_required[@]}" || \
       ! verify_pinned_sha256 "$TARGET_DIR" "${target_pins[@]}"; then
        rm -f "$GLIMMER_VERIFIED"
        echo "ERROR: target model verification failed in $TARGET_DIR" >&2
        exit 1
    fi

    local draft_ok=1
    if ! verify_sha256sums --prune "$DRAFT_DIR" "${draft_required[@]}" >/dev/null 2>&1; then
        draft_ok=0
    fi
    if ! verify_pinned_sha256 --prune "$DRAFT_DIR" "${draft_pins[@]}" >/dev/null 2>&1; then
        rm -f "$DRAFT_DIR/SHA256SUMS"
        draft_ok=0
    fi
    if [ "$draft_ok" -eq 0 ]; then
        echo "Downloading $DRAFT_REPO@$DRAFT_REV -> $DRAFT_DIR"
        download_repo "$DRAFT_REPO" "$DRAFT_REV" "$DRAFT_DIR" "$GLIMMER_VERIFIED"
    fi
    if ! verify_sha256sums "$DRAFT_DIR" "${draft_required[@]}" || \
       ! verify_pinned_sha256 "$DRAFT_DIR" "${draft_pins[@]}"; then
        rm -f "$GLIMMER_VERIFIED"
        echo "ERROR: draft model verification failed in $DRAFT_DIR" >&2
        exit 1
    fi

    write_verified "$GLIMMER_VERIFIED" "$(printf 'omlx_version=%s\ntarget_repo=%s\ntarget_revision=%s\ntarget_config_sha256=%s\ndraft_repo=%s\ndraft_revision=%s\ndraft_model_sha256=%s\n' \
        "$OMLX_VERSION" \
        "$TARGET_REPO" "$TARGET_REV" "$TARGET_CONFIG_SHA256" \
        "$DRAFT_REPO" "$DRAFT_REV" "$DRAFT_MODEL_SHA256")"
    echo "  glimmer_1_5: $TARGET_DIR"
    echo "  draft:       $DRAFT_DIR"
}

setup_qwen4() {
    # Pin weights, metadata, and all Python files executed under trust_remote_code.
    local qwen4_pins=(
        "bdbe3b2d72d1a5b32b0b11a5a71ab9330631c150ce9cdf7b1cbd3731efed9066:config.json"
        "5ace46422784a7c05e4b43015ebf009035139efcc2fdd12793c74dfff4ece333:model.safetensors.index.json"
        "65b904c1196040fce39387469b9c94a80d005a031eef441fdcdc282f2ee50ad7:encoding_qwen4.py"
        "8dc71255f89c3011b1b5ff58fc273b924c758a7cc08b80655a319d41b582bef8:processing_qwen4.py"
        "ce4252e2cbc736892abbb28b20270c3aa72246c42699367d926de1128e6eaa18:tokenization_qwen4.py"
        "c2d6667ed07497bda43030ad7e5b971d5248dd36a1e95f85fa2d80c8f42c3e05:qwen4_detector.py"
        "0962a705e31bbe4a227efd28017240ad97378a5aeb16ea0fa0b818048dda7315:tiktoken.model"
        "d749c002f404a445dbd02fcdd0de66b3511291c625665106d76769b2c1ed881a:model-00001-of-00007.safetensors"
        "9c2b2d23c48f885b2bb222a4fffdb5ccd239e52582b7fd2ec815a3d6c2d545ec:model-00002-of-00007.safetensors"
        "0fda9faa3bcf485eb7c676294b5b88cf83dd4e8a2385f293c377e870e6d0d001:model-00003-of-00007.safetensors"
        "6463c22d60f71386efdaefb2d4619db59d13aba891c55fa20a0ea5863f9c86e2:model-00004-of-00007.safetensors"
        "398b835c63e2382fc350f63aa31cfd74da78064909a8f0e9187ea293cffae585:model-00005-of-00007.safetensors"
        "cb1198bca2c9e9448fcef45f9d5b4efd3fc17fad81783276f65d007679830ed2:model-00006-of-00007.safetensors"
        "29afb6d6f9b8b9bef04a12fd10824026c6adbbc14014b224c8fe2f6365de112d:model-00007-of-00007.safetensors"
    )
    local lora_pins=(
        "1cd436a4aa52163a4912aa2df58c50699f6610045667366bbed3e3f9a838a353:peft/adapter_config.json"
        "44c9f9d63173599aee0dc6cde6e71a9063450079a50f1046540afb52ec2b6ba7:peft/adapter_model.safetensors"
    )

    if ! verify_pinned_sha256 --prune "$QWEN4_DIR" "${qwen4_pins[@]}" >/dev/null 2>&1; then
        echo "Downloading $QWEN4_REPO@$QWEN4_REV -> $QWEN4_DIR"
        download_repo "$QWEN4_REPO" "$QWEN4_REV" "$QWEN4_DIR" "$QWEN4_VERIFIED"
    fi
    if ! verify_pinned_sha256 "$QWEN4_DIR" "${qwen4_pins[@]}"; then
        rm -f "$QWEN4_VERIFIED"
        echo "ERROR: Qwen4 model verification failed in $QWEN4_DIR" >&2
        exit 1
    fi

    if ! verify_pinned_sha256 --prune "$QWEN4_LORA_DIR" "${lora_pins[@]}" >/dev/null 2>&1; then
        echo "Downloading $QWEN4_LORA_REPO@$QWEN4_LORA_REV -> $QWEN4_LORA_DIR"
        download_repo "$QWEN4_LORA_REPO" "$QWEN4_LORA_REV" "$QWEN4_LORA_DIR" "$QWEN4_VERIFIED" "peft/*" "README.md"
    fi
    if ! verify_pinned_sha256 "$QWEN4_LORA_DIR" "${lora_pins[@]}"; then
        rm -f "$QWEN4_VERIFIED"
        echo "ERROR: Qwen4 LoRA verification failed in $QWEN4_LORA_DIR" >&2
        exit 1
    fi

    write_verified "$QWEN4_VERIFIED" "$(printf 'omlx_version=%s\nqwen4_repo=%s\nqwen4_revision=%s\nqwen4_lora_repo=%s\nqwen4_lora_revision=%s\n' \
        "$OMLX_VERSION" \
        "$QWEN4_REPO" "$QWEN4_REV" \
        "$QWEN4_LORA_REPO" "$QWEN4_LORA_REV")"
    echo "  qwen4:       $QWEN4_DIR"
    echo "  qwen4_lora:  $QWEN4_LORA_DIR/peft"
}

setup_gemma4() {
    local gemma4_pins=(
        "29af862bccabb14b90a4ff951bcd14c33fe74b651c5f07fc7f2e9aa46a59fe7c:chat_template.jinja"
        "29910322dd085f45c8f95c6c0f1611b20f722d6f6c8394321b34817e98a972fa:config.json"
        "b69207f9be617e982d13cc273cce6fd88c98dda99a4bdc5e2d52ffe0a0d9f0a9:generation_config.json"
        "5455e83705bbdd4e3702c7d4f9d49d4900e84533036628f74500538075dd5c80:model.safetensors.index.json"
        "1bd0d00776284f369c1eff5fb631e865dfcdca861e0b7d60dbef27fcf37436a8:processor_config.json"
        "cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f:tokenizer.json"
        "91fe431216b0e1ce89d685b47ff0dbf69175c2f962d396edc97844b077bdfab3:tokenizer_config.json"
        "898863f0d5eba7153a9c9b9443aac1969809f2149e88481c725b6da40783f129:model-00001-of-00003.safetensors"
        "2abdca76ed4a647cfe8af680908894e2709b4e1221ddbbbef1b1edb14f60e303:model-00002-of-00003.safetensors"
        "a554f0fdb61bc9e510a5318e723a780c31434fd3e3dcdd3c16c700f835ade7b7:model-00003-of-00003.safetensors"
    )
    local draft_pins=(
        "0cd54ff36e53a258532c5c1433bc44b88ba758cfe9b59bb4e6eecfd5453fabcf:config.json"
        "3c4d43863abbbf455ec537c726eff7abeb88bb361e3ab23ff0d2d6006f620f74:model.safetensors"
        "ab54b0e481714d358d800ad10366f585841e678f982be3274ea6660e9bedd3eb:model.safetensors.index.json"
    )

    if ! verify_pinned_sha256 --prune "$GEMMA4_DIR" "${gemma4_pins[@]}" >/dev/null 2>&1; then
        echo "Downloading $GEMMA4_REPO@$GEMMA4_REV -> $GEMMA4_DIR"
        download_repo "$GEMMA4_REPO" "$GEMMA4_REV" "$GEMMA4_DIR" "$GEMMA4_VERIFIED"
    fi
    if ! verify_pinned_sha256 "$GEMMA4_DIR" "${gemma4_pins[@]}"; then
        rm -f "$GEMMA4_VERIFIED"
        echo "ERROR: Gemma4 model verification failed in $GEMMA4_DIR" >&2
        exit 1
    fi

    if ! verify_pinned_sha256 --prune "$GEMMA4_DRAFT_DIR" "${draft_pins[@]}" >/dev/null 2>&1; then
        echo "Downloading $GEMMA4_DRAFT_REPO@$GEMMA4_DRAFT_REV -> $GEMMA4_DRAFT_DIR"
        download_repo "$GEMMA4_DRAFT_REPO" "$GEMMA4_DRAFT_REV" "$GEMMA4_DRAFT_DIR" "$GEMMA4_VERIFIED"
    fi
    if ! verify_pinned_sha256 "$GEMMA4_DRAFT_DIR" "${draft_pins[@]}"; then
        rm -f "$GEMMA4_VERIFIED"
        echo "ERROR: Gemma4 assistant verification failed in $GEMMA4_DRAFT_DIR" >&2
        exit 1
    fi

    write_verified "$GEMMA4_VERIFIED" "$(printf 'omlx_version=%s\ngemma4_repo=%s\ngemma4_revision=%s\ngemma4_draft_repo=%s\ngemma4_draft_revision=%s\n' \
        "$OMLX_VERSION" \
        "$GEMMA4_REPO" "$GEMMA4_REV" \
        "$GEMMA4_DRAFT_REPO" "$GEMMA4_DRAFT_REV")"
    echo "  gemma4:      $GEMMA4_DIR"
    echo "  gemma4_mtp:  $GEMMA4_DRAFT_DIR"
}

case "$setup_target" in
    all)
        setup_glimmer
        setup_qwen4
        setup_gemma4
        ;;
    muse)
        setup_glimmer
        ;;
    qwen4)
        setup_qwen4
        ;;
    gemma4)
        setup_gemma4
        ;;
esac
echo "oMLX ready: venv=$VENV"
