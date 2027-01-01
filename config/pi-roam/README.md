# Pi Roam desktop setup

Basic declarative setup for trying out a Personal Agent in Pi Roam on macOS,
modeled on `usabarashi/infrastructure`'s Pi Roam memory and instruction
management. Pi Roam's own runtime data (projects, sessions, schedules, model
sign-ins) stays under `~/Library/Application Support/Pi` and is not managed by
Nix.

## Layout

| Path | Deployed as | Purpose |
| --- | --- | --- |
| `pi.json` | `~/.config/pi/server/default/pi.json` | Pi Roam session defaults |
| `memory/user-profile.md`, `memory/rules.md` | Part of `~/.config/pi/AGENTS.md` | Always-injected memory |
| `memory/workstreams/` | `~/.config/pi/roam-memory/workstreams/` | On-demand notes; read only when needed (`memory/` itself is linked at `~/.config/pi/roam-memory/`) |
| `instructions/global.md` | Part of `~/.config/pi/AGENTS.md` | Common desktop instructions |
| `instructions/personal-agent.md` | Project Settings → Instructions (manual) | Personal Agent-specific role and rules |
| `plugins/assistant-schedule/` | `~/.config/pi/plugins/assistant-schedule` | Editable `gen.assistant-schedule` plugin |

`modules/shared/pi-roam.nix` generates `~/.config/pi/AGENTS.md` from
`memory/user-profile.md`, `memory/rules.md`, and `instructions/global.md`, and
fails evaluation if the always-injected text exceeds 4500 bytes or a workstream
file exceeds 2000 bytes. Managed files are only replaced when their content
differs; unmanaged files are moved aside by Home Manager activation using
`HOME_MANAGER_BACKUP_EXT` (default `backup`), with a timestamp and PID suffix
when that backup name already exists. Plugin backups are placed outside the
plugin discovery root under `~/.config/pi/plugin-backups/` so Pi Roam does not
discover them as duplicate plugins. Because `AGENTS.md` and `models.json` are
content-compared, updating them also backs up the previous managed copy.

## Iterating on the Personal Agent

1. Edit the source files in this directory (memory, instructions, or plugin).
2. Apply the nix-config host: `nix run .#mac14-9` or `nix run .#mac14-10`.
   - Changes to `memory/` and `instructions/global.md` regenerate
     `~/.config/pi/AGENTS.md`.
   - `memory/workstreams/` and the plugin are live repo symlinks, so edits are
     visible immediately; `AGENTS.md` is copied from the Nix store.
3. For plugin code changes, run `pi-roam apply` (or Apply on the Plugins page)
   after installing dev dependencies once in the plugin folder
   (`npm install --ignore-scripts`). Node_modules is ignored by git.
4. For changes to `instructions/personal-agent.md`, copy the file into the
   Personal Agent project's Settings → Instructions in Pi Roam. This is kept
   manual so activation never overwrites live project edits or creates a
   project behind your back.
5. Start a new session in the Personal Agent project to check the new
   instructions. AGENTS.md is watched by Pi Roam and reloaded for later turns,
   but a new session is the clearest check.

The plugin registers the `gen__assistant_schedule__schedule` tool and Durable
wake tasks. Installing or enabling it does not create any wake; create
reminders only when you ask for them.

## Existing plugin source

The desktop previously registered `~/assistant-schedule-plugin` manually as a
Pi Roam plugin source. Because Pi Roam refuses duplicate plugin names, that
source record was removed when the Nix-managed
`~/.config/pi/plugins/assistant-schedule` link was introduced. The original
`~/assistant-schedule-plugin` folder is left untouched. On another machine
with the same manual source, remove it once (Plugins page or
`pi-roam plugin remove dir:...`) before activating this config.

## Validation

```sh
nix fmt -- --fail-on-change
nix flake check --impure
CURRENT_USER=$(whoami) REPOSITORY_PATH=$(pwd) \
  SERIAL_NUMBER=$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformSerialNumber/{print $4}') \
  nix build .#darwinConfigurations.mac14-9.system --impure --dry-run
```

Plugin checks and tla-ts lifecycle model check, if the plugin dev dependencies
are installed:

```sh
cd config/pi-roam/plugins/assistant-schedule
npm run check
npm run model-check
npm test
```
