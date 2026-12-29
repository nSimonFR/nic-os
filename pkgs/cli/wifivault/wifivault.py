#!/usr/bin/env python3
"""wifivault: keep Wi-Fi passwords in sync between Bitwarden/Vaultwarden and every device's Wi-Fi manager.

The vault holds the reference copy. A network is a Login item with a custom field
`ssid` (username = SSID, password = PSK), stored in organization WIFIVAULT_ORG
(default "Wi-Fi") when this account belongs to it, otherwise in the personal vault.

  wifivault sync                        what a timer runs: confirm, export new, import missing
                                        (macOS keychain, NetworkManager or iwd, see --backend)
  wifivault list                        SSIDs stored in the vault (no passwords)
  wifivault mac-export [SSID ...]       Mac keychain -> vault (all saved networks if none given)
  wifivault mac-import [SSID ...]       vault -> Mac (saves the network, does not join it)
  wifivault nm-export  [SSID ...]       NetworkManager profiles -> vault
  wifivault nm-import  [SSID ...]       vault -> NetworkManager profiles (they autoconnect)
  wifivault iwd-export / iwd-import     same with iwd's /var/lib/iwd (root)
  wifivault mobileconfig [-o FILE]      Apple profile with every network, for an iPhone/iPad
  wifivault setup-org --owner EMAIL     create the organization and invite its human owner
  wifivault confirm                     give the org key to members who accepted the invite

Rules: the vault wins. Exports only add networks the vault lacks (--overwrite to
replace); imports make the device match the vault. Nothing is ever deleted.
Vault access: --server/--email or WIFIVAULT_SERVER/WIFIVAULT_EMAIL; master
password from WIFIVAULT_PASSWORD_FILE, WIFIVAULT_PASSWORD, or a prompt.
"""

import argparse
import base64
import getpass
import hashlib
import hmac
import json
import os
import platform
import plistlib
import re
import ssl
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid

from cryptography.hazmat.primitives import hashes, padding, serialization
from cryptography.hazmat.primitives.asymmetric import padding as apad, rsa
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.kdf.hkdf import HKDFExpand

b64e = lambda b: base64.b64encode(b).decode()
OAEP = apad.OAEP(apad.MGF1(hashes.SHA1()), hashes.SHA1(), None)
STATE = os.path.join(
    os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"),
    "wifivault",
    "state.json",
)


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def ci(d, key, default=None):
    """Vaultwarden/Bitwarden JSON is camelCase or PascalCase depending on the version."""
    if d is None:
        return default
    for k, v in d.items():
        if k.lower() == key.lower():
            return v
    return default


class VaultError(Exception):
    pass


# ---------------------------------------------------------------- Bitwarden crypto


def enc(key64, data: bytes) -> str:
    iv = os.urandom(16)
    p = padding.PKCS7(128).padder()
    e = Cipher(algorithms.AES(key64[:32]), modes.CBC(iv)).encryptor()
    ct = e.update(p.update(data) + p.finalize()) + e.finalize()
    mac = hmac.new(key64[32:], iv + ct, hashlib.sha256).digest()
    return f"2.{b64e(iv)}|{b64e(ct)}|{b64e(mac)}"


def dec(key64, s: str) -> bytes:
    kind, rest = s.split(".", 1)
    if kind != "2":
        raise VaultError(f"unsupported EncString type {kind}")
    iv, ct, mac = (base64.b64decode(x) for x in rest.split("|"))
    if not hmac.compare_digest(
        hmac.new(key64[32:], iv + ct, hashlib.sha256).digest(), mac
    ):
        raise VaultError("EncString MAC mismatch")
    d = Cipher(algorithms.AES(key64[:32]), modes.CBC(iv)).decryptor()
    u = padding.PKCS7(128).unpadder()
    return u.update(d.update(ct) + d.finalize()) + u.finalize()


def dec_str(key64, s):
    return dec(key64, s).decode() if s else None


