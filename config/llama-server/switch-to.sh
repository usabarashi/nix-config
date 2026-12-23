#!/bin/bash
# Expands @llamaServer@ / @llamaServerQwen4@ / @promptProxy@ / @python3@ at build time.
set -euo pipefail

LLAMA_BIN="@llamaServer@"
# packages/llama-cpp-qwen4.nix = nixpkgs' build plus the Web UI date patch.
LLAMA_BIN_QWEN4="@llamaServerQwen4@"
# Injects the current date/time and web-search system prompt per request.
PROMPT_PROXY_BIN="@promptProxy@"
PYTHON3="@python3@"
LOCK_FILE="$HOME/.cache/llama-server/switch-to.lock"

# Hold a kernel flock for the lifetime of this script (fd 3). It is released
# automatically on exit or signal, so concurrent switches serialize cleanly.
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

# Public port (Web UI / Pi / SwiftBar); llama-server listens on UPSTREAM_PORT.
PORT=18080
UPSTREAM_PORT=18081
LOG="$HOME/.cache/llama-server/llama-server.log"
MAX_LOG_SIZE=104857600
WEBUI_CONFIG="$HOME/.config/llama-server/webui.json"
WEBUI_DEFAULTS="$HOME/.config/llama-server/webui-defaults.json"
LLAMA_PID_FILE="$HOME/.cache/llama-server/llama-server.pid"
PROXY_PID_FILE="$HOME/.cache/llama-server/llama-prompt-proxy.pid"
BATCH=4096
UBATCH=1024

# PLaMo reads the first system message as translation `context`, so the plamo-*
# cases pass their own instead of this default. This is the static Web UI
# default; the prompt proxy rewrites /props and chat requests with the current
# date/time on every request.
webui_config() {
    local system_message=${1:-}
    if [ -z "$system_message" ]; then
        system_message="Today is $(date '+%Y-%m-%d'). The current time is approximately $(date '+%H:%M'). Treat this as the current date and time for all references.

You have web search tools. For current or changing information (news, weather, prices, recent events, software versions) or any factual detail you are unsure about or that may have changed, you MUST call websearch_search before answering. Use websearch_read_page when the snippets are insufficient. Never answer such questions from memory alone and never claim you cannot search the web while websearch_search is available. Cite only sources you actually consulted, including the source URL(s) from the search results. For stable, well-established facts, answer directly. If a tool is unavailable or the evidence is insufficient, say what remains unverified rather than guessing."
    fi

    mkdir -p "$(dirname "$WEBUI_CONFIG")"
    WEBUI_SYSTEM_MESSAGE="$system_message" \
        WEBUI_DEFAULTS_PATH="$WEBUI_DEFAULTS" \
        WEBUI_CONFIG_PATH="$WEBUI_CONFIG" \
        "$PYTHON3" -c "
import json, os

defaults_path = os.environ['WEBUI_DEFAULTS_PATH']
runtime_path = os.environ['WEBUI_CONFIG_PATH']

if os.path.exists(defaults_path):
    with open(defaults_path) as f:
        cfg = json.load(f)
else:
    cfg = {}

# Add any runtime-only keys (e.g., mcpServers configured via Web UI)
# that don't exist in defaults — defaults always take priority.
if os.path.exists(runtime_path):
    with open(runtime_path) as f:
        existing = json.load(f)
    for k, v in existing.items():
        if k not in cfg:
            cfg[k] = v

cfg['systemMessage'] = os.environ['WEBUI_SYSTEM_MESSAGE']

with open(runtime_path, 'w') as f:
    json.dump(cfg, f, indent=2)
    f.write('\n')
" && [ -f "$WEBUI_CONFIG" ]
}

rotate_log() {
    if [ -f "$LOG" ] && [ "$(stat -f%z "$LOG" 2>/dev/null || echo 0)" -gt "$MAX_LOG_SIZE" ]; then
        mv "$LOG" "$LOG.old"
        echo "--- log rotated at $(date) ---"
    fi
}

process_start_time() {
    LC_ALL=C TZ=UTC ps -p "$1" -o lstart= 2>/dev/null | sed 's/^ *//' || true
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
    local pids pid filtered="" alive file_pid pid_file
    # Listeners only: `lsof -i :PORT` also matches browser client sockets.
    pids=$(lsof -tiTCP:$PORT -tiTCP:$UPSTREAM_PORT -sTCP:LISTEN 2>/dev/null || true)
    for pid in $pids; do
        if is_managed_pid "$pid"; then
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
        kill -TERM $filtered 2>/dev/null || true
        for i in $(seq 1 10); do
            alive=0
            for pid in $filtered; do
                kill -0 "$pid" 2>/dev/null && alive=1
            done
            [ "$alive" -eq 0 ] && break
            sleep 1
        done
        for pid in $filtered; do
            if kill -0 "$pid" 2>/dev/null && is_managed_pid "$pid"; then
                kill -9 "$pid" 2>/dev/null || true
            fi
        done
    fi
    rm -f "$LLAMA_PID_FILE" "$PROXY_PID_FILE"
    sleep 1
}

