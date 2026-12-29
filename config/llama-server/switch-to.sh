#!/bin/bash
# Expands @llamaServer@ / @python3@ at build time.
set -euo pipefail

LLAMA_BIN="@llamaServer@"
PYTHON3="@python3@"
LOCK_FILE="$HOME/.cache/llama-server/switch-to.lock"

# Hold a kernel flock for the script lifetime; released on exit or signal.
if [ -z "${SWITCH_TO_LOCKED:-}" ]; then
    mkdir -p "$(dirname "$LOCK_FILE")"
    exec "$PYTHON3" -c '
import fcntl, os, sys
f = open(sys.argv[1], "w")
try:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    print("switch-to: another instance is running", file=sys.stderr)
    sys.exit(1)
os.dup2(f.fileno(), 3)
os.set_inheritable(3, True)
os.environ["SWITCH_TO_LOCKED"] = "1"
os.execv(sys.argv[2], sys.argv[2:])
' "$LOCK_FILE" "$0" "$@"
fi

# API port for Pi / Pi Roam / SwiftBar.
PORT=18080
# Retired prompt-proxy upstream port; only inspected while its PID file exists.
LEGACY_PORT=18081
LOG="$HOME/.cache/llama-server/llama-server.log"
MAX_LOG_SIZE=104857600
LLAMA_PID_FILE="$HOME/.cache/llama-server/llama-server.pid"
PROXY_PID_FILE="$HOME/.cache/llama-server/llama-prompt-proxy.pid"
STATUS_FILE="$HOME/.cache/llama-server/status.json"
BATCH=4096
UBATCH=1024
STOP_TIMEOUT="${LLAMA_STOP_TIMEOUT:-60}"

# Muse Glimmer via Meta's muse-inference. Its venv, Python packages, selection
# state, and HF cache live under MUSE_INFERENCE_HOME (created by
# setup-muse-inference.sh); nothing is installed in the user/global Python env.
MUSE_INFERENCE_HOME="${MUSE_INFERENCE_HOME:-$HOME/.local/share/muse-inference}"
MUSE_INFERENCE_BIN="$MUSE_INFERENCE_HOME/venv/bin/muse-inference"
MUSE_INFERENCE_MODEL_FILE="$MUSE_INFERENCE_HOME/hf-cache/hub/models--meta-models--Muse-Glimmer-1.5-30B-ExecuTorch/snapshots/e290bb1556dce9ffc4d90b19ee819ea3b5ad89f9/metal-int4-text/model.pte"
MUSE_INFERENCE_MODEL_SIZE=16239454976
MUSE_INFERENCE_VERIFIED_FILE="$MUSE_INFERENCE_HOME/model.verified"

rotate_log() {
    if [ -f "$LOG" ] && [ "$(stat -f%z "$LOG" 2>/dev/null || echo 0)" -gt "$MAX_LOG_SIZE" ]; then
        mv "$LOG" "$LOG.old"
        echo "--- log rotated at $(date) ---"
    fi
}

write_status() {
    local state=$1 alias=${2:-} pid=${3:-} reason=${4:-} msg=${5:-}
    local tmp
    mkdir -p "$(dirname "$STATUS_FILE")"
    tmp=$(mktemp "${STATUS_FILE}.XXXXXX") || return 0
    if "$PYTHON3" - "$tmp" "$state" "$alias" "$pid" "$reason" "$msg" <<'PY'
import json, sys, time
path, state, alias, pid, reason, msg = sys.argv[1:7]
obj = {
    "state": state,
    "alias": alias or None,
    "pid": int(pid) if pid.isdigit() else None,
    "reason": reason or None,
    "message": msg or None,
    "updated": int(time.time()),
}
with open(path, "w") as f:
    json.dump(obj, f, ensure_ascii=False, sort_keys=True)
    f.write("\n")
PY
    then
        mv -f "$tmp" "$STATUS_FILE"
    else
        rm -f "$tmp"
    fi
}

process_start_time() {
    LC_ALL=C TZ=UTC ps -p "$1" -o lstart= 2>/dev/null | sed 's/^ *//' || true
}

