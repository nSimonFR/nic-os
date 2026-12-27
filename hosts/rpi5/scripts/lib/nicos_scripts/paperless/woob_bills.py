"""Portal bills → Paperless, through woob's document modules.

Each backend in the config file (agenix JSON, it holds the portal passwords) is
a woob module with CapDocument: every subscription's documents that carry a file
are downloaded once and uploaded to Paperless with their date, correspondent and
document type. The ids already uploaded are kept in a JSON state file.

Config file (PAPERLESS_WOOB_FILE):

    {"backends": [
      {"name": "phone", "module": "<woob module>", "vault": "<vault item>",
       "correspondent": "<sender>", "document_type": "Facture",
       "since": "2025-01-01"}
    ]}

`vault` names a login in the Vaultwarden "Agents" org: its username goes to the
module's `vault_user` param ("login" by default) and its password to
`password`, read at each run, so a password changed in the vault is picked up
by the next run. `params` holds the module's other settings (or a login
given inline).

`types` maps a woob document type (its `type` value: "payslip", "notice"…) to
a Paperless type, for portals whose documents are of several kinds;
`document_type` is the rest's.

`request_information` is never passed, so a module that needs a code (SMS, app
validation, captcha) raises instead of waiting: the run records it and goes on
with the next backend. Any backend error makes the run exit 1, so the
failed-unit alert says which portal needs a hand.

Env: PAPERLESS_WOOB_FILE, VAULT_URL / VAULT_AGENT_EMAIL /
VAULT_AGENT_PASSWORD_FILE (when a backend has `vault`), PAPERLESS_WOOB_MODULES (woob's modules/ dir),
PAPERLESS_WOOB_STATE_DIR (sent ids + woob storage: cookies, 2FA trust),
PAPERLESS_URL / PAPERLESS_USER / PAPERLESS_PASSWORD_FILE, PAPERLESS_WOOB_DRY=1.
"""

import datetime as dt
import functools
import json
import os
import sys
import dataclasses
from dataclasses import dataclass, replace

from .api import Paperless, no_ai_tag

# Errors that need Nico (wrong password, 2FA, a form to accept on the site),
# as opposed to a module or site bug. Matched by name: woob is imported lazily.
NEEDS_USER = {
    "BrowserIncorrectPassword",
    "BrowserUserBanned",
    "BrowserPasswordExpired",
    "BrowserQuestion",
    "BrowserInteraction",
    "NeedInteractive",
    "NeedInteractiveFor2FA",
    "NeedInteractiveForRedirect",
    "AppValidation",
    "AppValidationError",
    "AppValidationExpired",
    "DecoupledValidation",
    "ActionNeeded",
    "AuthMethodNotImplemented",
    "SentOTPQuestion",
}


@dataclass
class Backend:
    name: str
    module: str
    params: dict
    correspondent: str = ""
    document_type: str = ""
    since: dt.date | None = None
    vault: str = ""
    vault_user: str = "login"
    types: dict = dataclasses.field(default_factory=dict)

    @classmethod
    def from_dict(cls, d):
        since = d.get("since")
        return cls(
            name=d["name"],
            module=d.get("module", d["name"]),
            params={k: str(v) for k, v in d.get("params", {}).items()},
            correspondent=d.get("correspondent", ""),
            document_type=d.get("document_type", ""),
            since=dt.date.fromisoformat(since) if since else None,
            vault=d.get("vault", ""),
            vault_user=d.get("vault_user", "login"),
            types=d.get("types", {}),
        )


def load_backends(path):
    with open(path) as f:
        return [Backend.from_dict(b) for b in json.load(f).get("backends", [])]


def load_state(path):
    try:
        with open(path) as f:
            return set(json.load(f))
    except FileNotFoundError:
        return set()


def save_state(path, sent):
    tmp = f"{path}.tmp"
    with open(tmp, "w") as f:
        json.dump(sorted(sent), f)
    os.replace(tmp, path)


def with_login(backend, agent):
    """The backend with its vault login in its params; `agent()` opens the
    vault session (once, on the first backend that needs it)."""
    if not backend.vault:
        return backend
    user, password = agent().credentials(backend.vault)
    if not (user and password):
        raise ValueError(f"vault item {backend.vault!r} has no username or password")
    return replace(
        backend,
        params={**backend.params, backend.vault_user: user, "password": password},
    )


def needs_user(exc):
    return any(c.__name__ in NEEDS_USER for c in type(exc).__mro__)


def as_date(value):
    if isinstance(value, dt.datetime):
        return value.date()
    if isinstance(value, dt.date):
        return value
    return None


def filename_of(backend, doc):
    """`2026-11-05 Telecom - Facture.pdf`; woob's labels are often just "Facture"."""
    day = as_date(getattr(doc, "date", None))
    label = (getattr(doc, "label", None) or "").strip() or str(doc.id)
    who = backend.correspondent or backend.name
    fmt = (getattr(doc, "format", None) or "pdf").lower()
    stem = f"{day.isoformat()} {who} - {label}" if day else f"{who} - {label}"
    return f"{stem.replace('/', '-')}.{fmt}"


# Raw data, not a document Paperless can file (impots' third-party declaration is JSON).
DATA_FORMATS = {"json", "csv", "ofx", "qif"}


