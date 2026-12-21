# Agent sandbox profiles

Seatbelt (`sandbox-exec`) profiles for agent runtimes. Selected by the
`claude` and `pi` wrappers via `--seatbelt <name>` (both default to
`cloud-restricted`).

## Profiles

| Profile | Network | Filesystem | Use case |
|---------|---------|------------|----------|
| `cloud-restricted.sb` | Remote TCP 443 + TCP 4318 (OTel collector) + DNS TCP/UDP 53 + loopback TCP (all ports) + Nix and voicevox daemon UNIX sockets | Project + Claude/Pi state/cache read-write; OS/Nix runtime, `/nix/store`, and gcloud ADC read-only; everything else denied | Default for claude and pi (paid cloud models: Claude, OpenCode Go, Fireworks, ChatGPT, Vertex AI, Cursor, local llama.cpp) |
| `free-tier.sb` | Remote TCP 443 + TCP 4318 (OTel collector) + loopback TCP (all ports) | Project + a dedicated free-tier runtime read-write; immutable free-tier `auth.json` (read-only); NO Keychain, `~/.config/gh`, `~/.gitconfig`, paid auth | Pi free-tier cloud providers (Google/Groq/OpenRouter no-cost) |

`strict-closed.sb` and the unrestricted `permissive-open.sb` have both been
removed; there is no network-zero or fully-open profile. For sensitive work use
the deny-default profiles or run without a remote model.

## cloud-restricted.sb

Deny-default profile:

