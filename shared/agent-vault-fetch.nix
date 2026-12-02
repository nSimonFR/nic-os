# Copies the rpi5's Agent Vault proxy env (hosts/rpi5/security/agent-vault.nix)
# into `dir`, pointed at the Pi's tailnet listener (tailscale-serve.nix, :14322)
# and at a local copy of the vault's CA. Keeps the last copy when the Pi is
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
  if "''${ssh[@]}" cat /var/lib/agent-vault-hermes/ca-bundle.pem > "$d/ca.pem.tmp" \
    && "''${ssh[@]}" cat /var/lib/agent-vault-hermes/proxy.env > "$d/proxy.env.tmp" \
    && [ -s "$d/ca.pem.tmp" ] && [ -s "$d/proxy.env.tmp" ]; then
    mv "$d/ca.pem.tmp" "$d/ca.pem"
    ${pkgs.gnused}/bin/sed \
      -e 's/@127\.0\.0\.1:/@${tailnetFqdn}:/' \
      -e "s#/var/lib/agent-vault-hermes/ca-bundle.pem#$d/ca.pem#" \
      "$d/proxy.env.tmp" > "$d/proxy.env.new"
    echo "NIX_SSL_CERT_FILE=$d/ca.pem" >> "$d/proxy.env.new"
    mv "$d/proxy.env.new" "$d/proxy.env"
  fi
  rm -f "$d"/*.tmp
  exit 0
''
