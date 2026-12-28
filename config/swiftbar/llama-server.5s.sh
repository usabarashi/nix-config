#!/bin/bash
# Expands @switchTo@ / @python3@ at build time.
set -euo pipefail

SWITCH_TO="@switchTo@"
PYTHON3="@python3@"
PORT=18080
STATUS_FILE="$HOME/.cache/llama-server/status.json"

get_pid() {
    lsof -tiTCP:$PORT -sTCP:LISTEN 2>/dev/null | head -1 || true
}

probe_health() {
    curl -sS -o /dev/null -w '%{http_code}' --max-time 2 \
        "http://127.0.0.1:$PORT/health" 2>/dev/null || true
}

# State predicates. HEALTH_CODE is probed once per render; a 200 is what makes
# the server "running", because it can become ready between the lsof and health
# probes (requiring the PID too would then report Stopped).
is_running() {
    [ "${HEALTH_CODE:-}" = "200" ]
}

# Process exists (by command-line match) but health is not ready = transitioning.
# Match on our own --port so an unrelated llama-server on another port cannot make
# this report a transition that is not happening for this instance. The launcher
# always passes `--port $PORT` as a separate argument (see switch-to.sh).
is_transitioning() {
    [ "${HEALTH_CODE:-}" != "200" ] &&
        { pgrep -qf "(^|/)[l]lama-server[[:space:]]+(.*[[:space:]])?--port[[:space:]]+${PORT}([[:space:]]|$)" >/dev/null 2>&1 ||
          pgrep -qf "(^|/)[m]use-inference[[:space:]].*--port[[:space:]]+${PORT}([[:space:]]|$)" >/dev/null 2>&1; }
}

get_cpu() {
    local pid=$1
    ps -o %cpu= -p "$pid" 2>/dev/null | awk '{printf "%.1f", $1}' || true
}

read_status() {
    STATUS_STATE="" ; STATUS_ALIAS="" ; STATUS_PID="" ; STATUS_REASON=""
    [ -r "$STATUS_FILE" ] || return 0
    local fields
    fields=$("$PYTHON3" - "$STATUS_FILE" 2>/dev/null <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
    print("\t".join(str(d.get(k) or "") for k in ("state", "alias", "pid", "reason")))
except Exception:
    pass
PY
    ) || true
    IFS=$'\t' read -r STATUS_STATE STATUS_ALIAS STATUS_PID STATUS_REASON <<< "$fields" || true
}

# Read the active model from the server itself rather than assuming the first
# entry of /v1/models is the loaded model. /props exposes model_alias in single
# model mode; the /v1/models fallback only accepts a single unambiguous match.
get_model_alias() {
    local raw alias
    raw=$(curl -sS --max-time 2 "http://127.0.0.1:$PORT/props" 2>/dev/null || true)
    if [ -n "$raw" ]; then
        alias=$(printf '%s' "$raw" | "$PYTHON3" -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(d.get("model_alias") or "")
except Exception:
    pass
' 2>/dev/null || true)
        if [ -n "$alias" ]; then
            printf '%s' "$alias"
            return 0
        fi
    fi
    raw=$(curl -sS --max-time 2 "http://127.0.0.1:$PORT/v1/models" 2>/dev/null || true)
    [ -n "$raw" ] || return 0
    printf '%s' "$raw" | "$PYTHON3" -c '
import json, sys
status_alias = sys.argv[1]
known = ("qwen4", "gemma4", "muse-glimmer", "glimmer_1_5")
try:
    d = json.load(sys.stdin)
    ids = [m.get("id") for m in (d.get("data") or d.get("models") or []) if isinstance(m, dict) and m.get("id")]
except Exception:
    sys.exit(0)
if status_alias and status_alias in ids:
    print(status_alias)
elif len(ids) == 1:
    print(ids[0])
else:
    matches = [i for i in ids if any(k in i for k in known)]
    if len(matches) == 1:
        print(matches[0])
' "$STATUS_ALIAS" 2>/dev/null || true
}

up() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

model_display() {
    local alias=$1
    case "$alias" in
        glimmer_1_5)           DISPLAY="MUSE GLIMMER 1.5 30B" ; MEM="Meta INT4 PTE + DFlash" ;;
        *muse-glimmer*dflash*) DISPLAY="MUSE GLIMMER 1.5 DFLASH" ; MEM="14.6 + 1.8 GiB GGUF" ;;
        *muse-glimmer*meta*)   DISPLAY="MUSE GLIMMER 1.5 META" ; MEM="14.6 GiB GGUF" ;;
        *muse-glimmer*)        DISPLAY="MUSE GLIMMER 1.5 30B" ; MEM="14.6 GiB GGUF" ;;
        *gemma4*)              DISPLAY="GEMMA4 26B A4B" ; MEM="13.4 GiB GGUF +1.1 mmproj" ;;
        *qwen4*-ja-clean*)     DISPLAY="QWEN4 35B JA" ; MEM="33.6 GiB GGUF" ;;
        *)                     DISPLAY=$(echo "$alias" | grep -oE '^[[:alpha:]]+' | tr '[:lower:]' '[:upper:]' || true)
                               DISPLAY=${DISPLAY:-MODEL} ; MEM="?" ;;
    esac
}

error_display() {
    case "$STATUS_REASON" in
        timeout)           ERR_DISPLAY="ERROR: warmup timeout" ;;
        wrong-model)       ERR_DISPLAY="ERROR: wrong model" ;;
        generation-failed) ERR_DISPLAY="ERROR: generation failed" ;;
        startup-failed)    ERR_DISPLAY="ERROR: startup failed" ;;
        *)                 ERR_DISPLAY="ERROR: start failed" ;;
    esac
}

