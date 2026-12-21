# VODKA has no Linux updater (the launcher's is Windows-only), and ~/Games/vodka is
# unpacked by hand. This daily check reports a newer release, pre-releases
# included, through the agent webhook (:8088 aggregator, shared/notify.nix);
# the upgrade itself stays manual. `~/Games/vodka/VERSION` holds the installed
# tag (e.g. v0.9.0-rc.4): write it after each upgrade.
{ pkgs, username, ... }:
let
  notify = (import ../../shared/notify.nix { inherit pkgs; }).agent {
    name = "vodka-update";
    source = "vodka-update";
  };
  check = pkgs.writeShellApplication {
    name = "vodka-update-check";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
      pkgs.coreutils
      pkgs.gnused
    ];
    text = ''
      dir=''${VODKA_DIR:-$HOME/Games/vodka}
      seen=$HOME/.local/state/vodka-update-notified
      [[ -r $dir/VERSION ]] || { echo "no $dir/VERSION, nothing to compare"; exit 0; }
      installed=$(tr -d '[:space:]' <"$dir/VERSION")

      # sort -V ranks v0.9.0~rc.4 below v0.9.0; a bare "-" would rank it above.
      latest=$(curl -fsS -m 30 'https://api.github.com/repos/skuza-oss/vodka/releases?per_page=20' |
        jq -r '.[] | select(.draft | not) | .tag_name' | sed 's/-/~/' | sort -V | tail -1 | sed 's/~/-/')
      [[ -n $latest ]] || { echo "no release found"; exit 1; }

      top=$(printf '%s\n%s\n' "$installed" "$latest" | sed 's/-/~/' | sort -V | tail -1 | sed 's/~/-/')
      [[ $latest != "$installed" && $top == "$latest" ]] || { echo "up to date ($installed)"; exit 0; }
      [[ $(cat "$seen" 2>/dev/null) != "$latest" ]] || { echo "$latest already notified"; exit 0; }

      ${notify} --immediate --project vodka \
        --message "VODKA $latest is out (installed $installed): https://github.com/skuza-oss/vodka/releases/tag/$latest" </dev/null
      mkdir -p "$(dirname "$seen")"
      echo "$latest" >"$seen"
      echo "notified $latest"
    '';
  };
in
{
  systemd.services.vodka-update-check = {
    description = "Report a newer VODKA release";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = username;
      ExecStart = "${check}/bin/vodka-update-check";
    };
  };

  # beast hibernates: Persistent runs a missed check on resume.
  systemd.timers.vodka-update-check = {
    description = "Daily VODKA release check";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "1h";
      Persistent = true;
    };
  };
}
