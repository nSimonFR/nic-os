# shellcheck shell=bash
# Run by the Mac (`meet-headset auto`) over ssh. Prints "DESK CAM" on each change:
#   DESK=1  nsimon's session is the active one on seat0 and hyprlock is not running
#   CAM=1   some process other than meet-cam-feed has /dev/video10 open (an app uses the camera)
# CAM turns off only after 10 s without a reader, so a Meet tab switch doesn't flap the Mac camera.
# Ends with its sshd. Repeats the state every 5 min: an unanswered write makes sshd notice
# a Mac that dropped off the network in ~15 min, not TCP keepalive's 2 h.
cam=0 off=0 prev=
while [ -d "/proc/$PPID" ]; do
  desk=0
  s=$(loginctl show-seat seat0 -p ActiveSession --value 2>/dev/null) || s=
  if [ -n "$s" ] && [ "$(loginctl show-session "$s" -p Name --value)" = "$USER" ] && ! pgrep -x hyprlock >/dev/null; then
    desk=1
  fi

  user=0
  while read -r fd; do
    pid=${fd#/proc/}
    grep -q meet-cam-feed.service "/proc/${pid%%/*}/cgroup" || user=1
  done < <(find /proc/[0-9]*/fd -lname /dev/video10 2>/dev/null)
  if [ "$user" = 1 ]; then cam=1 off=0; else off=$((off + 1)); fi
  [ "$off" -lt 10 ] || cam=0

  now="$desk $cam $((SECONDS / 300))"
  [ "$now" = "$prev" ] || echo "$desk $cam"
  prev=$now
  sleep 1
done
