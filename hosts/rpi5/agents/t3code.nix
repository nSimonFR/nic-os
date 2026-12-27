# hosts/rpi5/agents/t3code.nix
#
# T3 Code server (Ferrum, see shared/t3-server.nix), reached from the desktop/mobile/web apps through T3 Connect
# (a cloudflared tunnel to 127.0.0.1:3773). On the tailnet it is reachable only as
# Aperture's `t3` MCP connector (aperture-sync.nix), at :4120; every
# request still needs a T3 credential.
#
# Sign-in and link state live in ~/.t3/userdata, set up once by hand:
#   t3 connect login --headless && t3 connect link
#   sudo systemctl restart t3code
{
  config,
  lib,
  pkgs,
  username,
  ...
}:
let
  inherit (pkgs) t3code;
  t3McpPort = 4120;
  # Aperture's credential for T3's /mcp, read by aperture-config-sync.
  t3McpTokenDir = "/var/lib/t3-mcp-token";
  # T3 Connect's relay refuses cloudflared older than 2026.10.3 since T3 0.1.11;
  # release-26.05 has 2026.7.3, nixpkgs-unstable has a new enough one.
  inherit (pkgs.unstablePkgs) cloudflared;
  homeDir = config.users.users.${username}.home;
  # proxy.env's NO_PROXY plus the GitHub API, so the side panel sends the
  # human's token saved in T3's Settings instead of the broker's nSimonFR-ai one.
  # Sessions still reach GitHub through the broker: git via its gitconfig, gh
  # via its wrapper, both of which re-apply the proxy.
  githubDirect =
    let
      noProxy = lib.concatStringsSep "," [
        "localhost"
        "127.0.0.1"
        "::1"
        "api.telegram.org"
        ".ts.net"
        ".entire.io"
        ".entire.com"
        "api.github.com"
        "uploads.github.com"
      ];
    in
    pkgs.writeText "t3code-github-direct.env" ''
      NO_PROXY=${noProxy}
      no_proxy=${noProxy}
    '';
