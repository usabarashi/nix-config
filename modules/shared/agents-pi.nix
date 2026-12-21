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
  # Pi calls these "prompt templates"; the shared source directory is
  # config/agents/commands (deployed as ~/.pi/agent/prompts, surfaced as
  # `/name` slash commands).
  agentPrompts = {
    source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/agents/commands";
    force = true;
    recursive = true;
  };
  # nix-agent-guard: render the pinned nix path and version stamp INTO the
  # deployed shim (placeholders @NIX_REAL_PATH@ / @NIX_VERSION_STAMP@) so the
  # guard's real binary cannot be repointed through the environment.
  nixGuardShim =
    builtins.replaceStrings
      [ "@NIX_REAL_PATH@" "@NIX_VERSION_STAMP@" ]
      [ "${pkgs.nix}/bin/nix" pkgs.nix.version ]
      (builtins.readFile "${repoPath}/config/agents/scripts/nix-agent-guard.sh");
in
{
  imports = [ ./agents-common.nix ];

  home.packages = [
    # Sandboxed wrapper (Apple Seatbelt + shared cloud-restricted.sb). Node/npm
    # for Pi's package installer is supplied inside that wrapper's PATH only;
    # it is intentionally not a nix-config-wide package.
    pkgs.customPackages.pi-sandboxed
  ];

  # Pi reads user-scoped state from ~/.pi/agent (settings.json, mcp.json,
  # models.json, skills/, prompts/, extensions/, ...). Pi rewrites
  # ~/.pi/agent/settings.json on /settings; the atomic write follows the leaf
  # symlink into this repo, so the managed file is the dotfiles-style source of
  # truth. pi-advisor-flow instead saves advisor.json with a temp-file rename,
  # which replaces the leaf symlink with a regular file; config/pi/advisor.json
  # is the declarative source of truth, so sync intentional runtime
  # /advisor-settings changes back into it (temporary outage workarounds stay
  # out of the repo). The entry below sets force = true, so the next Home
  # Manager activation replaces the regular file with the declarative symlink
  # and discards unsynced runtime changes.
  #
  # Inside the sandbox these symlinks resolve into this repo, so the wrapper
  # realpaths each managed input and grants the resolved path; the config files
  # are read-only under the (shared) profile, and Pi's runtime state under
  # ~/.pi/agent (auth.json, sessions, installed packages, logs) is read+write.
  #
  # Provider credentials are NOT managed here: OpenCode Go authenticates with
  # /login opencode-go (or OPENCODE_API_KEY in the environment), ChatGPT Plus
  # with /login openai -> "Sign in with ChatGPT", and Cursor via the
  # @rahularya01/pi-cursor extension with /login cursor (it can also reuse an
  # existing Cursor app/CLI login). Credentials live in agent-owned state
  # (auth.json / Cursor Keychain). Use `pi --no-sandbox` for the one-time
  # browser logins. Fireworks uses Pi's built-in `fireworks` provider:
  # either `/login fireworks` (stores the fw_ key in auth.json) or export
  # FIREWORKS_API_KEY in the environment. models.json only declares what Pi
  # does not ship in its catalog:
  # the local llama.cpp endpoint (llamacpp-local) and Fireworks Nexus Auto
  # (`auto` under the built-in fireworks provider, for Nexus accounts).
  home.file = {
    ".pi/agent/settings.json" = {
      source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/pi/settings.json";
      force = true;
    };
    ".pi/agent/mcp.json" = {
      source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/pi/mcp.json";
      force = true;
    };
    ".pi/agent/models.json" = {
      source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/pi/models.json";
      force = true;
    };
    # pi-advisor-flow (Claude-Code-advisor equivalent): executor = Fireworks
    # DeepSeek V4.1 Flash, advisor = GPT-6.3 Astra.
    ".pi/agent/advisor.json" = {
      source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/pi/advisor.json";
      force = true;
    };
    ".pi/agent/prompts" = agentPrompts;
    ".pi/agent/skills" = agentSkills;
    # Pi extensions, auto-discovered from the agent-dir extensions/:
    # herdr-agent-state.ts reports pane/agent state to herdr and is a no-op
    # outside it; `herdr integration install pi` generates it, but herdr is not
    # managed by this flake, so the generated file is committed as-is. It needs
    # the herdr socket granted in config/agents/cloud-restricted.sb. Re-run the
    # installer and commit the diff after upgrading herdr.
    # usage-otel/ takes its npm dependencies from the Nix-built
    # PI_USAGE_OTEL_MODULES because this tree is read-only in the sandbox.
    ".pi/agent/extensions" = {
      source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/pi/extensions";
      force = true;
      recursive = true;
    };
    # Shared Seatbelt profile (same deny-default policy as the claude wrapper).
    ".pi/agent/cloud-restricted.sb" = {
      source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/agents/cloud-restricted.sb";
      force = true;
    };
    # Free-tier profile for low-trust no-cost providers (`pi --seatbelt
    # free-tier.sb`): separate code path in the wrapper with an isolated
    # runtime root and a sandbox-immutable auth.json.
    ".pi/agent/free-tier.sb" = {
      source = config.lib.file.mkOutOfStoreSymlink "${repoPath}/config/agents/free-tier.sb";
      force = true;
    };
    # git-agent-guard: plain-script git deny shim (config/agents/scripts/),
    # deployed as a COPY (store content) so it stays readable inside the
    # sandbox; the wrapper puts ~/.pi/agent/bin first on the sandbox PATH.
    ".pi/agent/bin/git" = {
      text = builtins.readFile "${repoPath}/config/agents/scripts/git-agent-guard.sh";
      executable = true;
    };
    # nix-agent-guard: PATH-first `nix` shim that constrains the workspace
    # flake and options; the pinned nix path/version are rendered at build time.
    ".pi/agent/bin/nix" = {
      text = nixGuardShim;
      executable = true;
    };
  };
}
