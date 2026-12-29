# beast power discipline, rpi5 side. beast hibernates itself after an hour unused
# (hosts/beast/idle-hibernate.nix); `beast-wake` sends the WOL and can pin it
# awake, and `beast-idle-alert` pages every 4h if beast stays on without going to sleep —
# the backstop for when that guard breaks. The rpi5 owns both: WOL is layer-2
# only and this is the only box on beast's LAN, and a watcher has to outlive what
# it watches.
{
  config,
  pkgs,
  lib,
  telegramChatId,
  ...
}:
let
  # Send-once / edit-in-place / auto-resolve: "beast is idling" is a condition
  # that clears, not a one-shot event.
  telegramAlert = (import ../../../shared/notify.nix { inherit pkgs; }).alert {
    tokenFile = config.age.secrets.telegram-bot-token.path;
    chatId = telegramChatId;
    name = "telegram-alert-beast";
  };

  beastWake = pkgs.callPackage ../../../pkgs/cli/beast-wake { };

  beastIdleAlert = pkgs.writeShellApplication {
    name = "beast-idle-alert";
    runtimeInputs = [
      pkgs.tailscale
      pkgs.jq
      pkgs.gnugrep
      pkgs.gawk
      pkgs.coreutils
      pkgs.util-linux # runuser — the ssh hop goes as nsimon, not root
    ];
    text = ''
      TELEGRAM_ALERT=${telegramAlert}
    ''
    + builtins.readFile ../scripts/beast-idle-alert.sh;
  };
in
{
  # On PATH for humans and agents alike, in place of a bare `wakeonlan <mac>`.
  environment.systemPackages = [ beastWake ];

  systemd.services.beast-idle-alert = {
    description = "Alert when beast is on and will not hibernate by itself";
    # Root reads the age-encrypted bot token; the script drops to nsimon to ssh.
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe beastIdleAlert;
    };
  };

  systemd.timers.beast-idle-alert = {
    description = "Four-hourly check that beast can still put itself to sleep";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "15min";
      OnUnitActiveSec = "4h";
      Persistent = true; # an idling beast outlasts a Pi reboot
    };
  };
}