ports_in_use() {
    lsof -tiTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1 ||
        lsof -tiTCP:$UPSTREAM_PORT -sTCP:LISTEN >/dev/null 2>&1
}

write_pid_file() {
    local file=$1 pid=$2 start
    PID_START_TIME=""
    start=$(process_start_time "$pid")
    if [ -z "$start" ]; then
        echo "ERROR: failed to identify PID $pid" >> "$LOG"
        return 1
    fi
    PID_START_TIME="$start"
    if ! printf '%s\n%s\n' "$pid" "$start" > "$file"; then
        echo "ERROR: failed to write PID file: $file" >> "$LOG"
        return 1
    fi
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

start_proxy() {
    local proxy_pid lsof_pids
    PROMPT_PROXY_PORT="$PORT" \
        PROMPT_PROXY_UPSTREAM="http://127.0.0.1:$UPSTREAM_PORT" \
        nohup "$PROMPT_PROXY_BIN" --llama-prompt-proxy >> "$LOG" 2>&1 3>&- &
    proxy_pid=$!
    if ! write_pid_file "$PROXY_PID_FILE" "$proxy_pid"; then
        stop_pid "$proxy_pid" "${PID_START_TIME:-}"
        return 1
    fi
    for i in $(seq 1 25); do
        lsof_pids=$(lsof -tiTCP:$PORT -sTCP:LISTEN 2>/dev/null || true)
        if printf '%s\n' "$lsof_pids" | grep -Fxq "$proxy_pid"; then
            return 0
        fi
        kill -0 "$proxy_pid" 2>/dev/null || break
        sleep 0.2
    done
    echo "ERROR: prompt proxy failed to listen on $PORT" >> "$LOG"
    stop_pid "$proxy_pid"
    rm -f "$PROXY_PID_FILE"
    return 1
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
WARMUP_MARKER="/tmp/llama-server-warmup.${UID}"

# Warmup: pre-compile Metal pipelines and fault model pages into memory
# lsof has no timeout flag, so the caller's timer bounds it.
# Status: 0 = pid on stdout, 1 = no listener, 2 = inconclusive.
listener_pid() {
    local timeout=$1
    local tmp pid watchdog rc
    tmp=$(mktemp "${TMPDIR:-/tmp}/llama-port.XXXXXX")
    ( lsof -tiTCP:$UPSTREAM_PORT -sTCP:LISTEN >"$tmp" 2>/dev/null ) & pid=$!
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
    local msg=$1
    echo "$(date) warmup: $msg" >> "$LOG"
    kill_server
    return 1
}

warmup_server() {
    local pid="" found="" lookup_rc=0
    local deadline=$((SECONDS + 300))
    local remaining probe_cap lookup_cap warmed_pid=""
    echo "$(date) warmup: waiting for server..." >> "$LOG"
    # A bound port is not readiness: llama.cpp listens before it can serve a
    # chat request and answers 503 until the model is loaded.
    while :; do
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
        if [ "$lookup_rc" -eq 0 ]; then
            pid="$found"
        fi
        remaining=$((deadline - SECONDS))
        if [ "$remaining" -lt 1 ]; then
            break
        fi
        probe_cap=2
        if [ "$remaining" -lt 2 ]; then
            probe_cap=1
        fi
        if [ "$lookup_rc" -eq 0 ] && [ -n "$pid" ] && curl -fsS --max-time "$probe_cap" -o /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null; then
            break
        fi
        if [ $((deadline - SECONDS)) -lt 1 ]; then
            break
        fi
        sleep 1
    done
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -lt 1 ]; then
        warmup_fail "timeout waiting for server (budget spent)"
        return 1
    fi
    if [ -z "$pid" ]; then
        warmup_fail "timeout waiting for server (no listener)"
        return 1
    fi
    read -r warmed_pid < "$WARMUP_MARKER" 2>/dev/null || true
    if [ "${warmed_pid:-}" = "$pid" ]; then
        echo "$(date) warmup: already warmed (pid $pid)" >> "$LOG"
        return 0
    fi
    if [ "$remaining" -lt 7 ]; then
        echo "$(date) warmup: skipped, ${remaining}s left after readiness (pid $pid)" >> "$LOG"
        return 0
    fi
    chat_cap=$((remaining - 5))
    echo "$(date) warmup: sending request (pid $pid, cap ${chat_cap}s, ${remaining}s left)..." >> "$LOG"
    if curl --fail -sS --max-time "$chat_cap" -H "Content-Type: application/json" \
        -d '{"messages":[{"role":"system","content":"You are a helpful assistant."},{"role":"user","content":"Hello"}],"max_tokens":256,"temperature":0}' \
        "http://127.0.0.1:$PORT/v1/chat/completions" >/dev/null 2>&1; then
        printf "%s\n" "$pid" > "$WARMUP_MARKER"
        echo "$(date) warmup: done" >> "$LOG"
        return 0
    fi
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -lt 1 ]; then
        warmup_fail "could not confirm server health (budget spent, pid $pid)"
        return 1
    fi
    lookup_cap=2
    if [ "$remaining" -lt 2 ]; then
        lookup_cap=1
    fi
    lookup_rc=0
    found=$(listener_pid "$lookup_cap") || lookup_rc=$?
    if [ "$lookup_rc" -eq 2 ]; then
        warmup_fail "could not confirm server health (lookup inconclusive, pid $pid)"
        return 1
    fi
    if [ "$lookup_rc" -eq 1 ]; then
        warmup_fail "no listener on port $UPSTREAM_PORT after warmup (pid $pid)"
        return 1
    fi
    if [ "$found" != "$pid" ]; then
        warmup_fail "port $UPSTREAM_PORT is now held by pid ${found:-none}, not $pid"
        return 1
    fi
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -lt 1 ]; then
        warmup_fail "could not confirm server health (budget spent after lookup, pid $pid)"
        return 1
    fi
    probe_cap=2
    if [ "$remaining" -lt 2 ]; then
        probe_cap=1
    fi
    if curl -fsS --max-time "$probe_cap" -o /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null; then
        echo "$(date) warmup: request failed, server still healthy (pid $pid)" >> "$LOG"
        return 0
    fi
    warmup_fail "server unhealthy after warmup request (pid $pid)"
    return 1
}

