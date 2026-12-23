# Firefox/Zen extension: unloads background tabs of `host` after `idleMinutes`.
# The tab stays in the sidebar and reloads on click. An open page keeps its
# connection to a socket-activated app on the Pi, which then never sleeps (an
# Immich tab keeps ~400 MB of the 4 GB in use). Zen itself unloads tabs only
# when the Mac is short of memory. Unsigned, like homepage-newtab.
{
  lib,
  runCommand,
  zip,
  host,
  idleMinutes ? 30,
}:
runCommand "unload-idle-tabs.xpi" { nativeBuildInputs = [ zip ]; } ''
  substitute ${./manifest.json} manifest.json --replace-fail @HOST@ ${lib.escapeShellArg host}
  substitute ${./background.js} background.js \
    --replace-fail @HOST@ ${lib.escapeShellArg host} \
    --replace-fail @IDLE_MINUTES@ ${toString idleMinutes}
  zip -q -X $out manifest.json background.js
''
