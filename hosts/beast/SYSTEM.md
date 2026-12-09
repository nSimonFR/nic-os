# NIC-OS Project Notes - BeAsT

## Hardware
- Mouse: Logitech G502 (ratbagctl device name: `thundering-gerbil`)
- Keyboard: Catex Tech 72M RGB
- Monitors: LG 38GN950 ultrawide (primary) + Acer GN246HL (vertical)
- VKB Gladiator EVO R joystick

## Piper / Libratbag
- **G502 key binding gotcha**: Never use `ratbagctl action set key KEY_X` for button mappings — the `key` action type preserves HID modifier bytes from the firmware, causing phantom Ctrl/Alt. Always use **macro** actions instead: `ratbagctl ... action set macro +KEY_X -KEY_X`
- G502 has 3 profiles (0, 1, 2). Custom keybindings are on profile 2.
- Autoprofile switcher: `hosts/beast/piper-autoprofile.nix` (switches profiles based on Hyprland window class)

## Environment
- NixOS with Hyprland
- Hyprland kb_options: `ctrl:nocaps`
- See `hosts/beast/dotfiles/hypr/hyprland.lua` for keybindings and window rules

## Mac meetings on the headset (`meet-headset`, nbookpro)
- A (Meet on the Mac): set BlackHole 2ch as Meet's speaker, run `meet-headset audio`. ffmpeg sends
  raw L16 RTP to beast :5004, PipeWire's `rtp-source` (`meet-headset.nix`) plays it on the default sink.
- B (Meet on beast): `meet-headset camera` starts the `mac-webcam-in` user unit over ssh and streams
  H.264 (MPEG-TS) to :5006; ffmpeg writes it to `/dev/video10` ("Mac Webcam", v4l2loopback). Beast's
  own headset mic and output are used, so audio needs no stream.
- Env: `MEET_HOST` (default `beast`), `MEET_CAM`, `MEET_AUDIO_IN`. First run asks macOS for camera/mic
  access for the terminal. `v4l2loopback` loads at the next boot (or `sudo modprobe v4l2loopback`).
