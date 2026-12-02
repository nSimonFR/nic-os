# hosts/rpi5/security/sudo-pocket-id.nix
#
# `pocket-sudo cmd`: sudo admitted by a passkey approval in Pocket ID, for when
# the Mac is out of reach. The Pi starts an OAuth device grant on the `sudo`
# client (admins only, fresh passkey every time) and sends the link to Nico's
# Telegram DM; sudo_pocket_id.py checks the token and exits 0.
#
# Opt-in like mac-sudo: plain sudo never waits for it (the helper reads the
# marker from sudo's own environment). It is one `sufficient` method before the
# Unix password, which stays the way back in if Pocket ID is down.
{
  config,
  pkgs,
  telegramChatId,
  username,
  ...
}:
let
  # Pocket ID user id of Nico, an opaque identifier: the token's `sub` must match.
  subject = "1f9b7463-4960-427b-b49d-9c5c8b2df3ca";

  send = (import ../../../shared/notify.nix { inherit pkgs; }).send {
    tokenFile = config.age.secrets.telegram-bot-token.path;
    chatId = telegramChatId;
    name = "sudo-pocket-id-telegram-send";
  };

  # pam_exec hands the helper only PAM_* variables, so its settings go here.
  helper = pkgs.writeShellScript "pam-sudo-pocket-id" ''
    export CLIENT_ID=sudo
    export CLIENT_SECRET_FILE=${config.nic.sso.clients.sudo.secretFile}
    export EXPECTED_SUB=${subject}
    export SUDO_USER_NAME=${username}
    export TELEGRAM_SEND=${send}
    exec ${pkgs.nicos-scripts}/bin/sudo-pocket-id
  '';
in
{
  nic.sso.clients.sudo = {
    name = "rpi5 sudo";
    callbackUrls = [ "${config.nic.sso.issuer}/unused" ]; # the device grant has no redirect
    secretGroup = "root"; # root-only: nsimon must not be able to start a flow
    requireReauth = true;
    allowedGroups = [ "admins" ];
  };

  security.pam.services.sudo.rules.auth.pocket-id = {
    # After the Mac signature, before the Unix password.
    order = config.security.pam.services.sudo.rules.auth.unix.order - 10;
    control = "sufficient";
    modulePath = "${config.security.pam.package}/lib/security/pam_exec.so";
    # seteuid: the helper reads a root-only secret; stdout reaches the terminal.
    args = [
      "quiet"
      "stdout"
      "seteuid"
      "${helper}"
    ];
  };

  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "pocket-sudo";
      text = ''
        POCKET_ID_SUDO=1 exec /run/wrappers/bin/sudo "$@"
      '';
    })
  ];
}
