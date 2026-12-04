{
  pkgs,
  lib,
  username,
  ...
}:
let
  computer-use = pkgs.callPackage ../../pkgs/agents/computer-use-linux.nix { };
  deps = with pkgs; [
    grim
    wtype
    wl-clipboard
    hyprland # hyprctl
  ];
  # Agents run from the T3 system service, outside the graphical session: point the
  # server at the newest Hyprland instance of uid 1000.
  wrapper = pkgs.writeShellScriptBin "computer-use-mcp" ''
    export PATH=${lib.makeBinPath deps}:$PATH
    export XDG_RUNTIME_DIR=/run/user/1000
    sig=$(ls -t "$XDG_RUNTIME_DIR"/hypr 2>/dev/null | head -1)
    [ -n "$sig" ] && export HYPRLAND_INSTANCE_SIGNATURE=$sig
    sock=$(ls "$XDG_RUNTIME_DIR" | grep -E '^wayland-[0-9]+$' | head -1)
    [ -n "$sock" ] && export WAYLAND_DISPLAY=$sock
    exec ${lib.getExe computer-use} "$@"
  '';
in
{
  # /dev/uinput is root:uinput 0660.
  users.users.${username}.extraGroups = [ "uinput" ];
  environment.systemPackages = [ wrapper ] ++ deps;
}
