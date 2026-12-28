# Lets SideStore refresh apps without its on-device VPN: it talks to a fake "computer" at
# 10.7.0.1. rpi5 advertises that address (configuration.nix) and swaps source and destination
# to send the packets back to the phone, on Wi-Fi or cellular.
# https://lantian.pub/en/article/modify-computer/sidestore-without-stosvpn-across-lan.lantian/
#
#   - Its own nftables table, loaded by a oneshot: networking.nftables would break the iptables
#     rules in tailnet-mitm.nix.
#   - Only on tailscale0; LAN traffic to 10.7.0.1 is left alone.
#   - A `filter` chain at priority -350, before conntrack (-200) and Tailscale's forwarding,
#     with `notrack`. A `nat` chain can't run that early.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.sidestore-reflector;

  # StosVPN's fixed virtual-computer address — not configurable in SideStore.
  virtualComputerIp = "10.7.0.1";

  rules = pkgs.writeText "sidestore-reflector.nft" ''
    table ip sidestore {
      chain prerouting {
        type filter hook prerouting priority -350; policy accept;
        iifname "tailscale0" ip daddr ${virtualComputerIp} ip daddr set ip saddr ip saddr set ${virtualComputerIp} notrack
      }
    }
  '';
in
{
  options.services.sidestore-reflector = {
    enable = lib.mkEnableOption "SideStore 10.7.0.1 tailnet reflector" // {
      default = true;
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.sidestore-reflector = {
      description = "SideStore 10.7.0.1 tailnet reflector (nftables hairpin)";
      after = [
        "tailscaled.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      requires = [ "tailscaled.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # An independent table; delete-on-stop makes it fully reversible.
        ExecStart = "${pkgs.nftables}/bin/nft -f ${rules}";
        ExecStop = "${pkgs.nftables}/bin/nft delete table ip sidestore";
      };
    };
  };
}
