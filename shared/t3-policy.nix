# T3 Code managed policy, one for every T3 server (Mac, rpi5, beast).
#
# T3 reads it at startup only (`sudo systemctl restart t3code`, or quit the Mac app).
# Locked keys can't be changed in Settings; unlocked ones are defaults, and a value
# already in a host's settings.json wins over them. Left to each host: its own
# instances (rpi5's Hermes, Asale, Antigravity), host-local keys, credentials and
# per-project settings (a policy can't manage those). An invalid policy stops T3 from
# starting: check with `t3 policy check <file>` (the `t3-policy` flake check does it).
{
  lib,
  # Linux T3 servers put a bare claude-code first on PATH; use the account wrapper.
  claudeBinary ? null,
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

  # Both account dirs link to ~/.claude, so a thread can move between them.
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
      homePath = "~/.claude-${account}";
      customModels = [ ];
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
  settings = {
    # `claudeAgent` keeps its id (threads and project defaults name it) and is the Pro.
    "providerInstances.claudeAgent" = locked (claude "Claude (PERSO)" "#00ff00" "perso");
    "providerInstances.claudeAgent_trusk" = locked (claude "Claude (TRUSK)" "#0000ff" "trusk");
    # Replaced by `claudeAgent`; same config dir, so its threads continue there.
    "providerInstances.claudeAgent_claude_perso" = locked {
      driver = "claudeAgent";
      displayName = "Claude (old PERSO)";
      enabled = false;
    };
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

    defaultModelSelection = default {
      instanceId = "codex";
      model = "smart";
    };
    fallbackModelSelection = default {
      instanceId = "claudeAgent";
      model = "claude-opus-5-5";
    };
    textGenerationModelSelection = default haikuLow;
    reviewGuideModelSelection = default haikuLow;
    favorites = default [
      {
        provider = "claudeAgent";
        model = "claude-opus-5-5";
      }
      {
        provider = "claudeAgent_trusk";
        model = "claude-opus-5-5";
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
    idleCompaction = default "beforeCacheExpires";
    responseStreamingMode = default "turn";
    enableProviderUpdateChecks = default false;
    requireConnectDeviceApproval = default true;
    defaultAutoPull = default true;
    snoozeLimitedThreads = default true;
    autoResumeLimitedThreads = default true;
    guestSharingEnabled = default true;
    linkedEnvironmentsEnabled = default true;
    promptSuggestionsEnabled = default true;
    sidebarAutoSettleKeepPullRequests = default true;
    sidebarAutoSettleOnMerge = default false;
    backgroundActivity = default {
      schemaVersion = 1;
      profile = "performance";
      overrides = { };
    };
    backgroundActivityProfile = default "performance";
    automaticGitFetchInterval = default 15000;
    providerHealthRefreshInterval = default 60000;
    defaultThreadEnvMode = default "worktree";
    branchNamingMode = default "semantic";
    reviewGuidesEnabled = default true;
    pullRequestMergeMethod = default "rebase";
  };
}
