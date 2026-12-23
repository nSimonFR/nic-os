{
  lib,
  python3Packages,
  runCommandLocal,
  runtimeShell,
}:
# nicos-scripts — the shared library + connector entry points for the rpi5
# Python scripts (hosts/rpi5/scripts/lib/).
#
# Why a package at all: the old wiring was
# `${pkgs.python3}/bin/python3 ${./scripts/steam-to-ryot.py}`, which puts a bare
# file in the store with no importable sibling — so a shared helper module was
# impossible (hence nine copies of `log()`), and nothing could be imported by a
# test either. Building a real Python package gives both: `bin/steam-to-ryot` for
# the systemd units, and `import nicos_scripts` for pytest.
#
# Stdlib only, on purpose (see pyproject.toml). If a script ever needs a real
# dependency, add it to `dependencies` there AND to `dependencies` here — the
# build will not resolve anything from PyPI.
#
# The tests run in checkPhase, so building this derivation IS the test run:
#   nix build .#checks.aarch64-linux.nicos-scripts   (or x86_64-linux on beast)
# Pure Python, so it builds on either platform — the checks do not need the Pi.
let
  root = ../../hosts/rpi5/scripts/lib;

  # One entry point with only the files it imports, for units whose restart is costly.
  # Any edit to any script changes nicos-scripts' store path, so everything running from
  # it restarts on deploy; and Aperture's MCP revision (agents/aperture-sync.nix) saw new
  # MCP servers each time and woke every sleeping app (77 memory stalls on 2026-12-22).
  # `files` are paths under nicos_scripts/; the build imports the module, so a missing
  # one fails there (a lazy import does not: name its package in `deps`).
  slim =
    {
      name,
      module,
      function ? "main",
      files,
      deps ? _: [ ],
    }:
    let
      src = lib.fileset.toSource {
        inherit root;
        fileset = lib.fileset.unions (
          map (f: root + "/nicos_scripts/${f}") (
            [
              "__init__.py"
              "httpjson.py"
              "logs.py"
              "secrets.py"
            ]
            ++ files
          )
        );
      };
      python = python3Packages.python.withPackages deps;
      run = "import sys; from nicos_scripts.${module} import ${function} as main; sys.exit(main())";
    in
    runCommandLocal name { meta.mainProgram = name; } ''
      PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=${src} ${python.interpreter} -c \
        'from nicos_scripts.${module} import ${function}'
      mkdir -p $out/bin
      cat > $out/bin/${name} <<'EOS'
      #!${runtimeShell}
      export PYTHONPATH=${src}
      exec ${python.interpreter} -c '${run}' "$@"
      EOS
      chmod +x $out/bin/${name}
    '';
in
python3Packages.buildPythonPackage {
  pname = "nicos-scripts";
  version = "0.1.0";
  pyproject = true;

  src = lib.cleanSourceWith {
    src = root;
    # Keep the store path stable no matter what a local `pytest` run left behind.
    filter = path: _type: !(lib.hasInfix "__pycache__" path || lib.hasInfix ".pytest_cache" path);
  };

  build-system = [ python3Packages.setuptools ];

  # Declared in pyproject.toml too. connectors.arkose speaks DDP over a
  # websocket, imported lazily so the module stays importable without it.
  # vaultwarden.ea_bridge needs cryptography for the Bitwarden key wrap.
  dependencies = [
    python3Packages.websocket-client
    python3Packages.cryptography
    python3Packages.staticmap
    python3Packages.pillow
    python3Packages.icalendar
    python3Packages.recurring-ical-events
    python3Packages.beautifulsoup4
  ];

  nativeCheckInputs = [ python3Packages.pytestCheckHook ];

  # Every entry point, imported in the sandbox. This is the guard against the class
  # of bug that made these files unloadable off-host in the first place: an
  # `os.environ[...]`, a `sqlite3.connect()` or a secret read at module level fails
  # right here instead of at 05:20 on a timer.
  pythonImportsCheck = [
    "nicos_scripts"
    "nicos_scripts.connectors.steam"
    "nicos_scripts.connectors.spotify"
    "nicos_scripts.connectors.moxfield"
    "nicos_scripts.connectors.travel_cal"
    "nicos_scripts.connectors.ics_mirror"
    "nicos_scripts.connectors.wealthfolio"
    "nicos_scripts.connectors.arkose"
    "nicos_scripts.connectors.freereps_dawarich"
    "nicos_scripts.connectors.journal_daily"
    "nicos_scripts.connectors.journal_sources"
    "nicos_scripts.connectors.immich_dawarich"
    "nicos_scripts.homepage.stats"
    "nicos_scripts.claude.notify_aggregator"
    "nicos_scripts.claude.window_anchor"
    "nicos_scripts.claude.settle_retro"
    "nicos_scripts.immich.adopt"
    "nicos_scripts.paperless.proton_poll"
    "nicos_scripts.paperless.setup"
    "nicos_scripts.paperless.woob_bills"
    "nicos_scripts.paperless.cesu_bills"
    "nicos_scripts.paperless.navigo_bills"
    "nicos_scripts.paperless.sumeria_bills"
    "nicos_scripts.paperless.primeo_bills"
    "nicos_scripts.paperless.kereis_bills"
    "nicos_scripts.paperless.sfr_bills"
    "nicos_scripts.paperless.generali_bills"
    "nicos_scripts.paperless.sogessur_bills"
    "nicos_scripts.paperless.openai_bills"
    "nicos_scripts.paperless.mail_otp"
    "nicos_scripts.hermes.calendar_digest"
    "nicos_scripts.hermes.zen_watch"
    "nicos_scripts.hermes.mcp_token_check"
    "nicos_scripts.hermes.gate_models"
    "nicos_scripts.llm.aperture_sync"
    "nicos_scripts.trains.mcp"
    "nicos_scripts.messaging.mcp"
    "nicos_scripts.mitm.openrouter"
    "nicos_scripts.mitm.arkose"
    "nicos_scripts.vaultwarden.ea_bridge"
    "nicos_scripts.vaultwarden.agents"
    "nicos_scripts.onecli.bootstrap"
    "nicos_scripts.monitoring.psi_oom"
    "nicos_scripts.monitoring.mem_reclaim"
  ];

  passthru = { inherit slim; };

  meta = {
    description = "Shared library + connector entry points for the nic-os rpi5 scripts";
    license = lib.licenses.mit;
    platforms = lib.platforms.all;
  };
}