is_legacy_server_pid() {
    local pid=$1 comm cmd
    case "$pid" in
        '' | 0* | *[!0-9]*) return 1 ;;
    esac
    kill -0 "$pid" 2>/dev/null || return 1
    comm=$(ps -p "$pid" -o comm= 2>/dev/null || true)
    case "$comm" in
        */llama-server | llama-server) ;;
        *) return 1 ;;
    esac
    cmd=$(ps -p "$pid" -o command= 2>/dev/null || true)
    [[ "$cmd" =~ (^|[[:space:]])--port[[:space:]]${PORT}([[:space:]]|$) ]]
}

is_managed_pid() {
    local pid=$1 expected="" actual file
    case "$pid" in
        '' | 0* | *[!0-9]*) return 1 ;;
    esac
    kill -0 "$pid" 2>/dev/null || return 1
    for file in "$LLAMA_PID_FILE" "$PROXY_PID_FILE"; do
        [ -r "$file" ] || continue
        if [ "$(head -1 "$file" 2>/dev/null || true)" = "$pid" ]; then
            expected=$(sed -n '2p' "$file" 2>/dev/null || true)
            break
        fi
    done
    [ -n "$expected" ] || return 1
    actual=$(process_start_time "$pid")
    [ "$actual" = "$expected" ]
}

kill_server() {
    local pids pid filtered="" alive file_pid pid_file ports_args wait_ticks elapsed
    local term_pids="" groups="" kind
    # Listeners only: `lsof -i :PORT` also matches browser client sockets.
    ports_args="-tiTCP:$PORT"
    # Guard the retired port on its proxy PID file so an unrelated listener on
    # that port is never stopped.
    if [ -e "$PROXY_PID_FILE" ]; then
        ports_args="$ports_args -tiTCP:$LEGACY_PORT"
    fi
    pids=$(lsof $ports_args -sTCP:LISTEN 2>/dev/null || true)
    for pid in $pids; do
        if is_managed_pid "$pid"; then
            filtered="$filtered $pid"
        elif is_legacy_server_pid "$pid"; then
            echo "$(date) stopping legacy llama-server (pid $pid)" >> "$LOG"
            filtered="$filtered $pid"
        else
            echo "ERROR: refusing to kill unrelated listener: $pid $(ps -p "$pid" -o command= 2>/dev/null || true)" >> "$LOG"
        fi
    done
    for pid_file in "$LLAMA_PID_FILE" "$PROXY_PID_FILE"; do
        [ -r "$pid_file" ] || continue
        file_pid=$(head -1 "$pid_file" 2>/dev/null || true)
        case "$file_pid" in
            '' | 0* | *[!0-9]*) continue ;;
        esac
        if is_managed_pid "$file_pid"; then
            case " $filtered " in
                *" $file_pid "*) ;;
                *) filtered="$filtered $file_pid" ;;
            esac
        fi
    done
    if [ -n "$filtered" ]; then
        for pid in $filtered; do
            kind=$(pid_file_kind "$pid" || true)
            if [ "$kind" = "muse-inference" ] && is_our_group_leader "$pid"; then
                groups="$groups $pid"
            else
                term_pids="$term_pids $pid"
            fi
        done
        if [ -n "$term_pids" ]; then
            kill -TERM $term_pids 2>/dev/null || true
        fi
        # muse-inference spawns a worker in the same session; stop the whole
        # process group so no orphaned worker survives, but only after
        # re-checking the PID/start-time/PGID identity and member commands.
        for pid in $groups; do
            if is_our_group_leader "$pid"; then
                signal_process_group "$pid" SIGTERM || kill -TERM "$pid" 2>/dev/null || true
            else
                kill -TERM "$pid" 2>/dev/null || true
            fi
        done
        # Give the server time to save slot/disk caches before forcing exit.
        wait_ticks=$((STOP_TIMEOUT * 2))
        elapsed=0
        for i in $(seq 1 "$wait_ticks"); do
            alive=0
            for pid in $filtered; do
                kill -0 "$pid" 2>/dev/null && alive=1
            done
            for pid in $groups; do
                process_group_alive "$pid" && alive=1
            done
            [ "$alive" -eq 0 ] && break
            sleep 0.5
            elapsed=$((elapsed + 1))
        done
        if [ "$alive" -ne 0 ]; then
            echo "$(date) ERROR: server did not exit within ${STOP_TIMEOUT}s, forcing kill (pids:$filtered)" >> "$LOG"
            for pid in $term_pids; do
                if kill -0 "$pid" 2>/dev/null && is_managed_pid "$pid"; then
                    kill -9 "$pid" 2>/dev/null || true
                fi
            done
            for pid in $groups; do
                signal_process_group "$pid" SIGKILL || true
            done
            sleep 1
        elif [ "$elapsed" -gt 20 ]; then
            echo "$(date) stopped server gracefully in $((elapsed / 2))s" >> "$LOG"
        fi
    fi
    rm -f "$LLAMA_PID_FILE" "$PROXY_PID_FILE"
    if [ -n "$filtered" ]; then
        sleep 1
    fi
}

