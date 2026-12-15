# Mac meetings on beast's headset and Mac webcam on beast (hosts/beast/meet-headset/).
{ config, pkgs, ... }:
let
  meet-headset = pkgs.writeShellApplication {
    name = "meet-headset";
    runtimeInputs = [
      pkgs.ffmpeg
      pkgs.openssh
    ];
    text =
      "beast_speaker=${./scripts/beast-speaker.swift}\n" + builtins.readFile ./scripts/meet-headset.sh;
  };
  logs = "${config.home.homeDirectory}/Library/Logs/meet-headset.log";
in
{
  home.packages = [ meet-headset ];

  # Follows beast over one ssh session; idle (one retry every 15 s) when beast is off or away.
  launchd.agents.meet-headset = {
    enable = true;
    config = {
      ProgramArguments = [
        "${meet-headset}/bin/meet-headset"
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
