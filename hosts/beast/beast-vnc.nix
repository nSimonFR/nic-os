# beast-vnc: on-demand remote desktop. Starts wayvnc + noVNC on 127.0.0.1 only for as long
# as the command runs, for whichever Hyprland is live (the greeter's, or nsimon's).
# From a Mac: ssh -t -L 6080:127.0.0.1:6080 nsimon@beast.gate-mintaka.ts.net beast-vnc
# then http://localhost:6080/vnc.html. macOS Screen Sharing times out against wayvnc.
{ pkgs, lib, ... }:
let
  beast-vnc = pkgs.writeShellApplication {
    name = "beast-vnc";
    runtimeInputs = with pkgs; [
      coreutils
      gnugrep
      procps
      systemd
    ];
    text = ''
      web=${pkgs.novnc}/share/webapps/novnc
      wayvnc=${lib.getExe pkgs.wayvnc}
      websockify=${lib.getExe' pkgs.python3Packages.websockify "websockify"}
      port=''${BEAST_VNC_PORT:-5900}
      webport=''${BEAST_VNC_WEB_PORT:-6080}
      cur=""

      stop() {
        sudo systemctl stop beast-vnc-wayvnc beast-vnc-web 2>/dev/null || true
      }
      trap stop EXIT
      trap 'exit 0' INT TERM HUP

      # uid 1000 (nsimon) wins over the greeter (997) when both have a compositor.
      compositor() {
        for u in nsimon greeter; do
          uid=$(id -u "$u")
          pgrep -u "$uid" -x Hyprland >/dev/null || continue
          sock=$(sudo ls "/run/user/$uid" 2>/dev/null | grep -E '^wayland-[0-9]+$' | head -1) || true
          [ -n "$sock" ] && { echo "$u $uid $sock"; return; }
        done
      }

      stop
      sudo systemd-run --quiet --collect --unit=beast-vnc-web -p User=nsimon \
        "$websockify" --web="$web" "127.0.0.1:$webport" "127.0.0.1:$port"
      echo "noVNC on 127.0.0.1:$webport (tunnel it); Ctrl-C stops everything."

      while true; do
        want=$(compositor || true)
        if [ -n "$want" ] && { [ "$want" != "$cur" ] || ! systemctl -q is-active beast-vnc-wayvnc; }; then
          read -r user uid sock <<<"$want"
          sudo systemctl stop beast-vnc-wayvnc 2>/dev/null || true
          out=()
          [ -n "''${BEAST_VNC_OUTPUT:-}" ] && out=(-o "$BEAST_VNC_OUTPUT")
          sudo systemd-run --quiet --collect --unit=beast-vnc-wayvnc -p "User=$user" \
            -p "Environment=XDG_RUNTIME_DIR=/run/user/$uid" -p "Environment=WAYLAND_DISPLAY=$sock" \
            "$wayvnc" "''${out[@]}" 127.0.0.1 "$port"
          cur=$want
          echo "wayvnc attached to $user ($sock)"
        fi
        sleep 3
      done
    '';
  };
in
{
  environment.systemPackages = [ beast-vnc ];
}
