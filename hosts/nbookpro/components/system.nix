{
  pkgs,
  username,
  homepageUrl,
  ...
}:
{
  primaryUser = username;

  stateVersion = 5;

  # Post-rebuild: Remote Login — mosh
  # bootstraps over SSH, reached over the tailnet. No nix-darwin option for it,
  # and `systemsetup` needs Full Disk Access, hence the launchctl fallback.
  activationScripts.postActivation.text = ''
    if ! systemsetup -getremotelogin 2>/dev/null | grep -qx "Remote Login: On"; then
      systemsetup -setremotelogin on >/dev/null 2>&1 || {
        launchctl enable system/com.apple.sshd 2>/dev/null
        launchctl bootstrap system /System/Library/LaunchDaemons/ssh.plist 2>/dev/null
      } || true
    fi
  '';

  keyboard = {
    enableKeyMapping = true;
    remapCapsLockToEscape = true;
    nonUS.remapTilde = true;
  };

  defaults = {
    loginwindow.GuestEnabled = false;
    spaces.spans-displays = false;
    screencapture.location = "/tmp";

    # Dock: dock.json (dock.nix).
    finder = {
      AppleShowAllFiles = true;
      AppleShowAllExtensions = true;
      _FXShowPosixPathInTitle = true;
      FXEnableExtensionChangeWarning = false;
      CreateDesktop = false;
      FXPreferredViewStyle = "Nlsv"; # list view
      ShowPathbar = true;
    };

    CustomUserPreferences = {
      # Zen enterprise policies (read from its defaults domain): ⌘T opens a new
      # tab that shows the rpi5 homepage. It only gets the chance once
      # zen.urlbar.replace-newtab is off (zen.nix).
      "app.zen-browser.zen" = {
        EnterprisePoliciesEnabled = true;
      }
      // (import ../../../shared/zen-homepage.nix { inherit pkgs homepageUrl; }).policies;

      "com.apple.AppleMultitouchTrackpad" = {
        DragLock = false;
        Dragging = false;
        TrackpadThreeFingerDrag = true;
      };

      "com.apple.finder" = {
        NewWindowTargetPath = "file:///tmp";
        ShowExternalHardDrivesOnDesktop = true;
        ShowHardDrivesOnDesktop = true;
        ShowMountedServersOnDesktop = true;
        ShowRemovableMediaOnDesktop = true;
        _FXSortFoldersFirst = true;
        # When performing a search, search the current folder by default
        FXDefaultSearchScope = "SCcf";
        DisableAllAnimations = true;
      };

      "com.apple.screensaver" = {
        # Require password immediately after sleep or screen saver begins
        askForPassword = 1;
        askForPasswordDelay = 0;
      };

      "com.apple.AdLib" = {
        allowApplePersonalizedAdvertising = false;
      };

      "com.apple.print.PrintingPrefs" = {
        # Automatically quit printer app once the print jobs complete
        "Quit When Finished" = true;
      };

      "com.apple.SoftwareUpdate" = {
        AutomaticCheckEnabled = true;
        # Check for software updates daily, not just once per week
        ScheduleFrequency = 1;
        # Download newly available updates in background
        AutomaticDownload = 1;
        # Install System data files & security updates
        CriticalUpdateInstall = 1;
      };

      # Beta channel, as the cask (homebrew.nix). Manual arrangement skips the
      # saved layout, so a copied section order was never applied (09/12).
      "com.stonerl.Thaw" = {
        UpdateChannel = "beta";
        MenuBarArrangementMode = 0;
      };

      "com.apple.TimeMachine".DoNotOfferNewDisksForBackup = true;
      # Prevent Photos from opening automatically when devices are plugged in:
      "com.apple.ImageCapture".disableHotPlug = true;
      # Turn on app auto-update
      "com.apple.commerce".AutoUpdate = true;
    };

    NSGlobalDomain = {
      AppleICUForce24HourTime = true;
      AppleInterfaceStyleSwitchesAutomatically = false;
      AppleShowScrollBars = "WhenScrolling";
      NSNavPanelExpandedStateForSaveMode = true;
      "com.apple.mouse.tapBehavior" = 1;
      "com.apple.trackpad.scaling" = 1.0;
      _HIHideMenuBar = false;
      AppleInterfaceStyle = "Dark";
      # Units of 15 ms: 225 ms before repeating, then every 30 ms.
      InitialKeyRepeat = 15;
      KeyRepeat = 2;
      NSAutomaticSpellingCorrectionEnabled = false;
      NSAutomaticQuoteSubstitutionEnabled = false;
      NSAutomaticDashSubstitutionEnabled = false;
    };
  };
}
