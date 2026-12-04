# findmy: where my OpenHaystack-style Find My tags (hosts/steamdeck/findmy-advertise.py)
# were last seen, fetched on demand with FindMy.py; `findmy map` adds a web map, which
# also shows the iCloud devices (`findmy icloud-login` + `icloud-link`, via pyicloud).
#
# Since 2026-10 Apple gives the Find My token only to a macOS identity, and macOS 27
# refuses AOSKit to third-party callers. So the anisette comes from Apple's macOS 26
# `adid` run under Unicorn (sacca97's emulator), via the unmerged FindMy.py#279 and
# Anisette.py#6, pinned to the reviewed commits. Drop the pins once they are released.
{
  fetchFromGitHub,
  python3Packages,
  runCommand,
}:
let
  # macless-haystack's prebuilt web app (AGPL-3.0), served by `findmy map`.
  # It loads CanvasKit from gstatic by default; the build ships it, so use that.
  macless-web =
    runCommand "macless-haystack-web"
      {
        # no-renovate: the gh-pages build of the reviewed v2.7.2 release
        src = fetchFromGitHub {
          owner = "dchristl";
          repo = "macless-haystack";
          rev = "d1c20cab381ac35f7c322f6b867e83bf4c446c91";
          hash = "sha256-1AEa9j59QVSgHlbkBgkoaqgAOVVIr5wWvm2LTzvndCw=";
        };
      }
      ''
        cp -r $src $out
        chmod -R u+w $out
        substituteInPlace $out/flutter_bootstrap.js \
          --replace-fail '"engineRevision":' '"useLocalCanvasKit":true,"engineRevision":'
        # Default endpoint = the page's own origin, so the iPhone works with no settings.
        substituteInPlace $out/main.dart.js --replace-fail '"http://localhost:6176"' '"/"'
      '';

  macos-adi-emulator = python3Packages.buildPythonPackage {
    pname = "macos-adi-emulator";
    version = "0.1.0-unstable-2026-10-27";
    pyproject = true;
    # no-renovate: reviewed commit; upgrade only after re-reviewing the emulator
    src = fetchFromGitHub {
      owner = "sacca97";
      repo = "os-findmy-e";
      rev = "d4d2a832baf47d1cf43d989879950ac2aec45f47";
      hash = "sha256-SxbcC0gbR4+Y04p79/tJ/sNl4UjLlhovDt6VIdP9gT4=";
    };
    sourceRoot = "source/macOS-ADI-emulator";
    build-system = [ python3Packages.setuptools ];
    dependencies = with python3Packages; [
      certifi
      unicorn
    ];
    pythonImportsCheck = [ "macos_adi_emulator" ];
  };

  anisette = python3Packages.buildPythonPackage {
    pname = "anisette";
    version = "1.2.4";
    pyproject = true;
    # malmeloo/Anisette.py#6 (new macOS ADI backend)
    # no-renovate: reviewed PR head; switch to PyPI once released
    src = fetchFromGitHub {
      owner = "sacca97";
      repo = "Anisette.py";
      rev = "627c9c663062bd872182b653113759c9d66b7e13";
      hash = "sha256-uanogVfzYZzwjpYhYfbRjfTKXOi6Gtp2Qx9+i9sojKM=";
    };
    env.SETUPTOOLS_SCM_PRETEND_VERSION = "1.2.4";
    build-system = with python3Packages; [
      setuptools
      setuptools-scm
    ];
    # The git URL dependency is the emulator above; the rest only serve the CLI/server.
    pythonRemoveDeps = [
      "macOS-ADI-emulator"
      "typer"
      "rich"
      "fastapi"
      "granian"
    ];
    pythonRelaxDeps = [ "pyelftools" ];
    dependencies = [
      macos-adi-emulator
    ]
    ++ (with python3Packages; [
      httpx
      pyelftools
      typing-extensions
      unicorn
      websockets
    ]);
    pythonImportsCheck = [ "anisette" ];
  };

  findmy = python3Packages.buildPythonPackage {
    pname = "findmy";
    version = "0.10.2";
    pyproject = true;
    # malmeloo/FindMy.py#279 (fixes for the macOS anisette backend)
    # no-renovate: reviewed PR head; switch to PyPI once released
    src = fetchFromGitHub {
      owner = "sacca97";
      repo = "FindMy.py";
      rev = "f2d24c86c3357f93cc19dd605fa9dc34d6d1b1c6";
      hash = "sha256-6iqjZ4QR48z5CnhIchz8oMe6slCDO63QmieNVWedJoc=";
    };
    env.SETUPTOOLS_SCM_PRETEND_VERSION = "0.10.2";
    # Apple's edge answers 503 to Grand Slam requests without the machine ID header
    # (reported on FindMy.py#279, 2026-11-29).
    postPatch = ''
      substituteInPlace findmy/reports/account.py --replace-fail \
        '"X-MMe-Client-Info": self._anisette.client,' \
        '"X-MMe-Client-Info": self._anisette.client, "X-Apple-I-MD-M": cpd["X-Apple-I-MD-M"],'
    '';
    build-system = with python3Packages; [
      setuptools
      setuptools-scm
    ];
    # nixpkgs has bleak 2.1 (wants >=3.0.2); bleak only serves the BLE scanner, unused here.
    pythonRelaxDeps = [ "bleak" ];
    dependencies = [
      anisette
    ]
    ++ (with python3Packages; [
      aiohttp
      beautifulsoup4
      bleak
      cryptography
      srp
      typing-extensions
    ]);
    pythonImportsCheck = [ "findmy" ];
  };
in
python3Packages.buildPythonApplication {
  pname = "findmy";
  version = "0.4.0";
  format = "other";
  dontUnpack = true;
  # pyicloud: iCloud's Find My (icloud.com/find) for iPhones, Macs and AirPods.
  dependencies = [
    findmy
    python3Packages.pyicloud
  ];
  installPhase = ''
    install -Dm755 ${./findmy.py} $out/bin/findmy
  '';
  makeWrapperArgs = [
    "--set"
    "FINDMY_WEB"
    "${macless-web}"
  ];
  meta = {
    description = "Locate my OpenHaystack-style Find My tags";
    mainProgram = "findmy";
    platforms = [
      "aarch64-darwin"
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
}