ports_in_use() {
    lsof -tiTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1
}

write_pid_file() {
    local file=$1 pid=$2 kind=${3:-llama} start
    PID_START_TIME=""
    start=$(process_start_time "$pid")
    if [ -z "$start" ]; then
        echo "ERROR: failed to identify PID $pid" >> "$LOG"
        return 1
    fi
    PID_START_TIME="$start"
    if ! printf '%s\n%s\n%s\n' "$pid" "$start" "$kind" > "$file"; then
        echo "ERROR: failed to write PID file: $file" >> "$LOG"
        return 1
    fi
}

pid_file_kind() {
    local pid=$1 file kind
    for file in "$LLAMA_PID_FILE" "$PROXY_PID_FILE"; do
        [ -r "$file" ] || continue
        if [ "$(head -1 "$file" 2>/dev/null || true)" = "$pid" ]; then
            kind=$(sed -n '3p' "$file" 2>/dev/null || true)
            printf '%s' "${kind:-llama}"
            return 0
        fi
    done
    return 1
}

is_our_group_leader() {
    local pid=$1 pgid
    is_managed_pid "$pid" || return 1
    [ "$(pid_file_kind "$pid" 2>/dev/null || true)" = "muse-inference" ] || return 1
    pgid=$(ps -p "$pid" -o pgid= 2>/dev/null | tr -d ' ' || true)
    [ "$pgid" = "$pid" ]
}

signal_process_group() {
    local pid=$1 sig=$2
    "$PYTHON3" - "$pid" "$sig" <<'PY'
import os, signal, subprocess, sys
pid = int(sys.argv[1])
sig = getattr(signal, sys.argv[2])
allowed = ("muse-inference", "muse_glimmer_batching_worker")
try:
    out = subprocess.check_output(["ps", "-axo", "pid=,pgid=,command="], text=True)
except Exception:
    sys.exit(1)
members = []
for line in out.splitlines():
    parts = line.split(None, 2)
    if len(parts) < 3:
        continue
    try:
        mpid, mpgid = int(parts[0]), int(parts[1])
    except ValueError:
        continue
    if mpgid == pid:
        members.append((mpid, parts[2]))
if not members:
    sys.exit(0)
for mpid, cmd in members:
    if not any(a in cmd for a in allowed):
        print(f"refusing to signal process group {pid}: unexpected member {mpid}: {cmd}", file=sys.stderr)
        sys.exit(1)
try:
    os.killpg(pid, sig)
except ProcessLookupError:
    pass
PY
}

process_group_alive() {
    "$PYTHON3" - "$1" <<'PY'
import subprocess, sys
pid = int(sys.argv[1])
allowed = ("muse-inference", "muse_glimmer_batching_worker")
try:
    out = subprocess.check_output(["ps", "-axo", "pid=,pgid=,command="], text=True)
except Exception:
    sys.exit(1)
for line in out.splitlines():
    parts = line.split(None, 2)
    if len(parts) < 3:
        continue
    try:
        mpgid = int(parts[1])
    except ValueError:
        continue
    if mpgid == pid and any(a in parts[2] for a in allowed):
        sys.exit(0)
sys.exit(1)
PY
}

same_process() {
    local pid=$1 expected=${2:-} ppid
    case "$pid" in
        '' | 0* | *[!0-9]*) return 1 ;;
    esac
    if [ -n "$expected" ]; then
        [ "$(process_start_time "$pid")" = "$expected" ]
        return
    fi
    is_managed_pid "$pid" && return 0
    ppid=$(ps -p "$pid" -o ppid= 2>/dev/null | tr -d ' ' || true)
    [ "$ppid" = "$$" ]
}

