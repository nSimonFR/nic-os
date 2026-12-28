# Taildrop inbox: files sent to the Mac's personal node (`tailscale file cp f
# macbook-pro-appleosx-15:`) land in ~/Downloads, and an image also goes on the
# clipboard, so a Steam Deck screenshot (hosts/steamdeck/kdeconnect.nix) pastes
# with ⌘V. tailmux keeps received files until `file get` fetches them, so
# nothing is lost while this agent is down.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Homebrew build: Taildrop since tailmux 2.2.0.
  tailmux = "/opt/homebrew/opt/tailmux/bin/tailmux";
  # `tailmux cli` only needs the daemon's HTTP address (configuration.nix).
  cliConfig = pkgs.writeText "tailmux-cli.json" (
    builtins.toJSON {
      http = "127.0.0.1:1056";
      tailnets = [ { name = "personal"; } ];
    }
  );
  home = config.home.homeDirectory;
  receive = pkgs.writeShellApplication {
    name = "taildrop-receive";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      inbox=${home}/Library/Caches/taildrop-inbox
      out=${home}/Downloads
      mkdir -p "$inbox"
      while :; do
        if ! ${tailmux} cli -config ${cliConfig} -profile personal \
          file get --wait --conflict=rename "$inbox"; then
          sleep 30 # tailmux down or restarting
          continue
        fi
        for f in "$inbox"/*; do
          [ -f "$f" ] || continue
          name=$(basename "$f")
          dest=$out/$name
          [ -e "$dest" ] && dest="$out/$(date +%H%M%S)-$name"
          mv "$f" "$dest"
          # The path goes in as an argument, never into the script text.
          case $(tr '[:upper:]' '[:lower:]' <<<"$name") in
            *.png) read='read (POSIX file (item 1 of argv)) as «class PNGf»' ;;
            *.jpg | *.jpeg) read='read (POSIX file (item 1 of argv)) as JPEG picture' ;;
            *)
              echo "received $dest"
              continue
              ;;
          esac
          /usr/bin/osascript -e 'on run argv' -e "set the clipboard to ($read)" -e 'end run' "$dest" &&
            echo "received $dest (on the clipboard)"
        done
      done
    '';
  };
  logs = "${home}/Library/Logs/taildrop-receive.log";
in
{
  launchd.agents.taildrop-receive = {
    enable = true;
    config = {
      ProgramArguments = [ (lib.getExe receive) ];
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Interactive";
      StandardOutPath = logs;
      StandardErrorPath = logs;
    };
  };
}
