# T3 Code managed policy, one for every T3 server (Mac, rpi5, beast).
#
# T3 reads it at startup only (`sudo systemctl restart t3code`, or quit the Mac app).
# Locked keys are the synced ones: Settings shows them read-only, change them here.
# Unlocked keys are only defaults: a value already in a host's settings.json wins, so
# they seed a new host and leave the pickers (models, favorites, snooze, hidden
# models) free in the UI. Left to each host: its own instances (rpi5's Hermes, Asale,
# Antigravity), its name and icon, `fastWorktreeCheckout` and
# `requireConnectDeviceApproval` (Mac only, on purpose), credentials (GitHub token, MCP
# servers with secrets) and per-project settings (a policy can't manage those). Aperture's
# MCP server, which needs no secret, is locked below. An invalid policy stops T3 from
# starting: check with `t3 policy check <file>` (the `t3-policy` flake check does it).
{
  lib,
  # Linux T3 servers put a bare claude-code first on PATH; use the account wrapper.
  claudeBinary ? null,
  # Absolute on Linux: Ferrum starts Claude with `homePath` as written, `~` included.
  home ? "~",
  # The Linux T3 servers (rpi5, beast) also run the Labs MCP gateway and simlock hosts.
  server ? false,
  # The host's `aperture-codemode` (home/mcp.nix): Aperture's MCP behind Code Mode, for
  # every agent T3 runs (Claude also gets it from its own config).
  apertureCodemode ? null,
}:
let
  locked = value: {
    inherit value;
    locked = true;
  };
  default = value: {
    inherit value;
    locked = false;
  };

  # Models newer than T3's bundled catalog: without an entry the picker shows the bare id
  # and offers no effort. Drop one once T3's catalog names it (a built-in slug wins).
  claudeModels =
    map
      (m: {
        inherit (m) slug name;
        capabilities.optionDescriptors = [
          {
            id = "effort";
            label = "Reasoning";
            type = "select";
            options = [
              {
                id = "low";
                label = "Low";
              }
              {
                id = "medium";
                label = "Medium";
                isDefault = true;
              }
              {
                id = "high";
                label = "High";
              }
              {
                id = "xhigh";
                label = "Extra High";
              }
              {
                id = "max";
                label = "Max";
              }
            ];
            currentValue = "medium";
          }
        ];
      })
      [
        {
          slug = "claude-opus-5-6";
          name = "Claude Opus 5.6";
        }
        {
          slug = "claude-sonnet-5-6";
          name = "Claude Sonnet 5.6";
        }
      ];

  # Separate account dirs (home/claude.nix): switching a thread's account uses T3's handoff.
  claude = displayName: accentColor: account: {
    driver = "claudeAgent";
    inherit displayName accentColor;
    enabled = true;
    usageAccess = "allowed";
    environment = [
      {
        name = "CLAUDE_CODE_ARTIFACT";
        value = "1";
        sensitive = false;
      }
    ];
    config = {
      homePath = "${home}/.claude-${account}";
      customModels = claudeModels;
      launchArgs = "";
      autoCompactWindow = "";
    }
    // lib.optionalAttrs (claudeBinary != null) { binaryPath = claudeBinary; };
  };

  reasoningOptions = [
    {
      id = "low";
      label = "Low";
    }
    {
      id = "medium";
      label = "Medium";
      isDefault = true;
    }
    {
      id = "high";
      label = "High";
    }
    {
      id = "xhigh";
      label = "Extra High";
    }
    {
      id = "max";
      label = "Max";
    }
    {
      id = "ultra";
      label = "Ultra";
    }
  ];

  # Effort Medium: T3 opens some Claude models on High.
  medium = instanceId: model: {
    inherit instanceId model;
    options = [
      {
        id = "effort";
        value = "medium";
      }
    ];
  };

  haikuLow = {
    instanceId = "claudeAgent";
    model = "claude-haiku-5-5";
    options = [
      {
        id = "effort";
        value = "low";
      }
    ];
  };
