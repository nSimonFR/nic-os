{ pkgs, config, ... }:
let
  audioPort = 5004; # Mac -> beast: raw L16 RTP, see hosts/nbookpro/scripts/meet-headset.sh
  videoPort = 5006; # Mac -> beast: H.264 in MPEG-TS
  camDevice = "/dev/video10";
in
{
  # A: PipeWire plays the Mac's call audio (BlackHole -> RTP) on the default sink.
  # sess.latency.msec is the jitter buffer, so also the added output delay.
  services.pipewire.extraConfig.pipewire."90-mac-meet-audio" = {
    "context.modules" = [
      {
        name = "libpipewire-module-rtp-source";
        args = {
          "source.ip" = "0.0.0.0";
          "source.port" = audioPort;
          "sess.latency.msec" = 60;
          "sess.media" = "audio";
          "audio.format" = "S16BE";
          "audio.rate" = 48000;
          "audio.channels" = 2;
          "audio.position" = [
            "FL"
            "FR"
          ];
          "stream.props" = {
            "node.name" = "mac_meet_audio";
            "node.description" = "Mac meeting audio";
          };
        };
      }
    ];
  };

  # B: the Mac webcam shows up as a V4L2 camera ("Mac Webcam") for the browser.
  boot.extraModulePackages = [ config.boot.kernelPackages.v4l2loopback ];
  boot.kernelModules = [ "v4l2loopback" ];
  boot.extraModprobeConfig = ''
    options v4l2loopback devices=1 video_nr=10 card_label="Mac Webcam" exclusive_caps=1
  '';

  # Started and stopped over ssh by `meet-headset camera` on the Mac.
  systemd.user.services.mac-webcam-in = {
    description = "Mac webcam stream to ${camDevice}";
    serviceConfig = {
      # Exits when the stream stops for 10 s; restarts until the Mac script stops the unit.
      ExecStart = ''
        ${pkgs.ffmpeg}/bin/ffmpeg -hide_banner -loglevel warning \
          -fflags nobuffer -flags low_delay -probesize 32768 -analyzeduration 0 \
          -i "udp://0.0.0.0:${toString videoPort}?timeout=10000000" \
          -fps_mode passthrough -pix_fmt yuyv422 -f v4l2 ${camDevice}
      '';
      Restart = "always";
      RestartSec = 1;
    };
  };

  networking.firewall.allowedUDPPorts = [
    audioPort
    videoPort
  ];
}
