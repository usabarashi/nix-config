#!/bin/bash
set -euo pipefail

LLAMA_BIN="@llamaServer@"
PYTHON3="@python3@"
OMLX_LAUNCHER="@omlxLauncher@"
LOCK_FILE="$HOME/.cache/llama-server/switch-to.lock"

# Hold a flock for the script lifetime; released on exit or signal.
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

if [ -z "${LLAMA_ARG_THREADS:-}" ]; then
    p_cores=$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || true)
    case "$p_cores" in
        '' | *[!0-9]* | 0) ;;
        *) export LLAMA_ARG_THREADS="$p_cores" ;;
    esac
fi

# oMLX venv, models, adapters, and cache live under OMLX_HOME
# (created by setup-omlx.sh).
OMLX_HOME="${OMLX_HOME:-$HOME/.local/share/omlx}"
OMLX_PYTHON="$OMLX_HOME/venv/bin/python"
OMLX_MODELS_DIR="$OMLX_HOME/models"
OMLX_ADAPTERS_DIR="$OMLX_HOME/adapters"
OMLX_GLIMMER_DIR="$OMLX_MODELS_DIR/glimmer_1_5"
OMLX_GLIMMER_DRAFT_DIR="$OMLX_MODELS_DIR/dflash-glimmer-1.5-fp16"
OMLX_GLIMMER_VERIFIED="$OMLX_HOME/glimmer_1_5.verified"
OMLX_QWEN4_DIR="$OMLX_MODELS_DIR/qwen4_35b_a3b"
OMLX_QWEN4_LORA_DIR="$OMLX_ADAPTERS_DIR/qwen4-multilingual-fix/peft"
OMLX_QWEN4_VERIFIED="$OMLX_HOME/qwen4_35b_a3b.verified"
OMLX_GEMMA4_DIR="$OMLX_MODELS_DIR/gemma4_26b_a4b"
OMLX_GEMMA4_DRAFT_DIR="$OMLX_MODELS_DIR/assistant-gemma4-26b-a4b-qat-4bit"
OMLX_GEMMA4_VERIFIED="$OMLX_HOME/gemma4_26b_a4b.verified"
OMLX_BASE_DIR="$OMLX_HOME/base"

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
            if { [ "$kind" = "omlx" ] || [ "$kind" = "muse-inference" ]; } && is_our_group_leader "$pid"; then
                groups="$groups $pid"
            else
                term_pids="$term_pids $pid"
            fi
        done
        if [ -n "$term_pids" ]; then
            kill -TERM $term_pids 2>/dev/null || true
        fi
        # oMLX / muse-inference run in their own session; stop the whole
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
    local pid=$1 pgid kind
    is_managed_pid "$pid" || return 1
    kind=$(pid_file_kind "$pid" 2>/dev/null || true)
    [ "$kind" = "omlx" ] || [ "$kind" = "muse-inference" ] || return 1
    pgid=$(ps -p "$pid" -o pgid= 2>/dev/null | tr -d ' ' || true)
    [ "$pgid" = "$pid" ]
}

signal_process_group() {
    local pid=$1 sig=$2
    "$PYTHON3" - "$pid" "$sig" <<'PY'
import os, signal, subprocess, sys
pid = int(sys.argv[1])
sig = getattr(signal, sys.argv[2])
allowed = ("omlx-serve-m2.py", "omlx", "muse-inference", "muse_glimmer_batching_worker")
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
allowed = ("omlx-serve-m2.py", "omlx", "muse-inference", "muse_glimmer_batching_worker")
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
        qwen4_35b_a3b) warmup_extra=',"chat_template_kwargs":{"enable_thinking":false}' ;;
        gemma4_26b_a4b) warmup_extra=',"chat_template_kwargs":{"enable_thinking":false,"preserve_thinking":false}' ;;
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
        write_status failed "$alias" "" startup-failed "failed to record server PID"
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

