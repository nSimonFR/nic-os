let
  nsimon-age = "age1x99u04m887emqp9dp44r4ey8ky8m8gtuwx07z2fm89u8xu6jfa2sxjux9w";
  nsimon-ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBZ7wzLFXmWeZ52SWjvsfXSZr+LbvpZYt/EE/tzVZnFd";
  steamdeck-deck = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIPpb3O+TYeds6qfTE9VZX6iX7p2GSb9DPt9SJ9s4zJT"; # the Deck's deck user, for hosts/steamdeck
  rpi5-host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFeBo33hUAosqezYSzFOdVnzwnz0ShD0jnjysuU8LSCg"; # only for what the rpi5 decrypts (hosts/rpi5/secrets.nix)
in
{
  "secrets.zsh.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
  ];
  "telegram-bot-token.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
    rpi5-host
  ];
  "mcp-secrets.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
    rpi5-host
  ];
  "wakatime.cfg.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
    rpi5-host
  ];
  # `claude setup-token` of each Claude subscription (home/claude.nix, Linux hosts).
  "claude-token-perso.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
    rpi5-host
  ];
  "claude-token-trusk.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
    rpi5-host
  ];
  "terradex-convex-deploy-key.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
  ];
  # linear-t3-relay instance environments (hosts/nbookpro/linear-t3-relay.nix).
  "linear-t3-relay-nsimon.env.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
  ];
  "linear-t3-relay-work.env.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
  ];
  # Appservice tokens of the Mac-side iMessage bridge: the Mac (hosts/nbookpro/mautrix-imessage.nix)
  # and rpi5's registration for it (hosts/rpi5/messaging/bridges.nix) must hold the same pair.
  "mautrix-imessage-tokens.env.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
    rpi5-host
  ];
  # Beszel agent token of the nBookPro system (hosts/nbookpro/beszel-agent.nix).
  "beszel-agent-nbookpro.env.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
  ];
  # Beszel agent token of the steamdeck system (hosts/steamdeck/beszel-agent.nix).
  "beszel-agent-steamdeck.env.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
    steamdeck-deck
  ];
  # Master password of the Vaultwarden account nsimon+wifi@pm.me, owner of the "Wi-Fi" org
  # (hosts/nbookpro/wifivault.nix, hosts/steamdeck/wifivault.nix).
  "wifivault-password.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
    steamdeck-deck
  ];
}
