{
  lib,
  homeDirectory,
  userName,
  ...
}:

let
  swiftbarPlist = "${homeDirectory}/Library/LaunchAgents/org.nixos.swiftbar.plist";
in
{
  launchd.user.agents.swiftbar = {
    serviceConfig = {
      ProgramArguments = [
        "${homeDirectory}/Applications/Home Manager Apps/SwiftBar.app/Contents/MacOS/SwiftBar"
      ];
      RunAtLoad = true;
      # Auto-restart if it exits. Without this, `nix run .#mac14-9` (which
      # reloads the LaunchAgent) leaves SwiftBar stopped until the next login,
      # because the activation terminates the running app.
      # Trade-off: quitting from the menu bar is no longer persistent; use
      # `launchctl bootout gui/$(id -u)/org.nixos.swiftbar` to stop it until
      # the next activation or login.
      KeepAlive = true;
      # Limit to GUI session (not SSH)
      LimitLoadToSessionType = "Aqua";
      ThrottleInterval = 10;
      StandardOutPath = "${homeDirectory}/Library/Logs/swiftbar/stdout.log";
      StandardErrorPath = "${homeDirectory}/Library/Logs/swiftbar/stderr.log";
      SoftResourceLimits.NumberOfFiles = 65536;
    };
  };

  # nix-darwin only reloads a user LaunchAgent when its plist changes. If the
  # service was unloaded (bootout) or failed to load earlier, re-bootstrap it
  # on every activation when the GUI domain is present.
  system.activationScripts.postActivation.text = lib.mkAfter ''
    swiftbar_uid="$(id -u ${lib.escapeShellArg userName})"
    if [ -f ${lib.escapeShellArg swiftbarPlist} ] \
      && launchctl asuser "$swiftbar_uid" sudo --user=${lib.escapeShellArg userName} -- launchctl print "gui/$swiftbar_uid" >/dev/null 2>&1; then
      if ! launchctl asuser "$swiftbar_uid" sudo --user=${lib.escapeShellArg userName} -- launchctl print "gui/$swiftbar_uid/org.nixos.swiftbar" >/dev/null 2>&1; then
        echo "starting user service org.nixos.swiftbar" >&2
        if ! launchctl asuser "$swiftbar_uid" sudo --user=${lib.escapeShellArg userName} -- launchctl bootstrap "gui/$swiftbar_uid" ${lib.escapeShellArg swiftbarPlist}; then
          echo "warning: failed to start user service org.nixos.swiftbar" >&2
        fi
      fi
    fi
  '';
}
