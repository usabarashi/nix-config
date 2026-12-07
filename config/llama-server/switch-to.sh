#!/bin/bash
# Start/stop llama-server with the specified model.
# Called by SwiftBar plugin. Expands @llamaServer@ at build time.
set -euo pipefail

LLAMA_BIN="@llamaServer@"
# Qwen4 needs a llama.cpp newer than the nixpkgs pin (it knows the `qwen4`
# pre-tokenizer); packages/llama-cpp-qwen4.nix builds master for the `qwen4` entry.
LLAMA_BIN_QWEN4="@llamaServerQwen4@"
PORT=18080
LOG="$HOME/.cache/llama-server/llama-server.log"
MAX_LOG_SIZE=104857600
WEBUI_CONFIG="$HOME/.config/llama-server/webui.json"
WEBUI_DEFAULTS="$HOME/.config/llama-server/webui-defaults.json"
BATCH=4096
UBATCH=1024

# Generate WebUI config with a system message.
#
# By default the system message is today's date, so a chat model knows the
# current date and doesn't anchor to its training cutoff. Translation models
# pass their own message instead (see the plamo-* case): PLaMo 3 Translate
# reads its settings from the first system message, and a date line there
# would be consumed as translation `context` instead.
#
# Merges defaults from webui-defaults.json (symlink, repo-managed) with any
# existing runtime webui.json (user/MCP settings), sets the system message, and
# writes the result to webui.json (regular file, writable). The message travels
# through the environment so embedded newlines survive.
webui_config() {
    local system_message=${1:-}
    if [ -z "$system_message" ]; then
        system_message="Today is $(date '+%Y-%m-%d'). The current time is approximately $(date '+%H:%M'). Treat this as the current date and time for all references."
    fi

    mkdir -p "$(dirname "$WEBUI_CONFIG")"
    WEBUI_SYSTEM_MESSAGE="$system_message" \
        WEBUI_DEFAULTS_PATH="$WEBUI_DEFAULTS" \
        WEBUI_CONFIG_PATH="$WEBUI_CONFIG" \
        /usr/bin/python3 -c "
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

kill_server() {
    local pids
    pids=$(lsof -t -i :$PORT 2>/dev/null || true)
    if [ -n "$pids" ]; then
        kill -TERM $pids 2>/dev/null || true
        for i in $(seq 1 10); do
            lsof -t -i :$PORT >/dev/null 2>&1 || return 0
            sleep 1
        done
        pids=$(lsof -t -i :$PORT 2>/dev/null || true)
        [ -n "$pids" ] && kill -9 $pids 2>/dev/null || true
        sleep 1
    fi
}

WARMUP_MARKER="/tmp/llama-server-warmup.${UID}"

# Warmup: pre-compile Metal pipelines and fault model pages into memory
warmup_server() {
    local pid
    echo "$(date) warmup: waiting for server..." >> "$LOG"
    for i in $(seq 1 120); do
        pid=$(lsof -tiTCP:$PORT -sTCP:LISTEN 2>/dev/null || true)
        if [ -n "$pid" ]; then
            break
        fi
        sleep 1
    done
    if [ -z "$pid" ]; then
        echo "$(date) warmup: timeout waiting for server" >> "$LOG"
        return 1
    fi
    local warmed_pid=""
    read -r warmed_pid < "$WARMUP_MARKER" 2>/dev/null || true
    if [ "${warmed_pid:-}" = "$pid" ]; then
        echo "$(date) warmup: already warmed (pid $pid)" >> "$LOG"
        return 0
    fi
    echo "$(date) warmup: sending request (pid $pid)..." >> "$LOG"
    if curl --fail -sS --max-time 300 -H "Content-Type: application/json" \
        -d '{"messages":[{"role":"system","content":"You are a helpful assistant."},{"role":"user","content":"Hello"}],"max_tokens":256,"temperature":0}' \
        "http://127.0.0.1:$PORT/v1/chat/completions" >/dev/null 2>&1; then
        printf "%s\n" "$pid" > "$WARMUP_MARKER"
        echo "$(date) warmup: done" >> "$LOG"
        return 0
    fi
    echo "$(date) warmup: failed" >> "$LOG"
    return 1
}

start_model() {
    local hf_repo=$1
    local alias=$2
    shift 2
    kill_server
    sleep 1
    mkdir -p "$(dirname "$LOG")"
    rotate_log
    if ! webui_config "$SYSTEM_MESSAGE"; then
        echo "ERROR: failed to generate WebUI config" >> "$LOG"
        return 1
    fi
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
        --host 127.0.0.1 --port $PORT \
        --webui-config-file "$WEBUI_CONFIG" \
        >> "$LOG" 2>&1 &
}

start_model_local() {
    local model_file=$1
    local alias=$2
    shift 2
    if [ ! -f "$model_file" ]; then
        echo "ERROR: model file not found: $model_file" >> "$LOG"
        exit 1
    fi
    kill_server
    sleep 1
    mkdir -p "$(dirname "$LOG")"
    rotate_log
    if ! webui_config "$SYSTEM_MESSAGE"; then
        echo "ERROR: failed to generate WebUI config" >> "$LOG"
        return 1
    fi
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
        --host 127.0.0.1 --port $PORT \
        --webui-config-file "$WEBUI_CONFIG" \
        >> "$LOG" 2>&1 &
}

# SwiftBar passes parameters as param1=xxx, param2=yyy, etc.
first_param=${1:-}
first_param=${first_param#param1=}
SYSTEM_MESSAGE=""
# Bolt is excluded from the coding agent on purpose: `-rea off` and
# `conversational_mode` cap replies to a sentence or two, and its 64k context is
# smaller than the agent sessions this repo typically runs. Pick it by hand.
case "${first_param:-qwen4}" in
    bolt)
        # Nemotron 3.5 Bolt E4B (Gemma-4-E4B based, Q4_K_M, 6.2 GB).
        # VOICE ONLY: Open WebUI Voice Mode. Do not use it from a coding agent.
        #   -rea off              keeps TTFT low by disabling thinking
        #   --chat-template-kwargs forces speech-length replies (1-2 sentences)
        start_model \
            "nvidia/NVIDIA-Nemotron-3.5-Bolt-E4B-4GB" \
            "nemotron-bolt-e4b" \
            --hf-file "Nemotron-3.5-Bolt-E4B-Q4_K_M.gguf" \
            -c 65536 \
            --temp 1.0 --top-p 0.95 \
            -rea off \
            --chat-template-kwargs '{"conversational_mode":true}' \
            --tools read_file \
            --webui-mcp-proxy
        warmup_server
        ;;
    qwen4)
        # Qwen4-35B-A3B Uncensored (Q4_K_M, 36 GB). Abliterated weights from
        # OpenUncensored; other repos with this name are re-quants.
        #
        # 36 GB fits in 32 GB because llama.cpp keeps the 20B n-gram table as a
        # CPU/disk tensor instead of part of the GPU working set.
        #
        # Sampling is the model card's with thinking off. Naming reasoning_effort
        # here would merge into every request and clash with a client that
        # turns thinking on (the template raises on effort=off + thinking on).
        #
        # 131072 is the largest context that keeps decode speed on this machine;
        # 262144 loads but collapses. One slot because the KV pool is shared, so
        # a second concurrent long request would fail rather than wait.
        #
        # ngram-simple speeds up replies that repeat the prompt; free-form
        # replies are unaffected.
        LLAMA_BIN="$LLAMA_BIN_QWEN4"
        UBATCH=512
        kill_server
        start_model \
            "OpenUncensored/Qwen4-35B-A3B-Uncensored-GGUF:Q4_K_M" \
            "qwen4-35b-a3b-uncensored" \
            -c 131072 \
            --parallel 1 \
            --spec-type ngram-simple \
            --temp 0.7 --top-p 0.8 --top-k 20 --presence-penalty 1.5 \
            --chat-template-kwargs '{"enable_thinking":false}' \
            --no-mmproj \
            --tools read_file \
            --webui-mcp-proxy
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