{
  config,
  pkgs,
  inputs,
  outputs,
  username,
  hostname,
  homepageUrl,
  tailnetFqdn,
  lib,
  ...
}:
let
  tailnet = import ../../shared/nbookpro-tailnet.nix;
  # tailmux settings; launchd.daemons.tailmux reads them from the store.
  tailmuxConfig = pkgs.writeText "tailmux-config.json" (
    builtins.toJSON {
      hostname = "nbookpro";
      # Same ports as the old tailscaled, for anything still set to use a proxy.
      socks5 = "127.0.0.1:1055";
      http = "127.0.0.1:1056";
      direct = true;
      tailnets = [
        # Listed first: bare hostnames (`ssh rpi5`) try tailnets in this order.
        {
          name = "personal";
          # Explicit: tailmux writes a missing `state` back into the config at start.
          state = "personal";
          # Machines only: its DNS and subnet routes come from personal-dns below.
          peer_only = true;
          # Name and served ports: shared/nbookpro-tailnet.nix.
          inherit (tailnet) hostname;
          serve = lib.mapAttrsToList (_: s: {
            inherit (s) port;
            ${if s.https or false then "https" else "tcp"} = toString s.local;
          }) tailnet.serve;
        }
        # Same tailnet again, as a second device: it carries the console's
        # "Override local DNS" (blocky) and the subnet routes, so `tailmux-dns off`
        # (tailmux-dns.nix) drops them on a bad link and the machines stay reachable.
        # Before work: tailmux takes the first tailnet that overrides DNS, and
        # work overrides it too (Cloudflare, Google).
        {
          name = "personal-dns";
          state = "personal-dns";
          hostname = "nbookpro-dns";
          shields_up = true;
        }
        {
          name = "work";
          state = "work";
        }
      ];
      tun.enabled = true;
      # Upgrades go through `brew upgrade`, not a root daemon pulling releases.
      updates.auto = false;
    }
  );