start_model() {
    local hf_repo=$1
    local alias=$2
    shift 2
    mkdir -p "$(dirname "$LOG")"
    if ! webui_config "$SYSTEM_MESSAGE"; then
        echo "ERROR: failed to generate WebUI config" >> "$LOG"
        return 1
    fi
    if [ ! -x "$PROMPT_PROXY_BIN" ]; then
        echo "ERROR: prompt proxy not executable: $PROMPT_PROXY_BIN" >> "$LOG"
        return 1
    fi
    kill_server
    sleep 1
    if ports_in_use; then
        echo "ERROR: port $PORT or $UPSTREAM_PORT is still in use" >> "$LOG"
        return 1
    fi
    rotate_log
    nohup "$LLAMA_BIN" \
        -hf "$hf_repo" \
        --alias "$alias" \
        "$@" \
        -ngl 99 --flash-attn on \
        -b "$BATCH" -ub "$UBATCH" \
        --cache-type-k q4_0 --cache-type-v q4_0 \
        --cache-reuse 0 --cache-ram 0 \
        --slot-save-path "$HOME/.cache/llama-server-slots" \
        --jinja \
        --host 127.0.0.1 --port $UPSTREAM_PORT \
        --webui-config-file "$WEBUI_CONFIG" \
        >> "$LOG" 2>&1 3>&- &
    local llama_pid=$!
    if ! write_pid_file "$LLAMA_PID_FILE" "$llama_pid"; then
        stop_failed_upstream "$llama_pid" "${PID_START_TIME:-}"
        return 1
    fi
    local llama_start="$PID_START_TIME"
    if ! start_proxy; then
        stop_failed_upstream "$llama_pid" "$llama_start"
        return 1
    fi
}

start_model_local() {
    local model_file=$1
    local alias=$2
    shift 2
    if [ ! -f "$model_file" ]; then
        echo "ERROR: model file not found: $model_file" >> "$LOG"
        exit 1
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
                if [ ! -f "$shard" ]; then
                    echo "ERROR: missing model shard: $shard" | tee -a "$LOG" >&2
                    exit 1
                fi
            done
            ;;
    esac
    mkdir -p "$(dirname "$LOG")"
    if ! webui_config "$SYSTEM_MESSAGE"; then
        echo "ERROR: failed to generate WebUI config" >> "$LOG"
        return 1
    fi
    if [ ! -x "$PROMPT_PROXY_BIN" ]; then
        echo "ERROR: prompt proxy not executable: $PROMPT_PROXY_BIN" >> "$LOG"
        return 1
    fi
    kill_server
    sleep 1
    if ports_in_use; then
        echo "ERROR: port $PORT or $UPSTREAM_PORT is still in use" >> "$LOG"
        return 1
    fi
    rotate_log
    nohup "$LLAMA_BIN" \
        -m "$model_file" \
        --alias "$alias" \
        "$@" \
        -ngl 99 --flash-attn on \
        -b "$BATCH" -ub "$UBATCH" \
        --cache-type-k q4_0 --cache-type-v q4_0 \
        --cache-reuse 0 --cache-ram 0 \
        --slot-save-path "$HOME/.cache/llama-server-slots" \
        --jinja \
        --host 127.0.0.1 --port $UPSTREAM_PORT \
        --webui-config-file "$WEBUI_CONFIG" \
        >> "$LOG" 2>&1 3>&- &
    local llama_pid=$!
    if ! write_pid_file "$LLAMA_PID_FILE" "$llama_pid"; then
        stop_failed_upstream "$llama_pid" "${PID_START_TIME:-}"
        return 1
    fi
    local llama_start="$PID_START_TIME"
    if ! start_proxy; then
        stop_failed_upstream "$llama_pid" "$llama_start"
        return 1
    fi
}

