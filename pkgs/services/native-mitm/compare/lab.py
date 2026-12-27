"""A private network with TLS origins and one proxy, for compare.py and bench.py.

Runs inside `unshare -Urnm`: nothing here touches the host. The client sits in its own
network namespace behind a veth named tailscale0, so transparent mode goes through the
same iptables REDIRECT as on rpi5.
"""

import ctypes
import datetime
import os
import re
import socket
import ssl
import subprocess
import threading
import time
from pathlib import Path

HOSTS = {
    "api.anthropic.com": "10.9.0.1",
    "ai.gate-mintaka.ts.net": "10.9.0.2",
    "openrouter.ai": "10.9.0.3",
    "lc.lydia-app.com": "10.9.0.4",
    "plus.arkose.com": "10.9.0.5",
    "other.test": "10.9.0.6",
    # Served with a certificate for another name / from an unknown CA.
    "wrongname.lydia-app.com": "10.9.0.7",
    "badca.lydia-app.com": "10.9.0.8",
    # Nothing listens there.
    "dead.lydia-app.com": "10.9.0.9",
}
SHIM_PORT, TPROXY_PORT = 18888, 8889


def sh(cmd):
    subprocess.run(cmd, shell=True, check=True)


def make_ca(name):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID

    now = datetime.datetime.now(datetime.UTC)
    day = datetime.timedelta(days=1)

    def dn(cn):
        return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])

    key = ec.generate_private_key(ec.SECP256R1())
    ca = (
        x509.CertificateBuilder()
        .subject_name(dn(name))
        .issuer_name(dn(name))
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - day)
        .not_valid_after(now + 30 * day)
        .add_extension(x509.BasicConstraints(True, None), True)
        .add_extension(
            x509.KeyUsage(*[False] * 5, True, True, False, False), critical=True
        )
        .add_extension(
            x509.SubjectKeyIdentifier.from_public_key(key.public_key()), False
        )
        .sign(key, hashes.SHA256())
    )

    def issue(path, host):
        k = ec.generate_private_key(ec.SECP256R1())
        c = (
            x509.CertificateBuilder()
            .subject_name(dn(host))
            .issuer_name(dn(name))
            .public_key(k.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - day)
            .not_valid_after(now + 30 * day)
            .add_extension(x509.SubjectAlternativeName([x509.DNSName(host)]), False)
            .add_extension(
                x509.AuthorityKeyIdentifier.from_issuer_public_key(key.public_key()),
                False,
            )
            .sign(key, hashes.SHA256())
        )
        path.write_bytes(
            k.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            )
            + c.public_bytes(serialization.Encoding.PEM)
        )

    return ca.public_bytes(serialization.Encoding.PEM), issue


