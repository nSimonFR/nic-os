# Keep the newest GE-Proton in Steam's compatibilitytools.d (Steam lists it after a restart).
# Daily check, AC only; each release is checked against its published sha512. The three
# newest builds stay, so games pinned to an older one keep working.
{ pkgs, ... }:
let
  update = pkgs.writeShellApplication {
    name = "ge-proton-update";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      findutils
      gnugrep
      gnutar
      gzip
      jq
    ];
    text = ''
      repo=GloriousEggroll/proton-ge-custom
      dest="$HOME/.local/share/Steam/compatibilitytools.d"
      tag=$(curl -fsS "https://api.github.com/repos/$repo/releases/latest" | jq -r .tag_name)
      [[ "$tag" == GE-Proton* ]] || { echo "unexpected tag: $tag" >&2; exit 1; }
      build="$tag-x86_64"
      [ -d "$dest/$build" ] && exit 0

      mkdir -p "$dest"
      tmp=$(mktemp -d -p "$dest" .ge-update.XXXXXX)
      trap 'rm -rf "$tmp"' EXIT
      base="https://github.com/$repo/releases/download/$tag"
      curl -fsSL -o "$tmp/$build.tar.gz" "$base/$build.tar.gz"
      curl -fsSL -o "$tmp/$build.sha512sum" "$base/$build.sha512sum"
      (cd "$tmp" && sha512sum -c "$build.sha512sum")
      tar -xzf "$tmp/$build.tar.gz" -C "$tmp"
      mv "$tmp/$build" "$dest/$build"

      find "$dest" -maxdepth 1 -type d -name 'GE-Proton*-x86_64' | sort -V | head -n -3 | xargs -r rm -rf
      echo "installed $build"
    '';
  };
in
{
  systemd.user.services.ge-proton-update = {
    Unit = {
      Description = "Install the latest GE-Proton";
      ConditionACPower = true;
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${update}/bin/ge-proton-update";
    };
  };
  systemd.user.timers.ge-proton-update = {
    Unit.Description = "Check for a new GE-Proton daily";
    Timer = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
