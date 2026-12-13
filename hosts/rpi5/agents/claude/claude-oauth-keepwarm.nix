# Generic builder for a Claude Code OAuth keep-warm sidecar: a token-refresh
# timer (headless `claude -p` query to force rotation during idle periods)
# plus a token-extract oneshot + path unit that mirrors the current OAuth
# access token from a CLAUDE_CONFIG_DIR's credentials.json to a
# world-readable file under /run, for claude-window-anchor's usage read.
#
# Used by claude-oauth-1.nix (account 1, suffix "").
{ pkgs, username }:
{
  # Appended to service/timer/runtime-dir names (e.g. "-2") and description.
  suffix ? "",
  # CLAUDE_CONFIG_DIR override. null means the default ~/.claude (no env
  # var needed — that's where a bare `claude` invocation already reads from).
  configDir ? null,
  # This account's credential stores, owner first. Normally one entry; a LIST
  # because two config dirs for one account diverge — `claude` replaces
  # credentials.json on refresh, severing any symlink between them and blanking
  # the loser (same JSON shape, accessToken=""). ADR 0007.
  credentialsFiles,
  # Stagger boot-time refreshes across accounts so they don't race.
  onBootSec ? "15min",
}:
let
  oauthDirName = "claude-oauth${suffix}";
  oauthPath = "/run/${oauthDirName}/token";

  extractScript = pkgs.writeShellScript "claude-oauth-extract${suffix}" ''
    set -eu
    umask 0333  # -r--r--r--
    dest="$RUNTIME_DIRECTORY/token"

    # Live store = the candidate with a non-empty accessToken and the furthest
    # expiry. A blanked store parses fine, so presence is not evidence.
    best_exp=-1
    token=""
    src=""
    for f in ${pkgs.lib.escapeShellArgs credentialsFiles}; do
      [ -r "$f" ] || continue
      tok=$(${pkgs.jq}/bin/jq -r '.claudeAiOauth.accessToken // empty' "$f" 2>/dev/null || true)
      [ -n "$tok" ] || continue
      exp=$(${pkgs.jq}/bin/jq -r '.claudeAiOauth.expiresAt // 0' "$f" 2>/dev/null || echo 0)
      exp="''${exp%%.*}"  # ms integer; strip any fractional part before -gt
      if [ "$exp" -gt "$best_exp" ]; then
        best_exp="$exp"
        token="$tok"
        src="$f"
      fi
    done

    if [ -z "$token" ]; then
      echo "no live accessToken in any candidate store: ${pkgs.lib.concatStringsSep ", " credentialsFiles}" >&2
      exit 1
    fi
    echo "token resolved from $src (expiresAt=$best_exp)" >&2

    tmp="$dest.new"
    printf '%s' "$token" > "$tmp"
    mv "$tmp" "$dest"
  '';

  tokenRefreshScript = pkgs.writeShellScript "claude-token-refresh${suffix}" ''
    set -u
    # Only job: make `claude` refresh credentials.json near expiry.
    # `auth status` stopped refreshing (seen 2026-12-12: the token expired under
    # it). A print run on a model that does not exist refreshes first, then fails
    # on the model: no tokens spent, no Anthropic 5h window opened
    # (claude-window-anchor owns those). Verified 2026-12-13.
    claude -p refresh --model claude-refresh-only --setting-sources "" \
      --strict-mcp-config --tools "" >/dev/null 2>&1 || true
    # The run always fails on the model; fail the unit only if the login is expired.
    exp=$(${pkgs.jq}/bin/jq -r '.claudeAiOauth.expiresAt // 0' \
      "''${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.credentials.json")
    if [ "$exp" -le "$(( $(date +%s) * 1000 ))" ]; then
      echo "claude login expired (expiresAt=$exp): log in again" >&2
      exit 1
    fi
    echo "login valid until $(date -d "@$(( exp / 1000 ))")"
  '';
in
{
  inherit oauthPath;

  nixosConfig = {
    systemd.services."claude-token-refresh${suffix}" = {
      description = "Refresh Claude Code OAuth token via headless query${
        if suffix == "" then "" else " (${suffix})"
      }";
      serviceConfig = {
        Type = "oneshot";
        User = username;
        Group = "users";
        ExecStart = tokenRefreshScript;
        Environment = [
          "HOME=/home/${username}"
          "PATH=/etc/profiles/per-user/${username}/bin:/run/current-system/sw/bin:/usr/bin:/bin"
        ]
        ++ (if configDir == null then [ ] else [ "CLAUDE_CONFIG_DIR=${configDir}" ]);
      };
    };

    systemd.timers."claude-token-refresh${suffix}" = {
      description = "Periodic Claude Code OAuth token refresh timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = onBootSec;
        OnUnitActiveSec = "30min";
        Persistent = true;
      };
    };

    systemd.services."claude-oauth-extract${suffix}" = {
      description = "Extract Claude Code OAuth access token to ${oauthPath}";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = username;
        Group = "users";
        # /run/${oauthDirName}, kept after exit by RuntimeDirectoryPreserve.
        RuntimeDirectory = oauthDirName;
        RuntimeDirectoryMode = "0755";
        RuntimeDirectoryPreserve = "yes";
        ExecStart = extractScript;
      };
    };

    systemd.paths."claude-oauth-extract${suffix}" = {
      description = "Watch Claude credentials.json for OAuth token changes";
      wantedBy = [ "multi-user.target" ];
      pathConfig = {
        # Every candidate, not just the owner — a refresh can land in either dir.
        PathChanged = credentialsFiles;
        Unit = "claude-oauth-extract${suffix}.service";
        TriggerLimitIntervalSec = 0;
      };
    };
  };
}