class Lab:
    def __init__(self, tmp: Path):
        self.tmp = tmp
        self.procs = []
        sh("mount -t tmpfs none /run && mkdir -p /run/netns")
        sh("mount -t tmpfs none /var/lib && mkdir -p /var/lib/arkose-sync")
        hosts = "127.0.0.1 localhost\n" + "".join(
            f"{ip} {h}\n" for h, ip in HOSTS.items()
        )
        (tmp / "hosts").write_text(hosts)
        # /etc/hosts may be a link into the store: cover its target.
        sh(f"mount --bind {tmp}/hosts $(readlink -f /etc/hosts)")
        (tmp / "nsswitch.conf").write_text("hosts: files\n")
        sh(f"mount --bind {tmp}/nsswitch.conf $(readlink -f /etc/nsswitch.conf)")
        sh("ip link set lo up")
        for ip in HOSTS.values():
            sh(f"ip addr add {ip}/32 dev lo")
        sh("ip netns add client")
        sh("ip link add tailscale0 type veth peer name eth0 netns client")
        sh("ip addr add 10.8.0.1/24 dev tailscale0 && ip link set tailscale0 up")
        sh(
            "ip -n client addr add 10.8.0.2/24 dev eth0 && ip -n client link set eth0 up"
        )
        sh("ip -n client link set lo up && ip -n client route add default via 10.8.0.1")
        # The rule tailnet-mitm.nix installs.
        sh(
            "iptables -t nat -A PREROUTING -i tailscale0 -s 10.8.0.2 -p tcp --dport 443"
            f" -j REDIRECT --to-port {TPROXY_PORT}"
        )
        self.ca_pem, self.issue = make_ca("Origin CA")
        (tmp / "origin-ca.pem").write_bytes(self.ca_pem)
        for h in HOSTS:
            self.issue(tmp / f"{h}.pem", "else.test" if h.startswith("wrong") else h)
        _, bad = make_ca("Unknown CA")
        bad(tmp / "badca.lydia-app.com.pem", "badca.lydia-app.com")

    def connect(self, ip, port, netns=None, timeout=15):
        """A TCP socket living in `netns`."""
        out = []

        def run():
            try:
                if netns:
                    fd = os.open(f"/run/netns/{netns}", os.O_RDONLY)
                    if ctypes.CDLL(None, use_errno=True).setns(fd, 0x40000000):
                        raise OSError(ctypes.get_errno(), "setns")
                    os.close(fd)
                out.append(socket.create_connection((ip, port), timeout=timeout))
                out[0].setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError as e:
                out.append(e)

        t = threading.Thread(target=run)
        t.start()
        t.join()
        if isinstance(out[0], Exception):
            raise out[0]
        return out[0]

    def start_proxies(self, which, repo: Path, native: str):
        """The shim and tailnet-mitm, with the arguments their Nix modules give them."""
        shim, state = self.tmp / "shim", Path("/var/lib/sumeria-mitm")
        state.mkdir()
        env = {
            **os.environ,
            "PYTHONUNBUFFERED": "1",
            "SUMERIA_TOKEN_FILE": f"{state}/tokens.json",
        }
        lib = repo / "hosts/rpi5/scripts/lib/nicos_scripts/mitm"
        allow = [
            r"^(plus\.arkose\.com|(www\.)?sboulder\.com):",
            r"^openrouter\.ai:",
            r"lydia-app\.com|sumeria\.eu",
        ]
        ca = self.tmp / "origin-ca.pem"
        if which == "mitmproxy":
            nix = (repo / "hosts/rpi5/finance/sumeria-mitm.nix").read_text()
            addon = re.search(
                r'"sumeria-token-extractor.py" \'\'\n(.*?)\n  \'\';', nix, re.S
            ).group(1)
            addon = "\n".join(line[4:] for line in addon.split("\n"))
            addon = addon.replace("${apiDomain}", "lydia-app.com").replace(
                "${docsHost}", "api.sumeria.eu"
            )
            (self.tmp / "sumeria.py").write_text(addon)
            trust = ["--set", f"ssl_verify_upstream_trusted_ca={ca}"]
            cmds = {
                "shim": ["mitmdump", "--set", f"confdir={shim}", "--listen-host"]
                + ["127.0.0.1", "-p", str(SHIM_PORT)]
                + ["--set", r"allow_hosts=api\.anthropic\.com"]
                + ["-s", str(repo / "home/claude-aperture-shim/aperture_shim.py")]
                + trust,
                "tailnet": ["mitmdump", "--mode", "transparent", "-p"]
                + [str(TPROXY_PORT), "--allow-hosts"]
                + ["|".join(f"({a})" for a in allow)]
                + ["--set", f"confdir={state}/mitmproxy", "--set", "block_global=false"]
                + ["-s", f"{lib}/arkose.py", "-s", f"{lib}/openrouter.py"]
                + ["-s", f"{self.tmp}/sumeria.py"]
                + trust,
            }
        else:
            cmds = {
                "shim": [native, "--mode", "explicit"]
                + ["--listen", f"127.0.0.1:{SHIM_PORT}", "--confdir", str(shim)]
                + ["--trusted-ca", str(ca), "--allow-hosts", r"api\.anthropic\.com"]
                + ["--aperture", "https://ai.gate-mintaka.ts.net"],
                "tailnet": [native, "--mode", "transparent"]
                + ["--listen", f"0.0.0.0:{TPROXY_PORT}"]
                + ["--confdir", f"{state}/mitmproxy", "--trusted-ca", str(ca)]
                + [x for a in allow for x in ("--allow-hosts", a)]
                + ["--openrouter-gate", "127.0.0.1:4001"]
                + ["--sumeria-tokens", f"{state}/tokens.json"]
                + ["--arkose-token", "/var/lib/arkose-sync/token.json"],
            }
        self.pids = {}
        for name, cmd in cmds.items():
            log = open(self.tmp / f"{name}.log", "wb")
            p = subprocess.Popen(cmd, stdout=log, stderr=log, env=env)
            self.procs.append(p)
            self.pids[name] = p.pid
        self.cas = {
            "shim": shim / "mitmproxy-ca-cert.pem",
            "tailnet": state / "mitmproxy/mitmproxy-ca-cert.pem",
        }
        for port, ca in ((SHIM_PORT, "shim"), (TPROXY_PORT, "tailnet")):
            end = time.time() + 30
            while True:
                try:
                    assert self.cas[ca].exists()
                    socket.create_connection(("127.0.0.1", port), 1).close()
                    break
                except (OSError, AssertionError):
                    if time.time() > end:
                        raise SystemExit((self.tmp / f"{ca}.log").read_text()) from None
                    time.sleep(0.05)

    def memory(self, name):
        s = Path(f"/proc/{self.pids[name]}/status").read_text()
        return {
            k: int(re.search(rf"{k}:\s+(\d+)", s).group(1)) for k in ("VmRSS", "VmHWM")
        }

    def client_tls(self, sock, ca, host, alpn, sni=True):
        c = ssl.create_default_context(cafile=str(ca))
        if alpn:
            c.set_alpn_protocols(alpn)
        if not sni:
            c.check_hostname = False
        return c.wrap_socket(sock, server_hostname=host if sni else None)

    def stop(self):
        for p in self.procs:
            p.terminate()
        for p in self.procs:
            p.wait()