in
{
  schemaVersion = 1;
  organization = "nic-os";
  # No usage events to ingest.t3.codes. At home Blocky drops them; the Mac also runs elsewhere.
  limits.telemetry = false;
  settings = {
    # `claudeAgent` keeps its id (threads and project defaults name it) and is the Pro.
    "providerInstances.claudeAgent" = locked (claude "Claude (PERSO)" "#00ff00" "perso");
    "providerInstances.claudeAgent_trusk" = locked (claude "Claude (TRUSK)" "#0000ff" "trusk");
    "providerInstances.codex" = locked {
      driver = "codex";
      displayName = "Codex (PERSO)";
      accentColor = "#00ff00";
      enabled = true;
      usageAccess = "allowed";
      config = {
        homePath = "";
        shadowHomePath = "";
        launchArgs = "";
        customModels = [
          {
            slug = "gpt-6.1-sol";
            capabilities.optionDescriptors = [
              {
                id = "reasoningEffort";
                label = "Reasoning";
                type = "select";
                options = reasoningOptions;
                currentValue = "medium";
              }
              {
                id = "serviceTier";
                label = "Service Tier";
                type = "select";
                options = [
                  {
                    id = "default";
                    label = "Standard";
                    isDefault = true;
                  }
                  {
                    id = "priority";
                    label = "Fast";
                    description = "1.5x speed";
                  }
                ];
                currentValue = "default";
              }
            ];
          }
          {
            slug = "smart";
            name = "Smart (JEV router)";
          }
        ];
      };
    };

    # T3 refuses `storageCleanup` locked alone: `worktreeCleanup` overrides it.
    storageCleanup = locked {
      worktreeAfterDays = 5;
      worktreeSettledAfterDays = null;
      worktreeOnMerge = true;
      worktreeOnDelete = true;
      worktreeUnchanged = true;
      worktreeKeepWhen = "uncommitted-changes";
      browserArtifactsAfterDays = 5;
      logsAfterDays = 5;
    };
    worktreeCleanup = locked null;

    # Synced: behaviour, Labs, git and PRs, background work.
    guestSharingEnabled = locked true;
    linkedEnvironmentsEnabled = locked true;
    promptSuggestionsEnabled = locked true;
    mcpGatewayEnabled = locked server;
    simlockDeviceHostsEnabled = locked server;
    idleCompaction = locked "beforeCacheExpires";
    responseStreamingMode = locked "turn";
    enableProviderUpdateChecks = locked false;
    snoozeLimitedThreads = locked true;
    autoResumeLimitedThreads = locked true;
    sidebarAutoSettleKeepPullRequests = locked true;
    sidebarAutoSettleOnMerge = locked false;
    backgroundActivity = locked {
      schemaVersion = 1;
      profile = "performance";
      overrides = { };
    };
    backgroundActivityProfile = locked "performance";
    automaticGitFetchInterval = locked 15000;
    providerHealthRefreshInterval = locked 60000;
    defaultThreadEnvMode = locked "worktree";
    newWorktreesStartFromOrigin = locked true;
    defaultAutoPull = locked true;
    addProjectBaseDirectory = locked "~/MyDocuments/PERSO";
    branchNamingMode = locked "semantic";
    reviewGuidesEnabled = locked true;
    pullRequestMergeMethod = locked "rebase";

    # Defaults: pickers stay editable in the UI.
    defaultModelSelection = default (medium "claudeAgent" "claude-sonnet-5-6");
    fallbackModelSelection = default (medium "claudeAgent" "claude-opus-5-6");
    textGenerationModelSelection = default haikuLow;
    reviewGuideModelSelection = default haikuLow;
    # A favorite holds no effort: it opens on the model's default (see `medium`).
    favorites = default [
      {
        provider = "claudeAgent";
        model = "claude-sonnet-5-6";
      }
      {
        provider = "claudeAgent";
        model = "claude-opus-5-6";
      }
      {
        provider = "claudeAgent_trusk";
        model = "claude-sonnet-5-6";
      }
      {
        provider = "claudeAgent_trusk";
        model = "claude-opus-5-6";
      }
      {
        provider = "codex";
        model = "gpt-6.1-terra";
      }
    ];
    snoozePresets = default [
      {
        kind = "after";
        minutes = 30;
      }
      {
        kind = "after";
        minutes = 60;
      }
      {
        kind = "after";
        minutes = 180;
      }
      {
        kind = "at";
        day = "tomorrow";
        time = "09:00";
      }
      {
        kind = "at";
        day = "monday";
        time = "09:00";
      }
      {
        kind = "at";
        day = "saturday";
        time = "09:00";
      }
      {
        kind = "at";
        day = "today";
        time = "18:00";
      }
      {
        kind = "at";
        day = "monday";
        time = "15:00";
      }
    ];

    # The gate's Codex quota (hosts/rpi5/agents/tiny-llm-gate.nix, GET /v0/quota). T3 reports
    # no usage for a Codex routed through the gate; an `http` source needs no key, which a
    # policy could not hold.
    usageLimitSources = locked {
      tiny-llm-gate = {
        kind = "http";
        label = "tiny-llm-gate";
        url = "https://rpi5.gate-mintaka.ts.net:4001/v0/quota";
        # No key; written out because T3 fills it in with "" and the policy must match.
        managementKey = "";
        enabled = true;
      };
    };
  }
  // lib.optionalAttrs (apertureCodemode != null) {
    "mcpServers.aperture" = locked {
      enabled = true;
      transport = {
        type = "stdio";
        command = apertureCodemode;
        args = [ ];
        env = [ ];
      };
    };
  }
  // {
    # One-time prompts and migrations, done on every host already.
    deviceOnboardingCompleted = default true;
    githubStarPromptDismissed = default true;
    providerDisplayNamesMigrated = default true;
    projectSettingsFolded = default true;
  };
}
