# Firefox/Zen extension: the new tab shows `url` in a full-page frame. The tab
# keeps the extension's own URL, so the browser leaves the address bar empty
# and focused, and typing after ⌘T searches as in a plain new tab. A redirect
# (as New Tab Homepage does) put the homepage URL in the focused bar instead,
# and typed text landed inside it. Unsigned: only for builds that allow that
# (Zen sets MOZ_REQUIRE_SIGNING off).
{
  lib,
  runCommand,
  zip,
  url,
}:
runCommand "homepage-newtab.xpi" { nativeBuildInputs = [ zip ]; } ''
  cp ${./manifest.json} manifest.json
  substitute ${./newtab.html} newtab.html --replace-fail @URL@ ${lib.escapeShellArg url}
  zip -q -X $out manifest.json newtab.html
''
