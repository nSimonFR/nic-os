# hosts/beast/t3code.nix
#
# T3 Code server on beast, a second T3 Connect node beside the rpi5's
# (hosts/rpi5/agents/t3code.nix): a cloudflared tunnel to 127.0.0.1:3773, plus
# https://beast.<tailnet>, which the rpi5's link tries before the relay. Stock upstream `t3` (pkgs/agents/t3code.nix, linux-x64),
# without the nSimonFR-ai fork's changes.
#
# beast is off unless woken: `beast-wake` from the rpi5 (ADR 0012). Its
# idle hibernate (idle-hibernate.nix) waits while `t3-live-threads` reports a live thread, and T3's
# own sleep lock (polkit rule below) keeps hypridle from hibernating it, so a
# running thread is cut off by neither.
#
# Sign-in and link state live in ~/.t3/userdata, set up once by hand on beast:
#   t3 connect login --headless && t3 connect link
#   sudo systemctl restart t3code
# Agent CLIs (claude, codex) need their own login on beast too.
#
# Like the rpi5's server, it runs behind the Pi's Agent Vault: keys saved in T3
# (Linear: `__linear_key__`) and the ones sessions use are placeholders, swapped
# for the real value on the Pi. The env is fetched over ssh at each start
# (shared/agent-vault-fetch.nix); the last copy is reused if the Pi is down.
{
  config,
  inputs,
  lib,
  pkgs,
  tailnetFqdn,
  username,
  ...
}:
let
  inherit (pkgs) t3code;
  # T3 Connect's relay refuses cloudflared older than 2026.10.3 since T3 0.1.11;
  # release-26.05 has 2026.7.3, nixpkgs-unstable has a new enough one.
  # Not an NixOS module argument on beast (Home Manager only), so import it here.
  unstablePkgs = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    config.allowUnfree = true; # claude-code
  };
  inherit (unstablePkgs) cloudflared;
  homeDir = config.users.users.${username}.home;
  vaultDir = "${homeDir}/.config/agent-vault";
  fetchVaultEnv = import ../../shared/agent-vault-fetch.nix {
    inherit pkgs tailnetFqdn;
    dir = vaultDir;
  };
  # proxy.env's NO_PROXY (the rpi5's: loopback, .ts.net for Aperture, Telegram,
  # Entire) plus GitHub, which beast reaches with its own logins as before.
  noProxy = lib.concatStringsSep "," [
    "localhost"
    "127.0.0.1"
    "::1"
    "api.telegram.org"
    ".ts.net"
    ".entire.io"
    ".entire.com"
    "github.com"
    "api.github.com"
    "uploads.github.com"
  ];
  directEnv = pkgs.writeText "t3code-direct.env" ''
    NO_PROXY=${noProxy}
    no_proxy=${noProxy}
  '';

  # Live-thread count for the idle-hibernate guard and beast-idle-alert (rpi5).
  t3LiveThreads = pkgs.writeShellApplication {
    name = "t3-live-threads";
    runtimeInputs = [
      t3code
      pkgs.jq
      pkgs.sqlite
      pkgs.systemd
      pkgs.util-linux # runuser
      pkgs.getent
    ];
    text = builtins.readFile ./t3-live-threads.sh;
  };
in
{
  # `t3 pair`, `t3 connect status`, `t3 project …` talk to the running server.
  environment.systemPackages = [
    t3code
    t3LiveThreads
  ];

  # T3 holds a logind sleep lock while agents work (`systemd-inhibit --what=sleep
  # --mode=block`, KeepAwake.ts), so hypridle's 60-min `systemctl hibernate` is
  # refused mid-thread. As a system service it has no login session, so polkit
  # only allows that lock interactively and T3 logged "Access denied" while beast
  # suspended under a running thread (2026-11-30); the lock blocks hibernate too. Grant that one action to the
  # service's user; the lock ends 60 s after the last run.
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id === "org.freedesktop.login1.inhibit-block-sleep" &&
          subject.user === "${username}") {
        return polkit.Result.YES;
      }
    });
  '';

  # T3's own `tailscale serve` (T3CODE_TAILSCALE_SERVE) needs an operator.
  services.tailscale.extraSetFlags = [ "--operator=${username}" ];

  systemd.services.t3code = {
    description = "T3 Code server (T3 Connect host)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];

    # Agent sessions run in this unit's cgroup. New versions land on
    # `systemctl restart t3code` or the next boot.
    restartIfChanged = false;

    # Providers and the tools their sessions call, ahead of the system path.
    path = [
      unstablePkgs.claude-code
      unstablePkgs.codex
      pkgs.git
      pkgs.gh
      pkgs.openssh
    ];

    serviceConfig = {
      # As the human, like the rpi5's unit: sessions edit his checkouts.
      User = username;
      Group = config.users.users.${username}.group;
      WorkingDirectory = homeDir;

      # `-`: a failed fetch keeps the last env (or none: then T3 runs unproxied).
      ExecStartPre = "-${fetchVaultEnv}";
      ExecStart = "${t3code}/bin/t3 serve --no-browser";
      # Read at each exec, so ExecStart sees what ExecStartPre wrote. A later
      # file wins, so directEnv overrides proxy.env's NO_PROXY.
      EnvironmentFile = [
        "-${vaultDir}/proxy.env"
        "${directEnv}"
      ];

      # Upstream's own unit (`t3 service install`) uses these.
      KillMode = "mixed";
      Restart = "always";
      RestartSec = 5;
      # Killing the server takes every session in this cgroup with it. Sessions
      # still go first: T3 raises each agent to 800 at launch.
      OOMScoreAdjust = -500;
      # SIGTERM exits 130, which would mark every clean stop as failed.
      SuccessExitStatus = 130;

      Environment = [
        "HOME=${homeDir}"
        "T3CODE_TAILSCALE_SERVE=1"
        "SHELL=${pkgs.zsh}/bin/zsh"
        # Otherwise T3 Connect downloads its own cloudflared into ~/.t3.
        "T3CODE_CLOUDFLARED_PATH=${cloudflared}/bin/cloudflared"
        # T3 Connect's public config. Official builds bake these in; the same
        # values the rpi5 unit carries, from the official build.
        "T3CODE_RELAY_URL=https://relay.t3.codes"
        "T3CODE_CLERK_PUBLISHABLE_KEY=pk_live_Y2xlcmsudDMuY29kZXMk"
        "T3CODE_CLERK_CLI_OAUTH_CLIENT_ID=hzxSgY2cH10sDU2r"
      ];
    };
  };
}
