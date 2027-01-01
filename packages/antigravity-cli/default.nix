{
  antigravity-cli-bin,
  jq,
  runCommand,
  writeShellScript,
}:
let
  agyWrapper = writeShellScript "agy" ''
    set -euo pipefail

    AGY_BIN="${antigravity-cli-bin}/bin/agy"
    JQ_BIN="${jq}/bin/jq"
    CLAUDE_DEFAULT_MODEL="claude-opus-5-5-high"
    CLAUDE_ORCHESTRATOR_SETTINGS='{"orchestrator":{"planner":"claude-opus-5-5-high","executor":"claude-sonnet-5-5-high"}}'

    # Options that take a separate value argument, so a value like `-p --claude`
    # is never mistaken for the wrapper's `--claude` flag.
    takes_value() {
      case "$1" in
        --add-dir|--agent|--conversation|-r|--resume|--effort|--hub-port|\
        --input-format|--json-schema|--log-file|--mode|--model|--output-format|\
        -p|--print|--prompt|--print-timeout|--project|-i|--prompt-interactive|\
        --settings)
          return 0
          ;;
        *)
          return 1
          ;;
      esac
    }

    use_claude=0
    i=1
    while [ "$i" -le "$#" ]; do
      arg="''${!i}"
      if [ "$arg" = "--" ]; then
        break
      elif [ "$arg" = "--claude" ]; then
        use_claude=1
        break
      elif takes_value "$arg"; then
        i=$((i + 2))
        continue
      fi
      i=$((i + 1))
    done

    if [ "$use_claude" -eq 0 ]; then
      exec "$AGY_BIN" "$@"
    fi

    has_model=0
    settings_args=()
    passthrough=()
    after_double_dash=0

    while [ "$#" -gt 0 ]; do
      if [ "$after_double_dash" -eq 1 ]; then
        passthrough+=("$1")
        shift
        continue
      fi

      case "$1" in
        --)
          after_double_dash=1
          passthrough+=("$1")
          shift
          ;;
        --claude)
          shift
          ;;
        --model)
          has_model=1
          passthrough+=("$1")
          shift
          if [ "$#" -gt 0 ]; then
            passthrough+=("$1")
            shift
          fi
          ;;
        --model=*)
          has_model=1
          passthrough+=("$1")
          shift
          ;;
        --settings)
          if [ "$#" -lt 2 ]; then
            echo "Error: --settings requires a JSON object or file path" >&2
            exit 2
          fi
          settings_args+=("$2")
          shift 2
          ;;
        --settings=*)
          settings_args+=("''${1#--settings=}")
          shift
          ;;
        *)
          if takes_value "$1" && [ "$#" -ge 2 ]; then
            passthrough+=("$1" "$2")
            shift 2
          else
            passthrough+=("$1")
            shift
          fi
          ;;
      esac
    done

    merged_settings="$CLAUDE_ORCHESTRATOR_SETTINGS"
    if [ "''${#settings_args[@]}" -gt 0 ]; then
      for user_settings in "''${settings_args[@]}"; do
        if [ -f "$user_settings" ]; then
          if ! merged_settings="$("$JQ_BIN" -c --argjson base "$merged_settings" 'if type == "object" then $base * . else error("--settings must be a JSON object") end' -- "$user_settings")"; then
            echo "Error: failed to merge --settings file with --claude: $user_settings" >&2
            exit 2
          fi
        else
          if ! merged_settings="$("$JQ_BIN" -cn --argjson base "$merged_settings" --argjson user "$user_settings" '$user | if type == "object" then $base * . else error("--settings must be a JSON object") end')"; then
            echo "Error: failed to merge inline --settings JSON with --claude" >&2
            exit 2
          fi
        fi
      done
    fi

    final_args=()
    if [ "$has_model" -eq 0 ]; then
      final_args+=(--model "$CLAUDE_DEFAULT_MODEL")
    fi
    final_args+=(--settings "$merged_settings")
    if [ "''${#passthrough[@]}" -gt 0 ]; then
      final_args+=("''${passthrough[@]}")
    fi

    exec "$AGY_BIN" "''${final_args[@]}"
  '';
in
runCommand "antigravity-cli-${antigravity-cli-bin.version}"
  {
    meta = antigravity-cli-bin.meta // {
      mainProgram = "agy";
    };
  }
  ''
    mkdir -p "$out/bin"
    cp "${agyWrapper}" "$out/bin/agy"
    chmod +x "$out/bin/agy"
    ln -s agy "$out/bin/antigravity"
  ''
