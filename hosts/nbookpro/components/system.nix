{ username, ... }:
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

    dock = {
      autohide = true;
      mru-spaces = false;
      minimize-to-application = true;
      show-recents = false;
      tilesize = 67;
      launchanim = false;
      # Copied from the old Mac (09/12). An MDM Dock profile with static-only hides these
      # until it is lifted; the next deploy then shows them.
      persistent-apps = [
        "/System/Applications/Preview.app"
        "/Applications/Zen.app"
        "/Users/${username}/Applications/Home Manager Apps/T3 Code (Beta).app"
        "/Applications/iTerm.app"
        "/Applications/Linear.app"
        "/Applications/Slack.app"
        "/Applications/Spotify.app"
        "/Applications/WhatsApp.app"
        "/Applications/Telegram.app"
        "/System/Applications/Messages.app"
        "/Applications/ChatGPT.app"
        "/Applications/Spark Desktop.app"
        "/System/Applications/Reminders.app"
        "/Applications/Bitwarden.app"
      ];
      persistent-others = [
        # ~/Nextcloud: symlink to the CloudStorage folder, made in home.nix.
        {
          folder = {
            path = "/Users/${username}/Nextcloud";
            arrangement = "date-added";
            displayas = "folder";
          };
        }
        {
          folder = {
            path = "/private/tmp";
            arrangement = "date-added";
            showas = "fan";
          };
        }
        {
          folder = {
            path = "/Users/${username}/Downloads";
            arrangement = "date-added";
            showas = "fan";
          };
        }
      ];
    };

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

      # Menu bar manager. Its layout lives in the same domain but is per-machine
      # (it names every menu-bar item): copy the plist when moving Macs.
      "com.stonerl.Thaw" = {
        UpdateChannel = "beta";
        AllowsBetaUpdates = true;
        SUAutomaticallyUpdate = true;
        EnableAlwaysHiddenSection = true;
        UseDoubleClickToShowAlwaysHiddenSection = true;
        UseOptionClickToShowAlwaysHiddenSection = true;
        NewItemsSection = "hidden";
        SimpleMode = false;
        # Automatic: in manual mode Thaw skips its saved layout, so a copied
        # section order is never applied (09/12).
        MenuBarArrangementMode = 0;
      };

      # Clipboard history (sandboxed: `defaults` writes into its container). The
      # history itself stays in the app's database, out of this repo.
      "org.p0deje.Maccy" = {
        KeyboardShortcuts_popup = ''{"carbonKeyCode":9,"carbonModifiers":768}''; # ⇧⌘V
        KeyboardShortcuts_pin = ''{"carbonKeyCode":35,"carbonModifiers":2048}''; # ⌥P
        KeyboardShortcuts_delete = ''{"carbonKeyCode":51,"carbonModifiers":2048}''; # ⌥⌫
        pasteByDefault = true;
        historySize = 999;
        popupPosition = "cursor";
        searchMode = "mixed";
        highlightMatch = "bold";
        menuIcon = "clipboard";
        showApplicationIcons = true;
        showSearch = true;
        showFooter = true;
        showTitle = true;
        showSpecialSymbols = true;
        showRecentCopyInMenuBar = false;
        imageMaxHeight = 40;
        maxMenuItemLength = 50;
        previewWidth = 400.0;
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
    };
  };
}
