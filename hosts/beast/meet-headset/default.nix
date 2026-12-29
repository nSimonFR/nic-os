# Mac meetings on beast's headset, driven by `meet-headset` (hosts/nbookpro/scripts/meet-headset.sh).
{ pkgs, config, ... }:
let
  fifo = "/run/user/1000/mac-cam.yuv";
in
{
  # audio: Meet on the Mac outputs to "beast headset" (a loopback device), sent as raw L16 RTP (PipeWire's default format).
  # sess.latency.msec is the jitter buffer, so also the added delay.
  services.pipewire.extraConfig.pipewire."90-mac-meet-audio"."context.modules" = [
    {
      name = "libpipewire-module-rtp-source";
      args = {
        "source.ip" = "0.0.0.0";
        "source.port" = 5004;
        "sess.latency.msec" = 60;
        "stream.props"."node.description" = "Mac meeting audio";
      };
    }
  ];
  networking.firewall.allowedUDPPorts = [ 5004 ];

  # camera: Meet on beast. meet-cam-feed keeps /dev/video10 ("Mac Webcam") listed with black frames;
  # while an app reads it, the Mac (`meet-headset auto`) pipes its webcam over ssh into meet-cam-in.
  boot.extraModulePackages = [ config.boot.kernelPackages.v4l2loopback ];
  boot.kernelModules = [ "v4l2loopback" ];
  boot.extraModprobeConfig = ''
    options v4l2loopback devices=1 video_nr=10 card_label="Mac Webcam" exclusive_caps=1
  '';
  systemd.user.services.meet-cam-feed = {
    description = "Feed the Mac Webcam loopback (black until the Mac streams)";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${./cam-feed.py} ${fifo} ${pkgs.ffmpeg}/bin/ffmpeg /dev/video10";
      Restart = "always";
      RestartSec = 5;
    };
  };

  # A Mac that drops off the network leaves its sshd, and meet-headset-state with it, up
  # for TCP's ~2 h: end them after 5 min without an answer.
  services.openssh.settings = {
    ClientAliveInterval = 60;
    ClientAliveCountMax = 5;
  };

  # Called by the Mac over ssh, so they must be on PATH.
  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "meet-headset-state";
      runtimeInputs = [
        pkgs.findutils
        pkgs.procps
        pkgs.systemd
      ];
      text = builtins.readFile ./state.sh;
    })
    (pkgs.writeShellScriptBin "meet-cam-in" ''
      exec ${pkgs.ffmpeg}/bin/ffmpeg -hide_banner -loglevel warning -fflags nobuffer -flags low_delay \
        -probesize 32768 -analyzeduration 0 -i - -fps_mode passthrough \
        -vf scale=1280:720 -pix_fmt yuyv422 -f rawvideo -y ${fifo}
    '')
  ];
}
