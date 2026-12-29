{ lib, tileStat, ... }:
let
  # Keep Yahoo Finance reachable (market data).
  # Must be listed under every group in clientGroupsBlock to override its denylist.
  allowed = ''
    fc.yahoo.com
    finance.yahoo.com
    query1.finance.yahoo.com
    query2.finance.yahoo.com
    guce.yahoo.com
    consent.yahoo.com
    api.datadoghq.com
    # DataDome bot check: blocked, sites behind it (Trainline, leboncoin)
    # answer every login with a 403 the page shows as "bad credentials".
    dd.thetrainline.com
    js.datadome.co
    api-js.datadome.co
  '';
  # jsDelivr 403s files over its size cap, which Hagezi's lists exceed.
  # Wildcard format: blocky matches a bare `foo.com` exactly, `*.foo.com` covers subdomains.
  hagezi = name: "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/${name}.txt";
in
{
  # Backend health tile, no link: blocky has no UI. Its numbers are live
  # Prometheus counters (since the last restart) — see fetch_blocky.
  nic.externalTiles = [
    {
      order = 920;
      tile = {
        name = "Blocky";
        icon = "blocky.svg";
        group = "Home & system";
        description = "DNS + ad blocking";
        stats = {
          key = "blocky";
          refresh = 300000;
          fields = [
            (tileStat "queries" "Queries" "text")
            (tileStat "blocked" "Blocked" "text")
            (tileStat "failed" "Failed" "number")
          ];
        };
      };
    }
  ];

  # ── Blocky: network-wide DNS ad/tracker/malware blocker ─────────────
  services.blocky = {
    enable = true;
    settings = {
      # Listen on all interfaces so LAN clients can use the RPi as DNS
      ports = {
        dns = 53;
        http = 4000;
      };

      # Expose /metrics on the HTTP port for Prometheus scraping
      prometheus.enable = true;

      # Privacy-respecting upstream DNS (DNS-over-HTTPS)
      upstreams = {
        groups = {
          default = [
            "https://one.one.one.one/dns-query" # Cloudflare
            # Not Quad9: it left France on 2026-11-24 (Paris court blocking order)
            # and answers REFUSED here; parallel_best returns that answer instead
            # of failing over. The threats denylist covers malware.
            "https://dns.google/dns-query" # Google
          ];
        };
        strategy = "parallel_best"; # query all upstreams, use fastest answer
      };

      # Forward Tailscale MagicDNS names to Tailscale's resolver.
      # Without this, *.ts.net lookups fail because the DoH upstreams
      # don't know about tailnet-internal names (e.g. Aperture).
      conditional = {
        mapping = {
          "gate-mintaka.ts.net" = "100.100.100.100";
        };
      };

      # iCloud Private Relay resolves names at Apple, past this blocker. Apple's
      # opt-out is an empty answer or NXDOMAIN for these two hosts, not the
      # 0.0.0.0 a denylist gives. A TXT-only zone answers A/AAAA/HTTPS empty.
      customDNS.zone = ''
        $ORIGIN icloud.com.
        mask 3600 TXT "blocked"
        mask-h2 3600 TXT "blocked"
      '';

      # Bootstrap DNS — plain IPs to resolve the DoH hostnames above
      bootstrapDns = {
        upstream = "https://one.one.one.one/dns-query";
        ips = [
          "1.1.1.1"
          "1.0.0.1"
        ];
      };

      # ── Blocking ────────────────────────────────────────────────────
      blocking = {
        denylists = {
          # Ads, trackers, analytics, affiliate links
          ads = [
            # Steven Black unified hosts — ads + malware
            "https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
            # Hagezi Ultimate — most comprehensive ads/tracking/analytics blocking
            (hagezi "ultimate")
            # OISD Big — aggregated meta-blocklist covering gaps in the above
            "https://big.oisd.nl/domainswild2"
          ];
          # Malware, phishing, cryptojacking, scam
          threats = [
            # Hagezi Threat Intelligence Feeds — malware/phishing/scam.
            # medium = 620k domains; the full feed is 2M (35 MB).
            (hagezi "tif.medium")
          ];
        };

        allowlists = {
          ads = [ allowed ];
          threats = [ allowed ];
        };

        # Apply all denylist groups to every client on the network
        clientGroupsBlock = {
          default = [
            "ads"
            "threats"
          ];
        };

        # Return 0.0.0.0 / :: for blocked queries (fastest for clients)
        blockType = "zeroIp";

        # Refresh blocklists every 4 hours
        loading = {
          refreshPeriod = "4h";
          downloads = {
            timeout = "60s";
            attempts = 5;
            cooldown = "10s";
          };
        };
      };

      # ── Caching ─────────────────────────────────────────────────────
      caching = {
        minTime = "5m";
        maxTime = "30m";
        maxItemsCount = 10000; # bound cache memory (~4 KB/entry ≈ 40 MB cap)
        prefetching = true;
        prefetchExpires = "2h";
        prefetchThreshold = 5;
      };
    };
  };

  # ── Systemd hardening ───────────────────────────────────────────────
  # Enforced since platform/memory.nix: ~130 MiB RAM+swap measured 2026-12-02.
  systemd.services.blocky.serviceConfig.MemoryMax = "256M";

  # ── Firewall: allow DNS from the local network ─────────────────────
  networking.firewall = {
    allowedTCPPorts = [ 53 ];
    allowedUDPPorts = [ 53 ];
  };

  # ── Resolved: free port 53, forward DNS through Blocky ─────────────
  # The stub listener is disabled so Blocky can bind port 53.
  # Queries to 127.0.0.53 (from stub-resolv.conf) still reach Blocky
  # because it listens on 0.0.0.0:53.
  services.resolved.settings.Resolve = {
    DNSStubListener = "no";
    DNS = [ "127.0.0.1" ];
  };

}
