# mautrix-imessage has to run on the Mac: it reads Messages' chat.db and sends through
# AppleScript. rpi5's Tuwunel pushes events over the tailnet (registration in
# hosts/rpi5/messaging/bridges.nix); tailmux's `serve` entry exposes the loopback port.
#
# launchd runs a copy of the binary at a fixed path with no wrapper script (TCC blames a
# wrapper's bash, so the grant is denied); desktop.nix signs it so grants survive bumps.
#
# By hand, once: sign in to Messages.app; Full Disk Access for
# ~/.local/libexec/mautrix-imessage/mautrix-imessage (⌘⇧G in the file picker); Contacts and
# Automation → Messages on first prompt. Check with `mac-doctor`; `mautrix-imessage -p` only
# tests the terminal it runs in. SIP stays on, so Matrix → iMessage carries text and
# attachments only.
{
  config,
  lib,
  pkgs,
  tailnetFqdn,
  ...
}:
let
  home = config.home.homeDirectory;
  stateDir = "${home}/Library/Application Support/mautrix-imessage";
  logs = "${home}/Library/Logs/mautrix-imessage.log";
  port = (import ../../shared/nbookpro-tailnet.nix).serve.mautrix-imessage.local;
  identity = builtins.head config.age.identityPaths;
  tokensFile = ../../shared/mautrix-imessage-tokens.env.age;
  package = pkgs.callPackage ../../pkgs/services/mautrix-imessage.nix { };

  settings = {
    homeserver = {
      address = "https://${tailnetFqdn}:4040"; # Cinny's origin, which proxies /_matrix
      domain = tailnetFqdn;
      websocket_proxy = null;
    };
    appservice = {
      hostname = "127.0.0.1";
      inherit port;
      id = "imessage";
      bot.username = "imessagebot";
      as_token = "$AS_TOKEN";
      hs_token = "$HS_TOKEN";
    };
    imessage.platform = "mac";
    bridge = {
      user = "@nico:${tailnetFqdn}";
      # Double puppeting: log in as Nico with this bridge's own appservice token
      # (its registration covers @nico), so chat rooms join him instead of inviting.
      login_shared_secret = "appservice";
      # Tuwunel has no MSC2716 batch send.
      backfill.enable = false;
      encryption.allow = false;
    };
    logging = {
      min_level = "info";
      writers = [
        {
          type = "stdout";
          format = "pretty";
        }
      ];
    };
  };

  bin = "${home}/.local/libexec/mautrix-imessage/mautrix-imessage";
  configTemplate = (pkgs.formats.yaml { }).generate "mautrix-imessage.yaml" settings;

  # Writes config.yaml with the tokens filled in; refreshes the copy only when the
  # package changed. Compared by store path: the signed copy never matches the build.
  prepare = pkgs.writeShellApplication {
    name = "mautrix-imessage-prepare";
    runtimeInputs = [
      pkgs.age
      pkgs.envsubst
      pkgs.coreutils
    ];
    text = ''
      umask 077
      mkdir -p "${stateDir}" "$(dirname "${bin}")"
      # Decrypted from the ciphertext this build holds: reading the agenix-mounted
      # file could race a rotation's activation and keep the old pair.
      tokens=$(age -d -i "${identity}" ${tokensFile})
      set -a
      eval "$tokens"
      set +a
      envsubst < ${configTemplate} > "${stateDir}/config.yaml.new"
      mv "${stateDir}/config.yaml.new" "${stateDir}/config.yaml"
      if [ ! -e "${bin}" ] || [ "$(cat "${bin}.src" 2>/dev/null)" != ${lib.getExe package} ]; then
        install -m 755 ${lib.getExe package} "${bin}.new"
        mv "${bin}.new" "${bin}"
        echo ${lib.getExe package} > "${bin}.src"
      fi
    '';
  };
in
{
  home.packages = [ package ];

  home.activation.mautrixImessage = lib.hm.dag.entryBefore [ "setupLaunchAgents" ] ''
    run ${lib.getExe prepare}
  '';

  launchd.agents.mautrix-imessage = {
    enable = true;
    config = {
      ProgramArguments = [
        bin
        "-c"
        "config.yaml"
      ];
      WorkingDirectory = stateDir;
      EnvironmentVariables = {
        PATH = "${pkgs.ffmpeg-headless}/bin:/usr/bin:/bin"; # voice notes: Matrix opus → CAF
        # Not read by the bridge: they change the plist, so a new binary, config or
        # token pair restarts the agent.
        NIC_PACKAGE = "${package}";
        NIC_CONFIG = "${configTemplate}";
        NIC_TOKENS = builtins.hashFile "sha256" tokensFile;
      };
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30; # retry pace while off the tailnet
      ProcessType = "Background";
      StandardOutPath = logs;
      StandardErrorPath = logs;
    };
  };
}