in
{
  imports = [ ../../../shared/t3-policy-linux.nix ];

  # `t3 pair`, `t3 connect status`, `t3 project …` talk to the running server.
  environment.systemPackages = [ t3code ];

  # Preview tabs run the generic-Linux chrome-headless-shell T3 downloads into
  # ~/.t3/tools; `t3 browser setup` installs these with apt, which NixOS lacks.
  # List = its DT_NEEDED (checked on 157.0.8103.38).
  programs.nix-ld = {
    enable = true;
    libraries =
      with pkgs;
      [
        stdenv.cc.cc.lib
        glib
        nspr
        nss
        at-spi2-core # atk, atspi
        dbus
        libgbm
        expat
        libxkbcommon
        systemd # libudev; already in the closure
        alsa-lib
      ]
      ++ (with xorg; [
        libX11
        libXcomposite
        libXdamage
        libXext
        libXfixes
        libXrandr
        libxcb
      ]);
  };

  # T3 hands Chrome the server env, OneCLI's proxy included; Chrome drops
  # the proxy's credentials and the proxy refuses it. Under KDE, Chrome reads
  # kioslaverc instead of *_PROXY. Both KDE vars are required (tested).
  systemd.tmpfiles.rules = [
    "L+ ${homeDir}/.config/kioslaverc - - - - ${pkgs.writeText "kioslaverc" ''
      [Proxy Settings]
      ProxyType=0
    ''}"
  ];

  systemd.services.t3code = {
    description = "T3 Code server (T3 Connect host)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];

    # Agent sessions run in this unit's cgroup, and one of them may be the
    # rebuild itself. New versions land
    # on `systemctl restart t3code` or the next boot.
    restartIfChanged = false;

    serviceConfig = {
      # A system unit as the human: user units here can stop
      # despite Linger=yes, out of systemd-failed-alert's sight.
      User = username;
      Group = config.users.users.${username}.group;
      WorkingDirectory = homeDir;

      ExecStart = lib.getExe (import ../../../shared/t3-server.nix { inherit lib pkgs; });
      # OneCLI's proxy env (hosts/rpi5/security/onecli.nix), for the server and
      # every session: T3's own GitHub client and the skills hold placeholders
      # only. `-`: absent until the first bootstrap.
      # Overriding NO_PROXY takes a later EnvironmentFile: one wins over Environment=.
      EnvironmentFile = [
        "-/var/lib/onecli-agent/proxy.env"
        "${githubDirect}"
      ];

      # Upstream's own unit (`t3 service install`) uses these.
      KillMode = "mixed";
      Restart = "always";
      RestartSec = 5;
      # Ferrum's agents inherit this score (T3's own server raises its to 800), so the
      # largest of them goes first: an agent, not the ~90 MB server, and before any
      # other service. Below 0, psi-oom and the kernel would spare a runaway agent.
      OOMScoreAdjust = 300;
      # SIGTERM exits 130, which would mark every clean stop as failed.
      SuccessExitStatus = 130;

      Environment = [
        "HOME=${homeDir}"
        # Advertise the tailnet address (the :4120 serve below), so apps and
        # linked servers reach the Pi directly instead of through T3 Connect's relay.
        # Same route either way: if T3 may edit serve it re-adds it at start and drops
        # it at stop, when there is nothing behind it anyway.
        "T3CODE_TAILSCALE_SERVE=1"
        "T3CODE_TAILSCALE_SERVE_PORT=${toString t3McpPort}"
        # Providers (claude, codex) and the tools their sessions call.
        "PATH=/etc/profiles/per-user/${username}/bin:/run/wrappers/bin:/run/current-system/sw/bin"
        "SHELL=/etc/profiles/per-user/${username}/bin/zsh"
        # Otherwise T3 Connect downloads its own cloudflared into ~/.t3.
        "T3CODE_CLOUDFLARED_PATH=${cloudflared}/bin/cloudflared"
        # T3 Connect's public config. Official builds bake these in; the
        # nSimonFR-ai `-issues` builds may not, and without them the server
        # silently runs with T3 Connect off. Values from the official build.
        "T3CODE_RELAY_URL=https://relay.t3.codes"
        "T3CODE_CLERK_PUBLISHABLE_KEY=pk_live_Y2xlcmsudDMuY29kZXMk"
        "T3CODE_CLERK_CLI_OAUTH_CLIENT_ID=hzxSgY2cH10sDU2r"
        # Preview Chrome: proxy from kioslaverc, see tmpfiles above.
        "XDG_CURRENT_DESKTOP=KDE"
        "KDE_SESSION_VERSION=5"
      ];
    };
  };

  # T3's /mcp only takes its MCP OAuth tokens. A bearer session with subject `mcp-client`
  # is one, and the CLI may issue it for 10 years (the OAuth flow's own are 30 days with no
  # refresh, so a connector on those would need a click every month). Issued once; again
  # only when the session is gone (revoked, or the T3 data reset). `t3 auth session list`
  # shows it as `aperture`.
  # `--runtime-mode` (fork, spec.md §8) is the broadest mode its threads may start in.
  # Without it T3 caps them at approval-required, and a running Claude turn refuses a
  # mode change. A changed mode issues a new token.
  systemd.services.t3-mcp-token = {
    description = "Issue Aperture's T3 MCP token";
    after = [ "t3code.service" ];
    wants = [ "t3code.service" ];
    wantedBy = [ "multi-user.target" ];
    # Runs with the server it talks to, never ahead of it. A deploy leaves t3code on its
    # old version (restartIfChanged = false above), and a newer CLI refuses a database
    # an older server owns (ServerOwnsDatabaseError, 0.1.16 -> 0.1.17), which failed the
    # activation. So a deploy does not restart this unit either; `systemctl restart t3code`
    # (or a boot) restarts both, the CLI then matching the server.
    restartIfChanged = false;
    partOf = [ "t3code.service" ];
    path = [
      t3code
      pkgs.jq
    ];
    environment.HOME = homeDir;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = username;
      StateDirectory = "t3-mcp-token";
      StateDirectoryMode = "0700";
      UMask = "0077";
      # The CLI needs the server's auth store up; t3code may still be starting.
      Restart = "on-failure";
      RestartSec = 10;
      # Hand a new token to Aperture now, not at its next 10-minute sync. `+`: as root.
      ExecStartPost = "+-${pkgs.systemd}/bin/systemctl start --no-block aperture-config-sync.service";
    };
    script = ''
      dir=${t3McpTokenDir}
      mode=full-access
      if [ -s "$dir/token" ] && [ -s "$dir/session-id" ] &&
        [ "$(cat "$dir/runtime-mode" 2>/dev/null)" = "$mode" ] &&
        t3 auth session list --json | jq -e --arg id "$(< "$dir/session-id")" 'any(.[]; .sessionId == $id)' >/dev/null; then
        exit 0
      fi
      new=$(t3 auth session issue --subject mcp-client \
        --scope orchestration:read --scope orchestration:operate \
        --runtime-mode "$mode" --ttl 3650d --label aperture --json)
      id=$(jq -r .sessionId <<<"$new")
      jq -r .token <<<"$new" > "$dir/token.tmp"
      mv "$dir/token.tmp" "$dir/token"
      echo "$id" > "$dir/session-id"
      echo "$mode" > "$dir/runtime-mode"
      t3 auth session list --json \
        | jq -r --arg id "$id" '.[] | select(.client.label == "aperture" and .sessionId != $id) | .sessionId' \
        | while read -r old; do t3 auth session revoke "$old" >/dev/null; done
    '';
  };

  nic.services.t3code = {
    backup = [ "none" ];
    backupNote = "Thread history in ~/.t3/userdata; same class as ~/.claude, the durable output is commits.";
    # For Aperture only (tailnet, no funnel); the web UI there still asks for pairing.
    public = {
      order = 185;
      port = t3McpPort;
      backend = "http://127.0.0.1:3773";
      funnel = false;
      authenticated = true;
    };
  };
}
