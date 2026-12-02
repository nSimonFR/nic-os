let
  nsimon-age = "age1x99u04m887emqp9dp44r4ey8ky8m8gtuwx07z2fm89u8xu6jfa2sxjux9w";
  nsimon-ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBZ7wzLFXmWeZ52SWjvsfXSZr+LbvpZYt/EE/tzVZnFd";
  # BeAsT's SSH host key (`/etc/ssh/ssh_host_ed25519_key`, root-only): what it decrypts with.
  beast-host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAII78qDGJhZ9i2wh6JFuK0f+W4+oNS2xbyqbMEp3EV4QQ";
in
{
  "cachix-agent-token.age".publicKeys = [
    nsimon-age
    nsimon-ed25519
    beast-host
  ];
}
