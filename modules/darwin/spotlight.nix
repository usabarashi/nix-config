{
  lib,
  pkgs,
  userName,
  homeDirectory,
  ...
}:
let
  # Same path as programs.git.settings.ghq.root in modules/shared/git.
  ghqRoot = "${homeDirectory}/ghq";
  # Search Privacy list for the writable Data volume; Apple documents the
  # System Settings UI, not this file.
  spotlightPlist = "/System/Volumes/Data/.Spotlight-V100/VolumeConfiguration.plist";
  jq = "${pkgs.jq}/bin/jq";
in
{
  # .metadata_never_index no longer keeps a folder out of Spotlight on current
  # macOS, so use the Privacy list instead.
  #
  # Appended to postActivation because nix-darwin only runs the fixed, ordered
  # list of fragment names; a custom activationScripts name would never execute.
  system.activationScripts.postActivation.text = lib.mkAfter ''
    GHQ_ROOT=${lib.escapeShellArg ghqRoot}
    SPOTLIGHT_PLIST=${lib.escapeShellArg spotlightPlist}
    GHQ_OWNER=${lib.escapeShellArg userName}

    if [ ! -e "$GHQ_ROOT" ]; then
      /bin/mkdir -p "$GHQ_ROOT"
      /usr/sbin/chown "$GHQ_OWNER" "$GHQ_ROOT"
    fi

    read_exclusions() {
      /usr/bin/plutil -extract Exclusions json -o - "$SPOTLIGHT_PLIST"
    }

    if ! /usr/bin/plutil -p "$SPOTLIGHT_PLIST" >/dev/null 2>&1; then
      echo "spotlight: cannot read $SPOTLIGHT_PLIST; grant Full Disk Access to the terminal running darwin-rebuild, then re-apply so $GHQ_ROOT can be excluded from indexing" >&2
    else
      if ! /usr/bin/plutil -extract Exclusions xml1 -o /dev/null "$SPOTLIGHT_PLIST" >/dev/null 2>&1; then
        if ! /usr/bin/plutil -insert Exclusions -json '[]' "$SPOTLIGHT_PLIST"; then
          echo "spotlight: cannot create Exclusions in $SPOTLIGHT_PLIST; leaving it unchanged" >&2
        fi
      fi

      if current=$(read_exclusions 2>/dev/null); then
        current_type=$(${jq} -r 'type' <<< "$current" 2>/dev/null || echo invalid)
        if [ "$current_type" != "array" ]; then
          echo "spotlight: Exclusions in $SPOTLIGHT_PLIST is not an array; leaving it unchanged" >&2
        else
          already=$(${jq} -r --arg p "$GHQ_ROOT" 'index($p) != null' <<< "$current")
          if [ "$already" = "true" ]; then
            echo "spotlight: $GHQ_ROOT is already excluded from indexing"
          else
            # Re-read immediately before writing so a concurrent System Settings
            # edit is less likely to be overwritten.
            if current=$(read_exclusions 2>/dev/null); then
              current_type=$(${jq} -r 'type' <<< "$current" 2>/dev/null || echo invalid)
              if [ "$current_type" != "array" ]; then
                echo "spotlight: Exclusions in $SPOTLIGHT_PLIST is not an array; leaving it unchanged" >&2
              else
                already=$(${jq} -r --arg p "$GHQ_ROOT" 'index($p) != null' <<< "$current")
                if [ "$already" = "true" ]; then
                  echo "spotlight: $GHQ_ROOT is already excluded from indexing"
                else
                  updated=$(${jq} -c --arg p "$GHQ_ROOT" '. + [$p]' <<< "$current")
                  if /usr/bin/plutil -replace Exclusions -json "$updated" "$SPOTLIGHT_PLIST"; then
                    echo "spotlight: excluding $GHQ_ROOT from indexing"
                    # mds reads the list at startup; launchd restarts it after killall.
                    /usr/bin/killall mds >/dev/null 2>&1 || true
                  else
                    echo "spotlight: failed to add $GHQ_ROOT to $SPOTLIGHT_PLIST" >&2
                  fi
                fi
              fi
            else
              echo "spotlight: cannot re-read Exclusions in $SPOTLIGHT_PLIST; leaving it unchanged" >&2
            fi
          fi
        fi
      else
        echo "spotlight: cannot read Exclusions in $SPOTLIGHT_PLIST; leaving it unchanged" >&2
      fi
    fi
  '';
}
