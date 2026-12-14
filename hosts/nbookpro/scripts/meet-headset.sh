# shellcheck shell=bash
# meet-headset audio   Mac output (BlackHole 2ch) -> beast headset. Set BlackHole 2ch as Meet's speaker.
# meet-headset camera  Mac webcam -> beast's "Mac Webcam" (/dev/video10), for Meet running on beast.
# Foreground; Ctrl-C stops. MEET_HOST: beast's LAN IP or tailnet name. See hosts/beast/meet-headset.nix.
host=${MEET_HOST:-beast}
ff=(ffmpeg -hide_banner -loglevel warning)

case ${1:-} in
audio)
  exec "${ff[@]}" -f avfoundation -i ":BlackHole 2ch" -ac 2 -ar 48000 -c:a pcm_s16be -f rtp "rtp://$host:5004"
  ;;
camera)
  "${ff[@]}" -f avfoundation -framerate 30 -video_size 1280x720 -i "FaceTime HD Camera:none" \
    -c:v h264_videotoolbox -realtime 1 -b:v 3M -g 30 -bf 0 -f mpegts - |
    ssh "$host" ffmpeg -hide_banner -loglevel warning -fflags nobuffer -flags low_delay \
      -probesize 32768 -analyzeduration 0 -i - -fps_mode passthrough -pix_fmt yuyv422 -f v4l2 /dev/video10
  ;;
*)
  echo "usage: meet-headset audio|camera" >&2
  exit 2
  ;;
esac
