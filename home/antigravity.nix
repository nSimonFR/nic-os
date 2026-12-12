{
  lib,
  pkgs,
  inputs,
  ...
}:
let
  agy = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.antigravity-cli;
  skillTree = import ../shared/skill-tree.nix { inherit lib; };
  skillDirectory = ".gemini/config/skills";
in
{
  # This list is reviewed for use with a personal Google account.
  home.file = {
    ".local/libexec/antigravity/agy".source = lib.getExe agy;
  }
  //
    lib.getAttrs
      (map (name: "${skillDirectory}/${name}") [
        "event-aggregation"
        "media-automation-auditing"
        "notification-digests"
      ])
      (
        skillTree.homeFiles {
          targets = [ skillDirectory ];
          lineages = [ { source = ../shared/skills; } ];
        }
      );
}
