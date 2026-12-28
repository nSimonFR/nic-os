# tiny-llm-gate: single Go binary on :4001 serving the OpenAI and Gemini protocols, with a
# native ChatGPT/Codex Responses provider (`type: codex`). Target RSS: < 15 MiB.
{
  config,
  pkgs,
  lib,
  inputs,
  beastOllamaUrl,
  username,
  ...
}:
let
  port = 4001;
  beastApi = "${beastOllamaUrl}/v1";
  llmModels = import ../../../shared/llm-models.nix;

  # The TypeSafe key lives in OneCLI's root-only KEY=VAL file; the gate's
  # DynamicUser gets just that one key, in its runtime dir.
  typesafeKeyFile = "/run/tiny-llm-gate/typesafe-api-key";
  logNamespace = "tinyllmgate";
  logDir = "/var/log/journal/%m.${logNamespace}";
  typesafeKey = pkgs.writeShellApplication {
    name = "tiny-llm-gate-typesafe-key";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnused
    ];
    text = ''
      umask 077
      sed -n 's/^\(export \)\{0,1\}TYPESAFE_API_KEY=//p' ${config.age.secrets.agent-brokered-env.path} \
        | head -n1 | tr -d "'\"" > ${typesafeKeyFile}
      chown --reference=/run/tiny-llm-gate ${typesafeKeyFile}
    '';
  };