def wanted(backend, doc):
    if getattr(doc, "has_file", True) is False:
        return False
    if (getattr(doc, "format", None) or "").lower() in DATA_FORMATS:
        return False
    day = as_date(getattr(doc, "date", None))
    return not (backend.since and day and day < backend.since)


def fetch(module, backend, doc):
    """The document's bytes: the PDF rendering when the module has one."""
    if (getattr(doc, "format", None) or "").lower() not in ("", "pdf"):
        try:
            data = module.download_document_pdf(doc)
            if data:
                doc.format = "pdf"
                return data
        except NotImplementedError:
            pass
    return module.download_document(doc)


def collect(backend, module, client, sent, ids, log, dry=False):
    """Upload the backend's new documents; returns how many.

    `ids(type_name=None)` resolves the correspondent and type (the backend's,
    or `type_name`) on first use only: a run with nothing new never calls
    Paperless, so it stays asleep."""
    count = 0
    for sub in module.iter_subscription():
        for doc in module.iter_documents(sub):
            key = f"{backend.name}:{sub.id}:{doc.id}"
            if key in sent or not wanted(backend, doc):
                continue
            data = fetch(module, backend, doc)
            if not data:
                log(f"{backend.name}: {doc.id} has no file, skipped")
                continue
            name = filename_of(backend, doc)
            if dry:
                log(f"{backend.name}: would upload {name} ({len(data)} B)")
                continue
            day = as_date(getattr(doc, "date", None))
            kind = backend.types.get(str(getattr(doc, "type", "") or ""))
            fields = [
                ("title", name.rsplit(".", 1)[0]),
                ("created", day.isoformat() if day else None),
                ("correspondent", ids().get("correspondent")),
                ("document_type", ids(kind).get("document_type")),
                ("tags", ids()["no_ai"]),  # the bank's own metadata, no LLM
            ]
            client.upload(name, data, fields)
            sent.add(key)
            count += 1
            log(f"{backend.name}: uploaded {name}")
    return count


def object_ids(client, backend, cache, type_name=None):
    """Correspondent and type ids, created on first use (MATCH_AUTO), and the
    no-AI tag's. `type_name` replaces the backend's document type."""
    if type_name and type_name != backend.document_type:
        backend = replace(
            backend, name=f"{backend.name}\0{type_name}", document_type=type_name
        )
    if backend.name in cache:
        return cache[backend.name]
    if "no_ai" not in cache:
        cache["no_ai"] = no_ai_tag(client)
    ids = {"no_ai": cache["no_ai"]}
    for field, endpoint in (
        ("correspondent", "/api/correspondents/"),
        ("document_type", "/api/document_types/"),
    ):
        name = getattr(backend, field)
        if not name:
            continue
        if (endpoint, name) not in cache:
            cache[(endpoint, name)] = client.ensure(
                endpoint, name, matching_algorithm=6
            )
        ids[field] = cache[(endpoint, name)]
    cache[backend.name] = ids
    return ids


def run(backends, client, build, state_file, log=print, dry=False):
    """`build(backend)` -> a loaded woob module. Returns the exit code."""
    sent = load_state(state_file)
    cache, failed, total = {}, [], 0
    for backend in backends:
        try:
            module = build(backend)
            ids = lambda t=None, b=backend: object_ids(client, b, cache, t)  # noqa: E731
            try:
                total += collect(backend, module, client, sent, ids, log, dry)
            finally:
                if not dry:
                    save_state(state_file, sent)
        except Exception as exc:  # one portal never stops the others
            kind = "needs you" if needs_user(exc) else "failed"
            log(f"{backend.name}: {kind}: {type(exc).__name__}: {exc}")
            failed.append(backend.name)
    log(f"uploaded {total}; failed: {', '.join(failed) or 'none'}")
    return 1 if failed else 0


def woob_builder(modules_path, state_dir):
    from woob.core.woob import WoobBase
    from woob.tools.storage import StandardStorage

    storage = StandardStorage(os.path.join(state_dir, "woob-storage"))
    woob = WoobBase(modules_path=modules_path, storage=storage)

    def build(backend):
        return woob.load_backend(
            backend.module, backend.name, params=backend.params, storage=storage
        )

    # deinit dumps each browser's state (cookies, 2FA trust) into the storage.
    return build, woob.deinit


def vault_login(env, item_var):
    """(username, password) of the Agents-org login env[item_var] names."""
    from ..vaultwarden.agents import open_agent

    item = env[item_var]
    user, password = open_agent(env).credentials(item)
    if not (user and password):
        raise ValueError(f"vault item {item!r} has no username or password")
    return user, password


def main(env=None):
    env = os.environ if env is None else env
    state_dir = env.get("PAPERLESS_WOOB_STATE_DIR", "/var/lib/paperless-woob")
    backends = load_backends(env["PAPERLESS_WOOB_FILE"])
    if not backends:
        print("no backend configured")
        return 0
    client = Paperless.from_env(env)
    from ..vaultwarden.agents import open_agent

    agent = functools.cache(lambda: open_agent(env))
    build, close = woob_builder(env["PAPERLESS_WOOB_MODULES"], state_dir)
    try:
        return run(
            backends,
            client,
            lambda b: build(with_login(b, agent)),
            os.path.join(state_dir, "sent.json"),
            dry=env.get("PAPERLESS_WOOB_DRY") == "1",
        )
    finally:
        close()


if __name__ == "__main__":
    sys.exit(main())
