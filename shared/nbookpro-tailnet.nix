# nbookpro on the personal tailnet: its address, its node name, and the ports
# tailmux serves to the tailnet. Read by nbookpro (tailmux config and the
# services behind it) and by rpi5 (the services that call the Mac).
# tailmux nodes only accept what is listed here (TCP and HTTP(S); no UDP, so no
# mosh, and no Funnel).
{
  # Pinned in the Tailscale admin console.
  ip = "100.78.185.89";
  # Kept from the former Tailscale-app node: rpi5 reaches the Mac by this name.
  hostname = "macbook-pro-appleosx-15";
  # The Mac's login account (Trusk's MDM creates it; the servers' account is nsimon).
  # Same value as macUsername in flake.nix.
  user = "nicolas.simon";

  # name = { port = <tailnet port>; local = <port on the Mac>; https = true
  # when tailmux terminates TLS for it }.
  serve = {
    ssh = {
      port = 22;
      local = 22;
    }; # ssh, pbpaste from rpi5
    linear-t3-relay-nsimon = {
      port = 8787;
      local = 8787;
    }; # via rpi5's path-mux (front-proxy.nix)
    linear-t3-relay-work = {
      port = 8788;
      local = 8788;
    };
    omlx = {
      port = 8443;
      local = 8000;
      https = true;
    }; # oMLX, a provider of rpi5's tiny-llm-gate
    t3code = {
      port = 8910;
      local = 3773;
      https = true;
    }; # the desktop app's T3 Code server
    mautrix-imessage = {
      port = 29345;
      local = 29345;
    }; # appservice, pushed to by rpi5's Tuwunel
    kdeconnect = {
      port = 1716;
      local = 1716;
    }; # peers answer the Mac's UDP hello on this port (shared/kdeconnect-home.nix)
  };
}