require_omlx() {
    local alias=$1
    local hint="$HOME/.config/llama-server/setup-omlx.sh"
    if [ ! -x "$OMLX_PYTHON" ]; then
        echo "ERROR: oMLX is not installed: $OMLX_PYTHON" | tee -a "$LOG" >&2
        echo "ERROR: run $hint first" | tee -a "$LOG" >&2
        return 1
    fi
    case "$alias" in
        glimmer_1_5)
            if ! require_file "oMLX target config" "$OMLX_GLIMMER_DIR/config.json" ||
               ! require_file "oMLX target index" "$OMLX_GLIMMER_DIR/model.safetensors.index.json" ||
               ! require_file "oMLX draft model" "$OMLX_GLIMMER_DRAFT_DIR/model.safetensors"; then
                echo "ERROR: run $hint muse to download the model" | tee -a "$LOG" >&2
                return 1
            fi
            if [ ! -f "$OMLX_GLIMMER_VERIFIED" ]; then
                echo "ERROR: glimmer_1_5 is not verified; run $hint muse" | tee -a "$LOG" >&2
                return 1
            fi
            ;;
        qwen4_35b_a3b)
            if ! require_file "oMLX Qwen4 config" "$OMLX_QWEN4_DIR/config.json" ||
               ! require_file "oMLX Qwen4 index" "$OMLX_QWEN4_DIR/model.safetensors.index.json" ||
               ! require_file "oMLX Qwen4 LoRA config" "$OMLX_QWEN4_LORA_DIR/adapter_config.json" ||
               ! require_file "oMLX Qwen4 LoRA weights" "$OMLX_QWEN4_LORA_DIR/adapter_model.safetensors"; then
                echo "ERROR: run $hint qwen4 to download the model" | tee -a "$LOG" >&2
                return 1
            fi
            if [ ! -f "$OMLX_QWEN4_VERIFIED" ]; then
                echo "ERROR: qwen4_35b_a3b is not verified; run $hint qwen4" | tee -a "$LOG" >&2
                return 1
            fi
            ;;
        gemma4_26b_a4b)
            if ! require_file "oMLX Gemma4 config" "$OMLX_GEMMA4_DIR/config.json" ||
               ! require_file "oMLX Gemma4 index" "$OMLX_GEMMA4_DIR/model.safetensors.index.json" ||
               ! require_file "oMLX Gemma4 assistant" "$OMLX_GEMMA4_DRAFT_DIR/model.safetensors"; then
                echo "ERROR: run $hint gemma4 to download the model" | tee -a "$LOG" >&2
                return 1
            fi
            if [ ! -f "$OMLX_GEMMA4_VERIFIED" ]; then
                echo "ERROR: gemma4_26b_a4b is not verified; run $hint gemma4" | tee -a "$LOG" >&2
                return 1
            fi
            ;;
        *)
            echo "ERROR: unknown oMLX model alias: $alias" | tee -a "$LOG" >&2
            return 1
            ;;
    esac
}

