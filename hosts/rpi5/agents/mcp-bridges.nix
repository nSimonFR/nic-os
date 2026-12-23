# Stdio-only MCP servers behind mcp-stdio-bridge (nicos-scripts), served as
# Streamable HTTP for Aperture's `mail`, `mtg`, `karakeep`, `nextcloud`, `immich`, `beszel`, `paperless`, `github` and `places` connectors
# (aperture-sync.nix).
# Socket-activated: 0 at rest; the child server starts on the first request.
#
# A bridge with `token = true` requires a bearer token, generated once into
# /var/lib/mcp-tokens/<name> by mcp-tokens.service and handed to Aperture by
# aperture-config-sync.
{
  config,
  pkgs,
  lib,
  inputs,
  tailnetFqdn,
  ...
}:
let
  tokenDir = "/var/lib/mcp-tokens";

  mcpEmailServer = pkgs.callPackage ../../../pkgs/agents/mcp-email-server.nix { };
  mtgMcp = pkgs.callPackage ../../../pkgs/agents/mtg-mcp.nix { };
  karakeepMcp = pkgs.callPackage ../../../pkgs/agents/karakeep-mcp.nix { };
  # Owned by karakeep, written by karakeep-mcp-key.service.
  karakeepKeyFile = "/var/lib/karakeep/mcp-api-key";
  karakeepMcpRun = pkgs.writeShellScript "karakeep-mcp-run" ''
    KARAKEEP_API_KEY=$(< "$CREDENTIALS_DIRECTORY/apikey")
    export KARAKEEP_API_KEY
    exec ${karakeepMcp}/bin/karakeep-mcp
  '';

  nextcloudMcp = pkgs.callPackage ../../../pkgs/agents/nextcloud-mcp.nix { inherit inputs; };
  nextcloudApps = [
    "webdav"
    "sharing"
    "calendar"
    "contacts"
  ];
  # nsimon's app password (shared with homepage and travel-cal-sync); may end in CRLF.
  nextcloudMcpRun = pkgs.writeShellScript "nextcloud-mcp-run" ''
    NEXTCLOUD_PASSWORD=$(tr -d '\r\n' < "$CREDENTIALS_DIRECTORY/password")
    export NEXTCLOUD_PASSWORD
    exec ${nextcloudMcp}/bin/nextcloud-mcp-server "$@"
  '';

  # Proton through hydroxide (loopback) and Gmail. Passwords only inline, so
  # mailSetup fills the @…@ placeholders from credentials into the state dir.
  mailConfig =
    let
      endpoint = host: port: tls: password: {
        inherit host port password;
        use_ssl = tls;
        start_ssl = false;
        verify_ssl = tls;
      };
      account =
        name: address: imap: smtp: extra:
        {
          account_name = name;
          email_address = address;
          full_name = "Nicolas Simon"; # required by the TOML schema
          # Both providers file sent mail themselves; an IMAP append would duplicate it.
          save_to_sent = false;
          incoming = imap // {
            user_name = address;
          };
          outgoing = smtp // {
            user_name = address;
          };
        }
        // extra;
    in
    (pkgs.formats.toml { }).generate "mail-mcp.toml" {
      credential_storage = "plaintext";
      # Sending is granted here, gated in Hermes (mcp_servers.aperture-send) and for
      # ChatGPT and Claude Code (aperture-codemode's approvals), hidden from the others.
      allowed_recipients = [ "*" ];
      allowed_mutations = [
        "draft"
        "organize"
        "send"
      ];
      emails = [
        (account "proton" "nsimon@protonmail.com" (endpoint "127.0.0.1" 1143 false "@PROTON_PASSWORD@")
          (endpoint "127.0.0.1" 1025 false "@PROTON_PASSWORD@")
          {
            description = "Personal mail (nsimon@protonmail.com, @pm.me) via the hydroxide bridge";
            # No allowed_from_addresses: Proton refuses to send as @pm.me (SMTP DATA rejected).
          }
        )
        (account "gmail" "hemeraude@gmail.com" (endpoint "imap.gmail.com" 993 true "@GMAIL_PASSWORD@") (
          endpoint
            "smtp.gmail.com"
            465
            true
            "@GMAIL_PASSWORD@"
        ) { description = "Personal Gmail (hemeraude@gmail.com)"; })
      ];
    };

  # A missing password leaves that account failing its login, not the unit.
  mailSetup = pkgs.writeShellApplication {
    name = "mail-mcp-setup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.replace-secret
    ];
    text = ''
      cfg="$STATE_DIRECTORY/config.toml"
      install -m 0600 ${mailConfig} "$cfg"
      replace-secret @PROTON_PASSWORD@ "$CREDENTIALS_DIRECTORY/proton" "$cfg" || true
      replace-secret @GMAIL_PASSWORD@ "$CREDENTIALS_DIRECTORY/gmail" "$cfg" || true
    '';
  };

  paperlessMcp = pkgs.callPackage ../../../pkgs/agents/paperless-mcp.nix { };
  # /api/token/ returns Nico's API token, creating it on first use: no token to store.
  paperlessMcpRun = pkgs.writeShellScript "paperless-mcp-run" ''
    PAPERLESS_API_KEY=$(tr -d '\r\n' < "$CREDENTIALS_DIRECTORY/password" |
      ${pkgs.curl}/bin/curl -sf -m 240 --data-urlencode username=nsimon --data-urlencode password@- \
        "$PAPERLESS_URL/api/token/" | ${pkgs.jq}/bin/jq -er .token)
    export PAPERLESS_API_KEY
    exec ${paperlessMcp}/bin/paperless-mcp
  '';

  beszelMcp = pkgs.callPackage ../../../pkgs/agents/beszel-mcp.nix { };

  # nSimonFR-ai's token, so what agents do on GitHub stays authored by the bot.
  githubMcpRun = pkgs.writeShellScript "github-mcp-run" ''
    GITHUB_PERSONAL_ACCESS_TOKEN=$(tr -d '\r\n' < "$CREDENTIALS_DIRECTORY/ghtoken")
    export GITHUB_PERSONAL_ACCESS_TOKEN
    exec ${pkgs.github-mcp-server}/bin/github-mcp-server stdio --toolsets pull_requests,issues,actions,notifications,repos
  '';
  # The gh needs of the pr, github and digest skills. Held out on purpose:
  # merge_pull_request and pull_request_review_write (approving is Nico's), file and
  # branch writes, gists, security alerts, projects.
  githubTools = [
    "get_me"
    "list_pull_requests"
    "search_pull_requests"
    "pull_request_read"
    "create_pull_request"
    "update_pull_request"
    "update_pull_request_branch"
    "add_reply_to_pull_request_comment"
    "resolve_review_thread"
    "issue_read"
    "list_issues"
    "search_issues"
    "issue_write"
    "add_issue_comment"
    "get_file_contents"
    "list_commits"
    "get_commit"
    "list_releases"
    "get_latest_release"
    "get_release_by_tag"
    "actions_list"
    "actions_get"
    "get_job_logs"
    "actions_run_trigger"
    "list_notifications"
    "get_notification_details"
    "dismiss_notification"
  ];

  googleMapsMcp = pkgs.callPackage ../../../pkgs/agents/google-maps-mcp.nix { };
  # Google's key is brokered by OneCLI for the agents; this unit gets it by
  # itself: a root pre-start copies just that line out of the brokered env file.
  placesKeyPrep = pkgs.writeShellScript "places-mcp-key" ''
    umask 077
    ${pkgs.gnused}/bin/sed -n 's/^\(export \)\{0,1\}GOOGLE_PLACES_API_KEY=//p' "$CREDENTIALS_DIRECTORY/env" \
      | ${pkgs.coreutils}/bin/tr -d '\r\n' > "$RUNTIME_DIRECTORY/key"
    ${pkgs.coreutils}/bin/chown --reference="$RUNTIME_DIRECTORY" "$RUNTIME_DIRECTORY/key"
  '';
  placesMcpRun = pkgs.writeShellScript "places-mcp-run" ''
    GOOGLE_MAPS_API_KEY=$(< "$RUNTIME_DIRECTORY/key")
    export GOOGLE_MAPS_API_KEY
    exec ${googleMapsMcp}/bin/mcp-google-map --stdio
  '';

  immichMcp = pkgs.callPackage ../../../pkgs/agents/immich-mcp.nix { inherit inputs; };
  # mcp4immich gives Immich 10 s per startup check; a cold Immich takes longer
  # behind its socket-activate proxy, which allows 60 s.
  immichMcpRun = pkgs.writeShellScript "immich-mcp-run" ''
    IMMICH_API_KEY=$(tr -d '\r\n' < "$CREDENTIALS_DIRECTORY/apikey")
    export IMMICH_API_KEY
    # 60 s of wall clock, well under the bridge's 300 s call timeout; on failure
    # exit, so the next request retries the start.
    SECONDS=0
    until ${pkgs.curl}/bin/curl -sf -m 5 "$IMMICH_BASE_URL/api/server/ping" >/dev/null; do
      if [ "$SECONDS" -ge 60 ]; then
        echo "immich-mcp-run: Immich not ready after 60 s" >&2
        exit 1
      fi
      sleep 1
    done
    exec ${immichMcp}/bin/immich-mcp
  '';
  # 14 of its 117 read-only tools: search, albums, people, memories. No smart
  # search (its CLIP model runs on beast, frozen). Enforced here, so a client
  # holding the bridge token directly gets nothing more than Aperture serves.
  immichTools = map (op: "immich_${op}") [
    "searchassets"
    "searchrandom"
    "searchperson"
    "searchplaces"
    "getsearchsuggestions"
    "getassetsbycity"
    "getassetinfo"
    "getallalbums"
    "getalbuminfo"
    "getallpeople"
    "getperson"
    "searchmemories"
    "getmemory"
    "getalltags"
  ];

  bridges = {
    # Read-only by the include list. Nico's own token: documents with an owner
    # are invisible to any other user.
    paperless = {
      description = "Paperless MCP (baruchiro/paperless-mcp)";
      internalPort = 13374;
      proxyPort = 8490;
      publicPort = 4140;
      order = 187;
      token = true;
      units = [ ];
      command = [ "${paperlessMcpRun}" ];
      exclude = [ ];
      include = [
        "list_documents"
        "query_documents"
        "get_document"
        "get_document_content"
        "download_document"
        "list_document_notes"
        "list_tags"
        "list_correspondents"
        "get_correspondent"
        "list_document_types"
        "get_document_type"
        "list_storage_paths"
        "list_custom_fields"
        "get_custom_field"
      ];
      # Its socket-activate proxy (knowledge/paperless.nix): a call wakes it.
      environment.PAPERLESS_URL = "http://127.0.0.1:8220";
      serviceConfig.LoadCredential = [
        "password:${config.age.secrets.paperless-admin-password.path}"
      ];
      backup = [ "none" ];
      backupNote = "stateless — the documents live in Paperless";
    };
    mail = {
      description = "Mail MCP (mcp-email-server)";
      internalPort = 13363;
      proxyPort = 8410;
      publicPort = 4050;
      order = 178;
      token = true;
      units = [ ];
      command = [
        "${mcpEmailServer}/bin/mcp-email-server"
        "stdio"
      ];
      # Raw IMAP/SMTP, deletion and writing attachments to disk.
      exclude = [
        "email_command"
        "delete_emails"
        "download_attachment"
      ];
      environment = {
        MCP_EMAIL_SERVER_CONFIG_PATH = "/var/lib/mail-mcp/config.toml";
        HOME = "/var/lib/mail-mcp";
      };
      serviceConfig = {
        StateDirectory = "mail-mcp";
        StateDirectoryMode = "0700";
        ExecStartPre = "${mailSetup}/bin/mail-mcp-setup";
        LoadCredential = [
          "proton:/run/agenix/protonmail-bridge-password"
          "gmail:/run/agenix/gmail-app-password"
        ];
      };
      backup = [ "none" ];
      backupNote = "mail stays on Proton and Gmail; the state dir is a cache";
    };
    # Public Magic: The Gathering data: no token.
    mtg = {
      description = "MTG MCP (mtg-mcp)";
      internalPort = 13365;
      proxyPort = 8430;
      publicPort = 4070;
      order = 179;
      token = false;
      units = [ ];
      command = [ "${mtgMcp}/bin/mtg-mcp" ];
      exclude = [ ];
      environment = { };
      # It writes mtg-commander-server.log to its cwd and exits if it cannot.
      serviceConfig = {
        RuntimeDirectory = "mtg-mcp";
        WorkingDirectory = "/run/mtg-mcp";
      };
      backup = [ "none" ];
      backupNote = "stateless — Scryfall, EDHREC, Moxfield and Archidekt live";
    };
    karakeep = {
      description = "Karakeep MCP (apps/mcp)";
      internalPort = 13366;
      proxyPort = 8440;
      publicPort = 4080;
      order = 181;
      token = true;
      units = [ "karakeep-mcp-key.service" ];
      command = [ "${karakeepMcpRun}" ];
      exclude = [
        "delete-bookmark"
        "delete-highlight"
        "delete-list"
        "delete-tag"
      ];
      # karakeep's socket-activate proxy (karakeep.nix): a call wakes it.
      environment.KARAKEEP_API_ADDR = "http://127.0.0.1:8210";
      serviceConfig.LoadCredential = [ "apikey:${karakeepKeyFile}" ];
      backup = [ "none" ];
      backupNote = "stateless — the bookmarks live in Karakeep";
    };
    nextcloud = {
      description = "Nextcloud MCP (nextcloud-mcp-server)";
      internalPort = 13367;
      proxyPort = 8450;
      publicPort = 4090;
      order = 182;
      token = true;
      units = [ ];
      # Only the apps this instance runs; the others' tools would only fail.
      command = [
        "${nextcloudMcpRun}"
        "run"
        "--transport"
        "stdio"
      ]
      ++ lib.concatMap (a: [
        "--enable-app"
        a
      ]) nextcloudApps;
      # Tags, versions, trash, comments and favorites: unused, ~20 KB of schemas
      # in every client's context.
      exclude = [
        "nc_webdav_tag_file"
        "nc_webdav_untag_file"
        "nc_webdav_get_file_tags"
        "nc_webdav_find_by_tag_name"
        "nc_webdav_list_tags"
        "nc_webdav_list_versions"
        "nc_webdav_restore_version"
        "nc_webdav_list_trash"
        "nc_webdav_restore_from_trash"
        "nc_webdav_create_comment"
        "nc_webdav_list_comments"
        "nc_webdav_list_favorites"
      ];
      # create_event itself stays a send tool (aperture-send-tools.nix): invites go
      # out as Nico. This copy writes only to PERSO and has no way to name an
      # attendee, a recurrence or an email alarm.
      aliases = [
        {
          name = "nc_calendar_add_personal_event";
          tool = "nc_calendar_create_event";
          description = "Add an event to Nico's own PERSO calendar. Invites nobody: no attendees, no recurrence, popup reminder only. Anything else needs nc_calendar_create_event, which asks for his approval.";
          keep = [
            "title"
            "start_datetime"
            "end_datetime"
            "all_day"
            "description"
            "location"
            "reminder_minutes"
            "timezone"
          ];
          pin = {
            calendar_name = "personal";
            attendees = "";
            reminder_email = false;
          };
        }
      ];
      environment = {
        NEXTCLOUD_HOST = "https://${tailnetFqdn}/nextcloud";
        NEXTCLOUD_USERNAME = "nsimon";
        HOME = "/run/nextcloud-mcp";
      };
      serviceConfig = {
        RuntimeDirectory = "nextcloud-mcp";
        WorkingDirectory = "/run/nextcloud-mcp";
        LoadCredential = [ "password:/run/agenix/nextcloud-homepage-password" ];
      };
      backup = [ "none" ];
      backupNote = "stateless — the files, calendars and contacts live in Nextcloud";
    };
    # Read-only: IMMICH_PROFILE refuses every write, whatever the key may do.
    immich = {
      description = "Immich MCP (mcp4immich)";
      internalPort = 13368;
      proxyPort = 8460;
      publicPort = 4100;
      order = 183;
      token = true;
      units = [ ];
      command = [ "${immichMcpRun}" ];
      exclude = [ ];
      include = immichTools;
      environment = {
        # Immich's socket-activate proxy: a call wakes it.
        IMMICH_BASE_URL = "http://127.0.0.1:2283";
        IMMICH_ALLOW_HTTP = "1";
        IMMICH_PROFILE = "read_only";
        # Immich has no external domain set, so its web_url links would fall back
        # to the loopback base URL.
        IMMICH_EXTERNAL_DOMAIN = config.nic.services.immich.public.publicUrl;
        # Its write probe POSTs to /api/assets at startup; read_only never writes anyway.
        IMMICH_WRITE_PROBE_METHOD = "GET";
        IMMICH_WRITE_PROBE_PATH = "/api/server/ping";
        MCP4IMMICH_SPEC_CACHE = "/var/cache/immich-mcp";
        MCP_TRANSPORT = "stdio";
      };
      serviceConfig = {
        CacheDirectory = "immich-mcp";
        LoadCredential = [ "apikey:/run/agenix/immich-api-key" ];
      };
      backup = [ "none" ];
      backupNote = "stateless — the photos live in Immich";
    };
    # Read-only tools. The hub's own superuser, whose password is already in
    # platform/monitoring.nix; the hub is loopback-only.
    beszel = {
      description = "Beszel MCP (maxbth/beszel-mcp)";
      internalPort = 13369;
      proxyPort = 8470;
      publicPort = 4110;
      order = 184;
      token = true;
      units = [ "beszel-hub.service" ];
      command = [
        "${beszelMcp}/bin/beszel-mcp"
        "--stdio"
      ];
      exclude = [ ];
      environment = {
        BESZEL_URL = "http://127.0.0.1:8090";
        BESZEL_EMAIL = "homepage@nic-os.local";
        BESZEL_PASSWORD = "homepage-widget-pass";
        BESZEL_SUPERUSER = "true";
        HOME = "/run/beszel-mcp";
      };
      serviceConfig = {
        RuntimeDirectory = "beszel-mcp";
        WorkingDirectory = "/run/beszel-mcp";
      };
      backup = [ "none" ];
      backupNote = "stateless — the metrics live in the Beszel hub";
    };
    # Everything the gh skills do, as the bot. Merging and approving stay out.
    github = {
      description = "GitHub MCP (github-mcp-server)";
      internalPort = 13375;
      proxyPort = 8520;
      publicPort = 4150;
      order = 186;
      token = true;
      units = [ ];
      command = [ "${githubMcpRun}" ];
      exclude = [ ];
      include = githubTools;
      environment.HOME = "/run/github-mcp";
      serviceConfig = {
        RuntimeDirectory = "github-mcp";
        LoadCredential = [ "ghtoken:/run/agenix/github-ai-token" ];
      };
      backup = [ "none" ];
      backupNote = "stateless — the repositories live on GitHub";
    };
    # Google Maps Platform. Billed per call, so only the tools the goplaces and maps skills
    # use, and only those whose API is enabled on the key: Places API (New). Geocoding,
    # Directions, Distance Matrix and Time Zone answer "API key invalid or required API not
    # enabled" (checked 2026-12-15), so maps_geocode, maps_reverse_geocode, maps_directions,
    # maps_distance_matrix and maps_timezone stay out until those APIs are turned on.
    places = {
      description = "Google Maps MCP (cablate/mcp-google-map)";
      internalPort = 13373;
      proxyPort = 8500;
      publicPort = 4160;
      order = 189;
      token = true;
      units = [ ];
      command = [ "${placesMcpRun}" ];
      exclude = [ ];
      include = [
        "maps_search_places"
        "maps_search_nearby"
        "maps_place_details"
        "maps_explore_area"
      ];
      environment.HOME = "/run/places-mcp";
      serviceConfig = {
        RuntimeDirectory = "places-mcp";
        RuntimeDirectoryMode = "0700";
        LoadCredential = [ "env:/run/agenix/agent-brokered-env" ];
        ExecStartPre = "+${placesKeyPrep}";
      };
      backup = [ "none" ];
      backupNote = "stateless — Google Maps Platform";
    };
  };

  bridge = pkgs.nicos-scripts.slim {
    name = "mcp-stdio-bridge";
    module = "mcpbridge";
    files = [
      "mcpbridge.py"
      "mcpstdio.py"
    ];
  };

  mkBridge =
    name: b:
    let
      unit = "${name}-mcp";
      deps = b.units ++ lib.optional b.token "mcp-tokens.service";
    in
    {
      systemd.services.${unit} = {
        inherit (b) description;
        after = [ "network-online.target" ] ++ deps;
        wants = [ "network-online.target" ];
        requires = deps;
        environment = b.environment // {
          MCP_BRIDGE_HOST = "127.0.0.1";
          MCP_BRIDGE_PORT = toString b.internalPort;
        };
        serviceConfig = lib.mkMerge [
          {
            ExecStart = lib.escapeShellArgs (
              [ (lib.getExe bridge) ]
              ++ lib.concatMap (t: [
                "--exclude"
                t
              ]) b.exclude
              ++ lib.concatMap (t: [
                "--include"
                t
              ]) (b.include or [ ])
              ++ lib.concatMap (a: [
                "--alias"
                (builtins.toJSON a)
              ]) (b.aliases or [ ])
              ++ [ "--" ]
              ++ b.command
            );
            DynamicUser = true;
            Restart = "on-failure";
            RestartSec = "10s";
            NoNewPrivileges = true;
            PrivateTmp = true;
            ProtectSystem = "strict";
            ProtectHome = true;
          }
          (lib.mkIf b.token { LoadCredential = [ "token:${tokenDir}/${name}" ]; })
          b.serviceConfig
        ];
      };

      services.socketActivate.${unit} = {
        enable = true;
        realUnit = "${unit}.service";
        listen = [ "127.0.0.1:${toString b.proxyPort}" ];
        backend = "127.0.0.1:${toString b.internalPort}";
        idleSec = 600;
        readyProbe.url = "http://127.0.0.1:${toString b.internalPort}/health";
      };

      nic.services.${unit} = {
        inherit (b) backup backupNote;
        public = {
          inherit (b) order;
          port = b.publicPort;
          backend = "http://127.0.0.1:${toString b.proxyPort}";
          funnel = false;
          # Tailnet-only; a token-less bridge serves public data only.
          authenticated = b.token;
        };
      };
    };
