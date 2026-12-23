# nic-rom-tiles: put RetroDECK ROMs in Steam's library, with Steam running.
# README: "Adding a game".
{ pkgs, ... }:
{
  home.packages = [
    (pkgs.writers.writePython3Bin "nic-rom-tiles" {
      libraries = [ pkgs.python3Packages.aiohttp ];
      flakeIgnore = [
        "E203"
        "E501"
        "W503"
      ]; # treefmt formats with black (88 columns)
    } (builtins.readFile ./rom-tiles.py))
  ];
}
