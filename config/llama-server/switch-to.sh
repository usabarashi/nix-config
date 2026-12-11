#!/bin/bash
# Expands @llamaServer@ / @llamaServerQwen4@ at build time.
set -euo pipefail

LLAMA_BIN="@llamaServer@"
# packages/llama-cpp-qwen4.nix = nixpkgs' build plus the Web UI date patch.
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

# Chat model: satost112/Qwen4-35B-A3B-ja-clean (Skillbridge, Apache-2.0) — an
# unofficial Japanese derivative that retunes lm_head and the last six layers only.
# The GGUF below is en0002's quantization. The resolve URL tracks `main`, so the
# digest below is a locally measured value: compare the downloaded file against it.
# It identifies the file we run and measured; it is not upstream attestation.
#   36078192256 bytes  044009b4ec8215215fbdedf0add576d79bc121a66c69990cc633357307e769ef
#   mkdir -p "$MODEL_DIR_JA" && cd "$MODEL_DIR_JA"
#   curl -L -O https://huggingface.co/en0002/Qwen4-35B-A3B-ja-clean-GGUF/resolve/main/Qwen4-35B-A3B-ja-clean_Q4_K_M.gguf
#   shasum -a 256 Qwen4-35B-A3B-ja-clean_Q4_K_M.gguf   # compare once after download
# `-ot` below only changes placement: per_layer_token_embd.weight is present in this
# GGUF (a 20B lookup table) and the pattern pins it to CPU, matching the separate
# ngram shard the old split build mapped the same way.
# Cold start on this host: 21 s from exec to /health 200, well inside the 300 s
# warmup budget above. The file is checked before kill_server, so a missing model
# leaves a running server untouched.
# Probe (2026-12-11, 20 Japanese prompts): 0/20 answers with a non-JIS kanji, where
# the previous GSQ-RCO IQ3_S build (plus output-head LoRAs) had 7/20. JGLUE JCQA 90 /
# JNLI 84 / JSQuAD EM 88 against 87 / 75 / 84. That IQ3_S setup was removed once
# this model was in use; re-download it from ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF
# (IQ3_S shard 1 plus the ngram/Q8_0 shard) if it is ever needed again.
MODEL_DIR_JA="$HOME/.cache/llama-server/models/Qwen4-ja-clean-Q4_K_M"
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
case "${first_param:-qwen4}" in
    qwen4)
        # Qwen4-35B-A3B-ja-clean (Japanese derivative, Q4_K_M).
        # Its 20B per-layer token table sits inside this single file, so -ot keeps
        # it on CPU instead of in a Metal buffer (the previous split IQ3_S build
        # got the same placement implicitly through its separate ngram shard).
        # `draft-mtp` stays off: on the IQ3_S build the draft head accepted 0.367
        # tokens at mean length 2.10 and generation was slower with it (27-28 vs
        # 32 tok/s).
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