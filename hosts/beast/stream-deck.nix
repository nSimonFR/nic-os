# "Stream the Deck": the Deck's whole screen through Steam Remote Play. Streaming a RetroDECK
# game by itself stays black (Steam waits for a window from a process it tracks, and it cannot
# see into the Flatpak), and Tender only starts games launched on the Deck.
{ lib, pkgs, ... }:
let
  stream-deck = pkgs.writeShellApplication {
    name = "stream-deck";
    runtimeInputs = with pkgs; [
      curl
      jq
      libnotify
      websocat
      xrandr
    ];
    text = ''
      fail() {
        notify-send -u critical "Stream the Deck" "$1" || true
        echo "$1" >&2
        exit 1
      }
      # Steam sizes the stream for the X11 primary screen, else the portrait one.
      xrandr --output DP-2 --primary || true
      # Steam's debugger, enabled in tender.nix.
      ws=$(curl -sf -m 5 http://127.0.0.1:8080/json |
        jq -er '.[] | select(.title == "SharedJSContext").webSocketDebuggerUrl') ||
        fail "Steam is not running on beast."
      reply=$(jq -nc --rawfile js ${./stream-deck.js} \
        '{id: 1, method: "Runtime.evaluate", params: {expression: $js, awaitPromise: true, returnByValue: true}}' |
        timeout 20 websocat -n1 "$ws") || fail "Steam did not answer."
      error=$(jq -r 'if .result.result.type == "string" then .result.result.value
        else .result.exceptionDetails.exception.description // "Unexpected answer from Steam." end' <<<"$reply")
      [ -z "$error" ] || fail "$error"
    '';
  };
in
{
  home.packages = [ stream-deck ];
  xdg.desktopEntries.stream-deck = {
    name = "Stream the Deck";
    comment = "Show the Steam Deck's screen here, with this machine's controllers";
    exec = lib.getExe stream-deck;
    icon = "steam";
    categories = [ "Game" ];
  };
}
