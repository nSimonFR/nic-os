# One Telegram message per Epic Games Store giveaway: name, picture, end time, store link.
# Reads Epic's public promotions feed, without an account: it can't tell what is already
# owned, and claiming stays manual (Epic puts a captcha on checkout).
{
  config,
  pkgs,
  telegramChatId,
  ...
}:
let
  tokenFile = config.age.secrets.telegram-bot-token.path;
  telegramNotify = (import ../../../shared/notify.nix { inherit pkgs; }).send {
    inherit tokenFile;
    chatId = telegramChatId;
    name = "epic-free-games-notify";
  };
in
{
  systemd.services.epic-free-games = {
    description = "Announce Epic Games Store free games on Telegram";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    onFailure = [ "epic-free-games-failure.service" ];
    startLimitIntervalSec = 3600;
    startLimitBurst = 3;
    environment.TELEGRAM_CHAT_ID = toString telegramChatId;
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      StateDirectory = "epic-free-games";
      LoadCredential = "telegram-token:${tokenFile}";
      ExecStart = "${pkgs.nicos-scripts}/bin/epic-free-games";
      Restart = "on-failure";
      RestartSec = "5min";
    };
  };

  systemd.timers.epic-free-games = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Games change at 17:00 Paris, and holiday ones last a day. 20:15 catches a late feed.
      OnCalendar = "*-*-* 17,20:15:00";
      Persistent = true;
    };
  };

  systemd.services.epic-free-games-failure = {
    description = "Notify Telegram when the Epic free-games check fails";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = ''${telegramNotify} "⚠️ epic-free-games failed on rpi5: journalctl -u epic-free-games -e"'';
    };
  };
}
