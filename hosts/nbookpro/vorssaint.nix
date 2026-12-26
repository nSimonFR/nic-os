# Vorssaint (cask, homebrew.nix) stands in for Amphetamine, KeyboardCleanTool and
# Maccy. It re-applies this file at every launch, so a key listed here changes here:
# an in-app change to it lasts until the next launch. Unlisted keys stay local, as do
# app state (onboarding, seen versions) and device lists (audio priority order).
# Current values: `defaults export com.vorssaint.utils -` (non-defaults only).
{ lib, ... }:
let
  installed = [
    "audioPriority"
    "autoQuit"
    "bluetoothSleep"
    "brightness"
    "cameraPreview"
    "cleaner"
    "cleaningMode"
    "clipboardHistory"
    "colorPicker"
    "connectedDevices"
    "dockClick"
    "dockPreview"
    "extraBrightness"
    "fanControl"
    "keepAwake"
    "killProcess"
    "mediaTools"
    "mixer"
    "monitorCPU"
    "monitorDisk"
    "monitorGPU"
    "monitorMemory"
    "monitorNetwork"
    "monitorPower"
    "mouseNavigation"
    "musicBlock"
    "notch"
    "notchAccessories"
    "notchAgents"
    "notchCalendar"
    "notchDownloads"
    "notchGestures"
    "notchLiveEqualizer"
    "notchLyrics"
    "notchMascot"
    "notchNotifications"
    "notchQueue"
    "notchTimer"
    "notchWatch"
    "portManager"
    "scratchpad"
    "screenOCR"
    "scrollHorizontal"
    "shelf"
    "smoothScroll"
    "soundOutputSwitcher"
    "spacesOrder"
    "switcher"
    "uninstaller"
    "urlCleaner"
    "windowLayout"
    "windowMaximizer"
  ];
  notInstalled = [
    "appUpdates"
    "commandBar"
    "diskImageInstaller"
    "finderCutPaste"
    "finderNewFile"
    "finderRename"
    "focusFollowsMouse"
    "homebrew"
    "keyboardDebounce"
    "linearScroll"
    "micMute"
    "middleClick"
    "mouseAcceleration"
    "mouseButtonShortcuts"
    "mouseClickDebounce"
    "pastePlain"
    "quickLauncher"
    "quickToggles"
    "quitApps"
    "quitWindowProtection"
    "radialMenu"
    "screenRecorder"
    "screenshot"
    "scrollInverter"
    "scrollSpeed"
    "scrollZoom"
    "superKey"
    "textSnippets"
    "wallpaper"
  ];
  features =
    value: names: lib.listToAttrs (map (n: lib.nameValuePair "featureAvailable.${n}" value) names);
in
{
  xdg.configFile."vorssaint/settings.plist".text = lib.generators.toPlist { escape = true; } {
    vorssaintBackupVersion = 1;
    settings =
      features true installed
      // features false notInstalled
      // {
        audioPriorityInputEnabled = true;
        audioPriorityOutputEnabled = true;
        autoQuitEnabled = true;
        bluetoothSleepEnabled = true;
        brightnessControlEnabled = true;
        clipboardHistoryEnabled = true;
        clipboardHistoryLimit = 250;
        clipboardHistoryShortcut = "shift+command:8"; # ⇧⌘C, Maccy's default
        dockClickMinimize = true;
        dockPreviewEnabled = true;
        extraBrightnessEnabled = true;
        mixerHeadphonesDisconnectSilenceAllowed = true;
        monitorPwrPeripherals = false;
        monitorPwrTemperature = true;
        mouseNavigationEnabled = true;
        musicBlockEnabled = true;
        notchAccessoriesEnabled = true;
        notchAgentsEnabled = true;
        notchCalendarEnabled = true;
        notchDownloadsEnabled = true;
        notchEnabled = true;
        notchGesturesEnabled = true;
        notchKeyboardLightControlHidden = true;
        notchLiquidGlassEnabled = false;
        notchLyricsEnabled = true;
        notchMascotEnabled = true;
        notchNotificationsEnabled = true;
        notchQueueEnabled = true;
        notchScratchpadControlHidden = true;
        notchSize = "spacious";
        notchTimerEnabled = true;
        notchWatchEnabled = true;
        scrollHorizontalEnabled = true;
        scrollInverterHorizontalEnabled = false;
        shelfEnabled = true;
        smoothScrollEnabled = true;
        soundOutputSwitcherEnabled = true;
        spacesOrderEnabled = true;
        switcherEnabled = true;
        switcherPreviewSize = "normal";
        urlCleanerEnabled = true;
        windowLayoutShortcutsEnabled = true;
        windowMaximizeEnabled = true;
      };
  };
}
