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

## Mac meetings on the headset
- The Mac's `meet-headset auto` agent streams its audio to the headset, and beast's default mic back to the Mac (`pw-record` over ssh; Mac devices "beast headset" and "beast mic"),
  while I'm at beast (seat0 active, not locked) and its webcam while an app reads "Mac Webcam". Details in `meet-headset/`.
