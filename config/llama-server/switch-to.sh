#!/bin/bash
# Expands @llamaServer@ / @llamaServerQwen4@ at build time.
set -euo pipefail

LLAMA_BIN="@llamaServer@"
# Qwen4 needs a llama.cpp newer than the nixpkgs pin (it knows the `qwen4`
# pre-tokenizer); packages/llama-cpp-qwen4.nix builds master for the Qwen4 profiles.
LLAMA_BIN_QWEN4="@llamaServerQwen4@"
PORT=18080
LOG="$HOME/.cache/llama-server/llama-server.log"
MAX_LOG_SIZE=104857600
WEBUI_CONFIG="$HOME/.config/llama-server/webui.json"
WEBUI_DEFAULTS="$HOME/.config/llama-server/webui-defaults.json"
BATCH=4096
UBATCH=1024

# The default system message is today's date so a chat model does not anchor to
# its training cutoff. Translation models pass their own (see the plamo-* case):
# PLaMo reads the first system message as translation `context`.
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

# Two files, pinned to ISTA-DASLab revision 5ad37d0645bfce69cab202c1077fad1243e25bed.
# Install once and verify the hashes here, not on every start:
#   00001 weights 16613949728 bytes  4177fa7433d4f4d98a079d2520ae85316151ed883b2a2f2fd1ab05d18c2d73c6
#   00002 n-gram  21760487616 bytes  537fac733dd303202d4d13e517fd27eb0726b4e6452a45ae6540fa5db067ba0e
#   mkdir -p "$MODEL_DIR" && cd "$MODEL_DIR"
#   hf download ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF \
#     --revision 5ad37d0645bfce69cab202c1077fad1243e25bed \
#     --include "Qwen4-35B-A3B-GSQ-RCO-IQ3_S-00001-of-00002.gguf" "ngram/*Q8_0*" --local-dir .
#   mv ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf \
#     Qwen4-35B-A3B-GSQ-RCO-IQ3_S-00002-of-00002.gguf
#   shasum -a 256 Qwen4-35B-A3B-GSQ-RCO-IQ3_S-0000*.gguf   # compare with the two above
MODEL_DIR="$HOME/.cache/llama-server/models/Qwen4-35B-A3B-GSQ-RCO-IQ3_S"
WARMUP_MARKER="/tmp/llama-server-warmup.${UID}"

# Warmup: pre-compile Metal pipelines and fault model pages into memory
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
        echo "$(date) warmup: timeout waiting for server (budget spent)" >> "$LOG"
        return 1
    fi
    if [ -z "$pid" ]; then
        echo "$(date) warmup: timeout waiting for server (no listener)" >> "$LOG"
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
        echo "$(date) warmup: could not confirm server health (budget spent, pid $pid)" >> "$LOG"
        return 1
    fi
    lookup_cap=2
    if [ "$remaining" -lt 2 ]; then
        lookup_cap=1
    fi
    lookup_rc=0
    found=$(listener_pid "$lookup_cap") || lookup_rc=$?
    if [ "$lookup_rc" -eq 2 ]; then
        echo "$(date) warmup: could not confirm server health (lookup inconclusive, pid $pid)" >> "$LOG"
        return 1
    fi
    if [ "$lookup_rc" -eq 1 ]; then
        echo "$(date) warmup: no listener on port $PORT after warmup (pid $pid)" >> "$LOG"
        return 1
    fi
    if [ "$found" != "$pid" ]; then
        echo "$(date) warmup: port $PORT is now held by pid ${found:-none}, not $pid" >> "$LOG"
        return 1
    fi
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -lt 1 ]; then
        echo "$(date) warmup: could not confirm server health (budget spent after lookup, pid $pid)" >> "$LOG"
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
    echo "$(date) warmup: server unhealthy after warmup request (pid $pid)" >> "$LOG"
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
        # Qwen4-35B-A3B GSQ-RCO IQ3_S. `draft-mtp` uses the blk.40 head inside
        # the model file, not a second model; ngram-simple drafts nothing for
        # prose, so it is not combined.
        LLAMA_BIN="$LLAMA_BIN_QWEN4"
        UBATCH=512
        start_model_local \
            "$MODEL_DIR/Qwen4-35B-A3B-GSQ-RCO-IQ3_S-00001-of-00002.gguf" \
            "qwen4-35b-a3b-iq3s-mtp" \
            -c 131072 \
            --parallel 1 \
            --spec-type draft-mtp \
            --spec-draft-n-max 3 \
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