# Mac meetings on beast's headset, driven by `meet-headset` (hosts/nbookpro/scripts/meet-headset.sh).
{ pkgs, config, ... }:
{
  # audio: Meet on the Mac outputs to BlackHole, sent as raw L16 RTP (PipeWire's default format).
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

  # camera: Meet on beast; the Mac webcam arrives over ssh and ffmpeg writes it to /dev/video10.
  boot.extraModulePackages = [ config.boot.kernelPackages.v4l2loopback ];
  boot.kernelModules = [ "v4l2loopback" ];
  boot.extraModprobeConfig = ''
    options v4l2loopback devices=1 video_nr=10 card_label="Mac Webcam" exclusive_caps=1
  '';
  environment.systemPackages = [ pkgs.ffmpeg ];
}