stop_pid() {
    local pid=$1 expected=${2:-}
    same_process "$pid" "$expected" || return 0
    kill -TERM "$pid" 2>/dev/null || true
    for i in $(seq 1 10); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.5
    done
    if kill -0 "$pid" 2>/dev/null && same_process "$pid" "$expected"; then
        kill -9 "$pid" 2>/dev/null || true
    fi
}

stop_failed_upstream() {
    local pid=$1 expected=${2:-}
    stop_pid "$pid" "$expected"
    rm -f "$LLAMA_PID_FILE"
}

# Chat model: satost112/Qwen4-35B-A3B-ja-clean (Skillbridge, Apache-2.0) — an
# unofficial Japanese derivative that retunes lm_head and the last six layers only.
# The GGUF is en0002's quantization, and the resolve URL tracks `main`, so verify a
# fresh download against this locally measured digest (a local check, not upstream
# attestation):
#   36078192256 bytes  044009b4ec8215215fbdedf0add576d79bc121a66c69990cc633357307e769ef
#   mkdir -p "$MODEL_DIR_JA" && cd "$MODEL_DIR_JA"
#   curl -L -O https://huggingface.co/en0002/Qwen4-35B-A3B-ja-clean-GGUF/resolve/main/Qwen4-35B-A3B-ja-clean_Q4_K_M.gguf
#   shasum -a 256 Qwen4-35B-A3B-ja-clean_Q4_K_M.gguf
MODEL_DIR_JA="$HOME/.cache/llama-server/models/Qwen4-ja-clean-Q4_K_M"
MODEL_FILE_JA="$MODEL_DIR_JA/Qwen4-35B-A3B-ja-clean_Q4_K_M.gguf"

# Chat model: netprojects/Muse-Glimmer-1.5-30B-GGUF — Meta's Muse Glimmer 1.5 30B
# (Apache-2.0 + Meta Usage Policy) quantized with NetProjects' LayerFit recipe.
# Text only: the repo's mmproj files are not downloaded or loaded. The file tracks
# `main`, so verify a fresh download against the Hugging Face LFS digest:
#   15686287648 bytes  d9d11f3e54d5b180ebe8a7e923fd04d6f0ebe18735cbed7f6c1bd1a49d874303
#   mkdir -p "$MODEL_DIR_MUSE" && cd "$MODEL_DIR_MUSE"
#   curl -L -O https://huggingface.co/netprojects/Muse-Glimmer-1.5-30B-GGUF/resolve/main/Muse-Glimmer-1.5-30B-LayerFit-Q4_K_XL.gguf
#   shasum -a 256 Muse-Glimmer-1.5-30B-LayerFit-Q4_K_XL.gguf
MODEL_DIR_MUSE="$HOME/.cache/llama-server/models/Muse-Glimmer-1.5-30B-LayerFit-Q4_K_XL"
MODEL_FILE_MUSE="$MODEL_DIR_MUSE/Muse-Glimmer-1.5-30B-LayerFit-Q4_K_XL.gguf"

# Official Meta Muse Glimmer 1.5 INT4-Q4_K and bundled DFlash drafter. Both files
# must be verified against the Hugging Face LFS digests before use:
#   https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B-GGUF
MODEL_DIR_MUSE_META="$HOME/.cache/llama-server/models/Muse-Glimmer-1.5-30B-Meta-INT4-Q4_K"
MODEL_FILE_MUSE_META="$MODEL_DIR_MUSE_META/Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf"
DRAFT_FILE_MUSE_META="$MODEL_DIR_MUSE_META/dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf"

# Warmup: pre-compile Metal pipelines and fault model pages into memory.
# lsof has no timeout flag, so the caller's timer bounds it.
# Status: 0 = pid on stdout, 1 = no listener, 2 = inconclusive.
listener_pid() {
    local timeout=$1
    local tmp pid watchdog rc
    tmp=$(mktemp "${TMPDIR:-/tmp}/llama-port.XXXXXX")
    ( lsof -tiTCP:$PORT -sTCP:LISTEN >"$tmp" 2>/dev/null ) & pid=$!
    ( sleep "$timeout"; kill -TERM "$pid" 2>/dev/null ) & watchdog=$!
    rc=0
    wait "$pid" 2>/dev/null || rc=$?
    kill -TERM "$watchdog" 2>/dev/null || true
    wait "$watchdog" 2>/dev/null || true
    head -1 "$tmp"
    rm -f "$tmp"
    if [ "$rc" -eq 143 ]; then
        return 2
    fi
    if [ "$rc" -eq 0 ]; then
        return 0
    fi
    if [ "$rc" -eq 1 ]; then
        return 1
    fi
    return 2
}

