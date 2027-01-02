# Portal fetchers: one unit per portal, each run downloads the documents not yet
# filed and uploads them to Paperless. A new portal is one entry in `fetchers`
# plus its nicos_scripts/paperless module.
{
  config,
  lib,
  pkgs,
  inputs,
  username,
  ...
}:
let
  nicos = pkgs.nicos-scripts;
  secret = name: config.age.secrets.${name}.path;

  # woob core from nixpkgs, its site modules from the woob-src input (master).
  # schwifty: a bank module imports it. No python-jose (nixpkgs marks it
  # insecure), so the modules that need it can't load. cryptography: the
  # Vaultwarden org key (RSA) that opens the portal logins.
  # Site modules with local fixes (woob-patches/, see each patch's header).
  woobModules = "${
    pkgs.applyPatches {
      name = "woob-modules";
      src = inputs.woob-src;
      patches = [ ./woob-patches/franceconnect-impots-otp.patch ];
    }
  }/modules";

  woobPython = pkgs.python3.withPackages (ps: [
    ps.woob
    ps.schwifty
    ps.cryptography
    ps.websocket-client # ameli_sync drives ameli-cli's Chromium code step
  ]);

  # Ameli's monthly statements: its login rejects plain HTTP and headless
  # browsers (WAF), so woob can't log in. ameli-cli drives a real Chromium,
  # here on a virtual X display. See nicos_scripts/paperless/ameli_sync.py.
  ameli-cli = pkgs.python3Packages.buildPythonApplication {
    pname = "ameli-cli";
    version = "0.1.0-unstable-2026-10-01";
    pyproject = true;
    src = pkgs.fetchFromGitHub {
      owner = "cbenz";
      repo = "ameli-cli";
      # renovate: datasource=git-refs depName=https://github.com/cbenz/ameli-cli branch=main
      rev = "cb4afbcd6fdecebfd0932c228a2ffdbc7df464e0";
      hash = "sha256-yk7sLETWEMa6CvKyloGfDdJJLaZTfNuRH0H1MRGHyb4=";
    };
    # Pinned below the uv_build nixpkgs ships; the build is plain.
    postPatch = ''
      substituteInPlace pyproject.toml --replace-fail '"uv_build>=0.12.5,<0.13.0"' '"uv_build"'
    '';
    build-system = [ pkgs.python3Packages.uv-build ];
    dependencies = with pkgs.python3Packages; [
      playwright
      pydantic
      requests
    ];
  };

  # Amazon invoices: woob's amazon module can't follow amazon.fr's two-page
  # sign-in; amazon-orders can (see nicos_scripts/paperless/amazon_bills.py).
  amazon-auth = pkgs.python3Packages.buildPythonPackage rec {
    pname = "amazon-auth";
    # renovate: datasource=pypi depName=amazon-auth
    version = "1.1.5";
    format = "wheel";
    src = pkgs.python3Packages.fetchPypi {
      pname = "amazon_auth";
      inherit version format;
      dist = "py3";
      python = "py3";
      hash = "sha256-Gjq+JmphtVzg//eXvh/GPGxlp6vsHIvNmQaGJXVI+Gk=";
    };
    dependencies = with pkgs.python3Packages; [
      beautifulsoup4
      click
      pillow
      playwright
      pyotp
      pyyaml
      requests
    ];
    pythonImportsCheck = [ "amazonauth" ];
  };
  amazon-orders = pkgs.python3Packages.buildPythonPackage rec {
    pname = "amazon-orders";
    # renovate: datasource=pypi depName=amazon-orders
    version = "6.0.5";
    format = "wheel";
    src = pkgs.python3Packages.fetchPypi {
      pname = "amazon_orders";
      inherit version format;
      dist = "py3";
      python = "py3";
      hash = "sha256-TYDpdph+vzHyxeWDMBS4ajj7wnnFYwmCIUQxHU0nG9w=";
    };
    dependencies = with pkgs.python3Packages; [
      amazon-auth
      beautifulsoup4
      click
      pillow
      pyotp
      python-dateutil
      pyyaml
      requests
    ];
    pythonImportsCheck = [ "amazonorders" ];
  };
  # cryptography: the Vaultwarden org key that opens the login.
  amazonPython = pkgs.python3.withPackages (ps: [
    amazon-orders
    ps.cryptography
  ]);

  xvfb = size: "${pkgs.xvfb-run}/bin/xvfb-run -a -s '-screen 0 ${size}x24'";
  chromium = "${pkgs.chromium}/bin/chromium";
  # A real Chromium on a virtual display: these sites block headless ones.
  browser = "${xvfb "1366x900"} ${chromium}";

  # The last run's log of each fetcher, for agents checking a run (nsimon
  # cannot read the system journal). Portal names and errors only.
  reportDir = "/var/lib/paperless-woob-report";
  writeReport =
    file:
    pkgs.writeShellScript "paperless-fetch-report" ''
      ${pkgs.systemd}/bin/journalctl _SYSTEMD_INVOCATION_ID="$INVOCATION_ID" -o short-iso --no-pager \
        > ${file}.tmp
      echo "result: $SERVICE_RESULT exit: $EXIT_STATUS" >> ${file}.tmp
      chown ${username} ${file}.tmp
      chmod 0600 ${file}.tmp
      mv ${file}.tmp ${file}
    '';

  # Memory pressure fails the start (then the retry) instead of skipping the
  # month as ConditionMemoryPressure would.
  pressureGate = pkgs.writeShellScript "paperless-fetch-pressure" ''
    read -r _ _ avg60 _ < /proc/pressure/memory
    avg60=''${avg60#avg60=}
    if [ "''${avg60%%.*}" -ge 10 ]; then
      echo "memory pressure ''${avg60}% (avg60): retrying later"
      exit 1
    fi
  '';

  # The paperless-<name> unit of a fetcher.
  #   python   run `nicos_scripts.paperless.<module>` with this Python instead of
  #            the paperless-<name> script (for portal libraries)
  #   mail     mailbox (proton or gmail) where the portal's login codes arrive
  #   vault    read the portal login from the Vaultwarden Agents org
  #   asRoot   no DynamicUser: secrets are read from agenix directly
  mkFetcher =
    name:
    {
      description,
      environment,
      python ? null,
      module ? "${name}_bills",
      state ? name,
      report ? name,
      mail ? null,
      vault ? true,
      asRoot ? false,
      home ? false,
      timeout ? "25min",
      path ? [ ],
      serviceConfig ? { },
      monthly ? null,
      quarterly ? null,
    }:
    let
      stateDir = "/var/lib/paperless-${state}";
      # Chromium keeps its sandbox: no root, so secrets come as credentials.
      credentials = {
        paperless = secret "paperless-admin-password";
      }
      // lib.optionalAttrs vault { vault = secret "vaultwarden-agent-password"; }
      // lib.optionalAttrs (mail == "proton") { proton = secret "protonmail-bridge-password"; }
      // lib.optionalAttrs (mail == "gmail") { gmail = secret "gmail-app-password"; };
      credential = n: if asRoot then credentials.${n} else "%d/${n}";
      plus = lib.optionalString (!asRoot) "+";
      scheduled = monthly != null || quarterly != null;
    in
    {
      inherit description path;
      after = [
        "paperless-proxy.socket"
        "network-online.target"
      ]
      ++ lib.optional vault "vaultwarden-proxy.socket"
      ++ lib.optional (mail == "proton") "hydroxide.service";
      wants = [ "network-online.target" ];
      # Two starts in 12 h: the run and its retry; a third is refused (failed).
      # A hand re-run after that needs `systemctl reset-failed` first.
      unitConfig = lib.mkIf scheduled {
        StartLimitIntervalSec = "12h";
        StartLimitBurst = 2;
      };
      environment = {
        PAPERLESS_URL = "http://127.0.0.1:8220";
        PAPERLESS_USER = "nsimon";
        PAPERLESS_PASSWORD_FILE = credential "paperless";
      }
      // lib.optionalAttrs vault {
        "PAPERLESS_${lib.toUpper state}_STATE_DIR" = stateDir;
        VAULT_URL = "http://127.0.0.1:8222/vaultwarden";
        VAULT_AGENT_EMAIL = "${username}+agents@pm.me";
        VAULT_AGENT_PASSWORD_FILE = credential "vault";
      }
      // lib.optionalAttrs (mail != null) {
        "${lib.toUpper mail}_PASS_FILE" = credential mail;
      }
      // lib.optionalAttrs (python != null) {
        PYTHONPATH = "${nicos}/${pkgs.python3.sitePackages}";
      }
      // lib.optionalAttrs home { HOME = stateDir; }
      // environment;
      serviceConfig = {
        Type = "oneshot";
        StateDirectory = "paperless-${state}";
        StateDirectoryMode = "0700";
        # Fails the start under memory pressure; the retry comes 30 min later.
        ExecStartPre = "${pressureGate}";
        ExecStart =
          if python == null then
            "${nicos}/bin/paperless-${name}"
          else
            "${python}/bin/python -m nicos_scripts.paperless.${module}";
        # Uploads queue OCR: keep the stack awake until it is done.
        ExecStartPost = "${plus}${pkgs.systemd}/bin/systemctl start --no-block paperless-drain.service";
        TimeoutStartSec = timeout;
        # Runs on success and failure, after the main process.
        ExecStopPost = "${plus}${writeReport "${reportDir}/${report}.log"}";
      }
      // lib.optionalAttrs scheduled {
        Restart = "on-failure";
        RestartSec = "30min";
      }
      // (
        if asRoot then
          { User = "root"; }
        else
          {
            DynamicUser = true;
            LoadCredential = map (n: "${n}:${credentials.${n}}") (
              [ "paperless" ] ++ lib.optional vault "vault" ++ lib.optional (mail != null) mail
            );
          }
      )
      // serviceConfig;
    };

  # `monthly` / `quarterly` is the day of the run, at 01:00: one browser at a
  # time. A failed run is retried once 30 min later; with 25-min timeouts both
  # are over by ~02:20, clear of the 03:00 backups. The retry's failure leaves
  # the unit failed (the alert).
  fetchers = {
    # woob backends (one per portal, see woob_bills.py) live in agenix. With none
    # it is a no-op. Cookies and 2FA trust persist in the state dir.
    woob = {
      description = "Fetch portal bills with woob into Paperless";
      monthly = 2;
      python = woobPython;
      asRoot = true;
      report = "last";
      environment = {
        PAPERLESS_WOOB_FILE = secret "paperless-woob";
        PAPERLESS_WOOB_MODULES = woobModules;
        # Mailed login codes (impots.gouv), read from the Proton bridge.
        WOOB_OTP_CMD = "${woobPython}/bin/python -m nicos_scripts.paperless.mail_otp";
      };
    };

    # The Chromium profile is a trusted device for ~6 months; when Ameli mails a
    # code, ameli_sync.py reads it from Proton (ameli-cli waits 10 min for it).
    ameli = {
      description = "Fetch Ameli statements with ameli-cli into Paperless";
      monthly = 3;
      python = woobPython;
      module = "ameli_sync";
      mail = "proton";
      home = true;
      path = [ pkgs.chromium ]; # ameli-cli looks it up as `chromium`
      environment = {
        AMELI_CLI = "${xvfb "1280x900"} ${ameli-cli}/bin/ameli-cli";
        AMELI_VAULT_ITEM = "Ameli";
        AMELI_CORRESPONDENT = "Ameli";
        AMELI_DOCUMENT_TYPE = "Assurance maladie";
        # Older statements were imported by hand (2026-12-14).
        AMELI_SINCE = "2026-11-01";
      };
    };

    # Runs import every year until one has succeeded (amazon_bills.py).
    amazon = {
      description = "Fetch Amazon invoices with amazon-orders into Paperless";
      monthly = 4;
      python = amazonPython;
      home = true;
      environment = {
        AMAZON_VAULT_ITEM = "Amazon";
        AMAZON_DOMAIN = "amazon.fr";
        AMAZON_CORRESPONDENT = "Amazon";
        AMAZON_DOCUMENT_TYPE = "Facture";
        AMAZON_BROWSER = chromium;
      };
    };

    # woob's cesu module behind login.urssaf.fr; CESU mails a code at each run.
    cesu = {
      description = "Fetch CESU documents into Paperless";
      monthly = 5;
      python = woobPython;
      mail = "proton";
      home = true;
      environment = {
        PAPERLESS_WOOB_MODULES = woobModules;
        CESU_VAULT_ITEM = "Urssaf - Employeur";
        CESU_CORRESPONDENT = "CESU";
        CESU_DOCUMENT_TYPE = "Document administratif";
        CESU_PAYSLIP_TYPE = "Fiche de paie";
      };
    };

    # The profile is a trusted device for ~6 months, then IDFM mails a code (a
    # first login waits up to 5 min for it).
    navigo = {
      description = "Fetch Navigo attestations and invoices into Paperless";
      monthly = 6;
      mail = "gmail";
      home = true;
      environment = {
        NAVIGO_BROWSER = browser;
        NAVIGO_VAULT_ITEM = "IDF Mobilie / Navigo";
        NAVIGO_CORRESPONDENT = "Île-de-France Mobilités";
        NAVIGO_ATTESTATION_TYPE = "Document administratif";
        NAVIGO_INVOICE_TYPE = "Facture";
        GMAIL_USER = "hemeraude@gmail.com";
      };
    };

    primeo = {
      description = "Fetch Primeo Énergie bills into Paperless";
      monthly = 7;
      environment = {
        PRIMEO_VAULT_ITEM = "Primeo Energie";
        PRIMEO_DOCUMENT_TYPE = "Facture";
        PRIMEO_CONTRACT_TYPE = "Contrat";
        PRIMEO_MANDATE_TYPE = "Document administratif";
      };
    };

    kereis = {
      description = "Fetch Kereis Cardif letters into Paperless";
      monthly = 8;
      environment = {
        KEREIS_VAULT_ITEM = "Cardif";
        KEREIS_DOCUMENT_TYPE = "Assurance emprunteur";
      };
    };

    # The profile keeps "Rester connecté" between runs.
    sfr = {
      description = "Fetch RED by SFR bills into Paperless";
      monthly = 9;
      home = true;
      environment = {
        SFR_VAULT_ITEM = "SFR Red";
        SFR_DOCUMENT_TYPE = "Facture télécom";
        SFR_BROWSER = "${browser} --lang=fr-FR";
      };
    };

    # A few letters a year, and each login also texts a code to the phone; the
    # code is re-sent by mail and read from Proton.
    generali = {
      description = "Fetch Generali life-insurance letters into Paperless";
      quarterly = 10;
      mail = "proton";
      home = true;
      environment = {
        GENERALI_VAULT_ITEM = "Generali / e-vie";
        GENERALI_DOCUMENT_TYPE = "Assurance vie";
        GENERALI_BROWSER = "${browser} --lang=fr-FR";
      };
    };

    # woob's SG login in paperless-woob's state dir, so SG sees the device it
    # already trusts. Root, like paperless-woob.
    sogessur = {
      description = "Fetch Sogessur insurance letters into Paperless";
      monthly = 11;
      python = woobPython;
      asRoot = true;
      state = "woob";
      environment = {
        PAPERLESS_WOOB_MODULES = woobModules;
        SG_VAULT_ITEM = "Société Générale (SG)";
        SOGESSUR_DOCUMENT_TYPE = "Assurance habitation";
      };
    };

    openai = {
      description = "Fetch ChatGPT invoices into Paperless";
      monthly = 17; # ChatGPT bills on the 16th
      home = true;
      environment = {
        OPENAI_VAULT_ITEM = "OpenAI";
        OPENAI_DOCUMENT_TYPE = "Facture";
        OPENAI_BROWSER = "${browser} --lang=en-US";
      };
    };

    # No login: the app's access token, captured by tailnet-mitm when Sumeria is
    # opened over the exit node (~1 h life). That capture starts it (the path
    # unit below). The first run backfills every account, hence the timeout.
    sumeria = {
      description = "Fetch Sumeria account statements into Paperless";
      vault = false;
      timeout = "1h";
      environment = {
        SUMERIA_TOKEN_FILE = config.services.sumeria-mitm.tokenFile;
        SUMERIA_DOCUMENT_TYPE = "Relevé bancaire";
      };
      # The token file's directory belongs to this group.
      serviceConfig.SupplementaryGroups = [ config.services.tailnet-mitm.stateGroup ];
    };
  };

  mkTimer = period: months: name: day: {
    description = "${period} run of paperless-${name}";
    wantedBy = [ "timers.target" ];
    # Not Persistent: every run missed while the Pi was down would start at
    # once at boot. The next run's lookback catches up instead.
    timerConfig.OnCalendar = "*-${months}-${lib.fixedWidthNumber 2 day} 01:00:00";
  };
  timersOf =
    attr: period: months:
    lib.mapAttrs' (
      name: f: lib.nameValuePair "paperless-${name}" (mkTimer period months name f.${attr})
    ) (lib.filterAttrs (_: f: f ? ${attr}) fetchers);
in
{
  systemd.services = lib.mapAttrs' (
    name: f: lib.nameValuePair "paperless-${name}" (mkFetcher name f)
  ) fetchers;

  systemd.timers = timersOf "monthly" "Monthly" "*" // timersOf "quarterly" "Quarterly" "01,04,07,10";

  systemd.paths.paperless-sumeria = {
    description = "Fetch Sumeria statements when a fresh token is captured";
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathModified = config.services.sumeria-mitm.tokenFile;
  };

  # nsimon may start a run by hand (security/agent-access.nix).
  nic.agentUnits = map (n: "paperless-${n}.service") (lib.attrNames fetchers);

  # The fetchers' last-run logs, read by nsimon.
  systemd.tmpfiles.settings."10-paperless-root".${reportDir}.d = {
    user = username;
    group = "users";
    mode = "0700";
  };
}
