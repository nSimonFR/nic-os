# Epic Games weekly free games. `node src/index.ts` does one pass and exits (the cron is
# only in upstream's Docker entrypoint), so a timer runs it as a oneshot.
#
# It does not claim anything: Epic puts a captcha on checkout. Each unclaimed game gets one
# Telegram message with a checkout button, and one more on its last day
# (pkgs/services/epicgames-freegames/notices.ts, state in sent-notices.json).
#
# Auth: approve a device code once (link sent to Telegram); the session is then kept in the
# state dir and refreshed. On an hCaptcha the tool opens a portal (loopback :3211, tailnet
# :3750) and sends its link.
{
  config,
  pkgs,
  lib,
  telegramChatId,
  tailnetFqdn,
  ...
}:
let
  # ── Tunables ───────────────────────────────────────────────────────────────
  # Epic account email is injected from agenix at render time (not a secret, but
  # this repo is public → kept out of git): /run/agenix/epicgames-account-email.

  stateDir = "/var/lib/epicgames-freegames"; # = CONFIG_DIR (config.json + session)
  configFile = "${stateDir}/config.json";

  # Device/captcha web portal: bound to loopback here, exposed tailnet-only via
  # nic.services.epicgames-freegames below (external 3750 → 127.0.0.1:3211).
  portalPort = 3211;
  portalUrl = "https://${tailnetFqdn}:3750";

  epicgames-freegames = pkgs.callPackage ../../../pkgs/services/epicgames-freegames-node.nix { };

  # Telegram ping for systemd job failure (the tool's own notifier handles
  # game/captcha events). One-shot seam, not the stateful alerter: a failed run
  # has no "resolved" callback, so telegramAlert would leave a message stuck at
  # "⚠ ongoing" — the next successful run just never mentions it.
  telegramNotify = (import ../../../shared/notify.nix { inherit pkgs; }).send {
    tokenFile = config.age.secrets.telegram-bot-token.path;
    chatId = telegramChatId;
    name = "efg-telegram-notify";
  };
in
{
  users.users.epicgames-freegames = {
    isSystemUser = true;
    group = "epicgames-freegames";
    home = stateDir;
  };
  users.groups.epicgames-freegames = { };

  # Writes config.json for the service user (0400). Runs as root because the Telegram token is
  # only readable by group for-sure. Re-runs when the token rotates.
  systemd.services.epicgames-freegames-config = {
    description = "Render epicgames-freegames config.json (inject Telegram token)";
    before = [ "epicgames-freegames.service" ];
    restartTriggers = [
      config.age.secrets.telegram-bot-token.file
      config.age.secrets.epicgames-account-email.file
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      install -d -m 0750 -o epicgames-freegames -g epicgames-freegames ${stateDir}
      token=$(cat /run/agenix/telegram-bot-token)
      email=$(cat /run/agenix/epicgames-account-email)
      # The token reaches jq through the environment, not argv (ps shows argv).
      TG_TOKEN=$token ${pkgs.jq}/bin/jq -n \
        --arg email "$email" \
        --arg chatId "${toString telegramChatId}" \
        --arg baseUrl "${portalUrl}" \
        --argjson port ${toString portalPort} \
        '{
          logLevel: "info",
          webPortalConfig: { baseUrl: $baseUrl, listenOpts: { port: $port, host: "127.0.0.1" } },
          accounts: [ { email: $email } ],
          notifiers: [ { type: "telegram", token: $ENV.TG_TOKEN, chatId: $chatId } ]
        }' > ${configFile}
      chown epicgames-freegames:epicgames-freegames ${configFile}
      chmod 0400 ${configFile}
    '';
  };

  # ── Redeem run (oneshot: one pass, then process.exit(0) → zero idle RAM) ────
  systemd.services.epicgames-freegames = {
    description = "Find Epic Games Store free games to claim (single run)";
    after = [
      "network-online.target"
      "epicgames-freegames-config.service"
    ];
    wants = [ "network-online.target" ];
    requires = [ "epicgames-freegames-config.service" ];
    onFailure = [ "epicgames-freegames-failure.service" ];
    environment = {
      CONFIG_DIR = stateDir;
      CHROMIUM_PATH = lib.getExe pkgs.chromium;
      TZ = "Europe/Paris";
      NODE_ENV = "production";
      # Cap the Node heap here; the Chromium spike is bounded by this heap cap
      # + the earlyoom backstop (no MemoryMax measured for this unit yet).
      NODE_OPTIONS = "--max-old-space-size=384";
    };
    serviceConfig = {
      Type = "oneshot";
      User = "epicgames-freegames";
      Group = "epicgames-freegames";
      WorkingDirectory = stateDir;
      ExecStart = lib.getExe epicgames-freegames;
      # Cap a stuck run (e.g. an unattended captcha/device-code wait):
      # Epic's device code expires in ~10 min, so 15 min covers the happy path
      # and fails cleanly otherwise (→ Telegram alert, retries tomorrow).
      TimeoutStartSec = "15min";
    };
  };

  systemd.timers.epicgames-freegames = {
    description = "Daily Epic free-games check (12:30)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # At least every 2 days: Epic's refresh token lasts 48 h and only a run extends it. Longer
      # gaps need an interactive login each time.
      OnCalendar = "*-*-* 12:30:00";
      Persistent = true; # catch up a missed run if the Pi was off
      RandomizedDelaySec = "45m"; # be polite to Epic; don't hit exactly on the hour
    };
  };

  # ── Failure alert → Telegram ───────────────────────────────────────────────
  systemd.services.epicgames-freegames-failure = {
    description = "Notify Telegram when the Epic free-games run fails";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = ''${telegramNotify} "⚠️ epicgames-freegames run failed on rpi5 — check: journalctl -u epicgames-freegames -e"'';
    };
  };

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.epicgames-freegames = {
    backup = [ "none" ];
    backupNote =
      "${stateDir} holds a generated config.json plus an Epic device-auth "
      + "session. The config is rendered from the store on every run, and the "
      + "session refreshes itself every 48h (hence the daily timer) — a restored "
      + "copy would already be expired. Recovery is re-authenticating via the "
      + "captcha portal.";

    # No tile: the portal only listens during a run, and only when Epic demands
    # an interactive solve. Tailnet-only serve so the Telegram captcha link
    # resolves from a phone.
    public = {
      order = 380;
      port = 3750;
      backend = "http://127.0.0.1:${toString portalPort}";
    };
  };
}