write_omlx_config() {
    local alias=$1
    mkdir -p "$OMLX_BASE_DIR"
    "$PYTHON3" - "$OMLX_BASE_DIR" "$alias" "$OMLX_GLIMMER_DRAFT_DIR" "$OMLX_QWEN4_LORA_DIR" "$OMLX_GEMMA4_DRAFT_DIR" <<'PY'
import json, os, pathlib, sys, tempfile

base_dir = pathlib.Path(sys.argv[1])
active_alias = sys.argv[2]
glimmer_draft_dir = sys.argv[3]
qwen4_lora_dir = sys.argv[4]
gemma4_draft_dir = sys.argv[5]

def write_atomic(path: pathlib.Path, obj: dict) -> None:
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(obj, f, indent=2)
            f.write("\n")
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

settings = {
    "scheduler": {
        "max_concurrent_requests": 1,
        "chunked_prefill": True,
    },
    "memory": {
        "prefill_memory_guard": True,
        "memory_guard_tier": "custom",
        "memory_guard_custom_ceiling_gb": 26.0,
        "prefill_safe_zone_ratio": 0.78,
        "prefill_min_chunk_tokens": 64,
    },
    "cache": {
        "enabled": True,
        "hot_cache_only": False,
        "ssd_cache_max_size": "16GB",
        "hot_cache_max_size": "1GB",
        "hot_cache_write_through": False,
    },
}

model_settings = {
    "version": 4,
    "models": {
        "glimmer_1_5": {
            "is_hidden": active_alias != "glimmer_1_5",
            "temperature": 1.0,
            "top_p": 0.95,
            "top_k": 64,
            "dflash_enabled": True,
            "dflash_draft_model": glimmer_draft_dir,
            "dflash_draft_quant_enabled": False,
            "dflash_block_size": 8,
            "dflash_verify_mode": "adaptive",
            "dflash_draft_window_size": 512,
            "turboquant_kv_enabled": False,
        },
        "dflash-glimmer-1.5-fp16": {
            "is_hidden": True,
        },
        "qwen4_35b_a3b": {
            "is_hidden": active_alias != "qwen4_35b_a3b",
            "temperature": 0.7,
            "top_p": 0.8,
            "top_k": 20,
            "presence_penalty": 0.5,
            "qwen4_ple_ssd_offload": True,
            "trust_remote_code": True,
            "mtp_enabled": True,
            "lora_adapter": qwen4_lora_dir,
            "turboquant_kv_enabled": False,
        },
        "gemma4_26b_a4b": {
            "is_hidden": active_alias != "gemma4_26b_a4b",
            "temperature": 1.0,
            "top_p": 0.95,
            "top_k": 64,
            "vlm_mtp_enabled": True,
            "vlm_mtp_draft_model": gemma4_draft_dir,
            "turboquant_kv_enabled": False,
        },
        "assistant-gemma4-26b-a4b-qat-4bit": {
            "is_hidden": True,
        },
    },
}

write_atomic(base_dir / "settings.json", settings)
write_atomic(base_dir / "model_settings.json", model_settings)
PY
}

launch_omlx() {
    local alias=$1
    shift 1
    mkdir -p "$(dirname "$LOG")" "$OMLX_BASE_DIR"
    rotate_log
    nohup env \
        HF_HUB_OFFLINE=1 \
        HF_HUB_DISABLE_TELEMETRY=1 \
        PYTHONNOUSERSITE=1 \
        PYTHONUNBUFFERED=1 \
        "$PYTHON3" -c '
import os, sys
try:
    os.setsid()
except OSError as exc:
    print(f"omlx: setsid failed: {exc}", file=sys.stderr)
    sys.exit(1)
os.execv(sys.argv[1], sys.argv[1:])
' "$OMLX_PYTHON" "$OMLX_LAUNCHER" serve \
        --model-dir "$OMLX_MODELS_DIR" \
        --base-path "$OMLX_BASE_DIR" \
        --host 127.0.0.1 \
        --port "$PORT" \
        --headless \
        --no-hf-cache \
        --max-concurrent-requests 1 \
        --log-level info \
        "$@" \
        >> "$LOG" 2>&1 3>&- &
    local omlx_pid=$!
    if ! write_pid_file "$LLAMA_PID_FILE" "$omlx_pid" "omlx"; then
        stop_failed_upstream "$omlx_pid" "${PID_START_TIME:-}"
        write_status failed "$alias" "" startup-failed "failed to record server PID"
        return 1
    fi
    write_status starting "$alias" "$omlx_pid" "" ""
    SERVER_PID=$omlx_pid
}

start_omlx() {
    local alias=$1
    shift 1
    require_omlx "$alias" || return 1
    kill_server
    if ports_in_use; then
        echo "ERROR: port $PORT is still in use" >> "$LOG"
        write_status failed "$alias" "" startup-failed "port $PORT is still in use"
        return 1
    fi
    write_omlx_config "$alias" || return 1
    launch_omlx "$alias" "$@"
}

first_param=${1:-}
first_param=${first_param#param1=}
case "${first_param:-qwen4}" in
    qwen4)
        start_omlx "qwen4_35b_a3b"
        warmup_server "qwen4_35b_a3b" "$SERVER_PID"
        ;;
    gemma4)
        start_omlx "gemma4_26b_a4b"
        warmup_server "gemma4_26b_a4b" "$SERVER_PID"
        ;;
    muse | muse-glimmer)
        start_omlx "glimmer_1_5"
        warmup_server "glimmer_1_5" "$SERVER_PID"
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