first_param=${1:-}
first_param=${first_param#param1=}
SYSTEM_MESSAGE=""
case "${first_param:-qwen4}" in
    qwen4)
        # The 20B per-layer token table would otherwise take a Metal buffer.
        LLAMA_BIN="$LLAMA_BIN_QWEN4"
        UBATCH=512
        start_model_local \
            "$MODEL_DIR_JA/Qwen4-35B-A3B-ja-clean_Q4_K_M.gguf" \
            "qwen4-35b-a3b-ja-clean" \
            -c 65536 \
            -ot 'per_layer_token_embd\.weight=CPU' \
            --parallel 1 \
            --temp 0.7 --top-p 0.8 --top-k 20 --presence-penalty 1.5 \
            --chat-template-kwargs '{"enable_thinking":false}' \
            --no-mmproj \
            --tools read_file \
            --webui-mcp-proxy \
            --mcp-servers-config "$HOME/.config/llama-server/mcp.json"
        warmup_server
        ;;
    gemma4)
        # Gemma 4 26B-A4B IT QAT Q4_0 (Google DeepMind, Apache-2.0, 13.4 GiB)
        # with the official multimodal projector. The 3.8B-active MoE is the
        # daily-use balance on a 32GB Mac: much faster than the dense 31B while
        # keeping Gemma 4 quality. The repo has one model file whose name does
        # not carry a `:quant` tag, so --hf-file selects it directly.
        #
        # 32K context and thinking off by default leave memory headroom for
        # browser/IDE use. Pi can still turn thinking on per request through
        # chat_template_kwargs (enable_thinking). Sampling follows the model card.
        #
        # mlock keeps the mmap'd weights resident on this 32GB Mac. Without it,
        # memory pressure (e.g. Chrome) can evict them; generation was observed
        # dropping to ~0.1 t/s while the 13.4 GiB file was re-read from SSD.
        start_model \
            "google/gemma-4-26B-A4B-it-qat-q4_0-gguf" \
            "gemma4-26b-a4b-it-qat-q4_0" \
            --hf-file gemma-4-26B_q4_0-it.gguf \
            -c 32768 \
            -lm mmap+mlock \
            --parallel 1 \
            --temp 1.0 --top-p 0.95 --top-k 64 \
            --reasoning off \
            --tools read_file \
            --webui-mcp-proxy \
            --mcp-servers-config "$HOME/.config/llama-server/mcp.json"
        warmup_server
        ;;
    plamo-en | plamo-ja | plamo-ja-easy)
        # PLaMo 3 Translate 8B (PFN, 53 languages, Q4_K_M, 5.3 GB). Translation
        # only: no tools and no MCP proxy (the model cannot call them).
        #
        # The upstream chat template rejects any request that carries tools (and
        # documents), and the llama.cpp Web UI attaches its built-in tools
        # (get_datetime / get_info) to every chat. Hence plamo-chat-template.jinja:
        # the same template with tools ignored instead of fatal (repo-managed,
        # deployed next to webui-defaults.json). Actual tool calls in a request
        # are still rejected.
        #
        # The direction is a switch parameter because the template reads
        # `target_lang` from the first system message, and that is also what
        # the Web UI sends. `ja-easy` is PFML3's easy Japanese (plain words,
        # short sentences), not a `form`; `ja` with form=polite/plain stays the
        # ordinary style choice. Greedy decoding (--temp 0) is the model card's
        # recommendation. Each direction needs a new chat.
        SYSTEM_MESSAGE="[plamo-translate]
target_lang=${first_param#plamo-}"
        start_model \
            "pfnet/plamo-3-translate-8b-GGUF:Q4_K_M" \
            "plamo-3-translate-8b-${first_param#plamo-}" \
            -c 32768 \
            --temp 0 \
            --no-prefill-assistant \
            --chat-template-file "$HOME/.config/llama-server/plamo-chat-template.jinja"
        warmup_server
        ;;
    stopped)
        kill_server
        ;;
    *)
        echo "ERROR: Unknown model: $first_param" >> "$LOG"
        exit 1
        ;;
esac

echo "Switched to model: $first_param"