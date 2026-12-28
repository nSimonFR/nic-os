# Tell the T3 thread that owns a PR when its head gets approved, so the thread follows
# the merge and the deploy (shared/skills/pr, step 5) instead of staying stopped at its
# hand-back.
#
# GitHub pushes the review: webhook → 443 mux /hooks/ → webhook.service, which checks the
# signature and drops a trigger file → the path unit starts the relay. The public receiver
# runs nothing else and holds no token; the relay asks GitHub again what was approved.
#
# GitHub never resends a failed delivery and a T3 host may be asleep, hence the hourly run.
#
# GitHub side, once (repo Settings → Webhooks, owner only): the URL
# `https://<host>/hooks/github-review`, content type application/json, event "Pull request
# reviews", secret = secrets/github-review-webhook-secret.age.
#
# On-demand: sudo systemctl start pr-approval-relay
# Logic: hosts/rpi5/scripts/lib/nicos_scripts/claude/approval_relay.py
# State: ~/.local/state/pr-approval-relay/state.json. T3 delivers an approval's message
# once, so dropping an entry does not tell a thread again.
{
  config,
  pkgs,
  username,
  ...
}:
let
  port = 8350;
  runDir = "github-review";
  trigger = "/run/${runDir}/approved";
in
{
  age.secrets.github-review-webhook-secret.file = ../secrets/github-review-webhook-secret.age;

  services.webhook = {
    enable = true;
    ip = "127.0.0.1";
    inherit port;
    verbose = false;
    # Templated: `credential` reads the secret at start, so it stays out of the store.
    hooksTemplated.github-review = ''
      {
        "id": "github-review",
        "http-methods": ["POST"],
        "execute-command": "${pkgs.coreutils}/bin/touch",
        "pass-arguments-to-command": [{ "source": "string", "name": "${trigger}" }],
        "trigger-rule": { "and": [
          { "match": {
            "type": "payload-hmac-sha256",
            "secret": "{{ credential "secret" | js }}",
            "parameter": { "source": "header", "name": "X-Hub-Signature-256" } } },
          { "match": {
            "type": "value",
            "value": "approved",
            "parameter": { "source": "payload", "name": "review.state" } } }
        ] }
      }
    '';
  };
  systemd.services.webhook = {
    restartTriggers = [ config.age.secrets.github-review-webhook-secret.file ];
    serviceConfig = {
      LoadCredential = "secret:${config.age.secrets.github-review-webhook-secret.path}";
      RuntimeDirectory = runDir;
      MemoryMax = "64M";
      RestartSec = 10;
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      CapabilityBoundingSet = "";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_UNIX"
      ];
    };
  };

  systemd.paths.pr-approval-relay = {
    wantedBy = [ "paths.target" ];
    pathConfig.PathExists = trigger;
  };

  systemd.services.pr-approval-relay = {
    description = "Tell the owning T3 thread when a PR gets approved";
    after = [
      "t3code.service"
      "t3-mcp-token.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      User = username;
      Group = "users";
      # Removed before the run: an approval that lands during it starts another one.
      # Then GitHub's API gets a moment to list the review it just announced.
      ExecStartPre = [
        "+${pkgs.coreutils}/bin/rm -f ${trigger}"
        "${pkgs.coreutils}/bin/sleep 10"
      ];
      ExecStart = "${pkgs.nicos-scripts}/bin/pr-approval-relay";
      # No Restart=: a unit waiting for its restart makes every deploy's activation fail.
      TimeoutStartSec = "10min";
      Environment = [
        "HOME=/home/${username}"
        # gh from the user profile: the OneCLI-brokered one (hosts/rpi5/home.nix).
        "PATH=/etc/profiles/per-user/${username}/bin:/run/current-system/sw/bin"
        "RELAY_DRY_RUN=0"
      ];
    };
  };

  systemd.timers.pr-approval-relay = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitInactiveSec = "1h";
    };
  };

  nic.services.webhook = {
    backup = [ "none" ];
    backupNote = "stateless: the hooks are generated from this file";
    public = {
      order = 390;
      port = 443;
      backend = "http://127.0.0.1:${toString port}";
      proxied = true;
      authenticated = true; # GitHub's HMAC signature, checked by the hook
      muxPath = "/hooks";
    };
  };
}
