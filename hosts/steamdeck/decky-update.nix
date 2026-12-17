# Keep Decky Loader on its latest stable release. A Steam client update can break the
# installed Decky (its menu stops loading while plugin_loader keeps running), and the fix
# is usually a Decky release out within days. Decky itself is installed by hand (root unit,
# ~/homebrew): this only asks its root backend to run its own updater, so no sudo here.
# Hourly, on AC, never while a game runs (the update restarts plugin_loader).
{ pkgs, ... }:
let
  update = pkgs.writers.writePython3Bin "decky-update" {
    libraries = [ pkgs.python3Packages.aiohttp ];
    flakeIgnore = [ "E501" ]; # treefmt formats with black (88 columns)
  } (builtins.readFile ./decky-update.py);
in
{
  systemd.user.services.decky-update = {
    Unit = {
      Description = "Update Decky Loader to its latest stable release";
      ConditionACPower = true;
    };
    Service = {
      Type = "oneshot";
      Environment = [ "PGREP=${pkgs.procps}/bin/pgrep" ];
      ExecStart = "${update}/bin/decky-update";
    };
  };
  systemd.user.timers.decky-update = {
    Unit.Description = "Check for a new Decky Loader hourly";
    Timer = {
      OnCalendar = "hourly";
      Persistent = true;
      RandomizedDelaySec = "10min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