# Probe health first, then the PID/status: health decides the display state,
# status supplies failure details written by switch-to.sh's warmup.
HEALTH_CODE=$(probe_health)
PID=$(get_pid)
read_status

if is_running; then
    ALIAS=$(get_model_alias)
    if [ -z "$ALIAS" ] && [ "$STATUS_STATE" = "ready" ] && [ -n "$STATUS_ALIAS" ]; then
        ALIAS="$STATUS_ALIAS"
    fi
    CPU=$(get_cpu "$PID")
    if [ "$STATUS_STATE" = "failed" ] && [ -n "$PID" ] && [ "$STATUS_PID" = "$PID" ]; then
        error_display
        echo " | sfimage=exclamationmark.triangle"
        echo "---"
        echo "$ERR_DISPLAY"
        echo "Reason: ${STATUS_REASON:-unknown} | size=12"
        echo "Port: ${PORT} | size=12"
        echo "---"
        echo "Start Qwen4 35B JA (ja-clean) | bash=$SWITCH_TO param1=qwen4 terminal=false refresh=5s"
        echo "Start Gemma4 26B A4B | bash=$SWITCH_TO param1=gemma4 terminal=false refresh=5s"
        echo "Start Muse Glimmer 1.5 30B | bash=$SWITCH_TO param1=muse terminal=false refresh=5s"
        echo "Stop | bash=$SWITCH_TO param1=stopped terminal=false refresh=5s"
    else
        if [ -n "$ALIAS" ]; then
            model_display "$ALIAS"
        else
            DISPLAY="?" ; MEM="?" ; ALIAS=""
        fi

        echo "$DISPLAY | sfimage=brain.fill"
        echo "---"
        echo "$DISPLAY"
        echo "Model: ${ALIAS:-?} | size=12"
        echo "Memory: ${MEM} | size=12"
        echo "CPU: ${CPU}% | size=12"
        echo "Port: ${PORT} | size=12"
        echo "---"

        gemma4_gray="" ; muse_gray="" ; qwen4_ja_gray=""
        case "$ALIAS" in
            *gemma4*)       gemma4_gray="color=gray" ;;
            *muse-glimmer* | glimmer_1_5) muse_gray="color=gray" ;;
            *qwen4*-ja-clean*) qwen4_ja_gray="color=gray" ;;
        esac
        echo "Switch to Gemma4 26B A4B | bash=$SWITCH_TO param1=gemma4 terminal=false refresh=5s ${gemma4_gray}"
        echo "Switch to Muse Glimmer 1.5 30B | bash=$SWITCH_TO param1=muse terminal=false refresh=5s ${muse_gray}"
        echo "Switch to Qwen4 35B JA (ja-clean) | bash=$SWITCH_TO param1=qwen4 terminal=false refresh=5s ${qwen4_ja_gray}"
        echo "Stop | bash=$SWITCH_TO param1=stopped terminal=false refresh=5s"
    fi

elif is_transitioning; then
    echo " | sfimage=hourglass"
    echo "---"
    echo "Starting..."
    if [ "$STATUS_STATE" = "starting" ] && [ -n "$STATUS_ALIAS" ]; then
        echo "Target: ${STATUS_ALIAS} | size=12"
    fi
    echo "---"
    # Start actions are useless while a launch is in flight. Stop, however, only
    # works while the port is bound (switch-to stops by port), so keep it
    # readable exactly when a listener exists: otherwise a server whose health
    # never reaches 200 would have no way out.
    all="color=gray"
    if [ -n "${PID:-}" ]; then stop_all=""; else stop_all="color=gray"; fi
    echo "Start Gemma4 26B A4B | bash=$SWITCH_TO param1=gemma4 terminal=false refresh=5s $all"
    echo "Start Muse Glimmer 1.5 30B | bash=$SWITCH_TO param1=muse terminal=false refresh=5s $all"
    echo "Start Qwen4 35B JA (ja-clean) | bash=$SWITCH_TO param1=qwen4 terminal=false refresh=5s $all"
    echo "Stop | bash=$SWITCH_TO param1=stopped terminal=false refresh=5s $stop_all"

elif [ "$STATUS_STATE" = "failed" ]; then
    error_display
    echo " | sfimage=exclamationmark.triangle"
    echo "---"
    echo "$ERR_DISPLAY"
    echo "Reason: ${STATUS_REASON:-unknown} | size=12"
    echo "Port: ${PORT} | size=12"
    echo "---"
    echo "Start Qwen4 35B JA (ja-clean) | bash=$SWITCH_TO param1=qwen4 terminal=false refresh=5s"
    echo "Start Gemma4 26B A4B | bash=$SWITCH_TO param1=gemma4 terminal=false refresh=5s"
    echo "Start Muse Glimmer 1.5 30B | bash=$SWITCH_TO param1=muse terminal=false refresh=5s"
    echo "Stop | bash=$SWITCH_TO param1=stopped terminal=false refresh=5s"

else
    echo " | sfimage=brain"
    echo "---"
    echo "Stopped"
    echo "---"
    echo "Start Gemma4 26B A4B | bash=$SWITCH_TO param1=gemma4 terminal=false refresh=5s"
    echo "Start Muse Glimmer 1.5 30B | bash=$SWITCH_TO param1=muse terminal=false refresh=5s"
    echo "Start Qwen4 35B JA (ja-clean) | bash=$SWITCH_TO param1=qwen4 terminal=false refresh=5s"
fi