warmup_fail() {
    local alias=$1 pid=$2 reason=$3 msg=$4
    echo "$(date) warmup: failed reason=$reason pid=${pid:-none} alias=${alias:-none}: $msg" >> "$LOG"
    kill_server
    write_status failed "$alias" "$pid" "$reason" "$msg"
    return 1
}

warmup_server() {
    local alias=$1 pid=$2
    local found="" lookup_rc=0
    local deadline=$((SECONDS + 300))
    local remaining probe_cap lookup_cap chat_cap warmup_extra=""
    local body http_code curl_rc parse_rc parse_msg
    case "$alias" in
        glimmer_1_5) warmup_extra=',"chat_template_kwargs":{"reasoning_effort":"low"}' ;;
    esac
    echo "$(date) warmup: waiting for server (pid $pid, alias $alias)..." >> "$LOG"
    # A bound port is not readiness: llama.cpp listens before it can serve a
    # chat request and answers 503 until the model is loaded.
    while :; do
        if ! kill -0 "$pid" 2>/dev/null; then
            warmup_fail "$alias" "$pid" startup-failed "server process exited before readiness"
            return 1
        fi
        remaining=$((deadline - SECONDS))
        if [ "$remaining" -lt 1 ]; then
            break
        fi
        lookup_cap=2
        if [ "$remaining" -lt 2 ]; then
            lookup_cap=1
        fi
        lookup_rc=0
        found=$(listener_pid "$lookup_cap") || lookup_rc=$?
        remaining=$((deadline - SECONDS))
        if [ "$remaining" -lt 1 ]; then
            break
        fi
        probe_cap=2
        if [ "$remaining" -lt 2 ]; then
            probe_cap=1
        fi
        if [ "$lookup_rc" -eq 0 ] && [ -n "$found" ] && [ "$found" != "$pid" ]; then
            warmup_fail "$alias" "$pid" startup-failed "port $PORT is held by pid $found, expected $pid"
            return 1
        fi
        if [ "$lookup_rc" -eq 0 ] && [ "$found" = "$pid" ] && curl -fsS --max-time "$probe_cap" -o /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null; then
            break
        fi
        if [ $((deadline - SECONDS)) -lt 1 ]; then
            break
        fi
        sleep 1
    done
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -lt 1 ]; then
        warmup_fail "$alias" "$pid" timeout "timed out waiting for server readiness"
        return 1
    fi
    if [ -z "$found" ] || [ "$found" != "$pid" ]; then
        warmup_fail "$alias" "$pid" timeout "listener on port $PORT is not pid $pid"
        return 1
    fi
    if [ "$remaining" -lt 10 ]; then
        warmup_fail "$alias" "$pid" timeout "not enough time left for warmup response (${remaining}s)"
        return 1
    fi
    chat_cap=$((remaining - 5))
    body=$(mktemp "${TMPDIR:-/tmp}/llama-warmup.XXXXXX")
    echo "$(date) warmup: sending request (pid $pid, alias $alias, cap ${chat_cap}s, ${remaining}s left)..." >> "$LOG"
    http_code=$(curl -sS --max-time "$chat_cap" -o "$body" -w '%{http_code}' \
        -H "Content-Type: application/json" \
        -d "{\"model\":\"$alias\",\"messages\":[{\"role\":\"system\",\"content\":\"You are a helpful assistant.\"},{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":32,\"temperature\":0${warmup_extra}}" \
        "http://127.0.0.1:$PORT/v1/chat/completions" 2>/dev/null 3>&-) && curl_rc=0 || curl_rc=$?
    if [ "$curl_rc" -ne 0 ]; then
        rm -f "$body"
        if [ "$curl_rc" -eq 28 ]; then
            warmup_fail "$alias" "$pid" timeout "warmup chat request timed out"
        else
            warmup_fail "$alias" "$pid" generation-failed "warmup curl failed with exit $curl_rc"
        fi
        return 1
    fi
    if [ "$http_code" != "200" ]; then
        local detail
        detail=$(head -c 300 "$body" 2>/dev/null | tr '\n' ' ' || true)
        rm -f "$body"
        warmup_fail "$alias" "$pid" generation-failed "HTTP $http_code from chat completion: $detail"
        return 1
    fi
    parse_rc=0
    parse_msg=$("$PYTHON3" - "$body" "$alias" <<'PY' 2>&1
import json, sys
path, alias = sys.argv[1:3]
try:
    with open(path) as f:
        obj = json.load(f)
except Exception as e:
    print(f"invalid JSON response: {e}")
    sys.exit(3)
model = obj.get("model")
if model != alias:
    print(f"response model {model!r} does not match {alias!r}")
    sys.exit(2)
if obj.get("error"):
    print(f"response error: {obj.get('error')}")
    sys.exit(3)
choices = obj.get("choices") or []
if not choices:
    print("response has no choices")
    sys.exit(3)
msg = (choices[0] or {}).get("message") or {}
if not (msg.get("content") or msg.get("reasoning_content") or msg.get("reasoning") or msg.get("tool_calls")):
    print(f"response generated no content/reasoning/tool_calls (finish_reason={(choices[0] or {}).get('finish_reason')!r})")
    sys.exit(3)
PY
    ) || parse_rc=$?
    rm -f "$body"
    if [ "$parse_rc" -eq 2 ]; then
        warmup_fail "$alias" "$pid" wrong-model "$parse_msg"
        return 1
    fi
    if [ "$parse_rc" -ne 0 ]; then
        warmup_fail "$alias" "$pid" generation-failed "$parse_msg"
        return 1
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
        warmup_fail "$alias" "$pid" startup-failed "server exited after warmup response"
        return 1
    fi
    write_status ready "$alias" "$pid" "" ""
    echo "$(date) warmup: done (pid $pid, alias $alias)" >> "$LOG"
    return 0
}

