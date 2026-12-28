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
  # Search Privacy list for the writable Data volume. Apple documents the
  # System Settings UI, not this file; it is the list that actually stops
  # indexing.
  spotlightPlist = "/System/Volumes/Data/.Spotlight-V100/VolumeConfiguration.plist";
  jq = "${pkgs.jq}/bin/jq";
in
{
  # ~/ghq holds every checkout plus build and agent churn. With no Spotlight
  # exclusion, mds_stores was writing on the order of 8.6 GB/day indexing that
  # tree. /nix is already a separate nobrowse APFS volume without
  # .Spotlight-V100, so it needs no Spotlight configuration.
  #
  # .metadata_never_index does not keep a folder out of Spotlight on current
  # macOS, whether the marker is a regular file created by activation or a
  # home.file symlink into the Nix store. Apple QA1497 lists names beginning
  # with "." and names ending in ".noindex"; the Privacy list is the supported
  # folder exclusion. home.file is the wrong tool here even if the marker
  # still worked: Home Manager would plant a symlink, and Spotlight has
  # historically treated that sentinel as a regular file.
  #
  # Activation appends ghqRoot to Exclusions and leaves paths added in System
  # Settings alone. A failed read of Exclusions leaves the list unchanged
  # instead of treating it as empty. Reading or writing the plist needs Full
  # Disk Access for the terminal that runs darwin-rebuild (same requirement as
  # nix-store --gc in AGENTS.md). A missing permission prints a warning and
  # does not abort the rest of activation.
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
