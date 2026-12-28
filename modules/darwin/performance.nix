{
  lib,
  userName,
  homeDirectory,
  ...
}:
let
  # Same path as programs.git.settings.ghq.root in modules/shared/git.
  ghqRoot = "${homeDirectory}/ghq";
in
{
  # Keep AI coding sessions responsive on these MacBooks: drop Liquid Glass
  # compositing cost, keep ~/ghq out of Time Machine, and leave the machine
  # awake on AC so long agent runs are not suspended.
  #
  # system.defaults.universalaccess is not used. nix-darwin emits those
  # `defaults write com.apple.universalaccess` lines into userDefaults, which
  # runs under `set -e`. A terminal without Full Disk Access then aborts
  # activation (nix-darwin#1049) and skips launchd, networking, and
  # postActivation. Writing the same keys here, after userDefaults, lets a
  # missing grant warn and continue.
  #
  # The pinned nix-darwin power.sleep.* options call `systemsetup` and apply
  # to every power source, which would also disable sleep on battery. AC-only
  # `pmset -c sleep 0 womp 1` is the setting that matches a laptop.
  #
  # Appended to postActivation because nix-darwin only runs the fixed, ordered
  # list of fragment names; a custom activationScripts name would never execute.
  system.activationScripts.postActivation.text = lib.mkAfter ''
    UA_USER=${lib.escapeShellArg userName}
    GHQ_ROOT=${lib.escapeShellArg ghqRoot}
    GHQ_OWNER=${lib.escapeShellArg userName}

    write_universalaccess() {
      key="$1"
      current=$(
        /bin/launchctl asuser "$(/usr/bin/id -u -- "$UA_USER")" \
          /usr/bin/sudo --user="$UA_USER" -- \
          /usr/bin/defaults read com.apple.universalaccess "$key" 2>/dev/null || true
      )
      if [ "$current" = "1" ]; then
        echo "performance: $key already enabled"
        return 0
      fi
      if /bin/launchctl asuser "$(/usr/bin/id -u -- "$UA_USER")" \
        /usr/bin/sudo --user="$UA_USER" -- \
        /usr/bin/defaults write com.apple.universalaccess "$key" -bool true; then
        echo "performance: enabled $key"
      else
        echo "performance: cannot write com.apple.universalaccess $key; grant Full Disk Access to the terminal running darwin-rebuild, then re-apply" >&2
      fi
    }

    write_universalaccess reduceTransparency
    write_universalaccess reduceMotion

    if [ ! -e "$GHQ_ROOT" ]; then
      /bin/mkdir -p "$GHQ_ROOT"
      /usr/sbin/chown "$GHQ_OWNER":staff "$GHQ_ROOT"
    fi

    exclusion=$(/usr/bin/tmutil isexcluded "$GHQ_ROOT" 2>/dev/null || true)
    case "$exclusion" in
      *"[Excluded]"*)
        echo "performance: $GHQ_ROOT is already excluded from Time Machine"
        ;;
      *)
        if /usr/bin/tmutil addexclusion "$GHQ_ROOT"; then
          echo "performance: excluded $GHQ_ROOT from Time Machine"
        else
          echo "performance: cannot exclude $GHQ_ROOT from Time Machine; grant Full Disk Access to the terminal running darwin-rebuild, then re-apply" >&2
        fi
        ;;
    esac

    # -c is charger/AC only, so battery sleep and Wake on LAN stay unchanged.
    if /usr/bin/pmset -c sleep 0 womp 1; then
      echo "performance: AC power sleep disabled and Wake for network access enabled"
    else
      echo "performance: failed to apply AC pmset sleep 0 womp 1" >&2
    fi
  '';
}
