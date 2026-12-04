# VM test of shared/wifivault-nixos.nix: a network saved on one device reaches the others.
#   nix build .#wifivault.tests.vm   (x86_64-linux with KVM, e.g. beast)
# "deck" runs NetworkManager, "pi" runs iwd; each has its own access point "Home"
# (mac80211_hwsim radios do not cross VMs), "vault" is Vaultwarden.
{ wifivault }:
{ lib, pkgs, ... }:
let
  psk = "correct-horse-42";
  server = "http://vault:8000";
  pass = "wifi-account-password-1";
  py = pkgs.python3.withPackages (ps: [ ps.cryptography ]);
  register =
    email: password:
    "${py}/bin/python3 ${./test_register.py} ${./wifivault.py} ${server} ${email} ${password}";
  cli = "env WIFIVAULT_SERVER=${server} WIFIVAULT_EMAIL=wifi@test WIFIVAULT_PASSWORD_FILE=/etc/wifivault-pass ${lib.getExe wifivault}";

  wifiNode =
    extra:
    lib.recursiveUpdate {
      imports = [ ../../../shared/wifivault-nixos.nix ];
      boot.kernelModules = [ "mac80211_hwsim" ];
      boot.extraModprobeConfig = "options mac80211_hwsim radios=2";
      hardware.wirelessRegulatoryDatabase = true;
      services.hostapd = {
        enable = true;
        radios.wlan0 = {
          band = "2g";
          channel = 1;
          countryCode = "FR";
          networks.wlan0 = {
            ssid = "Home";
            authentication = {
              mode = "wpa2-sha1";
              wpaPassword = psk;
            };
          };
        };
      };
      environment.etc."wifivault-pass".text = pass;
      environment.systemPackages = [
        wifivault
        pkgs.iw
      ];
      nic.wifivault = {
        enable = true;
        package = wifivault;
        inherit server;
        email = "wifi@test";
        passwordFile = "/etc/wifivault-pass";
      };
    } extra;
in
{
  name = "wifivault";

  nodes = {
    vault = {
      services.vaultwarden = {
        enable = true;
        config = {
          ROCKET_ADDRESS = "0.0.0.0";
          ROCKET_PORT = 8000;
          SIGNUPS_ALLOWED = true;
          DOMAIN = server;
          # Each `list` in a wait_until_succeeds is a login; the default is 10 a minute.
          LOGIN_RATELIMIT_SECONDS = 1;
          LOGIN_RATELIMIT_MAX_BURST = 100;
        };
      };
      networking.firewall.allowedTCPPorts = [ 8000 ];
    };

    deck = wifiNode {
      networking.networkmanager = {
        enable = true;
        unmanaged = [ "wlan0" ];
      };
      # qemu-vm.nix forces wireless off (priority 10); NetworkManager needs wpa_supplicant.
      networking.wireless.enable = lib.mkOverride 5 true;
    };

    pi = wifiNode {
      networking.wireless.iwd.enable = true;
      # hostapd owns wlan0.
      systemd.services.iwd.serviceConfig.ExecStart = [
        ""
        "${pkgs.iwd}/libexec/iwd --nointerfaces wlan0"
      ];
    };
  };

  testScript = ''
    import base64
    import plistlib

    start_all()
    vault.wait_for_unit("vaultwarden.service")
    vault.wait_for_open_port(8000)

    with subtest("accounts: the Wi-Fi account owns the org, a human owner is invited and confirmed"):
        vault.succeed("${register "wifi@test" pass}")
        vault.succeed("${register "owner@test" "owner-password-1"}")
        deck.wait_for_unit("NetworkManager.service")
        deck.succeed("${cli} setup-org --owner owner@test")
        deck.succeed("${cli} confirm")

    with subtest("deck -> vault: a network saved on the Deck is exported"):
        deck.wait_until_succeeds("nmcli -t -f SSID device wifi list --rescan yes | grep -qx Home", timeout=60)
        deck.succeed("nmcli con add type wifi con-name Home ifname wlan1 ssid Home "
                     "wifi-sec.key-mgmt wpa-psk wifi-sec.psk ${psk} ipv4.method disabled ipv6.method disabled")
        deck.succeed("systemctl start wifivault.service")
        assert deck.succeed("${cli} list").split() == ["Home"]

    with subtest("vault -> pi (iwd): the network is written and joined"):
        pi.wait_for_unit("iwd.service")
        pi.succeed("systemctl start wifivault.service")
        pi.succeed("grep -qx 'Passphrase=${psk}' /var/lib/iwd/Home.psk")
        pi.succeed("iwctl station wlan1 scan || true")
        pi.wait_until_succeeds("iwctl station wlan1 show | grep -E 'State +connected'", timeout=90)
        pi.wait_until_succeeds("iw dev wlan1 link | grep -q 'SSID: Home'", timeout=30)

    with subtest("pi -> vault -> deck: a network saved on the Pi reaches NetworkManager"):
        pi.succeed("printf '[Security]\\nPassphrase=pi-secret-123\\n' > '/var/lib/iwd/Cafe_Wi-Fi.psk'")
        pi.succeed("systemctl start wifivault.service")
        deck.succeed("systemctl start wifivault.service")
        deck.succeed("nmcli -g 802-11-wireless.ssid con show Cafe_Wi-Fi | grep -qx Cafe_Wi-Fi")
        assert deck.succeed("nmcli -s -g 802-11-wireless-security.psk con show Cafe_Wi-Fi").strip() == "pi-secret-123"

    with subtest("the human owner sees the org's networks"):
        out = deck.succeed("env WIFIVAULT_SERVER=${server} WIFIVAULT_EMAIL=owner@test WIFIVAULT_PASSWORD=owner-password-1 "
                           "${lib.getExe wifivault} list")
        assert sorted(l.split()[0] for l in out.splitlines()) == ["Cafe_Wi-Fi", "Home"], out

    with subtest("phones: the Apple profile lists every network"):
        deck.succeed("${cli} mobileconfig -o /tmp/wifi.mobileconfig")
        prof = plistlib.loads(base64.b64decode(deck.succeed("base64 -w0 /tmp/wifi.mobileconfig")))
        nets = {p["SSID_STR"]: p["Password"] for p in prof["PayloadContent"]}
        assert nets == {"Home": "${psk}", "Cafe_Wi-Fi": "pi-secret-123"}, nets

    with subtest("saving a network syncs it at once (path unit, no timer)"):
        pi.succeed("printf '[Security]\\nPassphrase=instant-123\\n' > /var/lib/iwd/Instant.psk")
        deck.wait_until_succeeds("${cli} list | grep -qx Instant", timeout=60)
        deck.succeed("nmcli con add type wifi con-name Bistro ifname wlan1 ssid Bistro "
                     "wifi-sec.key-mgmt wpa-psk wifi-sec.psk bistro-123 ipv4.method disabled ipv6.method disabled")
        deck.wait_until_succeeds("${cli} list | grep -qx Bistro", timeout=60)
        pi.succeed("systemctl start wifivault.service")
        pi.succeed("grep -qx 'Passphrase=bistro-123' /var/lib/iwd/Bistro.psk")

    with subtest("a second sync changes nothing"):
        for node in (deck, pi):
            node.succeed("systemctl start wifivault.service")
        assert sorted(deck.succeed("${cli} list").split()) == ["Bistro", "Cafe_Wi-Fi", "Home", "Instant"]
  '';
}