in
{
  imports = [ inputs.tiny-llm-gate.nixosModules.default ];

  services.tiny-llm-gate = {
    enable = true;
    package = inputs.tiny-llm-gate.packages.${pkgs.stdenv.hostPlatform.system}.default;

    # A /v1/messages body may be 32 MiB, held whole plus a copy when the
    # model id is rewritten.
    memoryMax = "128M";
    goMemLimit = "96MiB";
    secretPaths = [
      "/run/agenix/asale-api-key"
    ];

    settings = {
      listen = "127.0.0.1:${toString port}";

      # GET /v0/quota: the codex provider's ChatGPT usage in T3 Code's HTTP
      # quota format, without a key, so the shared T3 policy can name it as a
      # usage source (shared/t3-policy.nix). T3 hides Codex's own usage when
      # Codex routes through the gate.
      quota.provider_instance_id = "codex";

      # GET /codex/models: the picker (patterns over declared + discovered
      # models) in Codex CLI's catalog format. rpi5's
      # ~/.codex/config.toml points codexproxy's model_catalog_url here, so T3
      # Code's Codex harness lists exactly these.
      codex_catalog = {
        provider = "codex";
        models = llmModels.picker;
        template = "gpt-6-luna";
      };

      providers = {
        # Ollama on beast — no auth, plain OpenAI-compat.
        ollama = {
          type = "openai";
          base_url = beastApi;
          api_key = "ollama";
          discover = true;
        };

        # ChatGPT/Codex Responses API, translated from OpenAI chat in-process. /v1/responses is
        # forwarded as-is: Codex CLI's code-mode tools only survive that way. The gate refreshes the
        # OAuth credential and writes it back to `file`, so it must be on writable state
        # (StateDirectory below), seeded once from a valid ChatGPT refresh token.
        codex = {
          type = "codex";
          base_url = "https://chatgpt.com/backend-api/codex";
          auth = {
            type = "oauth_chatgpt";
            file = "/var/lib/tiny-llm-gate/codex-credentials.json";
          };
          discover = true;
        };

        # Asale's shared-capacity market, explicitly selected by model id.
        # No automatic fallback points here: spending USDT is a manual switch.
        asale = {
          type = "openai";
          base_url = "https://gw.asale.ai/v1";
          auth = {
            type = "bearer";
            token_file = "/run/agenix/asale-api-key";
          };
          # Its /models lists ~390 paid models (images, audio, old gens);
          # only current and future GPT generations become routable.
          discover = true;
          discover_prefix = "asale-";
          discover_only = [
            "gpt-6*"
            "gpt-7*"
            "gpt-8*"
            "gpt-9*"
          ];
        };

        # oMLX on the Mac (M3 Pro, MLX backend). Reached via the Mac's
        # `tailscale serve` HTTPS endpoint so the cert is auto-issued by
        # Tailscale. Mac may be offline (laptop); requests fail in that case,
        # same posture as codex when its OAuth token is stale.
        omlx = {
          type = "openai";
          base_url =
            let
              mac = import ../../../shared/nbookpro-tailnet.nix;
            in
            "https://${mac.hostname}.gate-mintaka.ts.net:${toString mac.serve.omlx.port}/v1";
          api_key = "unused";
          discover = true;
        };
      };

      # Declared models only; the rest is discovered. See shared/llm-models.nix.
      models = llmModels.gate;
      inherit (llmModels) aliases;

      # `smart`: Jev reads each user turn and serves it on Luna, or on Sol when
      # a question fires. Thresholds are a first guess; tune from the
      # `route_signals` log field. Astra stays a manual /model pick.
      routers.smart = {
        classifier = {
          model = "jev-1.13.0";
          auth = {
            type = "bearer";
            token_file = typesafeKeyFile;
          };
        };
        tiers = [
          "gpt-6-luna"
          "gpt-6.1-sol"
        ];
        on_error = "gpt-6.1-sol";
        questions = {
          multi_step_tools = {
            instructions = "Will answering need several actions or tool calls (searching, reading files, running commands, querying services) rather than one direct reply?";
            escalate_to = "gpt-6.1-sol";
            threshold = 0.5;
          };
          deep_reasoning = {
            instructions = "Does it ask for debugging, root-cause analysis, planning, a design or a non-trivial calculation, rather than a lookup, a short fact or small talk?";
            escalate_to = "gpt-6.1-sol";
            threshold = 0.4;
          };
          high_stakes = {
            instructions = "Would a wrong or careless answer risk money, security, health, legal trouble, data loss or a production system?";
            escalate_to = "gpt-6.1-sol";
            threshold = 0.4;
          };
        };
      };

      anthropic = {
        upstream = "https://api.anthropic.com";

        # Opt-in Asale models on the Anthropic surface, picked by `claude-asale`
        # (zsh/aliases.zsh). Not Haiku: Claude Code forces tool_choice for
        # WebSearch, which Asale answers with a 400.
        # Also claude-token-refresh's ping (asale-luna), so it opens no 5h window.
        routes =
          lib.mapAttrs'
            (
              tier: model:
              lib.nameValuePair "asale-${tier}" {
                upstream = "https://gw.asale.ai";
                inherit model;
                auth = {
                  type = "bearer";
                  token_file = "/run/agenix/asale-api-key";
                };
              }
            )
            {
              luna = "gpt-6-luna";
              sol = "gpt-6.1-sol";
              astra = "gpt-6-astra";
            };

        # No `accounts`: Claude Code reaches Anthropic through Aperture's
        # passthrough provider with its own login. Only the routes above remain.
      };
    };
  };

  systemd.services.tiny-llm-gate = {
    after = [ "network.target" ];

    # Holds the codex OAuth credentials, which the gate rotates. systemd doesn't reliably
    # re-chown a file seeded as root and the gate then gets EACCES, so ExecStartPre does it:
    # "+" runs it as root, "-" tolerates a missing file (codex stays disabled, the rest serves).
    serviceConfig = {
      StateDirectory = "tiny-llm-gate";
      StateDirectoryMode = "0700";
      RuntimeDirectory = "tiny-llm-gate";
      RuntimeDirectoryMode = "0700";
      ExecStartPre = [
        "-+${pkgs.coreutils}/bin/chown --reference=/var/lib/tiny-llm-gate /var/lib/tiny-llm-gate/codex-credentials.json"
        # "-": a missing key only disables the router's classifier (turns go to on_error).
        "-+${lib.getExe typesafeKey}"
      ];
      # Own journal, readable by ${username} (ACL below) without systemd-journal,
      # which would expose every unit's logs: `journalctl --namespace=${logNamespace}`.
      LogNamespace = logNamespace;
    };
  };

  systemd.tmpfiles.rules = [
    "d ${logDir} 2755 root systemd-journal - -"
    "A+ ${logDir} - - - - u:${username}:r-x,d:u:${username}:r-x"
  ];
  # A namespace defaults to 10% of the disk; the main journal has 500M.
  environment.etc."systemd/journald@${logNamespace}.conf".text = ''
    [Journal]
    SystemMaxUse=100M
  '';

  # ── Service registration (hosts/rpi5/lib/service-registration.nix) ──────────────
  nic.services.tiny-llm-gate = {
    backup = [ "none" ];
    backupNote =
      "the only state is /var/lib/tiny-llm-gate/codex-credentials.json, a "
      + "self-rotating ChatGPT OAuth credential. It cannot be restored from a "
      + "backup usefully — a stale copy is already invalid — so recovery is "
      + "re-seeding it from a fresh ChatGPT refresh token. Everything else the "
      + "gate serves is config from the store.";

    public = {
      order = 300;
      port = 4001;
      backend = "http://127.0.0.1:4001";
      tile = {
        name = "tiny-llm-gate";
        icon = "mdi-brain";
        group = "Dev & AI";
        description = "LLM gateway (OpenAI + Gemini + Anthropic + native Codex)";
        # No page to open: an API gateway / webhook receiver.
        link = false;
      };
    };
  };
}
