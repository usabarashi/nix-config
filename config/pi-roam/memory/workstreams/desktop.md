# Desktop Pi Roam

- Host: Apple Silicon macOS managed by `usabarashi/nix-config`.
- Pi Roam desktop app is installed from `packages/pi-roam` via home-manager.
- Config: `config/pi-roam/` in `usabarashi/nix-config` (`pi.json`, memory, instructions, plugins).
- Local LLM: oMLX OpenAI-compatible endpoint `http://127.0.0.1:18080/v1`; default Pi Roam model `opencode-go` `deepseek-v4.1-flash` (DeepSeek V4.1 Flash).
- Plugin `gen.assistant-schedule` lives in `config/pi-roam/plugins/assistant-schedule` and is loaded from `~/.config/pi/plugins`.
- Live Pi Roam data is under `~/Library/Application Support/Pi/pis/default`; do not edit its sqlite stores directly.
- Apply config with `nix run .#mac14-9` (or `mac14-10`); after plugin edits run `pi-roam apply`.
