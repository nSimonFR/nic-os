# ppaglier/voltalis-homeassistant, wired in hosts/rpi5/home-assistant/default.nix.
# `python3Packages` must be Home Assistant's own set so the ABI matches.
{
  buildHomeAssistantComponent,
  python3Packages,
}:

let
  pin = import ../pins.nix "ha-voltalis-src";
in
buildHomeAssistantComponent {
  owner = "ppaglier";
  domain = "voltalis";
  inherit (pin) version src;
  dependencies = with python3Packages; [
    aiohttp
    pydantic
  ];
}
