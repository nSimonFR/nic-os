# ExecStart of a host's t3code unit: Ferrum (pkgs/agents/ferrum) on T3's own home,
# with T3's web client. Back to T3's server, no deploy needed:
#   touch ~/.t3/use-original-server && sudo systemctl restart t3code
{ lib, pkgs }:
let
  inherit (pkgs) ferrum t3code;
in
assert lib.assertMsg (
  ferrum.t3Version == t3code.version
) "Ferrum implements T3 ${ferrum.t3Version}, t3code is ${t3code.version}: bump them together.";
pkgs.writeShellApplication {
  name = "t3-server";
  runtimeInputs = [ pkgs.coreutils ];
  text = ''
    data=$HOME/.t3/userdata
    backup=$HOME/.t3/backups/pre-ferrum
    original() {
      echo "starting T3's own server: $1"
      exec ${t3code}/bin/t3 serve --no-browser
    }

    [ ! -e "$HOME/.t3/use-original-server" ] || original "use-original-server exists"

    # Once, before Ferrum's first write. The server is down, so a plain copy is consistent.
    backUp() (
      umask 077
      mkdir -p "$backup" || exit
      for f in "$data"/statev2.sqlite* "$data"/{settings,keybindings}.json; do
        [ ! -e "$f" ] || cp -p "$f" "$backup/" || exit
      done
      touch "$backup/done"
    )
    [ -e "$backup/done" ] || backUp || original "the backup failed"

    export T3CODE_STATIC_DIR=${t3code}/libexec/t3code/client
    exec ${lib.getExe ferrum} --no-browser true
  '';
}