def rsa_enc(public_der_b64, data):
    pub = serialization.load_der_public_key(base64.b64decode(public_der_b64))
    return "4." + b64e(pub.encrypt(data, OAEP))


def stretch(mk):
    return HKDFExpand(hashes.SHA256(), 32, b"enc").derive(mk) + HKDFExpand(
        hashes.SHA256(), 32, b"mac"
    ).derive(mk)


def master_key(password, email, kdf):
    email = email.strip().lower()
    if ci(kdf, "kdf", 0) == 0:
        return hashlib.pbkdf2_hmac(
            "sha256", password.encode(), email.encode(), ci(kdf, "kdfIterations"), 32
        )
    from argon2.low_level import Type, hash_secret_raw  # Argon2id accounts

    return hash_secret_raw(
        password.encode(),
        hashlib.sha256(email.encode()).digest(),
        time_cost=ci(kdf, "kdfIterations"),
        memory_cost=ci(kdf, "kdfMemory") * 1024,
        parallelism=ci(kdf, "kdfParallelism"),
        hash_len=32,
        type=Type.ID,
    )


# ---------------------------------------------------------------- vault client


class Vault:
    def __init__(self, server, email, password, org_name="Wi-Fi"):
        self.server, self.email, self.org_name = server.rstrip("/"), email, org_name
        self.ctx = ssl.create_default_context()
        self.token = None
        kdf = self.req("POST", "/identity/accounts/prelogin", {"email": email})
        mk = master_key(password, email, kdf)
        tok = self.req(
            "POST",
            "/identity/connect/token",
            form={
                "grant_type": "password",
                "username": email,
                "password": b64e(
                    hashlib.pbkdf2_hmac("sha256", mk, password.encode(), 1, 32)
                ),
                "scope": "api offline_access",
                "client_id": "cli",
                "deviceType": "8",
                # fixed per host, so Vaultwarden mails a new-device notice once, not every run
                "deviceIdentifier": str(
                    uuid.uuid5(uuid.NAMESPACE_DNS, f"wifivault-{platform.node()}")
                ),
                "deviceName": "wifivault",
            },
        )
        self.token = tok["access_token"]
        self.user_key = dec(stretch(mk), ci(tok, "Key"))
        self.sync()

    def req(self, method, path, body=None, form=None):
        headers = {
            "Accept": "application/json",
            "Device-Type": "8",
            # Vaultwarden 1.38 answers 400 version_header_missing without these
            "Bitwarden-Client-Name": "cli",
            "Bitwarden-Client-Version": "2025.12.0",
        }
        data = None
        if form is not None:
            data, headers["Content-Type"] = (
                urllib.parse.urlencode(form).encode(),
                "application/x-www-form-urlencoded",
            )
        elif body is not None:
            data, headers["Content-Type"] = (
                json.dumps(body).encode(),
                "application/json",
            )
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        r = urllib.request.Request(
            self.server + path, data=data, headers=headers, method=method
        )
        try:
            with urllib.request.urlopen(r, context=self.ctx, timeout=30) as resp:
                raw = resp.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as e:
            raise VaultError(f"{method} {path} -> {e.code}: {e.read().decode()[:300]}")
        except urllib.error.URLError as e:
            raise VaultError(f"{self.server} unreachable: {e.reason}")

    def sync(self):
        s = self.req("GET", "/api/sync?excludeDomains=true")
        prof = ci(s, "profile")
        self.user_id = ci(prof, "id")
        self.private_key = serialization.load_der_private_key(
            dec(self.user_key, ci(prof, "privateKey")), None
        )
        self.org_keys, self.org_id, self.collection_id = {}, None, None
        for o in ci(prof, "organizations") or []:
            k = ci(o, "key")
            if k and k.startswith("4."):
                self.org_keys[ci(o, "id")] = self.private_key.decrypt(
                    base64.b64decode(k[2:]), OAEP
                )
                if ci(o, "name") == self.org_name:
                    self.org_id = ci(o, "id")
        if self.org_id:
            self.collection_id = next(
                (
                    ci(c, "id")
                    for c in ci(s, "collections") or []
                    if ci(c, "organizationId") == self.org_id
                ),
                None,
            )
        self.networks = {}
        for c in ci(s, "ciphers") or []:
            if ci(c, "type") != 1 or ci(c, "deletedDate") or ci(c, "deletedAt"):
                continue
            org = ci(c, "organizationId")
            base = self.org_keys.get(org) if org else self.user_key
            if base is None:
                continue
            key = dec(base, ci(c, "key")) if ci(c, "key") else base
            fields = {
                dec_str(key, ci(f, "name")): dec_str(key, ci(f, "value"))
                for f in ci(c, "fields") or []
            }
            ssid = fields.get("ssid")
            if not ssid or (
                ssid in self.networks
                and self.networks[ssid]["org"] == self.org_id
                and org != self.org_id
            ):
                continue  # the Wi-Fi org's copy wins over a stray personal duplicate
            login = ci(c, "login") or {}
            self.networks[ssid] = {
                "id": ci(c, "id"),
                "psk": dec_str(key, ci(login, "password")),
                "org": org,
                "name": dec_str(key, ci(c, "name")),
                "raw": c,
                "key": key,
                "security": fields.get("security", "WPA2"),
            }
        return self.networks

    def save(self, ssid, psk, security="WPA2"):
        """Create the network item (in the Wi-Fi org when there is one), or change its password."""
        cur = self.networks.get(ssid)
        if cur and cur["org"] and cur["org"] != self.org_id:
            raise VaultError(
                f"{ssid} lives in another organization; update it in Bitwarden"
            )
        org = cur["org"] if cur else self.org_id
        key = cur["key"] if cur else (self.org_keys[org] if org else self.user_key)
        item = {
            "type": 1,
            "organizationId": org,
            "encryptedFor": self.user_id,
            "folderId": None,
            "favorite": False,
            "reprompt": 0,
            "notes": None,
            "name": enc(key, f"Wi-Fi {ssid}".encode()),
            "login": {
                "username": enc(key, ssid.encode()),
                "password": enc(key, psk.encode()),
                "uris": None,
            },
            "fields": [
                {
                    "type": 0,
                    "name": enc(key, b"ssid"),
                    "value": enc(key, ssid.encode()),
                },
                {
                    "type": 0,
                    "name": enc(key, b"security"),
                    "value": enc(key, security.encode()),
                },
            ],
        }
        if (
            cur and cur["raw"]
        ):  # keep the item as it is (name, other fields, folder), change only the password
            raw = cur["raw"]
            item.update(
                name=ci(raw, "name"),
                notes=ci(raw, "notes"),
                folderId=ci(raw, "folderId"),
                favorite=ci(raw, "favorite"),
                fields=ci(raw, "fields"),
                login={
                    **{
                        k: v
                        for k, v in ci(raw, "login").items()
                        if k.lower() != "password"
                    },
                    "password": item["login"]["password"],
                },
            )
            if ci(raw, "key"):
                item["key"] = ci(raw, "key")
            self.req("PUT", f"/api/ciphers/{cur['id']}", item)
        elif org:
            self.req(
                "POST",
                "/api/ciphers/create",
                {"cipher": item, "collectionIds": [self.collection_id]},
            )
        else:
            self.req("POST", "/api/ciphers", item)
        self.networks[ssid] = {
            "psk": psk,
            "org": org,
            "key": key,
            "id": None,
            "name": f"Wi-Fi {ssid}",
            "raw": None,
            "security": security,
        }

    # ------------------------------------------------ organization

    def setup_org(self, owner):
        if not self.org_id:
            org_key = os.urandom(64)
            priv = rsa.generate_private_key(public_exponent=65537, key_size=2048)
            pub = priv.public_key().public_bytes(
                serialization.Encoding.DER,
                serialization.PublicFormat.SubjectPublicKeyInfo,
            )
            prv = priv.private_bytes(
                serialization.Encoding.DER,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            )
            my_pub = self.private_key.public_key().public_bytes(
                serialization.Encoding.DER,
                serialization.PublicFormat.SubjectPublicKeyInfo,
            )
            self.req(
                "POST",
                "/api/organizations",
                {
                    "name": self.org_name,
                    "billingEmail": self.email,
                    "planType": 0,
                    "key": rsa_enc(b64e(my_pub), org_key),
                    "collectionName": enc(org_key, self.org_name.encode()),
                    "keys": {
                        "publicKey": b64e(pub),
                        "encryptedPrivateKey": enc(org_key, prv),
                    },
                },
            )
            self.sync()
            log(f"created organization {self.org_name}")
        members = self.req("GET", f"/api/organizations/{self.org_id}/users")
        if any(
            (ci(m, "email") or "").lower() == owner.lower()
            for m in ci(members, "data") or []
        ):
            log(f"{owner} is already invited")
            return
        self.req(
            "POST",
            f"/api/organizations/{self.org_id}/users/invite",
            {
                "emails": [owner],
                "type": 0,
                "accessAll": True,
                "collections": [],
                "groups": [],
                "permissions": {},
            },
        )
        log(
            f"invited {owner} as owner: accept the e-mail, then `wifivault confirm` (sync does it too)"
        )

    def confirm_members(self):
        if not self.org_id:
            return
        for m in (
            ci(self.req("GET", f"/api/organizations/{self.org_id}/users"), "data") or []
        ):
            if ci(m, "status") != 1:  # 1 = accepted, waiting for the org key
                continue
            pub = ci(
                self.req("GET", f"/api/users/{ci(m, 'userId')}/public-key"), "publicKey"
            )
            self.req(
                "POST",
                f"/api/organizations/{self.org_id}/users/{ci(m, 'id')}/confirm",
                {"key": rsa_enc(pub, self.org_keys[self.org_id])},
            )
            log(f"confirmed {ci(m, 'email')} in {self.org_name}")