require_file() {
    local label=$1 file=$2
    if [ ! -f "$file" ]; then
        echo "ERROR: $label not found: $file" | tee -a "$LOG" >&2
        return 1
    fi
}

# Build the shared argument list once so both local and HF start paths use the
# same flags. Callers may override UBATCH/CACHE_RAM per model.
launch_server() {
    local mode=$1 source=$2 alias=$3 cache_ram=$4
    shift 4
    local -a common_args=(
        -ngl 99 --flash-attn on
        -b "$BATCH" -ub "$UBATCH"
        --cache-type-k q4_0 --cache-type-v q4_0
        --parallel 1
        --cache-reuse 0 --cache-ram "$cache_ram"
        --slot-save-path "$HOME/.cache/llama-server-slots"
        --jinja
        --no-ui
        --host 127.0.0.1 --port "$PORT"
    )
    mkdir -p "$(dirname "$LOG")"
    rotate_log
    nohup "$LLAMA_BIN" \
        "$mode" "$source" \
        --alias "$alias" \
        "$@" \
        "${common_args[@]}" \
        >> "$LOG" 2>&1 3>&- &
    local llama_pid=$!
    if ! write_pid_file "$LLAMA_PID_FILE" "$llama_pid"; then
        stop_failed_upstream "$llama_pid" "${PID_START_TIME:-}"
        return 1
    fi
    write_status starting "$alias" "$llama_pid" "" ""
    SERVER_PID=$llama_pid
}

start_model() {
    local hf_repo=$1
    local alias=$2
    local cache_ram=$3
    shift 3
    kill_server
    if ports_in_use; then
        echo "ERROR: port $PORT is still in use" >> "$LOG"
        write_status failed "$alias" "" startup-failed "port $PORT is still in use"
        return 1
    fi
    launch_server -hf "$hf_repo" "$alias" "$cache_ram" "$@"
}

