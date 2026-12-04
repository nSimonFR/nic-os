"""VM test helper: register a Vaultwarden account (SIGNUPS_ALLOWED) with wifivault's crypto.

usage: test_register.py <wifivault.py> <server> <email> <password>
"""

import importlib.machinery
import importlib.util
import os
import sys

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

loader = importlib.machinery.SourceFileLoader("wifivault", sys.argv[1])
spec = importlib.util.spec_from_loader("wifivault", loader)
w = importlib.util.module_from_spec(spec)
loader.exec_module(w)


class Anon(w.Vault):
    def __init__(self, server):
        self.server, self.token = server.rstrip("/"), None
        self.ctx = None


server, email, password = sys.argv[2:5]
v = Anon(server)
kdf = {"kdf": 0, "kdfIterations": 600000}
mk = w.master_key(password, email, kdf)
user_key = os.urandom(64)
priv = rsa.generate_private_key(public_exponent=65537, key_size=2048)
pub = priv.public_key().public_bytes(
    serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo
)
prv = priv.private_bytes(
    serialization.Encoding.DER,
    serialization.PrivateFormat.PKCS8,
    serialization.NoEncryption(),
)
token = v.req(
    "POST",
    "/identity/accounts/register/send-verification-email",
    {"email": email, "name": email},
)
v.req(
    "POST",
    "/identity/accounts/register/finish",
    {
        "email": email,
        "emailVerificationToken": token,
        "masterPasswordHash": w.b64e(
            __import__("hashlib").pbkdf2_hmac("sha256", mk, password.encode(), 1, 32)
        ),
        "masterPasswordHint": None,
        "key": w.enc(w.stretch(mk), user_key),
        "kdf": 0,
        "kdfIterations": 600000,
        "keys": {
            "publicKey": w.b64e(pub),
            "encryptedPrivateKey": w.enc(user_key, prv),
        },
    },
)
print("registered", email)