- **Filesystem**: `TARGET_DIR` (the agent's working directory), the agent's
  config/state/cache dirs are read-write (state/cache) or read-only (config).
  `/nix/store` and OS runtimes are read-only. `/tmp` (`/private/tmp`) is
  read-write scratch so dev-server logs/artifacts (`/tmp/foo.log`, `curl -o
  /tmp/x.ts`) work as in a normal shell — note this is the shared system temp
  area, so the sandboxed process can also read other same-machine temp files.
  Beyond these, only explicit grants remain: the agent's own state file(s) and
  the shared read-only gcloud ADC directory (`~/.config/gcloud`, see "Accepted
  tradeoffs"). Everything else (home directory, `~/.ssh`, …) is denied.
- **Network**: outbound remote TCP port 443, TCP port 4318, and DNS TCP/UDP
  port 53, plus unrestricted loopback TCP (`localhost:*`) so local MCP servers
  (Chrome DevTools, Slack, the local llama.cpp provider) can reach their HTTP
  peers. Port 4318 is the HomeLab OpenTelemetry collector (Pi usage metrics,
  plain HTTP). Seatbelt cannot filter by host, only by `*` or `localhost`, so
  the grant is any remote host on that port. This profile is shared with
  `claude`, which receives the same allowance.
  Loopback **inbound**
  is also granted
  (`network-bind` + `network-inbound` on `localhost`; seatbelt host filters
  accept only `*`/`localhost`, which covers the whole loopback range) so dev
  servers can be started inside the sandbox and reached via `curl`/browser on
  the same host; nothing accepts connections from outside the loopback
  interface. `gh` and `curl` are executable, as is the git HTTP(S) remote
  helper that `git fetch` needs (other remote-capable tools such as
  `ssh`/`wget`/`git-remote-ssh` are denied by execute-list). Note this does not
  prevent arbitrary executables from sending data over HTTPS or DNS.
- **Processes**: `process-fork`/`process-exec` plus `process-info*`
  (setpriority/setpgid), so shells can background jobs with `&`/`nohup` (zsh's
  "nice(5) failed" otherwise). Signals are allowed only to processes in the
  same sandbox, so bounded tests can terminate their own process groups without
  granting signal access to host processes.
- **Nix startup probe**: `file-read-metadata` for
  `/Library/Apple/usr/libexec/oah/libRosettaRuntime` and its ancestors, so Nix's
  Rosetta 2 detection can stat the runtime. In Nix 2.34.x on aarch64-darwin,
  `pathExists()` rethrows the sandbox EPERM during static settings
  initialization, so without this grant `nix --version` and every other
  invocation abort ("getting status of ...: Operation not permitted"). This
  grants metadata only, not read access to the runtime's contents.
- **Clipboard**: the pasteboard Mach service (`com.apple.pasteboard.1`) is
  granted so in-TUI copy (`ctrl+c`), `pbcopy`, and image paste work. The Mach
  lookup does not distinguish clipboard reads from writes, so this also allows
  clipboard **reads** (`pbpaste`, native getText) inside the sandbox.
  `free-tier.sb` does not grant it. See "Accepted tradeoffs".
- **Authentication**:
  - `gh` uses a **dedicated GitHub agent PAT** (read-only except
    `Pull requests: Write`, the minimum needed to reply to PR review comments)
    provisioned from 1Password by the wrapper *outside* the sandbox and staged
    in the ephemeral
    per-invocation temp dir (`GH_CONFIG_DIR` points at that disposable
    `hosts.yml`). Inherited GitHub token environment variables
    (`GH_TOKEN`, `GITHUB_TOKEN`, `GH_ENTERPRISE_TOKEN`,
    `GITHUB_ENTERPRISE_TOKEN`) are scrubbed before launch, and personal git
    configuration (`~/.config/gh`, `~/.gitconfig`, `~/.config/git`) is not
    granted by the profile. The per-invocation temp dir is removed after the
    agent exits (by the shared C supervisor); a SIGKILLed wrapper may leave it
    behind until the OS cleans the system temp area — timing is not guaranteed.
  - **`git fetch` is allowed and authenticated with the agent PAT.** The
    `git-agent-guard` shim no longer denies `fetch`, and the profile permits the
    HTTPS remote helper — both `git-remote-https` and its symlink target
    `git-remote-http`, because Seatbelt matches the resolved path. The wrappers
    export command-scope git configuration that resets the credential-helper
    list (the host git system config otherwise selects `osxkeychain`) and binds
    `github.com` to `gh auth git-credential` against the staged disposable
    config, with `GIT_TERMINAL_PROMPT=0` and no askpass fallback. `https` is the
    only allowed git transport (`GIT_ALLOW_PROTOCOL`), so the permitted HTTP
    helper cannot be used in plaintext. `fetch` can still update remote-tracking
    refs and, with an explicit `src:dst` refspec, local refs; the guard remains
    friction, not a boundary.
  - **Fail-closed**: if the PAT cannot be provisioned (item missing, `op` not
    signed in, malformed token), the cloud session refuses to start. Set
    `AGENT_GH_ALLOW_UNAUTHENTICATED=1` to continue without GitHub instead.
  - The 1Password CLI (`op` / `op-please` / `op-http-call`) is **denied on the
    exec list** and absent from the sandbox PATH, so the model cannot reach
    the user's vault session directly. Provisioning happens in the wrapper,
    before `sandbox-exec`, and requires the host `op` CLI to be signed in (the
    same setup the direnv README assumes).
  - `/usr/bin/security` is **exec-allowed**, unlike the rest of this list.
    claude-code-bin spawns it unconditionally at startup regardless of auth
    method — confirmed by launching it with a dummy `ANTHROPIC_API_KEY` and
    with a dummy `CLAUDE_CODE_OAUTH_TOKEN`, both hitting the identical
    `EPERM posix_spawn 'security'` crash — so denying it makes `claude`
    unusable under this profile. This means the model can run `security`
    directly (list/dump Keychain items subject to each item's own ACL), which
    is a real widening of what a compromised/prompt-injected model can reach;
    see "Accepted tradeoffs".
  - **Residual risk (prompt-injection / compromised model):** Keychain and
    `securityd` access remain granted, and Seatbelt applies to the whole
    process tree — not per binary. A compromised model that constructs an
    alternate `gh` config (in a writable location) naming the *personal*
    account could therefore still recover the personal GitHub Keychain item
    through the permitted `gh` binary; with `security` now exec-allowed, it
    could also attempt to read Keychain items directly (still gated by each
    item's own ACL). The dedicated PAT bounds the *default* and *accidental*
    paths; these deliberate-override paths are defense-in-depth only.

### Provisioning the GitHub agent PAT

The default `gh` flow expects a **fine-grained PAT** stored in 1Password at
`op://Private/GitHub Agent PAT/credential` (reference and GitHub user label are
overridable via `AGENT_GH_OP_REF` / `AGENT_GH_USER`).

#### Recommended permission settings

Create the PAT as a **fine-grained PAT** with these settings:

**Repository access**

- **Only select repositories**: the repositories the agent may read (private
  repositories included). Do not grant "All repositories" unless every
  repository is meant to be readable by the agent.

**Repository permissions** — **Read** for everything except **Pull requests**,
which is **Write** (required so the PR skills can post/reply to review
comments); all other permissions stay at **Read** at most, never
`Write` / `Maintain` / `Admin`:

| Permission     | Setting (recommended) | Notes                                                        |
|----------------|-----------------------|--------------------------------------------------------------|
| Metadata       | **Read**              | Required for every fine-grained PAT                          |
| Contents       | **Read**              | Repository contents / branches / tags (needed for diffing)   |
| Pull requests  | **Write**             | PR metadata, plus posting/replying to review comments (github-pull-request-respond). Downgrade to **Read** if the agent never posts PR comments |
| Issues         | **Read**              | Issue cross-references in PR descriptions                    |
| Actions        | **Read**              | Action run status / logs, incl. check-run details (optional) |
| Commit statuses| **Read**              | Commit status of PRs / commits (optional)                   |
| All others     | **No access**         | e.g. Administration, Secrets, Workflows, Webhooks, Environments, Deployments |

**Account permissions**

- All entries **No access** (no SSH signing keys, deploy keys, profile/settings
  writes, organization management, …).

**Notes**

- Fine-grained PATs do **not** have a `Checks` permission (that is a classic-PAT
  scope, `checks:read`). For CI status read either `Actions: Read` (check runs
  for Actions) or `Commit statuses: Read`; neither is required for the core
  flow.
- Set an **expiration** (e.g. 90 days) and rotate periodically. Rotation is a
  single 1Password item update — the wrapper re-reads it on the next launch,
  no Nix rebuild or profile change required.

The host `op` CLI must be signed in before launching the agent; provisioning is
**fail-closed** — if the read fails or the item value is not a well-formed
GitHub token, the session exits with an error unless
`AGENT_GH_ALLOW_UNAUTHENTICATED=1` is set, in which case `gh` runs
unauthenticated with a warning on stderr. Side-effect-free invocations
(`--version`, `--help`) skip provisioning entirely, so they work without a
1Password session.

### Accepted tradeoffs

- **The clipboard is readable, for in-TUI copy and `pbcopy`.** Pi's copy path
  is a native NSPasteboard module with a `pbcopy` fallback, and both need the
  pasteboard Mach service (`com.apple.pasteboard.1`); without it copy fails and
  `pbcopy` exits non-zero. The Mach lookup does not distinguish reads from
  writes, so the grant also lets the model read and replace the clipboard
  (`pbpaste`, native getText, image paste) — including a password or token
  copied during the session — and send it over the permitted HTTPS/DNS egress.
  OSC 52 is not a verified workaround for this setup: Pi only emits it when
  `PI_CLIPBOARD_OSC52=1` (or SSH), and the VS Code integrated terminal the
  wrapper is normally run from may not support it (untested). This is a shared
  profile, so claude sessions gain the same access; `free-tier.sb` keeps the
  pasteboard denied. Accepted for convenience; a write-only host-side
  clipboard bridge would be the way to keep reads denied.
- **`/usr/bin/security` is exec-allowed, for Claude Code.** claude-code-bin
  spawns `security` unconditionally during startup — confirmed independent of
  auth method (dummy `ANTHROPIC_API_KEY` and dummy `CLAUDE_CODE_OAUTH_TOKEN`
  both crash identically with `EPERM posix_spawn 'security'` under the
  previous deny rule), so denying it makes `claude` unusable under this
  profile. Allowing it means the model can run `security` directly inside the
  sandbox (subject to each Keychain item's own ACL), which is a real widening
  versus the previous "no direct Keychain binary access" design. This is a
  shared profile (`cloud-restricted.sb` is also the pi default), so the
  allowance is not scoped to Claude Code sessions only. Accepted to keep
  `claude` launchable; revisit if a narrower mechanism (e.g. a Claude-specific
  profile, or upstream env-var support that avoids the `security` spawn)
  becomes available.
- **Gcloud ADC is readable, for Pi's Vertex AI provider.** The profile grants
  read access to `~/.config/gcloud` so Pi can use Application Default
  Credentials; the credential is provisioned outside the sandbox
  (`gcloud auth application-default login`) and the agent never writes it.
  Like `/usr/bin/security`, this is a shared-profile allowance, so claude
  sessions can read the same directory, including the user refresh token.
  Use `GOOGLE_CLOUD_API_KEY` instead (no file read), or a Pi-specific profile,
  if the ADC should not be exposed to claude sessions.
- **Environment variables are visible to the model.** The wrapper preserves
  the calling environment, and with `permission.bash = "allow"` the model's
  shell commands inherit it. Secrets such as `LIBRARY_API_KEY` and
  `SLACK_USER_TOKEN` are therefore readable by the model and theoretically
  transmissible over the permitted HTTPS or DNS egress. Accepted for
  friction-free Auto mode. Do not add secrets to the environment if that is
  unacceptable.
- **Any localhost TCP service is reachable.** Loopback TCP is open on all
  ports so that VoiceVox, Chrome DevTools, and the local llama.cpp provider
  work, which means any password-less service listening locally can also be
  contacted by the model or MCP subprocesses. Acceptable because none of these
  local peers typically hold remote credentials; document any service that
  does before enabling it.
- **Chrome DevTools MCP.** The profile grants read access to the
  `/Applications/Google Chrome.app` bundle; `--isolated --headless` runs Chrome
  against a temporary user-data directory inside the wrapper's private temp
  dir. End-to-end browser automation (launch → page → DevTools protocol)
  should be validated once under the actual profile before relying on it.
- **VoiceVox audio playback.** The `voicevox` MCP `text_to_speech` tool renders
  speech and plays it on the host through CoreAudio: it shells out to
  `/usr/bin/afplay` (or the in-process rodio backend when
  `VOICEVOX_LOW_LATENCY` is set), writing a temp WAV into `AGENT_TMP_DIR`. The
  profile therefore grants `mach-lookup` for `com.apple.audio.audiohald` and
  `com.apple.audio.AudioComponentRegistrar` (required for the AudioQueue) plus
  `com.apple.audio.coreaudiod` (default-device enumeration for the rodio
  backend). Without these, `afplay` fails with `AudioQueueStart failed
  (-66680)`. These are local audio services that expose no user data; playback
  is the intended side effect of the tool. The server also talks to its speech
  daemon over a UNIX socket under `~/.local/state/voicevox`, which is granted
  as a network-outbound literal (synthesis would otherwise fail with `Operation
  not permitted`). The daemon is detached and long-lived but is **not**
  auto-started from inside the sandbox — that would need write access to the
  state dir and read access to the model tree, so it must already be running
  (any voicevox use outside the sandbox starts it).

### Nix access (daemon)

The sandbox can talk to the Nix daemon so agents can run the packages defined
in the workspace flake (`nix build`, `nix eval`, `nix fmt`, `nix develop`,
`nix print-dev-env`, `nix flake check`, `nix flake update`, `nix flake show`,
`nix --version`).

**Accepted threat model — read this before relying on the sandbox.** The macOS
account is a Nix `trusted-user`; granting the daemon UNIX socket means the
sandboxed process receives the **full Nix-daemon authority of this trusted
account** (Nix documents trusted users as root-equivalent). Builders and
substitutions run *outside* this Seatbelt (in the daemon, as the build users)
and their network traffic is **not** constrained by the client's `*:443` rule.
The `/nix/store` contents are read-only *to the sandbox*, but everything the
daemon can do is available to the model. This is accepted for the productivity
gain of an in-session edit → build → verify loop.

**Controls provided, and their limits:**

- **`nix` guard shim** (`~/.pi/agent/bin/nix`, `~/.claude/bin/nix`): a
  PATH-first shim (the first `nix` on the agent PATH) that validates normal
  `nix` invocations. This is **friction,
  not a security boundary** — the same qualification as `git-agent-guard`.
  It can be bypassed by direct store-path execution of the pinned `nix` binary
  (including with a forged `argv[0]`), or by speaking the daemon protocol
  directly. It prevents *accidental* and *cooperative* misuse: any PATH-based
  `nix ...` call goes through it unless something earlier on PATH shadows it.
- **Workspace scope.** Only the flake rooted at the launch directory's
  ancestor (the wrapper sets `TARGET_DIR` to that root) is usable: references
  are restricted to `.`, `.#attrpath`, or omitted. External flakes
  (`nixpkgs#…`, `github:…`, `path:…`), store paths, `.drv` installables, and
  nested workspace flakes are rejected, as are `--expr`/`-E`, `--apply`,
  `--file`, `--option`, `--store`, `--override-input`, `--inputs-from`, and
  other expression/configuration-injection flags. `--impure` is allowed only
  for this workspace flake (required for the dotfiles configuration);
  combination with expression flags remains blocked.
- **Commands are allowlisted.** Core set only: `build`, `eval`, `fmt`,
  `develop`, `print-dev-env`, `flake check`, `flake update`, `flake show`,
  `--version`.
  `nix run` (including the `.#mac14-9` / `.#mac14-10` darwin-rebuild apps),
  `nix shell`, `nix flake lock`, and anything unknown are
  denied. Legacy standalone front-ends (`nix-store`, `nix-env`, `nix-build`,
  `nix-instantiate`, `nix-shell`, `nix-collect-garbage`, `nix-channel`,
  `nix-copy-closure`, `darwin-rebuild`, `home-manager`) are additionally
  exec-denied as defense-in-depth (again not a boundary).
- **Lock files are updatable in-session, but only the workspace lock.**
  `nix flake update` is the one flake command that receives no
  `--no-update-lock-file --no-write-lock-file` injection, because it exists to
  rewrite the lock. Its positionals are flake **input paths** (a name or a
  `/`-separated nested path such as `dep/child`; validated as input paths, not
  flake refs), and the lock it writes is always the workspace
  `flake.lock`: `--flake`, `--output-lock-file`, `--reference-lock-file`,
  `--override-input`, `--inputs-from`, and `--commit-lock-file` are denied, so
  the agent cannot redirect the lock to another path, repoint an input at an
  arbitrary flake, or create a git commit behind the `git` guard. New revisions
  are fetched over the profile's HTTPS egress (the daemon substitutes/building
  outside the Seatbelt as usual). Every other allowed command still runs with
  `--no-update-lock-file --no-write-lock-file` (injected before any `--command`
  payload).
- **Ephemeral Nix state.** The shim scrubs inherited Nix configuration/
  location variables (`NIX_CONFIG`, `NIX_USER_CONF_FILES`, `NIX_CONF_DIR`,
  `NIX_PATH`, `NIX_*_HOME`, `NIX_REGISTRY`, `XDG_CONFIG_DIRS`, …) and points
  `NIX_CONFIG_HOME` / `NIX_STATE_HOME` / `NIX_CACHE_HOME` at per-invocation
  temp directories created by the wrapper. The host's `~/.cache/nix` and
  `~/.config/nix` are neither read nor written; the system `/etc/nix/nix.conf`
  (public keys, substituters, experimental-features) is still read. Note that
  on nix-darwin hosts `/etc/nix/nix.conf` is a symlink into `/etc/static`
  (`/private/etc/static`); `cloud-restricted.sb` grants the resolved target so
  the config read must not silently drop to empty.
- **`nix develop` is non-interactive.** The agent shell has no TTY, so run
  payloads with `nix develop --command <argv>…` — e.g.
  `nix develop --command nixd -- --version`; use `--command bash -c '<snippet>'`
  for shell syntax. `develop` (like every allowed command except
  `flake update`) also injects the lock-policy flags and accepts only
  workspace references. The devShell's
  `treefmt`/`nixfmt-tree` normally write their cache to `~/Library/Caches`
  (Go's `os.UserCacheDir`), which the Seatbelt denies; the sandbox wrappers
  export `TREEFMT_NO_CACHE=1` (and redirect `XDG_CACHE_HOME` to the granted
  cache dir), so `nix fmt -- --fail-on-change` works unmodified inside the
  sandbox.
- **Package-manager state is the project's concern, not nix-config's.** The
  sandbox only denies the user environment; it does not redirect individual
  development package managers (Cargo, Cabal, Go, npm, …). Such tools default
  to the user home (`~/.cargo`, `~/.cabal`, `~/.cache`, `~/.local`, …), which
  `cloud-restricted.sb` does not grant, so a project that needs them must set
  its own project-local state (e.g. `CARGO_HOME`/`CABAL_DIR` in its devShell
  or `direnv`). Keeping tool-specific policy in each project avoids baking one
  project's conventions into the shared agent configuration. (The profile
  still grants DNS TCP/UDP 53 for GHC's `res_query(3)` resolver path and
  `/dev/fd` for Nixpkgs compiler-wrapper process substitution, which dev
  builds generally need.)
- **Client is the pinned nixpkgs `nix`, baked into the shim at deployment.**
  home-manager renders the guard shim with `${pkgs.nix}`'s path and version
  embedded, so the sandbox cannot repoint the shim's real binary through the
  environment. The shim fails closed when the pinned binary's `nix --version`
  does not exactly equal the baked-in option-table version stamp (the stamp
  and table must be regenerated together when bumping the pin).
- **Store reuse is best-effort.** `/nix/store` persists built outputs across
  sessions, but the weekly `nix gc` may collect unrooted results; cross-session
  build reuse is expected on most invocations, not guaranteed.

`free-tier.sb` deliberately has **no** Nix access: no daemon socket, no shim,
no `/etc/nix` grant. Low-trust providers get no store/daemon authority at all.

## Claude Code (unified profile)

`claude-code.sb` has been removed; the `claude` wrapper now defaults to
`cloud-restricted.sb`, the profile the pi wrapper shares. The wrapper maps
Claude's paths onto the profile parameters so behavior is preserved:

- `~/.claude` → `AGENT_CONFIG_DIR` (read) and `AGENT_STATE_DIR` /
  `AGENT_AUX_STATE_DIR` (write): settings, skills, commands, agents, scripts
  and the installed seatbelt copies stay accessible. The wrapper realpaths the
  repo-backed symlinks (`settings.json`, `CLAUDE.md`, `commands/`, `skills/`,
  `agents/`, `scripts/`) and grants each resolved target read access, because
  Seatbelt matches the resolved path when Claude runs outside this repo.
- `~/.cache/claude` → `AGENT_CACHE_DIR` (read/write).
- `~/.claude.json` → `AGENT_CLAUDE_JSON` (read/write; Claude's global state /
  MCP wiring such as Serena). The pi wrapper passes an inert path inside its
  own state dir, so this grant does not widen Pi sessions.
- Scratch/temp is redirected to the wrapper's private per-invocation temp dir
  (`AGENT_TMP_DIR`, removed on exit).

Authentication and credentials: the dedicated GitHub agent PAT is provisioned
from 1Password into the ephemeral `GH_CONFIG_DIR` (fail-closed, same env
overrides), and inherited GitHub token environment variables are scrubbed. The
`deny-check.sh` PreToolUse hook is a defense-in-depth string matcher for
ordinary agent mistakes, not a shell parser or security boundary; Seatbelt,
the PATH shims, and Claude Code's own permission checks are the enforcement
layers. The
1Password CLI is exec-denied here as well. `/usr/bin/security` is NOT
exec-denied — `claude` (claude-code-bin) requires it to launch at all,
unconditionally and regardless of auth method (see "Accepted tradeoffs" under
`cloud-restricted.sb`); this is a property of the shared profile, so Pi
sessions get the same allowance even though only Claude Code needs it.

## Pi

The `pi` wrapper (`packages/pi-sandboxed`) also defaults to
`cloud-restricted.sb`. Differences from the claude wrapper:

- Pi's config files (`settings.json`, `mcp.json`, `models.json`) and the
  `skills/`, `prompts/`, `extensions/` directories are out-of-store symlinks
  into this repo; the wrapper realpaths each managed input before launching,
  because Seatbelt matches the RESOLVED path (a `subpath` grant does not follow
  a symlink out of the granted tree). The repo-backed config is read-only
  through the config-dir grant, while Pi's runtime state under `~/.pi/agent`
  (`auth.json`, sessions, installed packages, logs) and `~/.cache/pi` are
  read+write. When `TARGET_DIR` contains this repository (the common case when
  working on nix-config itself), the `TARGET_DIR` write grant also covers the
  repo-backed config files, so an agent editing this repo can modify the
  harness configuration; the read-only guarantee applies to projects outside
  this checkout. Vertex AI uses the shared gcloud ADC grant
  (`~/.config/gcloud`, read-only; see "Accepted tradeoffs").
- **Node.js/npm is confined to the wrapper's PATH** (`packages/pi-sandboxed`
  adds `pkgs.nodejs_22`), so Pi's package installer can fetch provider
  extensions (e.g. `@rahularya01/pi-cursor`) without adding Node to
  nix-config-wide packages. The sandbox cannot read `~/.npmrc`, so the wrapper
  pins the Takumi Guard registry and a writable npm cache through
  `npm_config_registry` / `npm_config_cache`.
- `AGENT_CLAUDE_JSON` is passed an inert path inside Pi's state dir.
- GitHub access uses the same dedicated read-only agent PAT as claude: the
  wrapper provisions it from 1Password into the ephemeral `GH_CONFIG_DIR`
  (fail-closed; set `AGENT_GH_ALLOW_UNAUTHENTICATED=1` to opt out), `gh` is on
  the sandbox PATH, inherited GitHub token environment variables are scrubbed,
  and command-scope git config binds `github.com` to the staged PAT. `pi
  --no-sandbox` runs the bare binary for one-time browser logins (`/login`,
  Cursor).
- `pi --seatbelt free-tier.sb` uses the low-trust free-tier profile: an
  isolated runtime root under `~/.local/share/pi-free`, an independent minimal
  config (free-tier providers plus the chrome-devtools MCP only), an `env -i`
  allowlist, and a sandbox-immutable `auth.json` that must be provisioned
  outside the sandbox. Node/npm is not exposed in free-tier sessions.

## free-tier.sb

Dedicated profile for `pi --seatbelt free-tier.sb` sessions against
**free-tier cloud providers** (Google/Gemini free tier, Groq no-cost,
OpenRouter no-cost models), which are treated as **low-trust**: they may retain
or train on data. The design goal is to hand such models **no secrets and no
identity beyond what the session itself needs**.

### Design

Deny-default, modeled on `cloud-restricted.sb` with the following differences:

- **No Keychain**. `login.keychain-db`, `securityd`, `SecurityServer`,
  `systemkeychaincheck`, Keychain preference/shared-memory allowances are
  absent. Security.framework *code* stays readable (it is not a credential
  store); `trustd` and SystemConfiguration services are kept for HTTPS.
- **No `~/.config/gh/*`, no `~/.gitconfig`.**
- **No paid auth / isolated runtime.** The wrapper redirects Pi's runtime into
  a **dedicated free-tier root** (`~/.local/share/pi-free`), populated at each
  launch from an independent minimal config stored as immutable Nix-store
  content: `enabledModels` limited to the free-tier providers, and only the
  `chrome-devtools` MCP. The copied `settings.json` / `mcp.json` live inside
  the writable runtime root and are refreshed from the Nix store on the next
  launch; `settings.json` stays writable for Pi's runtime metadata, while
  `mcp.json` is denied write during the session (it defines launchable
  external processes). The credentials file (`agent/auth.json`) is
  provisioned **outside the sandbox** with only free-tier static API keys and
  is **immutable during the session** (the profile denies writes to it).
- **Exec deny + PATH exclusion**: `ssh`, `scp`, `sftp`, `gh`, `curl`, `wget`,
  `nc`, `ncat`, `netcat`, `ftp`, `rsync`, `git-remote-*` are denied by the
  Seatbelt exec list **and** excluded from the wrapper-built PATH (which is
  only `chrome-devtools-mcp` plus procps/ripgrep/jq/coreutils; no Node, no git,
  no gh).
- **Environment scrubbing**: the wrapper rebuilds the environment with
  `env -i` from an explicit allowlist (PATH, HOME, TERM, USER, LOGNAME, SHELL,
  TMPDIR/TMP/TEMP, SSL_CERT_FILE, `PI_CODING_AGENT_DIR`, and the `XDG_*` roots).
  `SLACK_USER_TOKEN`, `LIBRARY_API_KEY`, `SSH_AUTH_SOCK`, and provider keys
  from the caller are dropped.
- **TARGET_DIR guard**: refuses to run from `$HOME`, an ancestor of `$HOME`, or
  any protected root (`~/.config`, `~/.local`, `~/.ssh`, `~/.pi`, `~/.codex`
  — leftover Codex state, kept protected until that tree is cleaned up —
  `~/.claude`, `~/.cursor`, the dedicated free-tier root).
- **No mandatory model selector**: unlike a versioned per-provider allowlist,
  confinement rests on the minimal
  `enabledModels` and on `auth.json` holding only free-tier keys — the paid
  providers have no credential to resolve. Spending controls remain the real
  gate (see below).

### NOT a billing or exfiltration boundary

`free-tier.sb` is **not** a network firewall and cannot prevent data
exfiltration or paid usage by itself:

- Outbound remote TCP 443 is unrestricted at the Seatbelt level (Seatbelt
  cannot filter by domain), so any executable the model can run **or the model
  itself** can send readable data to any HTTPS destination.
- The exec deny list is **defense in depth only** (renamed copies,
  interpreters, and Chrome can all open HTTPS).
- A provider key placed in the environment would be visible to child
  processes; provider keys live in the immutable `auth.json` instead, but a
  low-trust model with a stolen key could still reach paid endpoints.

The real gates are **server-side spending controls**: for each free-tier
provider account, verify one of (a) billing disabled + hard zero-spend limit,
(b) a server-side key restricted to the exact free models, or (c) a trusted
proxy that enforces provider/model.

### Session contract

- Free-tier credentials are provisioned **outside the sandbox** and are
  **immutable during the session** (static API keys; refresh is memory-only,
  or fails closed with re-provisioning on expiry).
- The dedicated runtime root is persistent and created securely (0700, no
  symlink components, owner/link-count verified); per-session temporary data
  lives in the private per-invocation temp dir and is removed on exit.
