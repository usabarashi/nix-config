{
  config,
  pkgs,
  repoPath,
  ...
}:

let
  agentSkills = {
    source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/agents/skills";
    force = true;
    recursive = true;
  };
in
{
  imports = [ ./agents-common.nix ];

  home.packages = [
    pkgs.customPackages.antigravity-cli-bin
  ];

  # Antigravity CLI (agy) owns ~/.gemini/antigravity-cli/settings.json: it
  # persists gcp.project, gcp.location, trusted workspaces, and the selected
  # model there. Manage only the static assets agy reads.
  home.file = {
    ".gemini/config/mcp_config.json" = {
      source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/antigravity/mcp_config.json";
      force = true;
    };
    ".gemini/config/skills" = agentSkills;
  };
}
