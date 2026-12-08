{
  lib,
  buildGo126Module,
}:

let
  pin = import ../pins.nix "goplaces-src";
in

# v0.4.3 go.mod requires Go ≥1.25.10; nixpkgs 25.11 default Go (1.25.9)
# is too old, hence buildGo126Module.
buildGo126Module {
  pname = "goplaces";
  inherit (pin) version src;
  vendorHash = "sha256-eRAMY48Dr3ZHYgCfXeV4B8iMdaNmHaL4ZLtupCwTITA=";

  subPackages = [ "cmd/goplaces" ];

  ldflags = [
    "-s"
    "-w"
  ];

  meta = with lib; {
    description = "Modern Google Places CLI in Go";
    homepage = "https://github.com/steipete/goplaces";
    license = licenses.mit;
    mainProgram = "goplaces";
  };
}
