# agent-browser (vercel-labs): a Rust CLI driving Chromium over CDP, used by Cyrus
# (hosts/rpi5/agents/cyrus.nix, `enableBrowserUse`).
#
# npm tarballs with fetchurl: the package is a prebuilt binary per platform, with nothing to
# lock. Its Chrome download can't run on NixOS; AGENT_BROWSER_EXECUTABLE_PATH points at
# nixpkgs' chromium.
#
# After a Renovate bump: scripts/nix-fix-hashes.py --write pkgs/agents/agent-browser.nix
{
  lib,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
}:
let
  # renovate: datasource=npm depName=agent-browser
  version = "0.45.1";
in
stdenvNoCC.mkDerivation {
  pname = "agent-browser";
  inherit version;

  # Since 0.43 the main tarball holds only the launcher and skill docs; the binary is in
  # @agent-browser/cli-<platform>. Only aarch64-linux is fetched. Both URLs stay literal for
  # scripts/nix-fix-hashes.py, and `name` carries the version so a stale hash can't resolve to
  # the old path (pkgs/README.md, "Fixed-output names").
  src = fetchurl {
    name = "agent-browser-${version}.tgz";
    url = "https://registry.npmjs.org/agent-browser/-/agent-browser-${version}.tgz";
    hash = "sha256-pTJC/KyXCep5VybaFNYiotzdEaeqfIJ0nOFlEc5DBSY=";
  };
  binary = fetchurl {
    name = "agent-browser-cli-linux-arm64-gnu-${version}.tgz";
    url = "https://registry.npmjs.org/@agent-browser/cli-linux-arm64-gnu/-/cli-linux-arm64-gnu-${version}.tgz";
    hash = "sha256-HTRDWB0sHm2OJYQSNcjDLCLkpr6xS+g98EAPQUjhAKA=";
  };

  # The Rust binary needs only glibc (libc/libm/libpthread/libdl), but it is
  # linked against the generic /lib/ld-linux loader, so the interpreter still
  # has to be rewritten. autoPatchelfHook does both.
  nativeBuildInputs = lib.optional stdenvNoCC.hostPlatform.isLinux autoPatchelfHook;

  installPhase = ''
    runHook preInstall

    tar -xzf $binary --strip-components=2 package/bin/agent-browser
    install -Dm755 agent-browser $out/bin/agent-browser

    # The tarball also ships the agent-facing skill docs the CLI's own
    # AGENT_BROWSER_SKILLS_DIR points at. Small, and useful to hand to an agent.
    # skills/agent-browser (Cyrus's user skill, hosts/rpi5/agents/cyrus.nix) was
    # dropped upstream in 0.43; skill-data/core is the skill it pointed to.
    mkdir -p $out/share/agent-browser/skills
    cp -r skill-data $out/share/agent-browser/skill-data
    cp -r skill-data/core $out/share/agent-browser/skills/agent-browser

    runHook postInstall
  '';

  # `--version` exercises the patched interpreter without needing a browser.
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/agent-browser --version | grep -qF '${version}'
    runHook postInstallCheck
  '';

  meta = {
    description = "Browser automation CLI for AI agents";
    homepage = "https://github.com/vercel-labs/agent-browser";
    license = lib.licenses.asl20;
    mainProgram = "agent-browser";
    platforms = [ "aarch64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
