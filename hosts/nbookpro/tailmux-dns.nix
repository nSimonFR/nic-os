# `tailmux-dns on|off|status` switches the personal tailnet's DNS (blocky), which
# tailmux carries on its own `personal-dns` entry (configuration.nix). A launchd
# agent offers to switch it off when that DNS fails on an unsteady link, and back on
# once the link is steady again. It only asks; it never switches by itself.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  tailmux-dns = pkgs.writeShellApplication {
    name = "tailmux-dns";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
    ];
    text = builtins.readFile ./scripts/tailmux-dns.sh;
  };
  logs = "${config.home.homeDirectory}/Library/Logs/tailmux-dns.log";
in
{
  home.packages = [ tailmux-dns ];

  launchd.agents.tailmux-dns = {
    enable = true;
    config = {
      ProgramArguments = [
        (lib.getExe tailmux-dns)
        "watch"
      ];
      StartInterval = 30;
      ProcessType = "Background";
      StandardOutPath = logs;
      StandardErrorPath = logs;
    };
  };
}
