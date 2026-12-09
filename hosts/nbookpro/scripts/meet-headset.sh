# shellcheck shell=bash
# meet-headset audio   Mac output (BlackHole 2ch) -> beast headset. Set BlackHole 2ch as Meet's speaker.
# meet-headset camera  Mac webcam -> beast as the "Mac Webcam" camera, for Meet running on beast.
# Foreground; Ctrl-C stops. MEET_HOST: beast's LAN IP or tailnet name.
host=${MEET_HOST:-beast}
cam=${MEET_CAM:-FaceTime HD Camera}
mic_in=${MEET_AUDIO_IN:-BlackHole 2ch}

case ${1:-} in
audio)
  exec ffmpeg -hide_banner -loglevel warning -f avfoundation -i ":$mic_in" \
    -ac 2 -ar 48000 -c:a pcm_s16be -f rtp "rtp://$host:5004"
  ;;
camera)
  ssh "$host" systemctl --user start mac-webcam-in
  trap 'ssh "$host" systemctl --user stop mac-webcam-in' EXIT
  ffmpeg -hide_banner -loglevel warning -f avfoundation -framerate 30 -video_size 1280x720 \
    -i "$cam:none" -c:v h264_videotoolbox -realtime 1 -b:v 3M -g 30 -bf 0 \
    -f mpegts "udp://$host:5006?pkt_size=1316"
  ;;
*)
  echo "usage: meet-headset audio|camera" >&2
  exit 2
  ;;
esac
