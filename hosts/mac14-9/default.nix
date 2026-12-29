{
  userName,
  serialNumber,
  ...
}:
{
  imports = [
    ../../modules/darwin/distrust-emudhra.nix
    ../../modules/darwin/karabiner.nix
    ../../modules/darwin/nix-maintenance.nix
    ../../modules/darwin/nix-settings.nix
    ../../modules/darwin/llama-server.nix
    ../../modules/darwin/swiftbar.nix
  ];

  nix.settings = {
    http-connections = 50;
    max-substitution-jobs = 32;
    connect-timeout = 10;
    stalled-download-timeout = 60;
  };

  # The device name is the hardware serial number read by the deploy wrapper
  # from ioreg. macOS appends " (N)" when it believes the name is taken on the
  # network, so rewrite it on every activation.
  # https://apple.stackexchange.com/q/153080 https://apple.stackexchange.com/q/125411
  networking = {
    computerName = serialNumber;
    hostName = serialNumber;
    localHostName = serialNumber;
    wakeOnLan.enable = false;
  };

  # See: https://daiderd.com/nix-darwin/manual/
  system = {
    primaryUser = userName;
    # See: https://github.com/LnL7/nix-darwin/pull/1069
    stateVersion = 5;

    activationScripts.postActivation.text = ''
      if [ -e /run/current-system/sw/bin/sleepctl ]; then
        /usr/bin/pmset -a disablesleep 0
      fi

      if /usr/bin/pmset -c sleep 0; then
        echo "performance: AC power sleep disabled"
      else
        echo "performance: failed to disable AC power sleep" >&2
        exit 1
      fi
    '';

    defaults = {
      NSGlobalDomain = {
        AppleICUForce24HourTime = true;
        AppleInterfaceStyle = "Dark";
        ApplePressAndHoldEnabled = false;
        AppleShowAllExtensions = true;
        AppleShowAllFiles = true;
        NSAutomaticCapitalizationEnabled = false;
        NSAutomaticPeriodSubstitutionEnabled = false;
        NSAutomaticSpellingCorrectionEnabled = false;
        NSAutomaticDashSubstitutionEnabled = false;
        NSAutomaticQuoteSubstitutionEnabled = false;
      };

      SoftwareUpdate.AutomaticallyInstallMacOSUpdates = false;

      CustomSystemPreferences = {
        "/Library/Preferences/com.apple.TimeMachine".AutoBackup = false;
        "/System/Volumes/Data/.Spotlight-V100/VolumeConfiguration".Exclusions = [
          "/Users/${userName}/ghq"
        ];
      };

      universalaccess = {
        reduceTransparency = true;
        reduceMotion = true;
      };

      dock = {
        appswitcher-all-displays = true;
        autohide = true;
        launchanim = false;
        mru-spaces = false;
        wvous-bl-corner = 1; # Disabled
        wvous-br-corner = 4; # Desktop
        wvous-tl-corner = 1; # Disabled
        wvous-tr-corner = 6; # Disable Screen Saver
      };

      finder = {
        AppleShowAllExtensions = true;
        AppleShowAllFiles = true;
        FXDefaultSearchScope = "SCcf";
        ShowPathbar = true;
        _FXShowPosixPathInTitle = true;
      };

      menuExtraClock = {
        Show24Hour = true;
        ShowDate = 0;
        ShowSeconds = true;
      };

      screencapture = {
        location = "/Users/${userName}/Desktop";
        target = "file";
      };

      screensaver.askForPassword = true;
    };

    keyboard = {
      enableKeyMapping = true;
      userKeyMapping = [
        {
          HIDKeyboardModifierMappingSrc = 30064771129; # 0x700000039 Caps Lock
          HIDKeyboardModifierMappingDst = 30064771072; # 0x700000000 no action
        }
      ];
    };
  };

  launchd.daemons = {
    # Keep buffers below 32 MiB (aggressive sizes can degrade Wi-Fi); raise
    # kern.ipc.maxsockbuf first so the 8 MiB autotuning caps are not clamped.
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
  };

  # zsh exports these from /etc/zshenv (nix-darwin's environment.variables), so
  # they only reach clients that read them. curl, openssl, python, nix and node
  # with --use-openssl-ca reject AAA through the bundle's AUX "reject" data.
  # Clients that ignore AUX (Go, rustls)
  # may still accept the distrusted blocks the nix-darwin bundle keeps, so they
  # are not covered by this variable; that is why Apple's /etc/ssl/cert.pem is
  # filtered physically instead of relying on a blacklist. Security.framework
  # consumers read the keychain and are unaffected either way.
  # Pointing at the Mozilla bundle is deliberate: Apple's keychain roots (incl.
  # MDM-installed ones) are not merged in. PIP_CERT steers the built-in pip off
  # its private root copy. Do not set these on mac14-10: that host points the
  # same variables at the Netskope bundle.
  environment.variables = {
    SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
    REQUESTS_CA_BUNDLE = "/etc/ssl/certs/ca-certificates.crt";
    PIP_CERT = "/etc/ssl/cert.pem";
  };

  programs.zsh.enable = true;
  security.pam.services.sudo_local = {
    touchIdAuth = true;
    reattach = true;
  };
  time.timeZone = "Asia/Tokyo";
}
