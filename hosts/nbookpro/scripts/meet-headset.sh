# shellcheck shell=bash
# meet-headset audio   Mac output (BlackHole 2ch, Meet's speaker) -> beast headset.
# meet-headset mic     beast mic (its default source, the HyperX) -> "BlackHole 16ch", Meet's microphone.
# meet-headset camera  Mac webcam -> beast's "Mac Webcam" (/dev/video10), for Meet running on beast.
# meet-headset auto    launchd agent: audio while I'm at beast, camera while a beast app uses it.
# MEET_HOST: beast's LAN IP or tailnet name. See hosts/beast/meet-headset/.
host=${MEET_HOST:-beast}
ff=(ffmpeg -hide_banner -loglevel warning)

audio() {
  # sox captures: ffmpeg's avfoundation drops ~12% of BlackHole's samples (gaps on beast).
  # Fixed SSRC: beast's rtp-source locks onto the first SSRC it hears and drops a restarted stream's random one.
  # pkt_size: ffmpeg's default 1472-byte packets don't fit Tailscale's 1280 MTU and get dropped (choppy audio).
  sox -q -t coreaudio "BlackHole 2ch" -t raw -r 48000 -c 2 -b 16 -e signed -L - |
    "${ff[@]}" -f s16le -ar 48000 -ch_layout stereo -i - -c:a pcm_s16be -ssrc 1835361652 -sdp_file /dev/null -f rtp "rtp://$host:5004?pkt_size=1200"
}
mic() {
  ssh "$host" pw-record --rate 48000 --channels 1 --format s16 --raw - |
    sox -q -t raw -r 48000 -c 1 -b 16 -e signed -L - -t coreaudio "BlackHole 16ch"
}
camera() {
  "${ff[@]}" -f avfoundation -framerate 30 -video_size 1280x720 -i "default:none" \
    -c:v h264_videotoolbox -realtime 1 -b:v 3M -g 30 -bf 0 -f mpegts - | ssh "$host" meet-cam-in
}
alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
stop() { # KILL: sox ignores SIGTERM while blocked in CoreAudio
  [ -z "$1" ] || pkill -KILL -P "$1" 2>/dev/null || :
  [ -z "$1" ] || kill "$1" 2>/dev/null || :
}

case ${1:-} in
audio) audio ;;
mic) mic ;;
camera) camera ;;
auto)
  while :; do
    desk=0 cam=0 audio_pid='' mic_pid='' cam_pid=''
    exec 3< <(ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
      "$host" meet-headset-state 2>/dev/null)
    while :; do
      if read -r -t 10 line <&3; then
        read -r desk cam <<<"$line"
        echo "$(date +%T) at beast: $desk, camera in use: $cam"
      elif [ $? -le 128 ]; then break; fi # ssh ended; >128 is the 10 s tick
      # (re)start what beast needs, stop the rest; the tick restarts a stream that died
      if [ "$desk" = 1 ]; then
        alive "$audio_pid" || {
          audio &
          audio_pid=$!
        }
        alive "$mic_pid" || {
          mic &
          mic_pid=$!
        }
      else
        stop "$audio_pid"
        stop "$mic_pid"
        audio_pid='' mic_pid=''
      fi
      if [ "$cam" = 1 ]; then
        alive "$cam_pid" || {
          camera &
          cam_pid=$!
        }
      else
        stop "$cam_pid"
        cam_pid=''
      fi
    done
    exec 3<&-
    stop "$audio_pid"
    stop "$mic_pid"
    stop "$cam_pid"
    sleep 15
  done
  ;;
*)
  echo "usage: meet-headset audio|mic|camera|auto" >&2
  exit 2
  ;;
esac
