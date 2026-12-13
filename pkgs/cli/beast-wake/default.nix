# `beast-wake` (see beast-wake.sh). WOL only works from beast's LAN, i.e. the rpi5:
# elsewhere pass `lanHost = "rpi5"` and the command runs the rpi5's copy over ssh.
{
  writeShellApplication,
  wakeonlan,
  openssh,
  coreutils,
  lanHost ? null, # not `via`: callPackage would fill that with pkgs.via
}:
writeShellApplication (
  if lanHost == null then
    {
      name = "beast-wake";
      runtimeInputs = [
        wakeonlan
        openssh
        coreutils
      ];
      text = builtins.readFile ./beast-wake.sh;
    }
  else
    {
      name = "beast-wake";
      runtimeInputs = [ openssh ];
      text = ''exec ssh ${lanHost} beast-wake "$@"'';
    }
)
