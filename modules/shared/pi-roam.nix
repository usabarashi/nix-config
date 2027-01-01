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
      providers.local = piModels.providers.local;
    }
  );
  piRoamModelsJson = pkgs.lib.escapeShellArg "${piModelsJson}";
  piRoamPiConfig = pkgs.lib.escapeShellArg "${repoPath}/config/pi-roam/pi.json";
  piRoamMcpConfig = pkgs.lib.escapeShellArg "${repoPath}/config/pi/mcp.json";

  piRoamMemoryDir = ../../config/pi-roam/memory;
  piRoamInstructionsDir = ../../config/pi-roam/instructions;
  piRoamMemoryInstall = "${config.home.homeDirectory}/.config/pi/roam-memory";
  piRoamMemoryRepo = pkgs.lib.escapeShellArg "${repoPath}/config/pi-roam/memory";
  piRoamSchedulePluginRepo = pkgs.lib.escapeShellArg "${repoPath}/config/pi-roam/plugins/assistant-schedule";
  piRoamAgentsByteLimit = 4500;
  piRoamWorkstreamByteLimit = 2000;

  readPiRoamText =
    path:
    let
      text = builtins.readFile path;
    in
    if pkgs.lib.trim text == "" then throw "pi-roam: ${toString path} is empty" else text;

  piRoamWorkstreamDir = piRoamMemoryDir + "/workstreams";
  piRoamWorkstreamEntries = builtins.readDir piRoamWorkstreamDir;
  piRoamWorkstreamNames = builtins.filter (
    name: piRoamWorkstreamEntries.${name} == "regular" && pkgs.lib.hasSuffix ".md" name
  ) (builtins.attrNames piRoamWorkstreamEntries);
  piRoamWorkstreams = map (name: {
    inherit name;
    text = readPiRoamText (piRoamWorkstreamDir + "/${name}");
  }) piRoamWorkstreamNames;
  piRoamOversizedWorkstreams = pkgs.lib.filter (
    workstream: builtins.stringLength workstream.text > piRoamWorkstreamByteLimit
  ) piRoamWorkstreams;

  piRoamAgentsMdText = ''
    # Pi Roam desktop memory

    Git-managed notes for this Pi. Do not write secrets, personal schedules, or contact details here.

    ${readPiRoamText "${piRoamMemoryDir}/user-profile.md"}
    ${readPiRoamText "${piRoamMemoryDir}/rules.md"}
    ${readPiRoamText "${piRoamInstructionsDir}/global.md"}
    ## Workstreams (on demand)

    Read `${piRoamMemoryInstall}/workstreams/README.md` and the matching `${piRoamMemoryInstall}/workstreams/*.md` only when the task needs desktop or project context. Do not paste the whole tree into every reply.
  '';
  piRoamAgentsByteLength = builtins.stringLength piRoamAgentsMdText;
  piRoamAgentsMd = pkgs.writeText "pi-roam-AGENTS.md" piRoamAgentsMdText;
in
{
  assertions = [
    {
      assertion = piRoamAgentsMdText != "";
      message = "pi-roam: generated AGENTS.md must be non-empty.";
    }
    {
      assertion = piRoamAgentsByteLength <= piRoamAgentsByteLimit;
      message = "pi-roam: generated AGENTS.md is ${toString piRoamAgentsByteLength} bytes; limit is ${toString piRoamAgentsByteLimit}.";
    }
    {
      assertion = piRoamOversizedWorkstreams == [ ];
      message = "pi-roam: workstream files exceed ${toString piRoamWorkstreamByteLimit} bytes: ${
        pkgs.lib.concatStringsSep ", " (map (workstream: workstream.name) piRoamOversizedWorkstreams)
      }";
    }
  ];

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
      pi_roam_agents="$HOME/.config/pi/AGENTS.md"
      pi_roam_memory="$HOME/.config/pi/roam-memory"
      pi_roam_plugins_dir="$HOME/.config/pi/plugins"
      pi_roam_plugin_backup_dir="$HOME/.config/pi/plugin-backups"
      pi_roam_schedule_plugin="$pi_roam_plugins_dir/assistant-schedule"
      pi_roam_backup_ext="''${HOME_MANAGER_BACKUP_EXT:-backup}"

      backup_unmanaged() {
        local target=$1 backup
        if [ -e "$target" ] || [ -L "$target" ]; then
          if [ "$(dirname "$target")" = "$pi_roam_plugins_dir" ]; then
            run mkdir -p "$pi_roam_plugin_backup_dir"
            backup="$pi_roam_plugin_backup_dir/$(basename "$target").$pi_roam_backup_ext"
          else
            backup="$target.$pi_roam_backup_ext"
          fi
          if [ -e "$backup" ] || [ -L "$backup" ]; then
            backup="$backup.$(date +%s).$$"
          fi
          run mv -f "$target" "$backup"
        fi
      }

      run mkdir -p "$pi_roam_dir" "$HOME/.config/pi" "$pi_roam_plugins_dir"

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

      if [ ! -f "$pi_roam_agents" ] || [ -L "$pi_roam_agents" ] || ! cmp -s ${piRoamAgentsMd} "$pi_roam_agents"; then
        pi_roam_agents_tmp="$pi_roam_agents.tmp.$$"
        run install -m 0644 ${piRoamAgentsMd} "$pi_roam_agents_tmp"
        backup_unmanaged "$pi_roam_agents"
        run mv -f "$pi_roam_agents_tmp" "$pi_roam_agents"
      fi

      if [ -L "$pi_roam_memory" ] && [ "$(readlink "$pi_roam_memory")" = ${piRoamMemoryRepo} ]; then
        :
      else
        backup_unmanaged "$pi_roam_memory"
        run ln -s ${piRoamMemoryRepo} "$pi_roam_memory"
      fi

      if [ -L "$pi_roam_schedule_plugin" ] && [ "$(readlink "$pi_roam_schedule_plugin")" = ${piRoamSchedulePluginRepo} ]; then
        :
      else
        backup_unmanaged "$pi_roam_schedule_plugin"
        run ln -s ${piRoamSchedulePluginRepo} "$pi_roam_schedule_plugin"
      fi
    '';

    activation.piRoamDisableUpdateChecks = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      run /usr/bin/defaults write com.earendil.pi-roam SUEnableAutomaticChecks -bool false
      run /usr/bin/defaults write com.earendil.pi-roam SUAutomaticallyUpdate -bool false
    '';
  };
}
