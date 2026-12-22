# Copies the rpi5's OneCLI proxy env (hosts/rpi5/security/onecli.nix)
# into `dir`, pointed at the Pi's tailnet listeners (tailscale-serve.nix)
# and at a local copy of the gateway's CA. Keeps the last copy when the Pi is
# unreachable. Shared by the Mac's and beast's session hook (home/agent-vault.nix)
# and beast's T3 server (hosts/beast/t3code.nix).
{
  pkgs,
  tailnetFqdn,
  dir,
}:
let
  ssh = if pkgs.stdenv.isDarwin then "/usr/bin/ssh" else "${pkgs.openssh}/bin/ssh";
in
pkgs.writeShellScript "agent-vault-fetch" ''
  d=${dir}
  umask 077
  mkdir -p "$d"
  ssh=(${ssh} -o IdentityAgent=none -o BatchMode=yes -o ConnectTimeout=5 nsimon@rpi5)
  if "''${ssh[@]}" cat /var/lib/onecli-agent/ca-bundle.pem > "$d/ca.pem.tmp" \
    && "''${ssh[@]}" cat /var/lib/onecli-agent/proxy.env > "$d/proxy.env.tmp" \
    && [ -s "$d/ca.pem.tmp" ] && [ -s "$d/proxy.env.tmp" ]; then
    mv "$d/ca.pem.tmp" "$d/ca.pem"
    ${pkgs.gnused}/bin/sed \
      -e 's/@127\.0\.0\.1:10254/@${tailnetFqdn}:14254/' \
      -e 's/@127\.0\.0\.1:10255/@${tailnetFqdn}:10255/' \
      -e "s#/var/lib/onecli-agent/ca-bundle.pem#$d/ca.pem#" \
      "$d/proxy.env.tmp" > "$d/proxy.env.new"
    echo "NIX_SSL_CERT_FILE=$d/ca.pem" >> "$d/proxy.env.new"
    mv "$d/proxy.env.new" "$d/proxy.env"
  fi
  rm -f "$d"/*.tmp
  exit 0
''
