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
  piRoamModelsJson = pkgs.lib.escapeShellArg "${piModelsJson}";
  piRoamPiConfig = pkgs.lib.escapeShellArg "${repoPath}/config/pi-roam/pi.json";
  piRoamMcpConfig = pkgs.lib.escapeShellArg "${repoPath}/config/pi/mcp.json";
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
      pi_roam_dir="$HOME/.config/pi/server/default"
      pi_roam_models="$pi_roam_dir/models.json"
      pi_roam_pi="$pi_roam_dir/pi.json"
      pi_roam_mcp="$HOME/.config/pi/mcp.json"
      pi_roam_backup_ext="''${HOME_MANAGER_BACKUP_EXT:-backup}"

      backup_unmanaged() {
        local target=$1
        if [ -e "$target" ] || [ -L "$target" ]; then
          run mv -f "$target" "$target.$pi_roam_backup_ext"
        fi
      }

      run mkdir -p "$pi_roam_dir"

      if [ ! -f "$pi_roam_models" ] || [ -L "$pi_roam_models" ] || ! cmp -s ${piRoamModelsJson} "$pi_roam_models"; then
        pi_roam_models_tmp="$pi_roam_models.tmp.$$"
        run install -m 0644 ${piRoamModelsJson} "$pi_roam_models_tmp"
        backup_unmanaged "$pi_roam_models"
        run mv -f "$pi_roam_models_tmp" "$pi_roam_models"
      fi

      if [ -L "$pi_roam_pi" ] && [ "$(readlink "$pi_roam_pi")" = ${piRoamPiConfig} ]; then
        :
      else
        backup_unmanaged "$pi_roam_pi"
        run ln -s ${piRoamPiConfig} "$pi_roam_pi"
      fi

      if [ -L "$pi_roam_mcp" ] && [ "$(readlink "$pi_roam_mcp")" = ${piRoamMcpConfig} ]; then
        :
      else
        backup_unmanaged "$pi_roam_mcp"
        run ln -s ${piRoamMcpConfig} "$pi_roam_mcp"
      fi
    '';

    activation.piRoamDisableUpdateChecks = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      run /usr/bin/defaults write com.earendil.pi-roam SUEnableAutomaticChecks -bool false
      run /usr/bin/defaults write com.earendil.pi-roam SUAutomaticallyUpdate -bool false
    '';
  };
}
