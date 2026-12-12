{ config, ... }:
{
  # The host's own SSH key, on the root filesystem so stage-2 activation has it
  # before the RAID-backed /home mounts. Never the nsimon-age master key: that
  # one opens every host's secrets.
  age.identityPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

  age.secrets = {
    # Shared agent env (skill/tool creds: HA_*, SURE/LINEAR/RYOT keys, …)
    # sourced by the Hermes agent service. Named picoclaw-env historically; kept
    # as agent-env after PicoClaw was retired.
    agent-env = {
      file = ./secrets/agent-env.age;
      owner = "nsimon";
    };
    # The API keys agents use, root-only: Agent Vault swaps them in for the
    # placeholders in proxy.env. Homepage also reads HA_TOKEN and SURE_API_KEY.
    agent-brokered-env = {
      file = ./secrets/agent-brokered-env.age;
    };
    telegram-bot-token = {
      file = ../../shared/telegram-bot-token.age;
      owner = "nsimon";
      group = "for-sure";
      mode = "0440";
    };
    # User secrets (shared/agenix.nix, nic.userSecretsFromSystem in home.nix).
    mcp-secrets = {
      file = ../../shared/mcp-secrets.age;
      owner = "nsimon";
      mode = "0400";
    };
    wakatime-cfg = {
      file = ../../shared/wakatime.cfg.age;
      owner = "nsimon";
      mode = "0400";
    };
    claude-token-perso = {
      file = ../../shared/claude-token-perso.age;
      owner = "nsimon";
      mode = "0400";
    };
    claude-token-trusk = {
      file = ../../shared/claude-token-trusk.age;
      owner = "nsimon";
      mode = "0400";
    };
    supervisor-token = {
      file = ./secrets/supervisor-token.age;
    };
    linky-token = {
      file = ./secrets/linky-token.age;
    };
    linky-prm = {
      file = ./secrets/linky-prm.age;
    };
    # root-only: agents get a placeholder, Agent Vault swaps in the key.
    # Reactive Resume API key (x-api-key) used by the career repo's job-board sync.
    rxresume-api-key = {
      file = ./secrets/rxresume-api-key.age;
    };
    # Alfie's own Reactive Resume account (her CVs and application tracker), same broker.
    rxresume-alfie-api-key = {
      file = ./secrets/rxresume-alfie-api-key.age;
    };
    immich-api-key = {
      file = ./secrets/immich-api-key.age;
    };
    # The same key, decrypted a second time for the immich user. The CLIP sidecar
    # (immich-clip.nix) runs as `immich` to reach smart_search over the Postgres
    # socket under peer auth, and so cannot read the root-only copy above.
    # Same plaintext, different owner — no re-encryption needed.
    immich-clip-api-key = {
      file = ./secrets/immich-api-key.age;
      owner = "immich";
    };
    sure-app-env = {
      file = ./secrets/sure-app-env.age;
      # root-readable; sure-nix reads via EnvironmentFile
    };
    sure-pg-password = {
      file = ./secrets/sure-pg-password.age;
      owner = "postgres"; # ensurePasswordFile reads as postgres user
    };
    airtrail-env = {
      file = ./secrets/airtrail-env.age;
      owner = "airtrail"; # EnvironmentFile for airtrail.service (DB_URL)
      mode = "0400";
    };
    airtrail-pg-password = {
      file = ./secrets/airtrail-pg-password.age;
      owner = "postgres"; # airtrail-pg-setup runs as postgres and reads this
    };
    wealthfolio-env = {
      file = ./secrets/wealthfolio-env.age;
      # EnvironmentFile for wealthfolio.service: WF_SECRET_KEY (encrypts stored
      # broker credentials) + WF_AUTH_PASSWORD_HASH (argon2id login).
      owner = "wealthfolio";
      mode = "0400";
    };
    airtrail-mcp-token = {
      file = ./secrets/airtrail-mcp-token.age;
      # Scoped AirTrail API key for its MCP connector in Aperture (aperture-sync.nix).
      mode = "0400";
    };
    forgejo-mcp-token = {
      file = ./secrets/forgejo-mcp-token.age;
      # Read-only Forgejo PAT (nsimon, aperture-mcp-ro) for Aperture's forgejo
      # connector (aperture-sync.nix): root-only.
      mode = "0400";
    };
    wealthfolio-mcp-token = {
      file = ./secrets/wealthfolio-mcp-token.age;
      # Read-only agent PAT (wfp_…) for the Wealthfolio MCP connector in Aperture
      # (aperture-sync.nix): root-only.
      mode = "0400";
    };
    serpapi-api-key = {
      file = ./secrets/serpapi-api-key.age;
      # SerpApi free plan (250 searches/month), for Hermes' populartimes skill.
      # Brokered by Agent Vault: root-only, Hermes holds a placeholder.
      mode = "0400";
    };
    etherscan-api-key = {
      file = ./secrets/etherscan-api-key.age;
      # Read-only chain queries — used to trace where crypto moved between the
      # Ledger and Kraken wallets, which is what says whose cost basis is whose.
      # Root-owned because the Sure -> Wealthfolio sync runs as root.
      owner = "root";
      mode = "0400";
    };
    wealthfolio-sync-env = {
      file = ./secrets/wealthfolio-sync-env.age;
      # WF_PASSWORD for the Sure -> Wealthfolio mirror. Root-owned: the sync
      # runs as root so it can `runuser -u postgres` into Sure's database.
      owner = "root";
      mode = "0400";
    };
    ryot-env = {
      file = ./secrets/ryot-env.age;
      owner = "root"; # read by ryot.service ExecStartPre (admin token + provider keys) for V2
      mode = "0400";
    };
    ryot-import-env = {
      file = ./secrets/ryot-import-env.age;
      owner = "ryot-connector"; # PLEX_IMPORT_SERVERS for plex-to-ryot.service
      mode = "0400";
    };
    ryot-pg-password = {
      file = ./secrets/ryot-pg-password.age;
      owner = "postgres"; # ryot-pg-setup runs as postgres and reads this
    };
    freereps-pg-password = {
      file = ./secrets/freereps-pg-password.age;
      owner = "postgres"; # freereps-pg-setup runs as postgres and reads this
    };
    freereps-env = {
      file = ./secrets/freereps-env.age;
      owner = "freereps"; # EnvironmentFile for freereps.service (FREEREPS_DB_PASSWORD)
      mode = "0400";
    };
    # App « ServaTilis » on https://my.telegram.org/apps.
    mautrix-telegram-env = {
      file = ./secrets/mautrix-telegram-env.age;
      owner = "mautrix-telegram";
      mode = "0400";
    };
    # AS_TOKEN / HS_TOKEN of the iMessage bridge running on the Mac (messaging/bridges.nix).
    mautrix-imessage-tokens = {
      file = ../../shared/mautrix-imessage-tokens.env.age;
      mode = "0400";
    };
    # AGENT_VAULT_MASTER_PASSWORD — wraps the key that encrypts the vault DB.
    # Changing it needs `agent-vault master-password change` with the server stopped.
    agent-vault-env = {
      file = ./secrets/agent-vault-env.age;
    };
    # Owner login of the Agent Vault UI (admin@agent-vault.local).
    agent-vault-admin-password = {
      file = ./secrets/agent-vault-admin-password.age;
    };
    # nSimonFR-ai's GitHub token: Agent Vault attaches it, agents never see it.
    github-ai-token = {
      file = ./secrets/github-ai-token.age;
    };
    # Read-only GitHub token for forgejo-mirror-sync (nSimonFR's private repos).
    forgejo-github-mirror-token = {
      file = ./secrets/forgejo-github-mirror-token.age;
    };
    # Healthchecks.io ping URL: anyone holding it can keep the check green.
    rpi5-healthcheck = {
      file = ./secrets/rpi5-healthcheck.age;
    };
    searxng-env = {
      file = ./secrets/searxng-env.age;
      # SEARXNG_SECRET — signs the preferences cookie and the link token.
      # Read by searx-init (envsubst into /run/searx/settings.yml) and by
      # searx.service itself, both of which run as the searx user.
      owner = "searx";
      mode = "0400";
    };
    steam-connector-env = {
      file = ./secrets/steam-connector-env.age;
      owner = "ryot-connector"; # EnvironmentFile for steam-to-ryot.service
      mode = "0400";
    };
    spotify-connector-env = {
      file = ./secrets/spotify-connector-env.age;
      owner = "ryot-connector"; # EnvironmentFile for spotify-to-ryot.service
      mode = "0400";
    };
    for-sure-api-key = {
      file = ./secrets/for-sure-api-key.age;
      owner = "for-sure";
    };
    # The flat valued by for-sure's DVF account; JSON with a home address.
    for-sure-dvf-property = {
      file = ./secrets/for-sure-dvf-property.age;
      owner = "for-sure";
    };
    vaultwarden-admin-token = {
      file = ./secrets/vaultwarden-admin-token.age;
      owner = "vaultwarden";
    };
    # Master password of nsimon+agents@pm.me, the bot behind `vault-agent`. It
    # opens the "Agents" org only, so the agents (nsimon) may read it.
    vaultwarden-agent-password = {
      file = ./secrets/vaultwarden-agent-password.age;
      owner = "nsimon";
      mode = "0400";
    };
    rclone-storj = {
      file = ./secrets/rclone-storj.age;
    };
    aperture-s3-export = {
      file = ./secrets/aperture-s3-export.age;
      # Storj S3-gateway creds for Aperture's exporters.s3 block.
      # Sourced as KEY=VALUE by aperture-config-sync.service (runs as root).
    };
    restic-password = {
      file = ./secrets/restic-password.age;
    };
    gramps-web-secret = {
      file = ./secrets/gramps-web-secret.age;
      owner = "gramps-web";
    };
    cachix-agent-token.file = ./secrets/cachix-agent-token.age; # CACHIX_AGENT_TOKEN=…
    # nsimon-nicos Deploy activate token (bare), attached by Agent Vault. It can
    # read deployments and logs by UUID, and can also start deploys.
    cachix-activate-token.file = ./secrets/cachix-activate-token.age;
    asale-api-key = {
      file = ./secrets/asale-api-key.age;
      # tiny-llm-gate is a DynamicUser, so this must be world-readable inside
      # /run/agenix. The bearer is still absent from the Nix store and config.
      mode = "0444";
    };
    # Usage hubs (T3 Code) read every subscription's quota with this key.
    tiny-llm-gate-management-key = {
      file = ./secrets/tiny-llm-gate-management-key.age;
      mode = "0444"; # DynamicUser, as for asale-api-key
    };
    dawarich-geoapify = {
      file = ./secrets/dawarich-geoapify.age;
      owner = "dawarich";
      mode = "0440";
    };
    memos-token = {
      # Memos personal access token (user nsimon) for the journal collectors.
      file = ./secrets/memos-token.age;
      mode = "0400";
    };
    papra-archive-rules = {
      # Filename → document-type rules for paperless-import-papra; the names
      # they match are personal. Dropped once the Papra import is done.
      file = ./secrets/papra-archive-rules.age;
      mode = "0400";
    };
    journal-work-owners = {
      # GitHub owners whose repos count as work in the journal, one per line.
      file = ./secrets/journal-work-owners.age;
      mode = "0400";
    };
    sure-journal-api-key = {
      # Sure API key, read-write: journal-daily (reads only) and Agent Vault.
      file = ./secrets/sure-journal-api-key.age;
      mode = "0400";
    };
    sure-mcp-env = {
      # MCP_API_TOKEN + MCP_USER_EMAIL: sure-web's MCP; the token feeds its Aperture connector.
      file = ./secrets/sure-mcp-env.age;
      mode = "0400";
    };
    paperless-admin-password = {
      # Paperless admin (nsimon): the module's LoadCredential, and root's API oneshots.
      file = ./secrets/paperless-admin-password.age;
      mode = "0400";
    };
    paperless-env = {
      # Extra PAPERLESS_* settings that are personal: IGNORE_DATES lists dates
      # of birth, which the date parser would otherwise take for the document date.
      file = ./secrets/paperless-env.age;
      mode = "0400";
    };
    paperless-woob = {
      # Portal backends for paperless-woob (JSON, see nicos_scripts/paperless/woob_bills.py);
      # no password: those are read from the Vaultwarden Agents org.
      file = ./secrets/paperless-woob.age;
      mode = "0400";
    };
    paperless-mail = {
      # Mail accounts + rules for paperless-setup (JSON); the senders are personal.
      file = ./secrets/paperless-mail.age;
      mode = "0400";
    };
    nextcloud-pg-password = {
      file = ./secrets/nextcloud-pg-password.age;
      owner = "postgres"; # nextcloud-pg-setup runs as postgres; nextcloud-setup reads via LoadCredential as PID 1
    };
    # No nextcloud-admin-password agenix entry: install is done; the admin
    # password lives hashed in postgres oc_users and is rotated via
    # `occ user:resetpassword`. See nextcloud.nix for the placeholder.
    protonmail-bridge-password = {
      file = ./secrets/protonmail-bridge-password.age;
      owner = "hydroxide";
      group = "hydroxide";
      mode = "0440";
    };
    # Gmail app password for hemeraude@gmail.com: IMAP/SMTP for the mail MCP
    # (agents/mcp-bridges.nix) and the mail digest's Gmail fetch.
    gmail-app-password = {
      file = ./secrets/gmail-app-password.age;
      owner = "nsimon";
      mode = "0400";
    };
    nextcloud-homepage-password = {
      file = ./secrets/nextcloud-homepage-password.age;
      owner = "nsimon"; # homepage-stats-env reads this
    };
    # Feed list for ics-mirror (calino.nix). Root-readable only: the unit runs as
    # root and each value is an unexpiring read token for a whole calendar.
    calino-ics-feeds = {
      file = ./secrets/calino-ics-feeds.age;
    };
    wakapi-password-salt = {
      file = ./secrets/wakapi-password-salt.age;
      mode = "0444"; # DynamicUser (wakapi) needs to read via EnvironmentFile
    };
    wakapi-smtp-env = {
      file = ./secrets/wakapi-smtp-env.age;
      mode = "0444"; # DynamicUser (wakapi) reads via EnvironmentFile
    };
    wakapi-api-key = {
      file = ./secrets/wakapi-api-key.age;
      mode = "0440";
      # group "wheel" so the daily-import oneshot can read it without
      # owning the file outright.
      group = "wheel";
    };
    reactive-resume-db-password = {
      file = ./secrets/reactive-resume-db-password.age;
      owner = "postgres"; # reactive-resume-pg-setup runs as postgres; reactive-resume-env reads as root
    };
    reactive-resume-auth-secret = {
      file = ./secrets/reactive-resume-auth-secret.age;
      # root-readable; reactive-resume-env (root oneshot) reads it
    };
    reactive-resume-encryption-secret = {
      file = ./secrets/reactive-resume-encryption-secret.age;
      # ENCRYPTION_SECRET (>=32 chars): encrypts per-user AI-provider API keys at
      # rest (packages/api/.../ai/credentials.ts). root-readable; reactive-resume-env
      # (root oneshot) reads it.
    };
    epicgames-account-email = {
      file = ./secrets/epicgames-account-email.age;
      # Not secret, but the repo is public — kept out of git. root-readable;
      # epicgames-freegames-config (root oneshot) reads it into config.json.
    };
  };
}
