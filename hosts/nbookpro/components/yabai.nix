{ pkgs, inputs, ... }:
let
  unstablePkgs = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    config.allowUnfree = true;
  };
  # Pinned to AhsanFazal's fork for its macOS 27 scripting-addition fixes
  # (https://github.com/asmvik/yabai/issues/2822). The addition is off now, so the
  # plain package may do: switch once it is checked on macOS 27.
  package = unstablePkgs.yabai.overrideAttrs {
    src = unstablePkgs.fetchFromGitHub {
      owner = "AhsanFazal";
      repo = "yabai";
      # renovate: datasource=git-refs depName=https://github.com/AhsanFazal/yabai branch=master
      rev = "ad8d5adfdc39c76399599ae79a264f2525f6ca5e";
      hash = "sha256-berfA3vYih1YuCCSBEvpocCn2EPj+ZpftPmsE65ILWo=";
    };
  };
in
{
  enable = true;
  inherit package;
  # Off: it needs SIP partly disabled, which the work Mac keeps on.
  enableScriptingAddition = false;
  config = {
    layout = "stack";
    window_border = "on";
    window_border_width = 3;
    active_window_border_color = "0xff81a1c1";
    normal_window_border_color = "0xff3b4252";
    window_border_hidpi = "on";
    focus_follows_mouse = "autofocus";
    mouse_follows_focus = "on";
    #mouse_drop_action = "stack";
    #window_placement = "second_child";
    #window_opacity = "off";
    #window_topmost = "on";
    #window_origin_display = "focused";
    #active_window_opacity = "1.0";
    #normal_window_opacity = "1.0";
    split_ratio = "0.50";
    #auto_balance = "on";
    mouse_modifier = "alt";
    mouse_action1 = "move";
    mouse_action2 = "resize";
    #top_padding = 10;
    #bottom_padding = 10;
    #left_padding = 10;
    #right_padding = 10;
    #window_gap = 10;
    #external_bar = "all:0:0";
  };
  extraConfig = builtins.readFile ../dotfiles/yabairc;
}
