# Vorssaint (cask, homebrew.nix) stands in for Amphetamine, KeyboardCleanTool and
# Maccy. It re-applies this file at every launch: only what those three need is
# here, everything else is set in the app and stays local.
{ lib, ... }:
{
  xdg.configFile."vorssaint/settings.plist".text = lib.generators.toPlist { escape = true; } {
    vorssaintBackupVersion = 1;
    settings = {
      "featureAvailable.keepAwake" = true;
      "featureAvailable.cleaningMode" = true;
      "featureAvailable.clipboardHistory" = true;
      clipboardHistoryEnabled = true;
      clipboardHistoryLimit = 250;
      clipboardHistoryShortcut = "shift+command:8"; # ⇧⌘C, Maccy's default
    };
  };
}
