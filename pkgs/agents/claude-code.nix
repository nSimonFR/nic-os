# claude-code, pinned ahead of nixpkgs: the server gates models on the client version
# (claude-opus-5-5 needs 2.1.280).
#
# This attrset replaces nixpkgs' whole manifest. A Nix literal, because Renovate only reads
# pkgs/**/*.nix. Checksums come from
#   https://downloads.claude.ai/claude-code-releases/<version>/manifest.zst.json
# and scripts/nix-fix-hashes.py --write updates them.
{ claude-code }:

claude-code.override {
  manifest = {
    # renovate: datasource=npm depName=@anthropic-ai/claude-code
    version = "2.1.358";
    platforms = {
      # aarch64-darwin — nBookPro
      "darwin-arm64" = {
        binary = "claude.zst";
        checksum = "10d701d71c8f1905ae74e59ce61f726a2a2e728f4759c0d3d8e700e15ea6d817";
      };
      # aarch64-linux — rpi5
      "linux-arm64" = {
        binary = "claude.zst";
        checksum = "06b31a022bdd171be6f45e47456ef284a6f0219c697a7ca806373a8c97e5d3fa";
      };
      # x86_64-linux — BeAsT
      "linux-x64" = {
        binary = "claude.zst";
        checksum = "b6c7bb2d1f4e027908d26d995486368c4e28b394a9f2534d3dadfbc1660b3612";
      };
    };
  };
}
