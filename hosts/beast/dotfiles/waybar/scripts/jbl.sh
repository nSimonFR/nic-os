#!/usr/bin/env bash
#
# One-click JBL speaker: `jbl.sh` prints the waybar JSON state,
# `jbl.sh toggle` connects it (and makes it the default output) or disconnects it.

NAME='JBL Flip'
NID=1926 # Notification ID

mac=$(bluetoothctl devices | grep -F "$NAME" | head -n1 | awk '{print $2}')

connected() {
  [[ -n $mac ]] && bluetoothctl info "$mac" | grep -q 'Connected: yes'
}

case ${1:-} in
  toggle)
    if [[ -z $mac ]]; then
      notify-send 'JBL' 'Speaker not paired' -r $NID
    elif connected; then
      bluetoothctl disconnect "$mac" >/dev/null
      notify-send 'JBL' 'Disconnected' -r $NID
    else
      bluetoothctl power on >/dev/null
      if bluetoothctl connect "$mac" >/dev/null; then
        # The sink appears a moment after the connection.
        for _ in {1..20}; do
          sink=$(pw-cli ls Node 2>/dev/null | awk '/^\tid /{id=$2} /node.name = "bluez_output/{sub(",","",id); print id; exit}')
          [[ -n $sink ]] && break
          sleep 0.5
        done
        [[ -n $sink ]] && wpctl set-default "$sink"
        notify-send 'JBL' 'Connected' -r $NID
      else
        notify-send 'JBL' 'Connection failed (is it on?)' -r $NID
      fi
    fi
    pkill -RTMIN+9 waybar
    ;;
  *)
    if connected; then
      printf '{"text": "󰓃", "class": "connected", "tooltip": "JBL connected (click to disconnect)"}\n'
    else
      printf '{"text": "󰓄", "class": "disconnected", "tooltip": "JBL disconnected (click to connect)"}\n'
    fi
    ;;
esac
