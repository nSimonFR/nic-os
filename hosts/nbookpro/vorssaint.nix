# Vorssaint (cask, homebrew.nix) stands in for Amphetamine, KeyboardCleanTool and
# Maccy. It re-applies this file at every launch, so a key listed here changes here:
# an in-app change to it lasts until the next launch. Unlisted keys stay local, as do
# app state (onboarding, seen versions) and device lists (audio priority order).
# Current values: `defaults export com.vorssaint.utils -` (only keys the app has saved).
{ lib, ... }:
let
  installedFeatures = [
    "appUpdates"
    "audioPriority"
    "autoQuit"
    "bluetoothSleep"
    "brightness"
    "cameraPreview"
    "cleaner"
    "cleaningMode"
    "clipboardHistory"
    "colorPicker"
    "commandBar"
    "connectedDevices"
    "diskImageInstaller"
    "dockClick"
    "dockPreview"
    "extraBrightness"
    "fanControl"
    "finderCutPaste"
    "finderNewFile"
    "finderRename"
    "focusFollowsMouse"
    "homebrew"
    "keepAwake"
    "keyboardDebounce"
    "killProcess"
    "linearScroll"
    "mediaTools"
    "micMute"
    "middleClick"
    "mixer"
    "monitorCPU"
    "monitorDisk"
    "monitorGPU"
    "monitorMemory"
    "monitorNetwork"
    "monitorPower"
    "mouseAcceleration"
    "mouseButtonShortcuts"
    "mouseClickDebounce"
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
    "pastePlain"
    "portManager"
    "quickLauncher"
    "quickToggles"
    "quitApps"
    "quitWindowProtection"
    "radialMenu"
    "scratchpad"
    "screenOCR"
    "screenRecorder"
    "screenshot"
    "scrollHorizontal"
    "scrollInverter"
    "scrollSpeed"
    "scrollZoom"
    "shelf"
    "smoothScroll"
    "soundOutputSwitcher"
    "spacesOrder"
    "superKey"
    "switcher"
    "textSnippets"
    "uninstaller"
    "urlCleaner"
    "wallpaper"
    "windowLayout"
    "windowMaximizer"
  ];
in
{
  xdg.configFile."vorssaint/settings.plist".text = lib.generators.toPlist { escape = true; } {
    vorssaintBackupVersion = 1;
    settings =
      lib.listToAttrs (map (n: lib.nameValuePair "featureAvailable.${n}" true) installedFeatures)
      // {
        appAppearance = "dark";
        audioPriorityInputEnabled = true;
        audioPriorityOutputEnabled = true;
        autoQuitEnabled = true;
        batteryLimitPercent = 10;
        bluetoothSleepEnabled = true;
        brightnessControlEnabled = true;
        clipboardAutoClearDelaySeconds = 20;
        clipboardHistoryEnabled = true;
        clipboardHistoryLimit = 250;
        clipboardHistoryMenuBarPreviewLength = 20;
        clipboardHistoryRetentionDays = 0;
        clipboardHistoryShortcut = "shift+command:8"; # ⇧⌘C, Maccy's default
        defaultDurationMinutes = 0;
        dockClickMinimize = true;
        dockPreviewEnabled = true;
        extraBrightnessEnabled = true;
        keepAwakeActiveIcon = "vorssaint";
        keepAwakeIconTint = "orange";
        keepAwakeMouseJiggleIntervalMinutes = 5;
        keepAwakeRightClickToggle = true;
        keepAwakeSwitchUsesUntil = false;
        keyboardDebounceWindowMs = 5;
        launchAtLoginWanted = true;
        liquidGlassEnabled = true;
        menuBarBattery = false;
        menuBarBatteryTemperature = false;
        menuBarBatteryTime = true;
        menuBarCPU = false;
        menuBarConnectedDevices = false;
        menuBarFanSpeed = false;
        menuBarGPU = false;
        menuBarMemory = true;
        menuBarMemoryStyle = "both";
        menuBarMetricAppearance = "values";
        menuBarPower = false;
        minimalWindowPreviews = false;
        mixerHeadphonesDisconnectSilenceAllowed = true;
        monitorAlertBatteryPercent = 15;
        monitorAlertBatteryTemperatureThreshold = 40;
        monitorAlertCPUTemperatureThreshold = 90;
        monitorAlertCPUThreshold = 90;
        monitorAlertCooldownMinutes = 15;
        monitorAlertDiskFreePercent = 10;
        monitorIntervalSeconds = 2;
        monitorMemoryMetric = "used";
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
        notchHideUntilHover = false;
        notchHoverExpands = false;
        notchKeyboardLightControlHidden = true;
        notchLiquidGlassEnabled = true;
        notchLyricsEnabled = true;
        notchMascotEnabled = true;
        notchNotificationsEnabled = true;
        notchOpenOnHover = true;
        notchQueueEnabled = true;
        notchRestingGlass = false;
        notchScratchpadControlHidden = true;
        notchSize = "compact";
        notchTimerEnabled = true;
        notchWatchEnabled = true;
        previewSize = "normal";
        scrollHorizontalEnabled = true;
        scrollInverterHorizontalEnabled = false;
        shelfEnabled = true;
        smoothScrollEnabled = true;
        soundOutputSwitcherEnabled = true;
        spacesOrderEnabled = true;
        switcherEnabled = true;
        switcherIconRowMode = false;
        switcherPreviewSize = "small";
        switcherSimpleMode = false;
        urlCleanerEnabled = true;
        windowLayoutShortcutsEnabled = true;
        windowMaximizeEnabled = true;
      };
  };
}
