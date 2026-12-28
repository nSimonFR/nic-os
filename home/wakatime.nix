{
  pkgs,
  unstablePkgs,
  lib,
  config,
  ...
}:
{
  # Needs wakatime-cli 2.x: 1.x predates the [api_urls] section of ~/.wakatime.cfg, which also
  # sends heartbeats to the self-hosted wakapi.
  home.packages = [ unstablePkgs.wakatime-cli ];

  # AI transcript sync (Claude, Codex, Hermes…) — off the Claude Code hook,
  # where it took >30s per tool call. Resumes from ai_logs_last_parsed_at:
  # ~1s after a short gap, ~80s after 2h. Hourly: each run wakes the rpi5's wakapi,
  # which reads ~250 MB from the SSD to start and then stays up 10 minutes.
  systemd.user.services.wakatime-ai-sync = lib.mkIf pkgs.stdenv.isLinux {
    Unit.Description = "Sync AI agent activity to WakaTime/Wakapi";
    Service = {
      Type = "oneshot";
      ExecStart = "${unstablePkgs.wakatime-cli}/bin/wakatime-cli --sync-ai-activity --plugin Claude-Code-wakatime/1.0";
      Nice = 19;
      IOSchedulingClass = "idle";
    };
  };
  systemd.user.timers.wakatime-ai-sync = lib.mkIf pkgs.stdenv.isLinux {
    Unit.Description = "Periodic WakaTime AI activity sync";
    Timer = {
      OnBootSec = "5min";
      OnUnitActiveSec = "1h";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # ~/.wakatime.cfg — written from agenix-managed encrypted INI.
  # Plugins (Cursor, VS Code, Zed, Vim, browser ext, Claude Code hook) all
  # read this file. Editor-specific wiring lives in ./editors.nix.
  home.activation.wakatimeConfig = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    # The secret path expands $XDG_RUNTIME_DIR, unset when this runs at boot (set -u).
    XDG_RUNTIME_DIR=''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
    if [ -f "${config.nic.userSecrets.wakatime-cfg}" ]; then
      run install -m 600 "${config.nic.userSecrets.wakatime-cfg}" "$HOME/.wakatime.cfg"
    fi
  '';
}
