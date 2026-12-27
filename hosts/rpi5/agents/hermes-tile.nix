# Hermes's homepage tile. Hermes itself is a home-manager user unit
# (hermes/hermes.nix), and `nic.externalTiles` is a NixOS option, so the tile
# lives here. Backend health tile, no link: Hermes is driven from Telegram. A
# cron job that errors or gets auto-paused is otherwise silent — see fetch_hermes.
{ tileStat, ... }:
{
  nic.externalTiles = [
    {
      order = 340;
      tile = {
        name = "Hermes";
        icon = "mdi-robot-happy-outline";
        group = "Dev & AI";
        description = "Agent cron jobs (all profiles)";
        stats = {
          key = "hermes";
          fields = [
            (tileStat "jobs" "Jobs" "number")
            (tileStat "paused" "Paused" "number")
            (tileStat "failing" "Failing" "number")
          ];
        };
      };
    }
  ];
}
