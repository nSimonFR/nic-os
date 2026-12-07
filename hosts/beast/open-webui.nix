# hosts/beast/open-webui.nix
#
# Open WebUI, the ChatGPT-style chat UI, on beast. Models come from beast's own
# ollama (127.0.0.1:11434, the default connection) and from the rpi5's
# tiny-llm-gate (Codex, Claude, ...) over the tailnet. Served over HTTPS by
# `tailscale serve` at https://beast.gate-mintaka.ts.net/, tailnet only (port 8080 stays on
# loopback). Reachable only while beast is awake (ADR 0012).
#
# The first account created at the URL becomes admin; later sign-ups are open to
# the tailnet until ENABLE_SIGNUP is flipped off in Admin → Settings → General.
{ pkgs, ... }:
let
  port = 8080;
  ts = "${pkgs.tailscale}/bin/tailscale";
in
{
  services.open-webui = {
    enable = true;
    host = "127.0.0.1";
    inherit port;
    environment = {
      OLLAMA_BASE_URL = "http://127.0.0.1:11434";
      # The gate runs without client keys (no `client_keys`); the field only needs a value.
      OPENAI_API_BASE_URL = "https://rpi5.gate-mintaka.ts.net:4001/v1";
      OPENAI_API_KEY = "unused";
      WEBUI_URL = "https://beast.gate-mintaka.ts.net";
      ANONYMIZED_TELEMETRY = "False";
      DO_NOT_TRACK = "True";
      SCARF_NO_ANALYTICS = "True";
    };
  };

  systemd.services.open-webui-serve = {
    description = "Tailscale Serve for Open WebUI";
    after = [
      "tailscaled.service"
      "open-webui.service"
    ];
    wants = [ "tailscaled.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      Restart = "on-failure";
      RestartSec = "10s";
      ExecStart = "${ts} serve --bg --https=443 http://127.0.0.1:${toString port}";
      ExecStop = "${ts} serve --https=443 off";
    };
  };
}
