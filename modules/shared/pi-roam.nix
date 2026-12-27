{
  pkgs,
  config,
  repoPath,
  ...
}:

let
  piModels = builtins.fromJSON (builtins.readFile ../../config/pi/models.json);
  piModelsJson = pkgs.writeText "pi-roam-models.json" (
    builtins.toJSON {
      providers.llamacpp-local = piModels.providers.llamacpp-local;
    }
  );
in
{
  home = {
    packages = [
      pkgs.customPackages.pi-roam
      pkgs.customPackages.web-search-mcp
    ];

    # Pi Roam startup becomes very slow when a config path traverses a Nix
    # store symlink.
    activation.piRoamConfigFiles = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      mkdir -p "$HOME/.config/pi/server/default"
      /bin/rm -f "$HOME/.config/pi/server/default/models.json" \
        "$HOME/.config/pi/server/default/pi.json" \
        "$HOME/.config/pi/mcp.json"
      ${pkgs.coreutils}/bin/install -m 0644 ${piModelsJson} "$HOME/.config/pi/server/default/models.json"
      ${pkgs.coreutils}/bin/ln -s ${repoPath}/config/pi-roam/pi.json "$HOME/.config/pi/server/default/pi.json"
      ${pkgs.coreutils}/bin/ln -s ${repoPath}/config/pi/mcp.json "$HOME/.config/pi/mcp.json"
    '';

    activation.piRoamDisableUpdateChecks = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      /usr/bin/defaults write com.earendil.pi-roam SUEnableAutomaticChecks -bool false
      /usr/bin/defaults write com.earendil.pi-roam SUAutomaticallyUpdate -bool false
    '';
  };
}
