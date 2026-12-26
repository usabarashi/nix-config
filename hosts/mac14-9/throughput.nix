# Host-specific throughput tuning for mac14-9 (MacBook Pro 14", 2023 / M2 Pro).
# Hardware baseline (hosts/mac14-9/hardware.md):
#   10-core CPU (6 Performance + 4 Efficiency), 16-core GPU,
#   32 GB unified memory, 1 TB APFS SSD, Wi-Fi 6E (Broadcom BCM4388).
{
  # Additional Nix fetch/substitution tuning merged with modules/darwin/nix-settings.nix.
  # Keeps keys disjoint from the shared module so max-jobs/cores/substituters stay shared.
  # download-buffer-size is intentionally omitted (NixOS/nix#11728 backpressure fix in Nix >= 2.33).
  nix.settings = {
    http-connections = 50; # default: 25
    max-substitution-jobs = 32; # default: 16
    connect-timeout = 10; # default: 0 (no limit)
    stalled-download-timeout = 60; # default: 300
  };

  launchd = {
    daemons = {
      # Conservative TCP autotuning for Wi-Fi 6E / Thunderbolt Ethernet without
      # going to 32 MiB buffers (ESnet warns aggressive buffers can degrade Wi-Fi).
      # kern.ipc.maxsockbuf is set first so 8 MiB autotuning caps are not clamped.
      # mssdflt, delayed_ack, sendspace, and recvspace stay at macOS defaults.
      sysctl-throughput = {
        serviceConfig = {
          ProgramArguments = [
            "/usr/sbin/sysctl"
            "-w"
            "kern.ipc.maxsockbuf=16777216"
            "net.inet.tcp.win_scale_factor=7"
            "net.inet.tcp.autorcvbufmax=8388608"
            "net.inet.tcp.autosndbufmax=8388608"
          ];
          RunAtLoad = true;
          StandardOutPath = "/var/log/sysctl-throughput.log";
          StandardErrorPath = "/var/log/sysctl-throughput.log";
        };
      };

      # Raise the launchd file descriptor limits above macOS's 256 soft default
      # for heavy parallel builds, dev servers, container tooling, and MCP servers.
      # (nix-daemon already configures its own 1048576 limit via nix-darwin.)
      limit-maxfiles = {
        serviceConfig = {
          ProgramArguments = [
            "/bin/launchctl"
            "limit"
            "maxfiles"
            "65536"
            "524288"
          ];
          RunAtLoad = true;
          StandardOutPath = "/var/log/limit-maxfiles.log";
          StandardErrorPath = "/var/log/limit-maxfiles.log";
        };
      };
    };

    # Match llama-server CPU threads to M2 Pro's 6 Performance cores when launched
    # via SwiftBar (switch-to.sh does not pass -t/-tb on the CLI). Avoids E-core
    # stragglers on CPU-bound ops such as Qwen4's per_layer_token_embd table.
    user.agents.swiftbar.serviceConfig.EnvironmentVariables = {
      LLAMA_ARG_THREADS = "6";
    };
  };
}