# ---------------------------------------------------------------- state (what not to ask again)


def load_state():
    try:
        return json.load(open(STATE))
    except (OSError, ValueError):
        return {"unreadable": {}}


def save_state(state):
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
    os.replace(tmp, STATE)


# ---------------------------------------------------------------- macOS

NETWORKSETUP, SECURITY = (
    "/usr/sbin/networksetup",
    "/usr/bin/security",
)  # absolute: GUI shells may lack /usr/sbin
AIRPORT = "AirPort network password"


def mac_wifi_device():
    out = subprocess.run(
        [NETWORKSETUP, "-listallhardwareports"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    m = re.search(r"Hardware Port: Wi-Fi\nDevice: (\S+)", out)
    if not m:
        raise VaultError("no Wi-Fi interface on this Mac")
    return m.group(1)


def mac_saved_networks(dev):
    out = subprocess.run(
        [NETWORKSETUP, "-listpreferredwirelessnetworks", dev],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    return [line.strip() for line in out.splitlines()[1:] if line.strip()]


def mac_keychain_of(ssid):
    """Where the network's password item lives (metadata only: no prompt), or None for open networks."""
    for keychain in (["/Library/Keychains/System.keychain"], []):
        r = subprocess.run(
            [SECURITY, "find-generic-password", "-D", AIRPORT, "-a", ssid, *keychain],
            capture_output=True,
            text=True,
        )
        if r.returncode == 0:
            m = re.search(r'keychain: "([^"]+)"', r.stdout)
            return m.group(1) if m else keychain[0]
    return None


def mac_read_psk(ssid, timeout):
    """macOS asks for approval once per network ("Always Allow" makes later runs silent).

    The dialog only shows for a process in the logged-in desktop session (Terminal,
    a LaunchAgent); from an SSH/agent shell the read hangs, hence the timeout."""
    keychain = mac_keychain_of(ssid)
    if not keychain:
        return None, "no password item (open or enterprise network)"
    try:
        r = subprocess.run(
            [
                SECURITY,
                "find-generic-password",
                "-D",
                AIRPORT,
                "-a",
                ssid,
                "-w",
                keychain,
            ],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return None, "approval dialog not answered"
    if r.returncode != 0:
        return None, f"read refused ({r.stderr.strip() or r.returncode})"
    return r.stdout.rstrip("\n"), None


def as_root(cmd):
    return cmd if os.geteuid() == 0 else ["sudo", *cmd]


def mac_write_psk(dev, ssid, psk, known, security="WPA2"):
    keychain = mac_keychain_of(ssid) if ssid in known else None
    if keychain:  # networksetup refuses a network it already knows: update the keychain entry in place
        cmd = [
            SECURITY,
            "add-generic-password",
            "-U",
            "-D",
            AIRPORT,
            "-s",
            "AirPort",
            "-a",
            ssid,
            "-l",
            ssid,
            "-w",
            psk,
            keychain,
        ]
        if keychain.startswith("/Library/"):
            cmd = as_root(cmd)
    else:  # saves the network (login keychain when not root) without joining it; an admin user needs no sudo
        cmd = [
            NETWORKSETUP,
            "-addpreferredwirelessnetworkatindex",
            dev,
            ssid,
            str(len(known)),
            "WPA3" if security.startswith("WPA3") else "WPA2",
            psk,
        ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0 or "Error" in r.stdout:
        raise VaultError(f"saving {ssid} on the Mac failed: {r.stdout}{r.stderr}")


# ---------------------------------------------------------------- NetworkManager


def nmcli(*args, check=True):
    r = subprocess.run(["nmcli", *args], capture_output=True, text=True)
    if check and r.returncode != 0:
        raise VaultError(f"nmcli {' '.join(args[:3])}: {r.stderr.strip()}")
    return r.stdout


def nm_wifi_profiles():
    """SSID -> (profile name, key-mgmt) for every saved Wi-Fi profile."""
    profiles = {}
    for line in nmcli("-t", "-f", "NAME,TYPE", "con", "show").splitlines():
        name, _, typ = line.rpartition(":")
        name = name.replace("\\:", ":")
        if typ == "802-11-wireless":
            out = nmcli(
                "-g",
                "802-11-wireless.ssid,802-11-wireless-security.key-mgmt",
                "con",
                "show",
                name,
            ).splitlines()
            ssid, mgmt = (out + ["", ""])[:2]
            profiles.setdefault(ssid.strip(), (name, mgmt.strip()))
    return profiles


def nm_psk(name):
    return nmcli(
        "-s", "-g", "802-11-wireless-security.psk", "con", "show", name, check=False
    ).strip()


def nm_running():
    try:
        return (
            subprocess.run(
                ["nmcli", "-t", "-f", "RUNNING", "general"],
                capture_output=True,
                text=True,
            ).stdout.strip()
            == "running"
        )
    except FileNotFoundError:
        return False


# ---------------------------------------------------------------- iwd (root: /var/lib/iwd)

IWD_DIR = os.environ.get("WIFIVAULT_IWD_DIR", "/var/lib/iwd")


def iwd_file(ssid):
    """iwd's file name: the SSID itself when it is plain, else '=' + hex."""
    if re.fullmatch(r"[A-Za-z0-9_-]+", ssid):
        return os.path.join(IWD_DIR, ssid + ".psk")
    return os.path.join(IWD_DIR, "=" + ssid.encode().hex() + ".psk")


def iwd_networks():
    """SSID -> passphrase (None when iwd only kept the derived key)."""
    nets = {}
    for f in sorted(os.listdir(IWD_DIR)):
        if not f.endswith(".psk"):
            continue
        stem = f[:-4]
        ssid = bytes.fromhex(stem[1:]).decode() if stem.startswith("=") else stem
        nets[ssid] = None
        for line in open(os.path.join(IWD_DIR, f)):
            if line.startswith("Passphrase="):
                nets[ssid] = line[len("Passphrase=") :].rstrip("\n")
    return nets


def iwd_write(ssid, psk):
    """Writes the passphrase; iwd watches the directory and re-derives its keys."""
    path = iwd_file(ssid)
    keep = []
    if os.path.exists(
        path
    ):  # keep [Settings] etc., drop keys derived from the old passphrase
        section = None
        for line in open(path):
            if line.startswith("["):
                section = line.strip()
            if section == "[Security]" and not line.startswith("["):
                continue
            keep.append(line)
    body = "".join(keep).replace("[Security]\n", "")
    fd = os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(
            f"[Security]\nPassphrase={psk}\n" + ("\n" + body if body.strip() else "")
        )
    os.replace(path + ".tmp", path)


# ---------------------------------------------------------------- commands


def cmd_list(a, v):
    for ssid in sorted(v.networks):
        n = v.networks[ssid]
        print(
            ssid
            + (
                ""
                if n["org"] == v.org_id
                else "  (personal)"
                if not n["org"]
                else "  (other org)"
            )
        )


def cmd_mac_export(a, v, only_new=False):
    dev = mac_wifi_device()
    state = load_state()
    saved = mac_saved_networks(dev)
    if only_new and "known" not in state:
        # First sync: the networks already saved are not asked about (one keychain
        # approval each); only networks saved from now on are. `mac-export` takes the rest.
        state["known"] = sorted(saved)
        save_state(state)
        log(
            f"first sync: {len(saved)} saved networks left out, run mac-export for them"
        )
    reads = 0
    for ssid in a.ssid or saved:
        cur = v.networks.get(ssid)
        # A network read once is in the vault; a refused one is in "unreadable".
        if only_new and (cur or ssid in state["unreadable"] or ssid in state["known"]):
            continue
        if only_new and reads >= a.max_reads:
            log(
                f"stop: {a.max_reads} approvals asked this run, the rest waits for the next one"
            )
            break
        reads += 1
        psk, why = mac_read_psk(ssid, a.timeout)
        if psk is None:
            log(f"skip  {ssid}: {why}")
            state["unreadable"][ssid] = why
            save_state(state)
            continue
        state["unreadable"].pop(ssid, None)
        if cur and cur["psk"] == psk:
            log(f"same  {ssid}")
        elif cur and not a.overwrite:
            log(
                f"diff  {ssid}: vault differs, kept the vault's (use --overwrite to replace it)"
            )
        else:
            v.save(ssid, psk)
            log(f"{'updated' if cur else 'added'} {ssid}")
        save_state(state)


def cmd_mac_import(a, v, only_missing=False):
    dev = mac_wifi_device()
    known = mac_saved_networks(dev)
    for ssid in a.ssid or sorted(v.networks):
        net = v.networks.get(ssid)
        if not net:
            log(f"skip  {ssid}: not in the vault")
            continue
        if ssid in known:
            if only_missing:
                continue  # comparing would need a keychain approval per network
            psk, _ = mac_read_psk(ssid, a.timeout)
            if psk == net["psk"]:
                log(f"same  {ssid}")
                continue
        mac_write_psk(dev, ssid, net["psk"], known, net["security"])
        log(f"{'updated' if ssid in known else 'added'} {ssid}")
        known.append(ssid)


def cmd_nm_export(a, v, only_new=False):
    for ssid, (name, mgmt) in sorted(nm_wifi_profiles().items()):
        if a.ssid and ssid not in a.ssid:
            continue
        if mgmt not in ("wpa-psk", "sae"):
            continue  # open, WEP or enterprise: nothing to sync
        cur = v.networks.get(ssid)
        if only_new and cur:
            continue
        psk = nm_psk(name)
        if not psk:
            log(f"skip  {ssid}: password not readable (agent-owned, or no rights)")
        elif cur and cur["psk"] == psk:
            log(f"same  {ssid}")
        elif cur and not a.overwrite:
            log(
                f"diff  {ssid}: vault differs, kept the vault's (use --overwrite to replace it)"
            )
        else:
            v.save(ssid, psk, "WPA3" if mgmt == "sae" else "WPA2")
            log(f"{'updated' if cur else 'added'} {ssid}")


def cmd_nm_import(a, v):
    profiles = nm_wifi_profiles()
    for ssid in a.ssid or sorted(v.networks):
        net = v.networks.get(ssid)
        if not net:
            log(f"skip  {ssid}: not in the vault")
            continue
        name = profiles.get(ssid, (None, None))[0]
        if name and nm_psk(name) == net["psk"]:
            continue
        if name:
            nmcli(
                "con",
                "modify",
                name,
                "wifi-sec.key-mgmt",
                "wpa-psk",
                "wifi-sec.psk",
                net["psk"],
            )
        else:  # autoconnect is on by default: NetworkManager joins it whenever it is in range
            nmcli(
                "con",
                "add",
                "type",
                "wifi",
                "con-name",
                ssid,
                "ssid",
                ssid,
                "wifi-sec.key-mgmt",
                "wpa-psk",
                "wifi-sec.psk",
                net["psk"],
            )
        log(f"{'updated' if name else 'added'} {ssid}")


def cmd_iwd_export(a, v, only_new=False):
    for ssid, psk in iwd_networks().items():
        if a.ssid and ssid not in a.ssid:
            continue
        cur = v.networks.get(ssid)
        if only_new and cur:
            continue
        if not psk:
            log(f"skip  {ssid}: iwd kept only the derived key, no passphrase")
        elif cur and cur["psk"] == psk:
            log(f"same  {ssid}")
        elif cur and not a.overwrite:
            log(
                f"diff  {ssid}: vault differs, kept the vault's (use --overwrite to replace it)"
            )
        else:
            v.save(ssid, psk)
            log(f"{'updated' if cur else 'added'} {ssid}")


def cmd_iwd_import(a, v):
    known = iwd_networks()
    for ssid in a.ssid or sorted(v.networks):
        net = v.networks.get(ssid)
        if not net:
            log(f"skip  {ssid}: not in the vault")
            continue
        if known.get(ssid) == net["psk"]:
            continue
        iwd_write(ssid, net["psk"])
        log(f"{'updated' if ssid in known else 'added'} {ssid}")


def mobileconfig(networks):
    """An Apple configuration profile holding every network: open it on an iPhone/iPad
    (AirDrop, Files, Safari) or a Mac and install it to know them all."""
    ns = uuid.UUID("6f0e1b9e-4a35-4c1e-9d0e-77a5f1f0a7c1")
    payloads = [
        {
            "PayloadType": "com.apple.wifi.managed",
            "PayloadVersion": 1,
            "PayloadIdentifier": f"fr.nsimon.wifivault.{uuid.uuid5(ns, ssid)}",
            "PayloadUUID": str(uuid.uuid5(ns, ssid)).upper(),
            "PayloadDisplayName": f"Wi-Fi {ssid}",
            "SSID_STR": ssid,
            "EncryptionType": "Any",
            "Password": net["psk"],
            "AutoJoin": True,
            "HIDDEN_NETWORK": False,
        }
        for ssid, net in sorted(networks.items())
    ]
    return plistlib.dumps(
        {
            "PayloadType": "Configuration",
            "PayloadVersion": 1,
            "PayloadIdentifier": "fr.nsimon.wifivault",
            "PayloadUUID": str(uuid.uuid5(ns, "profile")).upper(),
            "PayloadDisplayName": "Wi-Fi networks (wifivault)",
            "PayloadDescription": f"{len(payloads)} Wi-Fi networks from Vaultwarden",
            "PayloadRemovalDisallowed": False,
            "PayloadContent": payloads,
        }
    )


def cmd_mobileconfig(a, v):
    nets = {s: n for s, n in v.networks.items() if not a.ssid or s in a.ssid}
    data = mobileconfig(nets)
    if a.output == "-":
        sys.stdout.buffer.write(data)
    else:
        fd = os.open(a.output, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        log(f"wrote {a.output}: {len(nets)} networks (contains the passwords in clear)")


def backend(a):
    if a.backend != "auto":
        return a.backend
    if sys.platform == "darwin":
        return "mac"
    if nm_running():
        return "nm"
    if os.path.isdir(IWD_DIR):
        return "iwd"
    raise VaultError("no Wi-Fi manager found (NetworkManager or iwd)")


def cmd_sync(a, v):
    """Unattended: never re-asks about a network it could not read, never compares known ones."""
    v.confirm_members()
    b = backend(a)
    if b == "mac":
        cmd_mac_export(a, v, only_new=True)
        cmd_mac_import(a, v, only_missing=True)
    elif b == "nm":
        cmd_nm_export(a, v, only_new=True)
        cmd_nm_import(a, v)
    else:
        cmd_iwd_export(a, v, only_new=True)
        cmd_iwd_import(a, v)


def cmd_setup_org(a, v):
    v.setup_org(a.owner)


def cmd_confirm(a, v):
    v.confirm_members()


def open_vault(a):
    pw = None
    if os.environ.get("WIFIVAULT_PASSWORD_FILE"):
        pw = open(os.environ["WIFIVAULT_PASSWORD_FILE"]).read().strip()
    pw = (
        pw
        or os.environ.get("WIFIVAULT_PASSWORD")
        or getpass.getpass(f"Master password for {a.email}: ")
    )
    return Vault(a.server, a.email, pw, a.org)


def main():
    p = argparse.ArgumentParser(prog="wifivault", description=__doc__.split("\n\n")[0])
    p.add_argument(
        "--server", default=os.environ.get("WIFIVAULT_SERVER"), help="Vaultwarden URL"
    )
    p.add_argument("--email", default=os.environ.get("WIFIVAULT_EMAIL"))
    p.add_argument("--org", default=os.environ.get("WIFIVAULT_ORG", "Wi-Fi"))
    p.add_argument(
        "--timeout",
        type=int,
        default=120,
        help="seconds to wait for a macOS keychain approval",
    )
    p.add_argument(
        "--max-reads",
        type=int,
        default=3,
        help="sync: keychain approvals asked per run (a first bulk export is `mac-export`)",
    )
    p.add_argument(
        "--overwrite",
        action="store_true",
        help="exports replace a different vault password",
    )
    p.add_argument(
        "--backend",
        choices=("auto", "mac", "nm", "iwd"),
        default=os.environ.get("WIFIVAULT_BACKEND", "auto"),
        help="sync: which Wi-Fi manager to sync (auto: macOS, NetworkManager, then iwd)",
    )
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("list", "sync", "confirm"):
        sub.add_parser(name)
    for name in (
        "mac-export",
        "mac-import",
        "nm-export",
        "nm-import",
        "iwd-export",
        "iwd-import",
    ):
        sub.add_parser(name).add_argument("ssid", nargs="*")
    m = sub.add_parser("mobileconfig")
    m.add_argument("ssid", nargs="*")
    m.add_argument("-o", "--output", default="-", help="file to write (default stdout)")
    sub.add_parser("setup-org").add_argument("--owner", required=True)
    a = p.parse_args()
    a.ssid = getattr(a, "ssid", None) or []  # sync/list/confirm take none
    if not a.email or not a.server:
        p.error("--server/--email (or WIFIVAULT_SERVER/WIFIVAULT_EMAIL) are required")
    try:
        v = open_vault(a)
        globals()["cmd_" + a.cmd.replace("-", "_")](a, v)
    except VaultError as e:
        sys.exit(f"wifivault: {e}")


if __name__ == "__main__":
    main()
