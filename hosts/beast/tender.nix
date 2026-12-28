# Tender on beast: the Deck's module, for one Steam account.
{
  imports = [ ../steamdeck/tender.nix ];

  nic.tender.mirrorAccounts = false; # one account: games are added by hand

  systemd.user.services.nic-tender.Service.Environment = [ "ACCOUNT=wycer" ];

  services.flatpak.packages = [
    {
      appId = "net.retrodeck.retrodeck"; # 0.10.10b, the Deck's version: they share saves
      origin = "flathub";
      commit = "edd2837718838f164bda1bde59ccb94e423f7fce4f349f5f7f585cf5b3b10c51"; # no-renovate: moves with hosts/steamdeck/flatpak.nix
    }
  ];

  # Steam's debugger, read when Steam starts: the only way in for Tender's panel.
  home.file.".local/share/Steam/.cef-enable-remote-debugging".text = "";
}
