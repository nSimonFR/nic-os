# Three ways to notify, by lifecycle:
#
#   alert  a condition that fires, then clears: one self-updating message per incident.
#                                    → hosts/rpi5/scripts/telegram-alert.sh
#   send   a one-shot event; through `alert` it would stay "⚠ ongoing" forever.
#                                    → shared/scripts/telegram-send.sh
#   agent  agent chatter, batched by rpi5's :8088 aggregator for up to 15 min.
#                                    → shared/scripts/agent-notify.sh
#
# Usage:  notify = import ./notify.nix { inherit pkgs; };
#         printf '%s' "$body" | ${notify.alert { inherit tokenFile chatId; }} <key> "<title>"
{ pkgs }:
let
  inherit (pkgs) lib;
  path = drvs: "${lib.makeBinPath drvs}\${PATH:+:$PATH}";
in
{
  alert =
    {
      tokenFile,
      chatId,
      name ? "telegram-alert",
      stateDir ? "/var/lib/telegram-alerts",
    }:
    pkgs.writeShellScript name ''
      export TELEGRAM_TOKEN_FILE=${tokenFile}
      export TELEGRAM_CHAT_ID=${toString chatId}
      export ALERT_STATE_DIR=${stateDir}
      export PATH=${
        path [
          pkgs.curl
          pkgs.jq
          pkgs.coreutils
        ]
      }
      exec ${pkgs.bash}/bin/bash ${../hosts/rpi5/scripts/telegram-alert.sh} "$@"
    '';

  send =
    {
      tokenFile,
      chatId,
      name ? "telegram-send",
    }:
    pkgs.writeShellScript name ''
      export TELEGRAM_TOKEN_FILE=${tokenFile}
      export TELEGRAM_CHAT_ID=${toString chatId}
      export PATH=${
        path [
          pkgs.curl
          pkgs.coreutils
          pkgs.python3
        ]
      }
      exec ${pkgs.bash}/bin/bash ${./scripts/telegram-send.sh} "$@"
    '';

  # `source` is baked in unless null — home/scripts/claude-notify.sh varies it
  # per invocation and passes its own.
  agent =
    {
      name,
      source ? null,
    }:
    pkgs.writeShellScript "${name}-agent-notify" ''
      export PATH=${
        path [
          pkgs.curl
          pkgs.jq
          pkgs.coreutils
        ]
      }
      exec ${pkgs.bash}/bin/bash ${./scripts/agent-notify.sh} ${
        lib.optionalString (source != null) "--source ${lib.escapeShellArg source}"
      } "$@"
    '';
}
