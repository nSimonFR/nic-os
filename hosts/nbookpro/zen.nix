# Zen settings, versioned. Zen reads each profile's user.js at every start and
# its values win over prefs.js, so a setting changed in Zen's UI comes back to
# the value here on the next start: change it here instead.
# Enterprise policies (homepage, new-tab extension) live in
# components/system.nix; the Preferences policy refuses zen.* prefs, hence
# this file.
{ lib, pkgs, ... }:
let
  prefs = {
    # ⌘T opens a new tab (the homepage, via New Tab Homepage), not Zen's
    # floating URL bar.
    "zen.urlbar.replace-newtab" = false;
    "zen.glance.activation-modifiers" = "alt";
    "zen.view.compact.enable-at-startup" = false;
    "zen.workspaces.continue-where-left-off" = true;
    "zen.swipe.is-fast-swipe" = false;
    "zen.developer-mode.unlocked" = true;
    "zen.welcome-screen.seen" = true;

    "browser.ctrlTab.sortByRecentlyUsed" = true;
    "browser.warnOnQuitShortcut" = false;
    "browser.translations.neverTranslateLanguages" = "fr";
    "browser.theme.toolbar-theme" = 0;
    "browser.ml.enable" = true;
    "dom.modelcontext.enabled" = true;
    "dom.modelcontext.testing.enabled" = true;
    "sidebar.visibility" = "hide-launcher";
    "findbar.highlightAll" = true;
    "accessibility.typeaheadfind.flashBar" = 0;

    # Passwords live in Bitwarden.
    "signon.rememberSignons" = false;
    "privacy.history.custom" = true;
    "privacy.clearOnShutdown_v2.formdata" = true;
    "privacy.globalprivacycontrol.enabled" = false;
    "network.dns.disablePrefetch" = true;
    "network.prefetch-next" = false;
    "network.http.speculative-parallel-limit" = 0;

    # Settings of the installed Zen mods (the mods themselves stay in the profile).
    "uc.fixcontext.ergonomicsfortabs" = true;
    "uc.hidecontext.bookmark" = true;
    "uc.hidecontext.copylink" = true;
    "uc.hidecontext.printselection" = true;
    "uc.hidecontext.reloadtab" = true;
    "uc.hidecontext.searchinpriv" = true;
    "uc.hidecontext.selectalltabs" = true;
    "uc.hidecontext.selectalltext" = true;
    "mod.sameerasw.zen_bg_blur" = "3px";
    "mod.sameerasw.zen_bg_color_enabled" = false;
    "mod.sameerasw.zen_bg_img_enabled" = false;
    "mod.sameerasw.zen_bg_img_not_fullscreen" = false;
    "mod.sameerasw.zen_bg_opacity" = "0.8";
    "mod.sameerasw.zen_compact_sidebar_width" = "165px";
    "mod.sameerasw.zen_no_shadow" = false;
    "mod.sameerasw.zen_notab_img_opacity" = "1";
    "mod.sameerasw.zen_notab_img_size" = "150px";
    "mod.sameerasw.zen_tab_switch_anim" = true;
    "mod.sameerasw.zen_trackpad_anim" = false;
    "mod.sameerasw.zen_transparency_color" = "#00000000";
    "mod.sameerasw.zen_transparent_glance_enabled" = true;
    "mod.sameerasw.zen_transparent_sidebar_enabled" = true;
    "mod.sameerasw.zen_urlbar_zoom_anim" = false;
    "mod.sameerasw_zen_animations" = "1";
    "mod.sameerasw_zen_compact_sidebar_type" = "0";
    "mod.sameerasw_zen_empty_tab_logo" = "0";
    "mod.sameerasw_zen_light_tint" = "2";
    "mod.tidypopup.usecustomhovercolor" = false;
    "zen.mods.AudioIndicatorEnhanced.audioWave.enabled" = false;
    "zen.mods.AudioIndicatorEnhanced.audioWave.opacity" = "0.2";
    "zen.mods.AudioIndicatorEnhanced.bigEssentialIcons.enabled" = false;
    "zen.mods.AudioIndicatorEnhanced.hoverScaleAnimationEnabled" = true;
    "zen.mods.AudioIndicatorEnhanced.returnOldIcons" = true;
    "zen.mods.AudioIndicatorEnhanced.reverseAudioIcons" = false;
  };

  userJs = pkgs.writeText "zen-user.js" (
    lib.concatStrings (
      lib.mapAttrsToList (k: v: "user_pref(${builtins.toJSON k}, ${builtins.toJSON v});\n") prefs
    )
  );
in
{
  # Profile folders have random names: copy user.js into each one.
  home.activation.zenUserJs = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    for d in "$HOME/Library/Application Support/zen/Profiles"/*/; do
      run install -m 644 ${userJs} "$d/user.js"
    done
  '';

  # Space Routing: a link from another app, with no rule of its own, opens in
  # the space in use, not in a fixed one. Zen keeps this in
  # zen-space-routing.jsonlz4, next to the rules; only that key is changed.
  # A running Zen picks it up at its next start.
  home.activation.zenSpaceRouting = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${
      lib.getExe (pkgs.python3.withPackages (p: [ p.lz4 ]))
    } ${./scripts/zen-space-route.py} most-recent-space
  '';
}