in
{
  imports = [
    ./components/homebrew.nix
    ./dock.nix
    ./dock-nextcloud.nix
    ./cachix-agent.nix
    ./entire.nix
    ./home-manager-activation.nix
    ./t3-policy.nix
    ./pull-deploy.nix
    ./beast-audio-devices.nix
  ];

  nixpkgs.config.allowUnfree = true;

  # Homebrew 5.x's `brew bundle` invokes `mas get <id>` to install Mac App Store
  # apps, but nixpkgs release-25.11 still ships mas 2.2.2 (pre-`get`). Pull mas
  # from nixpkgs-unstable (6.0.1+) so masApps entries can actually install.
  nixpkgs.overlays = [
    (_final: prev: {
      inherit
        (
          (import inputs.nixpkgs-unstable {
            inherit (prev.stdenv.hostPlatform) system;
            config.allowUnfree = true;
          })
        )
        mas
        ;
    })
  ];

  #nix.configureBuildUsers = true;

  nix.extraOptions = ''
    experimental-features = nix-command flakes
  '';

  # 461 GB disk shared with everything else; GC freed 8.6 GB on 2026-10-28 at 4 GB free.
  nix.gc = {
    automatic = true;
    interval = [
      {
        Weekday = 0;
        Hour = 12;
        Minute = 0;
      }
    ];
    options = "--delete-older-than 14d";
  };
  nix.optimise.automatic = true;
  # GC on free space too, as on rpi5: when the disk drops below 15 GiB during a
  # build or substitution, the daemon collects dead paths until 30 GiB are free.
  # The weekly nix.gc alone let the disk hit 2.9 GB free on 2026-11-23 (one
  # user-level GC then freed 14 GiB of dead paths).
  nix.settings = {
    min-free = 15 * 1024 * 1024 * 1024;
    max-free = 30 * 1024 * 1024 * 1024;
  };

  networking = {
    # Without it macOS shows "MacBook Pro de <first name>" in Finder, AirDrop and Sharing.
    computerName = hostname;
    # Not plain `hostname`: KDE Connect announces "<gethostname()>.local" over mDNS, and when it
    # starts while mDNSResponder is still probing (at login) macOS renames the Mac "nBookPro-2".
    hostName = "${hostname}.home.arpa";
    localHostName = hostname;
    knownNetworkServices = [
      "USB 10/100/1000 LAN"
      "Thunderbolt Bridge"
      "Wi-Fi"
      "iPhone USB"
      "ProtonVPN"
      "Urban VPN Desktop"
    ];
    # Blocky comes through tailmux's personal-dns entry (resolver #1 while it is
    # on). Off (`tailmux-dns off`, bad link), DNS is the network's own (DHCP), so
    # it does not hang on the tunnel and captive portals still resolve.
    dns = [ ];
    # Bare names (`ssh rpi5`) even while personal-dns is off: personal is
    # peer_only, so tailmux only installs this search domain through personal-dns.
    search = [ "gate-mintaka.ts.net" ];
  };

  programs.zsh.enable = true;
  # An app started from a terminal passes on __NIX_DARWIN_SET_ENVIRONMENT_DONE
  # but its `zsh -ilc` probe gets a plain PATH, so set-environment is skipped and
  # no nix dir is on PATH (T3 lost `gh`, every https fetch failed auth).
  programs.zsh.shellInit = ''
    if [[ ":$PATH:" != *":/run/current-system/sw/bin:"* ]]; then
      . ${config.system.build.setEnvironment}
    fi
  '';

  users.users.${username} = {
    home = "/Users/${username}";
    # Declared so a clean install accepts ssh at once: the 2026-12 Mac lost the
    # hand-placed ~/.ssh/authorized_keys. nix-darwin writes them to
    # /etc/ssh/nix_authorized_keys.d (read through AuthorizedKeysCommand);
    # ~/.ssh/authorized_keys still works beside it.
    # The Deck is driven from here, never the other way: its key is dropped.
    openssh.authorizedKeys.keys = lib.filter (k: k != "" && !lib.hasSuffix "deck@steamdeck" k) (
      lib.splitString "\n" (builtins.readFile ../../shared/ssh-authorized-keys)
    );
  };

  environment.systemPackages = [
    pkgs.gcc
    pkgs.gnupg
  ];

  security.pam.services.sudo_local.touchIdAuth = true;
  # pam_reattach: without it pam_tid falls back to a password inside herdr/tmux.
  security.pam.services.sudo_local.reattach = true;

  services.skhd = {
    enable = true;
    skhdConfig = builtins.readFile ./dotfiles/skhdrc;
  };

  launchd.daemons."start-programs".serviceConfig = {
    ProgramArguments = [
      "open"
      "/Applications/Vanilla.app/"
    ];
    RunAtLoad = true;
    StandardErrorPath = "/var/log/start-programs.log";
    StandardOutPath = "/var/log/start-programs.log";
  };

  # Both tailnets (personal, work) via tailmux in TUN mode; no Tailscale app.
  # It writes /etc/resolver files for the tailnet's names and split-DNS domains
  # and routes its peers and subnets into its own utun, so apps need no proxy.
  # Status: `tailmux status`; re-apply routes and DNS: `tailmux repair`.
  # Never stop or restart it from an agent session here: agent API traffic goes
  # through it, so the session cuts itself off (09/12).
  # On a new Mac, log in to each tailnet fresh; a copied node state asks for a new
  # login anyway, and its tailnet IP changes unless re-pinned in the admin console.
  # State (node key): /opt/homebrew/var/lib/tailmux/<state>.
  # The daemon reads its config from the store, not /etc: a restart during
  # activation once found /etc/tailmux/config.json missing and left DNS down.
  # Menu-bar settings can't be saved there (read-only): edit tailmuxConfig above.
  launchd.daemons."tailmux" = {
    serviceConfig = {
      # A new config is a new path, so the plist changes and activation
      # reloads the daemon (it reads its config at start only).
      # Taildrop build (pkgs/cli/tailmux-taildrop.nix) until a release has it;
      # then back to "/opt/homebrew/opt/tailmux/bin/tailmux".
      ProgramArguments = [
        (lib.getExe (pkgs.callPackage ../../pkgs/cli/tailmux-taildrop.nix { }))
        "up"
        "-config"
        "${tailmuxConfig}"
      ];
      RunAtLoad = true;
      KeepAlive = true;
      StandardErrorPath = "/var/log/tailmux.log";
      StandardOutPath = "/var/log/tailmux.log";
    };
  };

  # cluster.local -> work K8s CoreDNS, reached through a tailmux subnet route
  environment.etc."resolver/cluster.local".text = "nameserver 192.168.64.10\n";

  system = import ./components/system.nix {
    inherit
      pkgs
      username
      homepageUrl
      tailnetFqdn
      ;
  };
  services.yabai = import ./components/yabai.nix { inherit pkgs inputs; };

}
