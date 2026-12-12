{ config, lib, ... }:
let
  files = {
    secrets-zsh = ./secrets.zsh.age;
    telegram-bot-token = ./telegram-bot-token.age;
    mcp-secrets = ./mcp-secrets.age;
    wakatime-cfg = ./wakatime.cfg.age;
    # `claude setup-token` per subscription, read by home/claude.nix on Linux.
    claude-token-perso = ./claude-token-perso.age;
    claude-token-trusk = ./claude-token-trusk.age;
  };
  fromSystem = config.nic.userSecretsFromSystem;
  declared = removeAttrs files config.nic.userSecretsSkip;
in
{
  options.nic = {
    # The host's system agenix decrypts these instead, so the user holds no age
    # identity. A secret the host doesn't declare is simply absent.
    userSecretsFromSystem = lib.mkEnableOption "user secrets from /run/agenix";
    # Not decrypted on this host at all; their userSecrets entry is absent.
    userSecretsSkip = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
    };
    userSecrets = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      readOnly = true;
      description = "Decrypted path of each user secret.";
    };
  };

  config = lib.mkMerge [
    {
      nic.userSecrets = lib.mapAttrs (
        n: _: if fromSystem then "/run/agenix/${n}" else config.age.secrets.${n}.path
      ) declared;
    }
    (lib.mkIf (!fromSystem) {
      age.identityPaths = [ "${config.home.homeDirectory}/.ssh/age" ];
      age.secrets = lib.mapAttrs (_: file: { inherit file; }) declared;
    })
  ];
}
