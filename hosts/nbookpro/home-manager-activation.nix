# Home Manager on the Mac is standalone (homeConfigurations."nicolas.simon@nBookPro"),
# so `darwin-rebuild switch` used to leave it on an old generation. Activate it
# here, as the user and from the same flake revision. A failure only warns: the
# system switch has already happened.
{
  lib,
  pkgs,
  outputs,
  username,
  hostname,
  ...
}:
let
  hmConfig = outputs.homeConfigurations."${username}@${hostname}";
  hm = hmConfig.activationPackage;
  # Warns (sound + notification) when the running T3 server is older than the app
  # just installed: see scripts/t3-stale-server-check.sh.
  t3StaleCheck = pkgs.writeShellApplication {
    name = "t3-stale-server-check";
    runtimeInputs = [
      pkgs.jq
      pkgs.coreutils
    ];
    text = builtins.readFile ./scripts/t3-stale-server-check.sh;
  };
in
{
  system.activationScripts.postActivation.text = lib.mkAfter ''
    echo "activating Home Manager for ${username}..."
    # Dated: with a fixed name, an old backup blocks every later activation.
    sudo -u ${username} -H env HOME_MANAGER_BACKUP_EXT="hm-backup-$(date +%Y%m%d-%H%M%S)" ${hm}/activate \
      || echo "warning: Home Manager activation failed; run home-manager switch by hand" >&2
    ${lib.getExe t3StaleCheck} ${username} ${hmConfig.pkgs.t3code-desktop.version} || true
  '';
}