in
{
  config = lib.mkMerge (
    lib.mapAttrsToList mkBridge bridges
    ++ [
      {
        systemd.services.karakeep-mcp-key = {
          description = "Karakeep API key for its MCP server";
          after = [ "karakeep-init.service" ];
          serviceConfig = {
            # No RemainAfterExit: it re-checks the key before each karakeep-mcp start.
            Type = "oneshot";
            User = "karakeep";
            Group = "karakeep";
            ExecStart = "${pkgs.nicos-scripts}/bin/karakeep-mcp-key";
          };
          environment.KEY_FILE = karakeepKeyFile;
        };

        # One random bearer per token-protected MCP server, kept across boots.
        systemd.services.mcp-tokens = {
          description = "Bearer tokens for the token-protected MCP servers";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            # No RemainAfterExit: it re-runs before each dependent starts, so a
            # name added here gets its token without a manual restart. With it,
            # the unit stayed active across a switch and the new name was never
            # written (nextcloud, 2026-11-17).
            Type = "oneshot";
            StateDirectory = "mcp-tokens";
            StateDirectoryMode = "0700";
            UMask = "0077";
          };
          script = ''
            # messaging is in messaging/messaging-mcp.nix, the rest here.
            for name in mail messaging karakeep nextcloud immich beszel codemode-direct paperless github places ryot; do
              f=${tokenDir}/$name
              [ -s "$f" ] || ${pkgs.openssl}/bin/openssl rand -hex 32 > "$f"
            done
          '';
        };
      }
    ]
  );
}