start_model_local() {
    local model_file=$1
    local alias=$2
    local cache_ram=$3
    shift 3
    if ! require_file "model file" "$model_file"; then
        return 1
    fi
    # llama.cpp opens a split GGUF shard by shard, but only after the running
    # server was stopped, so check the set before kill_server.
    case "$model_file" in
        *-00001-of-*.gguf)
            local shard_total=${model_file#*-00001-of-}
            shard_total=${shard_total%.gguf}
            local i shard
            for ((i = 1; i <= 10#$shard_total; i++)); do
                shard=$(printf '%s-%05d-of-%s.gguf' "${model_file%-00001-of-*}" "$i" "$shard_total")
                if ! require_file "model shard" "$shard"; then
                    return 1
                fi
            done
            ;;
    esac
    kill_server
    if ports_in_use; then
        echo "ERROR: port $PORT is still in use" >> "$LOG"
        write_status failed "$alias" "" startup-failed "port $PORT is still in use"
        return 1
    fi
    launch_server -m "$model_file" "$alias" "$cache_ram" "$@"
}

require_muse_inference() {
    if [ ! -x "$MUSE_INFERENCE_BIN" ]; then
        local hint="$HOME/.config/llama-server/setup-muse-inference.sh"
        echo "ERROR: muse-inference is not installed: $MUSE_INFERENCE_BIN" | tee -a "$LOG" >&2
        echo "ERROR: run $hint first" | tee -a "$LOG" >&2
        return 1
    fi
    if ! require_file "muse-inference model" "$MUSE_INFERENCE_MODEL_FILE"; then
        local hint="$HOME/.config/llama-server/setup-muse-inference.sh"
        echo "ERROR: run $hint to download the model" | tee -a "$LOG" >&2
        return 1
    fi
    if [ ! -f "$MUSE_INFERENCE_VERIFIED_FILE" ]; then
        local hint="$HOME/.config/llama-server/setup-muse-inference.sh"
        echo "ERROR: muse-inference model is not verified; run $hint" | tee -a "$LOG" >&2
        return 1
    fi
    local actual_size
    actual_size=$(/usr/bin/stat -L -f%z "$MUSE_INFERENCE_MODEL_FILE" 2>/dev/null || echo 0)
    if [ "$actual_size" != "$MUSE_INFERENCE_MODEL_SIZE" ]; then
        local hint="$HOME/.config/llama-server/setup-muse-inference.sh"
        echo "ERROR: muse-inference model size mismatch ($actual_size); run $hint" | tee -a "$LOG" >&2
        return 1
    fi
}

launch_muse_inference() {
    local alias=$1
    shift 1
    mkdir -p "$(dirname "$LOG")" "$MUSE_INFERENCE_HOME/home/.cache" "$MUSE_INFERENCE_HOME/home/.local/share"
    rotate_log
    nohup env \
        HOME="$MUSE_INFERENCE_HOME/home" \
        XDG_CACHE_HOME="$MUSE_INFERENCE_HOME/home/.cache" \
        XDG_DATA_HOME="$MUSE_INFERENCE_HOME/home/.local/share" \
        HF_HOME="$MUSE_INFERENCE_HOME/hf-cache" \
        HF_HUB_CACHE="$MUSE_INFERENCE_HOME/hf-cache/hub" \
        HF_HUB_OFFLINE=1 \
        HF_HUB_DISABLE_TELEMETRY=1 \
        PYTHONNOUSERSITE=1 \
        PYTHONUNBUFFERED=1 \
        "$PYTHON3" -c '
import os, sys
try:
    os.setsid()
except OSError as exc:
    print(f"muse-inference: setsid failed: {exc}", file=sys.stderr)
    sys.exit(1)
os.execv(sys.argv[1], sys.argv[1:])
' "$MUSE_INFERENCE_BIN" serve \
        --host 127.0.0.1 \
        --port "$PORT" \
        --concurrency 1 \
        --context 65536 \
        --dflash \
        --dflash-n-draft 7 \
        "$@" \
        >> "$LOG" 2>&1 3>&- &
    local muse_pid=$!
    if ! write_pid_file "$LLAMA_PID_FILE" "$muse_pid" "muse-inference"; then
        stop_failed_upstream "$muse_pid" "${PID_START_TIME:-}"
        return 1
    fi
    write_status starting "$alias" "$muse_pid" "" ""
    SERVER_PID=$muse_pid
}

start_muse_inference() {
    local alias=$1
    shift 1
    require_muse_inference || return 1
    kill_server
    if ports_in_use; then
        echo "ERROR: port $PORT is still in use" >> "$LOG"
        write_status failed "$alias" "" startup-failed "port $PORT is still in use"
        return 1
    fi
    launch_muse_inference "$alias" "$@"
}

check_official_muse_files() {
    require_file "Muse official model" "$MODEL_FILE_MUSE_META" || return 1
    require_file "Muse DFlash draft model" "$DRAFT_FILE_MUSE_META" || return 1
}

first_param=${1:-}
first_param=${first_param#param1=}
case "${first_param:-qwen4}" in
    qwen4)
        # The 20B per-layer token table would otherwise take a Metal buffer.
        UBATCH=512
        start_model_local \
            "$MODEL_FILE_JA" \
            "qwen4-35b-a3b-ja-clean" \
            4096 \
            -c 131072 \
            -ot 'per_layer_token_embd\.weight=CPU' \
            --temp 0.7 --top-p 0.8 --top-k 20 --presence-penalty 1.5 \
            --chat-template-kwargs '{"enable_thinking":false}' \
            --no-mmproj
        warmup_server "qwen4-35b-a3b-ja-clean" "$SERVER_PID"
        ;;
    gemma4)
        # --hf-file: the repo's single model file has no :quant tag.
        # mlock keeps the mmap'd weights resident under memory pressure.
        start_model \
            "google/gemma-4-26B-A4B-it-qat-q4_0-gguf" \
            "gemma4-26b-a4b-it-qat-q4_0" \
            0 \
            --hf-file gemma-4-26B_q4_0-it.gguf \
            -c 262144 \
            -lm mmap+mlock \
            --temp 1.0 --top-p 0.95 --top-k 64 \
            --reasoning off
        warmup_server "gemma4-26b-a4b-it-qat-q4_0" "$SERVER_PID"
        ;;
    muse | muse-glimmer)
        # Meta's muse-inference engine (macOS 26.2+), 64K context, DFlash2 with
        # the default 7 draft tokens. The isolated venv/model are installed by
        # setup-muse-inference.sh; llama.cpp remains the engine for Qwen/Gemma.
        start_muse_inference "glimmer_1_5"
        warmup_server "glimmer_1_5" "$SERVER_PID"
        ;;
    muse-llama)
        # llama.cpp fallback using the existing LayerFit model (1M context).
        start_model_local \
            "$MODEL_FILE_MUSE" \
            "muse-glimmer-1.5-30b-layerfit-q4_k_xl" \
            0 \
            -c 1048576 \
            --temp 1.0 --top-p 0.95 --top-k 64 \
            --reasoning-effort low \
            --no-mmproj
        warmup_server "muse-glimmer-1.5-30b-layerfit-q4_k_xl" "$SERVER_PID"
        ;;
    muse-meta)
        # Experimental Meta official INT4-Q4_K at 32K, text only.
        check_official_muse_files || exit 1
        start_model_local \
            "$MODEL_FILE_MUSE_META" \
            "muse-glimmer-1.5-30b-meta-int4-q4k" \
            0 \
            -c 32768 \
            --temp 1.0 --top-p 0.95 --top-k 64 \
            --reasoning-effort low \
            --no-mmproj
        warmup_server "muse-glimmer-1.5-30b-meta-int4-q4k" "$SERVER_PID"
        ;;
    muse-dflash)
        # Experimental Meta official INT4-Q4_K + bundled DFlash drafter at 32K.
        check_official_muse_files || exit 1
        start_model_local \
            "$MODEL_FILE_MUSE_META" \
            "muse-glimmer-1.5-30b-meta-int4-q4k-dflash" \
            0 \
            -c 32768 \
            --temp 1.0 --top-p 0.95 --top-k 64 \
            --reasoning-effort low \
            --no-mmproj \
            --model-draft "$DRAFT_FILE_MUSE_META" \
            --spec-type draft-dflash --spec-draft-n-max 15 -ngld 99
        warmup_server "muse-glimmer-1.5-30b-meta-int4-q4k-dflash" "$SERVER_PID"
        ;;
    stopped)
        kill_server
        write_status stopped "" "" "user-stop" ""
        ;;
    *)
        echo "ERROR: Unknown model: $first_param" >> "$LOG"
        exit 1
        ;;
esac

echo "Switched to model: $first_param"
