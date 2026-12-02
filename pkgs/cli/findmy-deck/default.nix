# findmy-deck: where the Steam Deck's Find My tag (hosts/steamdeck/findmy-advertise.py)
# was last seen, fetched on demand with FindMy.py. macOS only: Apple gives the
# Find My token only to a real Apple device, so it signs in with the Mac's own
# anisette (native_anisette.py) instead of an anisette server.
{ python3Packages }:
let
  anisette = python3Packages.buildPythonPackage rec {
    pname = "anisette";
    # renovate: datasource=pypi depName=anisette
    version = "1.2.4";
    pyproject = true;
    src = python3Packages.fetchPypi {
      inherit pname version;
      hash = "sha256-Bhhm8F/b3imQ0uJhdFcmSiDKEmeSF5Qbs4tf7+9JLmI=";
    };
    build-system = with python3Packages; [
      setuptools
      setuptools-scm
    ];
    dependencies = with python3Packages; [
      certifi
      fs
      pyelftools
      typing-extensions
      unicorn
      urllib3
    ];
    pythonImportsCheck = [ "anisette" ];
  };

  findmy = python3Packages.buildPythonPackage rec {
    pname = "findmy";
    # renovate: datasource=pypi depName=findmy
    version = "0.10.2";
    pyproject = true;
    src = python3Packages.fetchPypi {
      inherit pname version;
      hash = "sha256-Y8XpDNHXtFMzs9u5Q6eNGF3HuYnW9WvZzBWRd7wFB/s=";
    };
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
  pname = "findmy-deck";
  version = "0.1.0";
  format = "other";
  dontUnpack = true;
  dependencies = [
    findmy
  ]
  ++ (with python3Packages; [
    pyobjc-core
    pyobjc-framework-Cocoa
  ]);
  installPhase = ''
    install -Dm644 ${./native_anisette.py} $out/${python3Packages.python.sitePackages}/native_anisette.py
    install -Dm755 ${./findmy_deck.py} $out/bin/findmy-deck
  '';
  meta = {
    description = "Last known locations of the Steam Deck's Find My tag";
    mainProgram = "findmy-deck";
    platforms = [ "aarch64-darwin" ];
  };
}
