# Mac meetings on beast's headset and Mac webcam on beast (hosts/beast/meet-headset/).
#
# launchd starts the agent through meet-headset-launch, which TCC charges for the
# microphone ("beast headset" loopback) and camera use: without it the capture is silently zeroed. Its
# Info.plist carries the usage strings, so macOS asks once; desktop.nix signs the copy
# so the grant survives rebuilds.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Raw 48 kHz s16 stereo between a pipe and a CoreAudio device, by UID (hidden ones too).
  bh-pipe = pkgs.runCommandCC "bh-pipe" { } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -o $out/bin/bh-pipe ${./scripts/bh-pipe.c} \
      -framework AudioToolbox -framework CoreFoundation
  '';
  meet-headset = pkgs.writeShellApplication {
    name = "meet-headset";
    runtimeInputs = [
      bh-pipe
      pkgs.ffmpeg
      pkgs.openssh
    ];
    text = builtins.readFile ./scripts/meet-headset.sh;
  };
  launcher = pkgs.runCommandCC "meet-headset-launch" { } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -o $out/bin/meet-headset-launch ${./scripts/meet-headset-launch.c} \
      -Wl,-sectcreate,__TEXT,__info_plist,${./scripts/meet-headset-launch.plist}
  '';
  bin = "${config.home.homeDirectory}/.local/libexec/meet-headset/meet-headset-launch";
  logs = "${config.home.homeDirectory}/Library/Logs/meet-headset.log";
in
{
  home.packages = [ meet-headset ];

  # Refreshed only when the build changed (by store path: the signed copy never matches it).
  home.activation.meetHeadsetLauncher = lib.hm.dag.entryBefore [ "setupLaunchAgents" ] ''
    run mkdir -p "$(dirname "${bin}")"
    if [ ! -e "${bin}" ] || [ "$(cat "${bin}.src" 2>/dev/null)" != ${launcher} ]; then
      run install -m 755 ${launcher}/bin/meet-headset-launch "${bin}.new"
      run mv "${bin}.new" "${bin}"
      run sh -c 'echo ${launcher} > "$1"' _ "${bin}.src"
    fi
  '';

  # Follows beast over one ssh session; idle (one retry every 15 s) when beast is off or away.
  launchd.agents.meet-headset = {
    enable = true;
    config = {
      ProgramArguments = [
        bin
        (lib.getExe meet-headset)
        "auto"
      ];
      RunAtLoad = true;
      KeepAlive = true;
      ProcessType = "Interactive";
      StandardOutPath = logs;
      StandardErrorPath = logs;
    };
  };
}
