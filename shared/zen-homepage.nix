# The rpi5 homepage in Nico's Zen on every host: the home page, and each new tab
# (pkgs/desktop/homepage-newtab), under an empty address bar. Used by
# hosts/nbookpro/components/system.nix and hosts/beast/home.nix. Not alfie's
# Zen on beast: the dashboard shows finances.
{ pkgs, homepageUrl }:
{
  # Enterprise policies.
  policies = {
    Homepage.URL = homepageUrl;
    Preferences."xpinstall.signatures.required" = {
      Value = false;
      Status = "locked";
    };
    ExtensionSettings = {
      "homepage-newtab@nic-os" = {
        installation_mode = "force_installed";
        install_url = "file://${pkgs.callPackage ../pkgs/desktop/homepage-newtab { url = homepageUrl; }}";
      };
      # New Tab Homepage, used before on the Mac: blocked so it gets removed.
      "{66E978CD-981F-47DF-AC42-E3CF417C1467}".installation_mode = "blocked";
    };
  };

  # Each host also turns zen.urlbar.replace-newtab off in user.js, so Ctrl+T
  # opens a new tab and not Zen's floating URL bar: the Preferences policy
  # refuses zen.* prefs, and on Linux Zen never reads the wrapper's mozilla.cfg
  # (programs.zen-browser.extraPrefs).
}
