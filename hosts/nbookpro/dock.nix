# The Dock lives in dock.json ("~/" = home), saved from the Mac with `dock-save`.
# Written only when it changed since the last write, so a deploy keeps hand changes.
# Tiles use nix-darwin's own encoding; system.defaults.dock would rewrite at every switch.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  user = config.system.primaryUser;
  dock = builtins.fromJSON (
    builtins.replaceStrings [ ''"~/'' ] [ ''"/Users/${user}/'' ] (builtins.readFile ./dock.json)
  );
  opts = options.system.defaults.dock;
  prefs = dock.settings // {
    persistent-apps = opts.persistent-apps.apply (
      map (a: if builtins.isString a then { app = a; } else a) dock.apps
    );
    persistent-others = opts.persistent-others.apply dock.others;
  };
  # Its own store path is the marker: it changes exactly when a value does.
  apply = pkgs.writeShellScript "dock-apply" ''
    marker=$HOME/.local/state/nic-os/dock-applied
    [ "$(cat "$marker" 2>/dev/null)" = "$0" ] && exit 0
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (
        k: v:
        "defaults write com.apple.dock ${lib.escapeShellArg k} ${
          lib.escapeShellArg (lib.generators.toPlist { escape = true; } v)
        }"
      ) prefs
    )}
    killall Dock || true
    mkdir -p "''${marker%/*}" && echo "$0" >"$marker"
  '';
  save = pkgs.writeShellScriptBin "dock-save" ''exec ${pkgs.python3}/bin/python3 -I ${./scripts/dock-save.py} ${./dock.json} "$@"'';
  asUser = "launchctl asuser \"$(id -u -- ${user})\" sudo -H --user=${user} --";
in
{
  environment.systemPackages = [ save ];

  # Before dock-nextcloud.nix (mkAfter = 1500), which repoints the ~/Nextcloud tile.
  # -H: macOS sudo keeps root's HOME.
  # The check runs after dock-nextcloud.nix, and lands in the switch and deploy logs.
  system.activationScripts.userDefaults.text = lib.mkMerge [
    (lib.mkOrder 1450 "${asUser} ${apply} || true")
    (lib.mkOrder 1600 "${asUser} ${lib.getExe save} --check || true")
  ];
}
