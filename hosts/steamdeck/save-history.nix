# Every version of every game save, so an overwritten save is a copy away. Each file
# under ~/Emulation/saves (save states too) is copied on write into
# ~/.local/share/nic-save-history/<path>/, keeping the last 50 distinct versions. Outside
# ~/Emulation/saves so Decky Cloud Save does not upload it. README: "Save history".
{ lib, pkgs, ... }:
let
  history = pkgs.writeShellApplication {
    name = "nic-save-history";
    runtimeInputs = with pkgs; [
      coreutils
      diffutils
      findutils
      inotify-tools
    ];
    text = ''
      root=$HOME/Emulation/saves
      hist=$HOME/.local/share/nic-save-history
      keep=50
      max_size=$((16 * 1024 * 1024))
      skip='/by-user/\.(backup|pre-split)/'

      snapshot() {
        local f=$1 rel dir last
        [[ -f $f && ! -L $f ]] || return 0
        [[ $f =~ $skip ]] && return 0
        (($(stat -c %s "$f") <= max_size)) || return 0
        rel=''${f#"$root"/}
        dir=$hist/$rel
        mkdir -p "$dir"
        last=$(find "$dir" -maxdepth 1 -type f | sort | tail -n 1)
        [[ -n $last ]] && cmp -s "$f" "$last" && return 0
        cp --preserve=timestamps "$f" "$dir/$(date +%Y%m%d-%H%M%S)"
        find "$dir" -maxdepth 1 -type f | sort | head -n -"$keep" | xargs -r rm -f --
      }

      mkdir -p "$hist"
      # Watch first, then record what is there now, so no write falls between the two.
      coproc WATCH {
        inotifywait -m -r -q -e close_write -e moved_to --format '%w%f' \
          --exclude "$skip" "$root"
      }
      find "$root" -type f -print0 | while IFS= read -r -d "" f; do snapshot "$f"; done
      while IFS= read -r f <&"''${WATCH[0]}"; do
        snapshot "$f"
      done
    '';
  };
in
{
  home.packages = [ history ];

  systemd.user.services.nic-save-history = {
    Unit.Description = "Keep the last versions of every game save";
    Service = {
      ExecStart = lib.getExe history;
      Restart = "always";
      RestartSec = 10;
    };
    Install.WantedBy = [ "default.target" ];
  };
}
