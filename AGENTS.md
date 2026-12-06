# Nix Config

Personal Nix Flake configuration for macOS using **nix-darwin** + **home-manager**.

## Commands

| Command | Description |
|---------|-------------|
| `nix run .#mac14-9` | Build and deploy MAC14,9 configuration |
| `nix run .#mac14-10` | Build and deploy MAC14,10 configuration |
| `nix fmt` | Auto-format all `*.nix` files |
| `nix fmt -- --fail-on-change` | Check formatting without modifying |
| `nix flake check --impure` | Validate flake syntax |
| `nix flake show --impure` | Show current configuration |
| `nix flake update` | Update flake dependencies |

```bash
# Deploy
nix run .#mac14-9  # or: nix run .#mac14-10

# Build test (without applying) — env vars required for --impure eval
CURRENT_USER=$(whoami) REPOSITORY_PATH=$(pwd) \
  SERIAL_NUMBER=$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformSerialNumber/{print $4}') \
  nix build .#darwinConfigurations.mac14-9.system --impure --dry-run
```

## Architecture

```text
flake.nix              Entry point - assembles system (mac14-9/mac14-10 configs)
lib/
  env.nix              Environment variable resolution
  builders.nix         mkDarwinSystem - composes nix-darwin + home-manager
  overlays.nix         Custom package overlays
hosts/                 System-level nix-darwin config per host (model identifier)
  mac14-9/             MacBook Pro 14" 2023 (M2 Pro): system defaults, nix-maintenance, hardware.md, firmware.md
  mac14-10/            MAC14,10: system defaults, nix-maintenance
home/                  User-level home-manager config per role
  private/             Personal packages and modules
  work/                Work packages and modules
modules/
  darwin/              nix-darwin modules (distrust-emudhra, netskope-ssl, karabiner, nix-maintenance, nix-settings)
  shared/              home-manager modules (git, terminal, neovim, vscode, agents, ...)
packages/              Custom package definitions
```

### Package Sources

1. Standard nixpkgs packages
2. Custom packages (`packages/`)
3. External flake inputs (voicevox-cli, etc.)
4. Optional local packages (`~/.config/nix-extra/`) -- not tracked in git

### Extra Packages (optional, git-untracked)

`~/.config/nix-extra/` allows git-untracked, machine-specific configuration.
Two modes supported:

- **Simple**: Place `default.nix` (home-manager module) for nixpkgs packages only
- **Flake**: Place `flake.nix` for custom inputs with lock file

Flake mode supports two optional outputs:

- `homeManagerModule`: user-level packages and settings (imported by `modules/shared/extra.nix`)
- `darwinModule`: system-level settings such as nix substituters (imported by `lib/builders.nix`)

See `config/nix-extra/*.example` for templates.

## Environment Variables

| Variable | Required | Description |
|----------|----------|-------------|
| `CURRENT_USER` | Auto | Via `whoami` |
| `REPOSITORY_PATH` | Auto | Via `pwd` |
| `SERIAL_NUMBER` | Auto | Via `ioreg`; used as the device name. Derived by `nix run`, required when evaluating a `darwinConfigurations.*` directly |

## Formatting

- Formatter: `nixfmt-tree` (treefmt wrapper for nixfmt-rfc-style)
- Run `nix fmt -- --fail-on-change` before commit/push
- If validation fails: run `nix fmt`, then re-validate
- Keep formatting-only changes separate from semantic changes

## Operational Notes

- Build requires `--impure` flag for environment variable access
- Qwen4: Qwen4-35B-A3B runs under a pinned llama.cpp master
  (`packages/llama-cpp-qwen4.nix`; the nixpkgs pin predates Qwen4) via the
  SwiftBar `Qwen4 35B` entry; the other models keep the nixpkgs build. The
  model (OpenUncensored Qwen4 Q4_K_M, ~36 GB) is downloaded on the first
  switch.
- Weekly maintenance runs automatically via launchd (configured in `modules/darwin/nix-maintenance.nix`):
  home-manager generation cleanup (00:00) -> nix store GC (00:30) -> nix store optimise (01:00)
- If manual `nix-store --gc` fails with "Operation not permitted", run from
  Terminal.app with Full Disk Access enabled
  (System Settings > Privacy & Security > Full Disk Access)
- `lib/cacert-distrust.nix` is the single list of roots distrusted for the eMudhra
  intermediate CA compromise. Activation drops them from Apple's `/etc/ssl/cert.pem`
  (`modules/darwin/distrust-emudhra.nix`) and, because that 2021 OpenBSD bundle has no
  self-signed SSL.com root, appends the missing SSL.com roots from
  `distrust.extraRoots` so `curl https://example.com` keeps working. A macOS update
  restores the original file, so run `nix run .#mac14-*` again after an OS update.
