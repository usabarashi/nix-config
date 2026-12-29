{
  userName,
  ...
}:
{
  imports = [
    ../../modules/darwin/distrust-emudhra.nix
    ../../modules/darwin/karabiner.nix
    ../../modules/darwin/netskope-ssl.nix
    ../../modules/darwin/nix-maintenance.nix
    ../../modules/darwin/nix-settings.nix
  ];

  networking.wakeOnLan.enable = false;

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

  programs.zsh.enable = true;
  security.pam.services.sudo_local = {
    touchIdAuth = true;
    reattach = true;
  };
  time.timeZone = "Asia/Tokyo";
}
