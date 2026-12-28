{
  config,
  osConfig,
  lib,
  pkgs,
  inputs,
  telegramChatId,
  apertureUrl,
  tailnetFqdn,
  ...
}:
# Hermes Agent, the rpi5 Telegram agent: an `nsimon` user service reaching tiny-llm-gate
# through Aperture. Python + Node, hundreds of MB resident, hence MemoryMax=2G (headless
# Chromium included).
#
# Config facts, checked against hermes 0.19.0:
#   - A custom OpenAI-compatible endpoint needs `model` as a dict plus a matching entry in
#     `custom_providers`. The documented `providers:` map did not register.
#   - `api_mode = "chat"` avoids the hang on the Ollama-native probe (upstream #26489).
#   - A model with context_length under 64k is rejected at startup.
#   - No failover is configured (see gateModel): a plan-cap 429 takes Hermes offline until the
#     quota resets.
#   - TELEGRAM_ALLOWED_USERS gates DMs and senders, TELEGRAM_GROUP_ALLOWED_CHATS the groups.
#
# ~/.hermes at runtime:
#   config.yaml   generated below, overwritten on restart
#   .env          bot token + allowlist, written 0600 at start
#   skills/       shared/skills + ./skills
#   *.md          persona files from ./documents
#   the rest      SQLite memory and state, owned by Hermes
let
  hermes = pkgs.hermes-messaging;

  # Seeded into ~/.hermes/plugins/; it reads the same ~/.hermes/memory_store.db.
  # numpy (HRR) is absent from `messaging`, so it runs keyword-only, as before.
  holographicPlugin = pkgs.callPackage ../../../../pkgs/agents/hermes-holographic.nix { };

  hermesHome = "/home/nsimon/.hermes";

  # Aperture rather than the gate's loopback :4001, so usage and bodies show on its dashboard.
  # The cost: inference depends on tailscaled. Aperture rejects /v1/embeddings, unused here
  # (`holographic` memory is local SQLite).
  gateBase = "${apertureUrl}/v1";
  # Hermes defaults to GPT-6 Luna through tiny-llm-gate's Codex route.
  gateModel = "gpt-6-luna";

  # `/model` in Telegram switches the session to any id declared here —
  # hermes_cli/model_switch.py `_declared_model_ids` takes this mapping's KEYS
  # as the picker's list. The switch is session-scoped, so a /new or restart
  # returns to gateModel. Cron jobs pin their own model and are unaffected.
  # Only the fallback: hermes-gate-models fills it at start from the gate's
  # catalog (the picker in shared/llm-models.nix, shared with T3 Code).
  gateModels.${gateModel} = 131072;

  # No Anthropic fallback without funding Extra Usage (claude.ai/settings/usage): Anthropic
  # spots third-party clients by request content, and Hermes' system prompt or tool set each
  # trip it with HTTP 400 "Third-party apps now draw from your extra usage" on every account
  # and transport (2026-08-05). Cyrus is unaffected: it runs the real Claude Code SDK.

  # What the repo seeds into ~/.hermes/skills: shared/skills plus Hermes' own, which several
  # cron jobs need. hermes-skill-promote derives its exclusions from this list. The MTG pair
  # stays out of shared/skills, which home/claude.nix gives to every agent.
  skillTree = import ../../../../shared/skill-tree.nix { inherit lib; };
  skillLineages = [
    { source = ../../../../shared/skills; }
    { source = ./skills; }
    {
      source = ../../../../shared/mtg-skills;
      prefix = "mtg";
    }
  ];
  skillsSource = skillTree.tree {
    inherit pkgs;
    name = "hermes-skills";
    lineages = skillLineages;
  };
  documentsSource = ./documents;

  # Workspace scripts the cron jobs shell out to (daily pending digest,
  # weekly events). Runtime state is deliberately NOT tracked and survives
  # restarts because the seed rsync below omits --delete.
  workspaceSource = ./workspace;

  # The `send` seam (shared/notify.nix): one-shot events with no resolved state.
  # Shared by the dawarich recap and the start-time binding check below.
  hermesNotify = (import ../../../../shared/notify.nix { inherit pkgs; }).send {
    tokenFile = "/run/agenix/telegram-bot-token";
    chatId = telegramChatId;
    name = "hermes-telegram-send";
  };

  # Cron bodies (./cron-scripts/*.sh), seeded into ~/.hermes/scripts/ and bound with
  # `hermes cron edit <id> --script <name>.sh --no-agent`: no tokens, so no plan-cap 429.
  #
  # Contract: non-empty stdout is delivered verbatim, empty is a silent run, a non-zero exit is
  # an alert. The interpreter follows the extension, so files must end in `.sh` (anything else
  # runs as Python), and must be real files: the containment check resolves symlinks.
  #
  # They don't source agent-env: the cron path keeps its variables, except known provider keys
  # such as GEMINI_API_KEY (0.19.1). The terminal path strips far more, see
  # `terminal.env_passthrough` below.
  #
  # `--replace-quiet` because no script uses every placeholder; the grep fails the build on a
  # typo'd one.
  cronScriptsDir =
    pkgs.runCommand "hermes-cron-scripts" { nativeBuildInputs = [ pkgs.shellcheck ]; }
      ''
        install -Dm0755 ${./cron-scripts}/*.sh -t "$out"
        substituteInPlace "$out"/*.sh \
          --replace-quiet '@bash@' ${pkgs.bash}/bin/bash \
          --replace-quiet '@python3@' ${pkgs.python3}/bin/python3 \
          --replace-quiet '@bin@' ${pkgs.nicos-scripts}/bin \
          --replace-quiet '@hermesHome@' ${hermesHome} \
          --replace-quiet '@chatId@' '${toString telegramChatId}' \
          --replace-quiet '@tgSend@' ${hermesNotify}
        if grep -Hn '@[A-Za-z0-9_-]\+@' "$out"/*.sh; then
          echo "hermes-cron-scripts: unsubstituted placeholder(s) above" >&2
          exit 1
        fi
        shellcheck "$out"/*.sh
      '';

  apertureSendTools = import ../../../../shared/aperture-send-tools.nix;
  # plugins/send-guard plus the tool list it guards, so the two cannot drift.
  sendGuardPlugin = pkgs.runCommand "hermes-send-guard" { } ''
    cp -r ${./plugins/send-guard} $out
    chmod -R u+w $out
    cp ${pkgs.writeText "send-guard-tools.json" (builtins.toJSON apertureSendTools)} $out/tools.json
  '';

  # Interpreter for the job-offer collector scripts of the digest cron jobs.
  jobScoutPython = pkgs.callPackage ../../../../pkgs/agents/job-scout-python.nix { };

  hermesConfig = {
    # A dict-form `model` with provider=custom is how hermes 0.19 selects a
    # user-defined OpenAI-compatible endpoint (see header note).
    model = {
      provider = "custom";
      base_url = gateBase;
      model = gateModel;
      api_key = "unused";
    };
    agent.reasoning_effort = "medium";
    # v1 dropped the default cap (250); subagents share the ChatGPT plan quota.
    delegation.max_iterations = 250;
    custom_providers = [
      {
        name = "tiny-llm-gate";
        base_url = gateBase;
        model = gateModel;
        api_mode = "chat";
        models = lib.mapAttrs (_: len: { context_length = len; }) gateModels;
        # A dict `models` is only metadata to Hermes: without this it live-probes
        # Aperture's /v1/models and lists all ~100 ids, not the gate's picker.
        discover_models = false;
      }
    ];
    # /model offers only the gate. These are detected from stray credentials
    # (Nous login, CLAUDE_CODE_OAUTH_TOKEN, a Gemini key, GH_TOKEN).
    model_catalog.excluded_providers = [
      "nous"
      "anthropic"
      "gemini"
      "copilot"
      "openai-codex"
    ];

    # Nous Portal "connectors" (connectors__linear__*, …): tools that ask Nico to
    # OAuth into a third-party app through portal.nousresearch.com. None was ever
    # connected, and the model picked them over Aperture (2026-12-02: Trusk Linear,
    # CONNECTION_REQUIRED). Aperture is the one route to his services.
    tools.connectors.enabled = false;

    # Every MCP server but T3, aggregated by Aperture (agents/aperture-sync.nix), behind
    # Code Mode: `search` returns the types of codemode.<connector>_<tool>, `execute`
    # runs code calling them. The full listing was 415 tools / 513 KB of context.
    # Listing the tools wakes the socket-activated ones (cold Sure: 14s to >30s).
    # The Pi's shared server (agents/aperture-codemode.nix), which hides apertureSendTools.
    mcp_servers.aperture = {
      url = "http://${lib.head osConfig.services.socketActivate.aperture-codemode.listen}/mcp?client=hermes";
      connect_timeout = 120;
      # Hermes pings remote MCP servers every 180 s to keep their sessions alive. Code
      # Mode is stateless (no session to keep), and that ping kept its socket-activated
      # unit from ever idling out (30 min). A daily ping keeps the reconnect check.
      keepalive_interval = 86400;
    };
    # The same gateway, holding only apertureSendTools (they act as Nico). Trusted at
    # the server level: plugins/send-guard asks him on Telegram per call (and lets a
    # calendar write with no attendees through; without its tools.json it asks for all).
    # If the plugin itself fails to load these tools run unasked: a "send-guard" line
    # in the gateway log is the check after a deploy.
    mcp_servers.aperture-send = {
      url = "${apertureUrl}/v1/mcp";
      connect_timeout = 120;
      tools.include = apertureSendTools;
    };

    # T3 Code (hosts/rpi5/agents/t3code.nix): launch and follow coding threads.
    # OAuth with no refresh token: the login lasts 30 days, watched by the
    # mcp-token-check cron job. `untrusted` puts every write call (thread launch,
    # send) behind a Telegram approval, whatever approvals.mode says; the access level
    # picked on T3's approval page caps what the launched threads may do.
    mcp_servers.t3 = {
      url = "http://127.0.0.1:3773/mcp";
      auth = "oauth";
      trust = "untrusted";
    };

    # Local shell backend so the agent can shell out to system tools (mirrors
    # picoclaw's restrict_to_workspace=false trust model: safety comes from the
    # Telegram allowlist — nSimon's DM + one group — not workspace isolation).
    terminal = {
      backend = "local";
      cwd = "${hermesHome}/workspace";
      # Hermes' execute_code/terminal sandbox scrubs any env var whose NAME
      # contains a secret substring (KEY/TOKEN/SECRET/PASSWORD/…) before spawning
      # agent subprocesses (code_execution_tool.py `_scrub_child_env`).
      # `env_passthrough` is the opt-in escape hatch, checked before the scrub.
      env_passthrough = [
        "GOOGLE_PLACES_API_KEY"
        "SERPAPI_API_KEY"
      ];
    };

    compression = {
      enabled = true;
      threshold = 0.85;
      # Compact inactive gateway sessions too, so a turn interrupted by a
      # provider rate limit resumes from a fresh summary instead of replaying
      # the complete accumulated prompt.
      idle_compact_after_seconds = 300;
    };

    # "off" skips the whole gate, including a plugin's `approve` (plugins/send-guard).
    # "smart": an auxiliary LLM judges flagged shell commands (benign ones run, no
    # prompt for Nico) while a plugin `approve` always asks him. Declarative because
    # setupScript regenerates ~/.hermes/config.yaml on every gateway restart.
    approvals.mode = "smart";

    # Stream replies progressively by editing a Telegram message as tokens arrive.
    # This is the documented transport for Hermes 0.19.0.
    gateway.streaming = {
      enabled = true;
      transport = "edit";
    };
    # Messaging ignores OneCLI's proxy env (execWrapper): Telegram is the
    # only way to reach Hermes, so it must not depend on the broker being up.
    gateway.trust_env = false;
    # No "gateway shutting down" ping to the home DM on every restart: ~12/day
    # (deploys + earlyoom kills). Interrupted-task pings to the active chat still go out.
    platforms.telegram.gateway_restart_notification = false;
    # Keep messages sent while the gateway was down. The default drops pending
    # updates on every cold boot, and with several earlyoom kills a day a message
    # sent during a restart vanished without trace (no session, no log line).
    # Only allowlisted chats reach the gateway, so replaying them is safe.
    platforms.telegram.extra.drop_pending_on_cold_boot = false;
    # `/` menu order: /door first (plugins/door), then Hermes' own default ranking.
    # Hermes ranks the configured names before its built-ins (priority_mode "prepend").
    platforms.telegram.extra.command_menu.priority = [ "door" ];
    # One conversation per group, shared by its members (default: one per member).
    # Gateway-wide: also applies to the main group shared by nSimon and Alfie.
    group_sessions_per_user = false;
    # One gateway serves every profile (multiplexing). The "candidatures" profile
    # (Alfie's job search, ~/.hermes/profiles/candidatures, deployed from the private
    # job-scout repo) has no bot of its own: routes below send it messages from the
    # shared bot. The route is location-only (no user_id): every message in Alfie's
    # « Alfie Postule ! » group goes to that profile, and its cron jobs (morning
    # digest) may deliver there through the shared bot. "candidatures-nico" is the
    # same setup for nSimon's own job search, in his « Nicolas Postule ! » group.
    gateway.multiplex_profiles = true;
    gateway.profile_routes = [
      {
        name = "candidatures";
        platform = "telegram";
        chat_id = "-1003331502255";
        profile = "candidatures";
      }
      {
        name = "candidatures-nico";
        platform = "telegram";
        chat_id = "-1004397019196";
        profile = "candidatures-nico";
      }
    ];
    # Telegram is a plugin since v0.22. Its import + register() took ~36s on the
    # Pi after a deploy (cold store paths, memory pressure); past the 10s default
    # the gateway drops the adapter and never connects Telegram.
    plugins.load_timeout_seconds = 120;
    # Opt-in allow-list for directory plugins (holographic is `exclusive`, activated
    # by memory.provider, so it is unaffected).
    # door: `/door` auto-open window for the hall intercom — see plugins/door.
    # send-guard: Telegram approval before the tools that act as Nico.
    plugins.enabled = [
      "door"
      "send-guard"
    ];

    # External memory provider. `holographic` is the local, zero-API-key store
    # (SQLite + FTS5 full-text search + fact extraction + consolidation) — a real
    # upgrade over the built-in flat markdown recall, and it needs no cloud key.
    # NOTE: true dense-vector semantic recall would need an embedding endpoint;
    # the gate advertises embedding models but currently routes them to beast
    # (502 when beast is asleep), so holographic runs in its always-available
    # local/FTS5 mode here rather than depending on that intermittent upstream.
    memory.provider = "holographic";
  };

  configFile = pkgs.writeText "hermes-config.yaml" (builtins.toJSON hermesConfig);

  # ExecStartPre: materialise config.yaml + .env + skills/documents into
  # $HERMES_HOME. Runs on every restart, keeping state in sync with the Nix
  # store. The bot token is read from /run/agenix at start time and written into
  # .env (0600) so it never lands in the world-readable Nix store.
  setupScript = pkgs.writeShellScript "hermes-setup" ''
    set -eu
    ${pkgs.coreutils}/bin/mkdir -p ${hermesHome} ${hermesHome}/workspace ${hermesHome}/skills
    ${pkgs.coreutils}/bin/install -m 0600 ${configFile} ${hermesHome}/config.yaml
    # /model list from the gate's catalog; keeps the baked one if the gate is down.
    HERMES_CONFIG=${hermesHome}/config.yaml ${pkgs.nicos-scripts}/bin/hermes-gate-models || true

    # .env — bot token (secret) + allowlists. TELEGRAM_BOT_TOKEN presence
    # auto-enables the Telegram platform. DMs: nSimon only (ALLOWED_USERS is
    # platform-wide). Alfie reaches Hermes only through the allowed groups, by
    # chat id (any member of those groups): the shared group, and the
    # « Alfie Postule ! » group served by the "candidatures" profile, and
    # « Nicolas Postule ! » served by "candidatures-nico" (routes above).
    # Without that second entry the adapter drops her messages as "unauthorized user".
    tg_tok="$(${pkgs.coreutils}/bin/cat /run/agenix/telegram-bot-token)"
    umask 077
    # TELEGRAM_HOME_CHANNEL pins where Hermes delivers cron results + proactive
    # messages (gateway/config.py:1741) — nSimon's DM (chat_id == user id for a
    # private chat). Set declaratively rather than via /sethome, which would be
    # wiped when this setup script regenerates config.yaml on the next restart.
    ${pkgs.coreutils}/bin/cat > ${hermesHome}/.env <<EOF
    TELEGRAM_BOT_TOKEN=$tg_tok
    TELEGRAM_ALLOWED_USERS=${toString telegramChatId}
    TELEGRAM_GROUP_ALLOWED_CHATS=-1003356011841,-1003331502255,-1004397019196
    TELEGRAM_HOME_CHANNEL=${toString telegramChatId}
    TELEGRAM_HOME_CHANNEL_NAME=nSimon
    EOF
    ${pkgs.coreutils}/bin/chmod 0600 ${hermesHome}/.env
    # The retired « messagerie » profile (the DM is back on the default one).
    ${pkgs.coreutils}/bin/rm -rf ${hermesHome}/profiles/messagerie

    # `--checksum` on every seed below is load-bearing, not belt-and-braces. Nix
    # normalises store mtimes to epoch 1, and substituting one store path for
    # another never changes a file's SIZE (store hashes are fixed-length) — so
    # rsync's default quick check (size equal AND mtime equal -> skip) is blind to
    # exactly the change these files see most often. Reproduced: two
    # hermes-cron-scripts generations differing only in the nicos-scripts hash,
    # both 304 bytes, both mtime 1; `rsync -aL` copies neither, leaving the shim
    # pointing at a store path that disappears at the next GC (ENOENT at 10:30).
    # Costs 0.05s across all four here.
    #
    # Skills + persona docs (copy, not symlink, so realpath stays inside HOME).
    # NOTE: deliberately NO --delete here. Hermes writes its own self-authored
    # skills into this same dir (see hermes-skill-promote below); --delete would
    # wipe them on every restart before they can be reviewed. The cost is that a
    # skill removed from the repo lingers in the runtime dir until manually
    # cleaned (Hermes' own `curator prune` archives idle ones anyway).
    ${pkgs.rsync}/bin/rsync -aL --checksum --chmod=Du+rwx,Dgo+rx,Fu+rw,Fgo+r \
      "${skillsSource}/" "${hermesHome}/skills/"
    ${pkgs.rsync}/bin/rsync -aL --checksum --chmod=Du+rwx,Dgo+rx,Fu+rw,Fgo+r \
      "${documentsSource}/" "${hermesHome}/"

    # Skills dropped from the repo (mail, caldav-calendar and linear for their
    # MCPs; four unused ones on 2026-11-18): no --delete above, so removed by
    # name, or hermes-skill-promote would take them for self-authored ones.
    # Bundled ones also go in .curator_suppressed, which Hermes' bundled-skill
    # sync never re-seeds from.
    for dropped in gog protonmail email/himalaya email/email-inbox-triage \
      productivity/google-workspace caldav-calendar linear yuanbao \
      jupyter-live-kernel data-science/jupyter-live-kernel hermes-desktop-plugins \
      motion-graphics; do
      ${pkgs.coreutils}/bin/chmod -R u+w "${hermesHome}/skills/$dropped" 2>/dev/null || true
      ${pkgs.coreutils}/bin/rm -rf "${hermesHome}/skills/$dropped"
    done
    for name in himalaya email-inbox-triage google-workspace jupyter-live-kernel; do
      ${pkgs.gnugrep}/bin/grep -qxF "$name" "${hermesHome}/skills/.curator_suppressed" 2>/dev/null \
        || echo "$name" >>"${hermesHome}/skills/.curator_suppressed"
    done

    # Memory provider plugin: owned wholly by Nix, so --delete is safe here.
    ${pkgs.coreutils}/bin/mkdir -p ${hermesHome}/plugins/holographic
    ${pkgs.rsync}/bin/rsync -aL --checksum --delete --chmod=Du+rwx,Dgo+rx,Fu+rw,Fgo+r \
      "${holographicPlugin}/" "${hermesHome}/plugins/holographic/"

    # The retired candidatures-relay plugin (Alfie's group now has its own profile).
    ${pkgs.coreutils}/bin/rm -rf ${hermesHome}/plugins/candidatures-relay
    ${pkgs.coreutils}/bin/mkdir -p ${hermesHome}/plugins/door
    ${pkgs.rsync}/bin/rsync -aL --checksum --delete --exclude=test_door.py --chmod=Du+rwx,Dgo+rx,Fu+rw,Fgo+r \
      "${./plugins/door}/" "${hermesHome}/plugins/door/"
    ${pkgs.coreutils}/bin/rm -rf ${hermesHome}/plugins/calendar-guard
    ${pkgs.coreutils}/bin/mkdir -p ${hermesHome}/plugins/send-guard
    ${pkgs.rsync}/bin/rsync -aL --checksum --delete --chmod=Du+rwx,Dgo+rx,Fu+rw,Fgo+r \
      "${sendGuardPlugin}/" "${hermesHome}/plugins/send-guard/"

    # Cron workspace scripts (executable). Same NO --delete rule: the workspace
    # also holds live runtime state (kanban.db, sandboxes)
    # that must survive restarts, so only add/refresh the tracked scripts.
    ${pkgs.rsync}/bin/rsync -aL --checksum --chmod=Du+rwx,Dgo+rx,Fu+rwx,Fgo+rx \
      "${workspaceSource}/" "${hermesHome}/workspace/"

    # Cron job bodies. `-L` is load-bearing (real files, not store symlinks — see
    # cronScriptsDir above), and NO --delete for the same reason as skills/: Hermes
    # installs its own things here at runtime (scripts/whatsapp-bridge,
    # scripts/gmail-triage) and wiping those on restart would be a silent regression.
    ${pkgs.coreutils}/bin/mkdir -p ${hermesHome}/scripts
    ${pkgs.rsync}/bin/rsync -aL --checksum --chmod=Du+rwx,Dgo+rx,Fu+rwx,Fgo+rx \
      "${cronScriptsDir}/" "${hermesHome}/scripts/"

    # Which job runs which script is recorded in Hermes-managed cron/jobs.json,
    # which this repo does not track — so renaming a shim above is a green
    # rebuild and a "Script not found" at that job's next fire, up to a week
    # later for the weeklies. Nudge, never fail: a stale binding is not a reason
    # to hold the agent down, and this runs before every start.
    cron_check_msg="$(${pkgs.nicos-scripts}/bin/hermes-cron-check || true)"
    if [ -n "$cron_check_msg" ]; then
      printf '%s\n' "$cron_check_msg" | ${hermesNotify} || true
    fi
  '';

  # ExecStart wrapper: source shared skill creds, set HERMES_HOME, and give the
  # agent the same PATH an interactive nsimon shell (and picoclaw) sees so its
  # local terminal backend can shell out to firefly/gh/HA tools. ripgrep is a
  # hermes code-search dependency (see `hermes postinstall`), so ensure it's on
  # PATH. HERMES_ACCEPT_HOOKS=1 auto-approves shell hooks in this headless
  # service (no TTY to prompt on).
  execWrapper = pkgs.writeShellScript "hermes-exec" ''
    set -a
    . /run/agenix/agent-env
    # OneCLI (hosts/rpi5/security/onecli.nix): proxy env + __placeholder__ values
    # for the API keys, which are not in agent-env. Absent until the first bootstrap.
    if [ -r /var/lib/onecli-agent/proxy.env ]; then
      . /var/lib/onecli-agent/proxy.env
    fi
    set +a
    export HOME="/home/nsimon"
    export HERMES_HOME="${hermesHome}"
    export HERMES_ACCEPT_HOOKS=1
    # /etc/profiles/per-user (the profile `nixos-rebuild switch` refreshes) must
    # precede the standalone HM profile, which only `home-manager switch` updates
    # and so goes stale — it had the agent on a two-week-old atuin.
    export PATH="${pkgs.rtk}/bin:${pkgs.ripgrep}/bin:/etc/profiles/per-user/nsimon/bin:$HOME/.local/state/nix/profiles/home-manager/home-path/bin:/run/current-system/sw/bin:/run/wrappers/bin:$HOME/.nix-profile/bin:$PATH"
    # Hermes' own Chromium download is a generic ELF (exit 127 on NixOS).
    export AGENT_BROWSER_EXECUTABLE_PATH=${pkgs.chromium}/bin/chromium
    exec ${hermes}/bin/hermes gateway run
  '';

  # Bridge Hermes' self-authored skills back into the repo for manual
  # versioning. Hermes writes generated skills into ~/.hermes/skills/; this
  # copies any that aren't builtin/seeded into the canonical checkout's
  # shared/skills/ as UNTRACKED files, then nudges via Telegram. It never runs
  # git — a human reviews and commits. Logic lives in hermes-skill-promote.sh
  # (kept out of Nix per the repo's no-inline-scripts convention).
  nicosRepo = "/home/nsimon/nic-os";
  # One-shot seam (shared/notify.nix). Note this is the *agenix* bot token, not
  # the one in $HERMES_HOME/.env that Hermes itself runs on: this nudge is
  # nic-os telling a human to review a promoted skill, not Hermes talking.
  # Hardcoded path because this is a home-manager module — no age.secrets here.
  promoteNotify = (import ../../../../shared/notify.nix { inherit pkgs; }).send {
    tokenFile = "/run/agenix/telegram-bot-token";
    chatId = telegramChatId;
    name = "hermes-skill-promote-notify";
  };
  promoteWrapper = pkgs.writeShellScript "hermes-skill-promote-wrapper" ''
    export HOME="/home/nsimon"
    export HERMES_SKILLS_DIR="${hermesHome}/skills"
    export DEST_SKILLS="${nicosRepo}/shared/skills"
    # From skillLineages above, so the exclusion set covers every lineage —
    # mtg-skills and its `mtg/` dir included, which the old listing missed.
    export SEEDED_SKILL_NAMES="${lib.concatStringsSep ":" (skillTree.names skillLineages)}"
    export TELEGRAM_SEND="${promoteNotify}"
    export PATH="${
      lib.makeBinPath [
        hermes
        pkgs.systemd
        pkgs.rsync
        pkgs.curl
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
        pkgs.gnused
        pkgs.findutils
      ]
    }:$PATH"
    exec ${pkgs.bash}/bin/bash ${./hermes-skill-promote.sh}
  '';
in
{
  home.packages = [
    hermes
    jobScoutPython
  ];

  systemd.user.services.hermes = {
    Unit = {
      Description = "Hermes Agent gateway (Telegram agent)";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
    };
    Service = {
      ExecStartPre = "${setupScript}";
      ExecStart = "${execWrapper}";
      # always: an earlyoom SIGTERM exits 0, which on-failure treats as a clean stop.
      Restart = "always";
      RestartSec = 5;
      # Python runtime plus a headless Chromium (~500-700MB) when browsing.
      MemoryMax = "2G";
      # 7 glibc thread arenas held 132 MiB next to a 182 MiB main heap (2026-12-08).
      Environment = [ "MALLOC_ARENA_MAX=2" ];
      # An OOM kill of Chromium must not stop the gateway (the user manager's
      # default OOMPolicy is stop; platform/memory.nix sets the system one).
      OOMPolicy = "continue";
    };
    # Hermes is the sole Telegram agent (PicoClaw retired), so always autostart.
    Install.WantedBy = [ "default.target" ];
  };

  # Promote Hermes self-authored skills into the repo (untracked) for manual
  # versioning. Oneshot driven by an hourly timer; the script no-ops when Hermes
  # is inactive, so it's safe to leave the timer enabled regardless of backend.
  systemd.user.services.hermes-skill-promote = {
    Unit = {
      Description = "Promote Hermes self-authored skills into nic-os (untracked, for manual versioning)";
      After = [ "hermes.service" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${promoteWrapper}";
    };
  };
  # No systemd timer for weekly-tabletop-events: Hermes cron job 92715566fb3e runs it
  # (cron-scripts/weekly-events.sh), and two runs on the same state consume each other's diff.

  systemd.user.timers.hermes-skill-promote = {
    Unit.Description = "Hourly promotion of Hermes self-authored skills into nic-os";
    Timer = {
      OnBootSec = "10min";
      OnUnitActiveSec = "1h";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
