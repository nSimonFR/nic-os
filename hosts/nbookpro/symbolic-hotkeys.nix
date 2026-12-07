# macOS shortcuts that were set by hand in System Settings: Spotlight off (Raycast
# takes cmd-space) and ctrl-1..0 switching to desktops 1..10, which yabai can no
# longer do without its scripting addition. -dict-add merges, other shortcuts stay.
# The desktops themselves still have to exist (Mission Control, "+").
{ lib, ... }:
let
  hotkey = id: enabled: params: ''
    run /usr/bin/defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add ${toString id} \
      '<dict><key>enabled</key><${lib.boolToString enabled}/><key>value</key><dict><key>parameters</key><array>${
        lib.concatMapStrings (p: "<integer>${toString p}</integer>") params
      }</array><key>type</key><string>standard</string></dict></dict>'
  '';
  ctrl = 262144;
  # Key codes of 1..9 and 0: Switch to Desktop 1..10 are ids 118..127.
  digitKeys = [
    18
    19
    20
    21
    23
    22
    26
    28
    25
    29
  ];
in
{
  home.activation.symbolicHotkeys = lib.hm.dag.entryAfter [ "writeBoundary" ] (
    hotkey 64 false [
      32
      49
      1048576
    ] # Spotlight search
    + hotkey 65 false [
      32
      49
      1572864
    ] # Finder search window
    + lib.concatStrings (
      lib.imap0 (
        i: key:
        hotkey (118 + i) true [
          65535
          key
          ctrl
        ]
      ) digitKeys
    )
    + ''
      run /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u || true
    ''
  );
}
