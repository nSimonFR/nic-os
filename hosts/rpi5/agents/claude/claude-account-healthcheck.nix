# Hourly probe of the two long-lived Claude subscription tokens (Pro and Trusk,
# `claude setup-token`, in agenix) that rpi5, beast, cyrus and open-knowledge
# run on, with a self-updating Telegram alert when one is dead or missing. A
# `setup-token` token lasts a year: this is what tells you to renew it.
#
# On demand: sudo systemctl start anthropic-account-healthcheck
# (then journalctl -u it -n 20).
{
  config,
  pkgs,
  lib,
  telegramChatId,
  ...
}:
let
  # Same self-updating alerter monitoring.nix uses (send-once / edit-in-place /
  # resolve), from the shared seam in shared/notify.nix.
  telegramAlert = (import ../../../../shared/notify.nix { inherit pkgs; }).alert {
    tokenFile = config.age.secrets.telegram-bot-token.path;
    chatId = telegramChatId;
    name = "telegram-alert-anthropic";
  };

  healthcheck = pkgs.writeShellScript "anthropic-account-healthcheck" ''
    set -u
    export PATH=${
      lib.makeBinPath [
        pkgs.curl
        pkgs.coreutils
      ]
    }''${PATH:+:$PATH}

    # Probe one token file against the real Anthropic API. Uses an empty JSON
    # body: auth is validated before request-body validation, so a live token
    # returns 400 (invalid_request) while a dead token returns 401/403 — this
    # is a zero-cost probe (no model tokens are ever consumed). Any non-auth
    # status therefore means the credential was accepted.
    #   echoes: "OK <code>" | "DEAD <code>" | "MISSING" | "EMPTY" | "NETERR"
    probe() {
      local f=$1 tok code
      [ -r "$f" ] || { echo "MISSING"; return; }
      tok=$(cat "$f")
      [ -n "$tok" ] || { echo "EMPTY"; return; }
      code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
        -X POST https://api.anthropic.com/v1/messages \
        -H "content-type: application/json" \
        -H "authorization: Bearer $tok" \
        -H "anthropic-version: 2023-06-01" \
        -H "anthropic-beta: oauth-2025-04-20" \
        -d '{}' 2>/dev/null) || { echo "NETERR"; return; }
      case "$code" in
        401|403) echo "DEAD $code" ;;
        000|"")  echo "NETERR" ;;
        *)       echo "OK $code" ;;
      esac
    }

    body=""
    summary=""
    for f in ${config.age.secrets.claude-token-perso.path} ${config.age.secrets.claude-token-trusk.path}; do
      st=$(probe "$f")
      summary="$summary ''${f##*/}=$st"
      # Page on definitive credential problems, not transient network errors.
      case "$st" in DEAD*|MISSING|EMPTY) body="''${body}• $f: $st"$'\n' ;; esac
    done
    echo "anthropic-account-healthcheck:$summary"

    # Empty body clears any open alert; non-empty opens/updates one.
    printf '%s' "$body" | ${telegramAlert} "anthropic-accounts" "🔴 Claude subscription token issue"
  '';
in
{
  systemd.services.anthropic-account-healthcheck = {
    description = "Probe both Claude subscription tokens and alert on failure";
    # Runs as root: reads the nsimon-owned token secrets and the Telegram bot token.
    serviceConfig = {
      Type = "oneshot";
      ExecStart = healthcheck;
    };
  };

  systemd.timers.anthropic-account-healthcheck = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "10min";
      OnUnitActiveSec = "1h";
      Persistent = true;
    };
  };
}
