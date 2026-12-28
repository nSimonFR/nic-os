# LG 38GN950 sphere lighting — the system side of the video-sync ambient
# daemon. The package (protocol bindings, HID codec, screencopy client) lives
# in pkgs/rgb/lg-sphere-ambient.
{
  lib,
  pkgs,
  ...
}:

let
  lg-sphere-ambient = pkgs.callPackage ../../../pkgs/rgb/lg-sphere-ambient { };
in
{
  # Access to the LG 38GN950's lighting endpoint by group. Not TAG+="uaccess": its ACL once came
  # up with an empty mask after a reboot, and the daemon crash-looped.
  services.udev.extraRules = ''
    # LG 38GN950 (UltraGear) sphere lighting HID interface
    SUBSYSTEM=="hidraw", ATTRS{idVendor}=="043e", ATTRS{idProduct}=="9a8a", GROUP="input", MODE="0660"
  '';

  environment.systemPackages = [ lg-sphere-ambient ];

  # OpenRGB's LG plugin opens /dev/hidraw11 too — hidraw allows concurrent
  # writers, so its writes race ours and the sphere flashes on every
  # disagreement. Disable OpenRGB's LG-monitor detector before the server
  # starts so this daemon is the sole writer; the rest of the OpenRGB
  # device list (RAM, mobo, mouse, gamepad) is unaffected.
  systemd.services.openrgb.preStart = lib.mkAfter ''
    cfg=/var/lib/OpenRGB/OpenRGB.json
    if [ -s "$cfg" ]; then
      ${pkgs.jq}/bin/jq '.Detectors.detectors."LG 27GN950-B Monitor" = false' "$cfg" > "$cfg.tmp" \
        && mv "$cfg.tmp" "$cfg"
    else
      mkdir -p /var/lib/OpenRGB
      printf '{"Detectors":{"detectors":{"LG 27GN950-B Monitor":false}}}' > "$cfg"
    fi
  '';

  # OpenRGB dlopens libnvidia-api.so.1, which NixOS keeps outside the default search path;
  # without it the GeForce side logo is not detected.
  systemd.services.openrgb.environment.LD_LIBRARY_PATH = "/run/opengl-driver/lib";

  # User service — runs from boot (linger). Until a session shows the LG output
  # (boot, greeter, logout, monitor asleep) and on exit it holds every RGB
  # device dark; restarts on failure.
  systemd.user.services.lg-sphere-ambient = {
    description = "LG 38GN950 sphere-lighting ambient sync";
    after = [ "graphical-session.target" ];
    wants = [ "graphical-session.target" ];
    wantedBy = [ "default.target" ];

    serviceConfig = {
      Type = "simple";
      ExecStart = ''
        ${lg-sphere-ambient}/bin/lg-sphere-ambient \
                --output "desc:LG Electronics 38GN950" --fps 30 --brightness 12 \
                --openrgb --openrgb-devices all \
                --openrgb-zone-sizes "motherboard/Aura Addressable 1=24,motherboard/Aura Addressable 2=0,motherboard/Aura Addressable 3=8"'';
      Restart = "on-failure";
      RestartSec = "5s";
      # turn the lights off if the service is stopped or fails terminally
      TimeoutStopSec = "5s";
      KillSignal = "SIGTERM";
    };
  };
}
