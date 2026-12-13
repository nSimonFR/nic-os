# Moonlight (flatpak.nix) streaming settings for beast's Sunshine (hosts/beast/sunshine.nix),
# applied at each activation:
# - 1280x800 at 60 fps, 20 Mbps: the Deck's screen and Sunshine's headless output. At the
#   default 1080p Sunshine pillarboxes the 16:10 picture (grey bars on the sides).
# - beast's manual address `beast` (MagicDNS): Moonlight tries it after the LAN and public
#   addresses, so streaming works over Tailscale away from home.
# Moonlight rewrites its file on exit, so this skips while it runs (the next switch applies it),
# and before the first pairing (no file, or no BeAsT host yet). Changes made in Moonlight's own
# settings to these keys are reset.
{ lib, pkgs, ... }:
let
  apply = pkgs.writeShellApplication {
    name = "moonlight-settings";
    runtimeInputs = [
      pkgs.gnugrep
      pkgs.gnused
      pkgs.procps
    ];
    text = ''
      f="$HOME/.var/app/com.moonlight_stream.Moonlight/config/Moonlight Game Streaming Project/Moonlight.conf"
      [[ -f $f ]] || exit 0
      if pgrep -x moonlight >/dev/null; then
        echo "moonlight-settings: Moonlight is running, skipped"
        exit 0
      fi
      sed -i -E '/^(width|height|fps|bitrate)=/d' "$f"
      sed -i 's/^\[General\]$/[General]\nwidth=1280\nheight=800\nfps=60\nbitrate=20000/' "$f"
      idx=$(grep -oP '^\K[0-9]+(?=\\hostname=BeAsT$)' "$f" || true)
      if [[ -n $idx ]]; then
        sed -i -E "s/^$idx\\\\manualaddress=.*/$idx\\\\manualaddress=beast/; s/^$idx\\\\manualport=.*/$idx\\\\manualport=47989/" "$f"
      fi
    '';
  };
in
{
  home.activation.moonlightSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${lib.getExe apply}
  '';
}
