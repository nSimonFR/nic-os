let
  nsimon-age = "age1x99u04m887emqp9dp44r4ey8ky8m8gtuwx07z2fm89u8xu6jfa2sxjux9w";
  nsimon-ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBZ7wzLFXmWeZ52SWjvsfXSZr+LbvpZYt/EE/tzVZnFd";
  # rpi5's SSH host key (`/etc/ssh/ssh_host_ed25519_key`, root-only): what it decrypts with.
  rpi5-host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFeBo33hUAosqezYSzFOdVnzwnz0ShD0jnjysuU8LSCg";

  # Every secret here has the same recipients.
  forRpi5 = file: {
    name = file;
    value.publicKeys = [
      nsimon-age
      nsimon-ed25519
      rpi5-host
    ];
  };
in
builtins.listToAttrs (
  map forRpi5 [
    "agent-env.age"
    "agent-brokered-env.age"
    "home-address.age"
    "supervisor-token.age"
    "linky-token.age"
    "linky-prm.age"
    "rclone-storj.age"
    "aperture-s3-export.age"
    "rxresume-alfie-api-key.age"
    "rxresume-api-key.age"
    "immich-api-key.age"
    "memos-token.age"
    "journal-work-owners.age"
    "sure-journal-api-key.age"
    "sure-mcp-env.age"
    "sure-app-env.age"
    "sure-pg-password.age"
    "airtrail-env.age"
    "airtrail-pg-password.age"
    "forgejo-mcp-token.age"
    "airtrail-mcp-token.age"
    "romm-api-token.age"
    "romm-metadata-env.age"
    "ryot-env.age"
    "ryot-import-env.age"
    "ryot-pg-password.age"
    "steam-connector-env.age"
    "spotify-connector-env.age"
    "vaultwarden-admin-token.age"
    "github-ai-token.age"
    "forgejo-github-mirror-token.age"
    "vaultwarden-agent-password.age"
    "restic-password.age"
    "asale-api-key.age"
    "cachix-agent-token.age"
    "cachix-activate-token.age"
    "tavily-api-key.age"
    "for-sure-api-key.age"
    "for-sure-dvf-property.age"
    "dawarich-geoapify.age"
    "paperless-env.age"
    "paperless-admin-password.age"
    "paperless-woob.age"
    "paperless-mail.age"
    "nextcloud-pg-password.age"
    "protonmail-bridge-password.age"
    "gmail-app-password.age"
    "nextcloud-homepage-password.age"
    # {"<slug>": "<ics url>"} for ics-mirror. Encrypted because a Google
    # `private-<token>/basic.ics` URL is unexpiring read access to the whole
    # calendar — it must never be committed in clear to this PUBLIC repo.
    "pocket-id-env.age"
    "calino-ics-feeds.age"
    "wakapi-password-salt.age"
    "wakapi-smtp-env.age"
    "wakapi-api-key.age"
    "cyrus-linear-client-id.age"
    "cyrus-linear-client-secret.age"
    "cyrus-linear-webhook-secret.age"
    "cyrus-github-webhook-secret.age"
    "reactive-resume-encryption-secret.age"
    "reactive-resume-auth-secret.age"
    "reactive-resume-db-password.age"
    "gramps-web-secret.age"
    "epicgames-account-email.age"
    "wealthfolio-env.age"
    "wealthfolio-sync-env.age"
    "wealthfolio-mcp-token.age"
    "serpapi-api-key.age"
    "etherscan-api-key.age"
    # Two encryptions of one password: the bare value for nic.pgRole's ALTER USER,
    # and the FREEREPS_DB_PASSWORD= assignment for freereps.service's
    # EnvironmentFile. Same split as airtrail-pg-password / airtrail-env.
    "freereps-pg-password.age"
    "freereps-env.age"
    # TELEGRAM_API_ID / TELEGRAM_API_HASH for the mautrix-telegram bridge.
    "mautrix-telegram-env.age"
    "searxng-env.age"
    "rpi5-healthcheck.age"
  ]
)
