#!/usr/bin/env python3
"""One-way import of the Papra archive into Paperless-ngx.

Reads Papra's SQLite (read-only) and blob store, and uploads every live document
with its title, date, tags and a document type. The type is the folder the old
papra-nc-sync archive used (first filename rule, else the first TYPE_TAGS tag,
else a FALLBACK_TAGS topic), so Paperless' `{{ document_type }}/{{ created_year }}`
filename format rebuilds the same Nextcloud tree. Identity-like types go to the
"undated" storage path, which drops the year folder.

Tags, types and the storage path are created with MATCH_AUTO, so the classifier
Paperless trains on these 400-odd documents tags new ones without any LLM.

Idempotent and checked: each upload is recorded with its consume task, and a
document only counts as imported once that task succeeded (or was rejected as a
duplicate). A task that failed, vanished, or sat "started" for STALE_HOURS (its
worker was stopped mid-task) is uploaded again on the next run. When every
document is confirmed, the `complete` file next to the state stops the unit.
Papra's files are never modified.

Env:
  PAPRA_DB  PAPRA_DOCUMENTS_ROOT  PAPRA_ARCHIVE_RULES_FILE
  PAPERLESS_URL  PAPERLESS_USER  PAPERLESS_PASSWORD_FILE  PAPERLESS_IMPORT_STATE
  PAPERLESS_IMPORT_APPLY=1 to upload (dry run otherwise)
"""

import datetime
import json
import os
import re
import sqlite3
import sys
import unicodedata
from dataclasses import dataclass

from ..logs import logger
from ..secrets import env_str, read_secret
from ..state import load_json, save_json
from .api import MATCH_AUTO, Paperless, no_ai_tag

STALE_HOURS = 12
TASKS = "/api/tasks/?task_type=consume_file&trigger_source=api_upload"

# Document-type tags, most specific first: the first one a document carries is
# its type. Everything else (Abonnement, Streaming, Impôts, …) stays a tag.
TYPE_TAGS = [
    "Facture télécom",
    "Fiche de paie",
    "Avis d'imposition",
    "Déclaration fiscale",
    "Taxe d'habitation",
    "Carte d'identité",
    "Passeport",
    "Relevé bancaire",
    "RIB",
    "Bail",
    "Contrat",
    "Assurance maladie",
    "Santé",
    "Attestation",
    "Facture",
    "Document administratif",
]

# Topic tags that still say what a document is when no type tag does.
FALLBACK_TAGS = {
    "Transport": "Billets",
    "Achat en ligne": "Facture",
    "Streaming": "Facture",
    "Électricité": "Facture",
    "Énergie": "Facture",
    "Téléphonie mobile": "Facture télécom",
    "Internet Box": "Facture télécom",
    "Banque": "Relevé bancaire",
}

# No meaningful year: filed under the "undated" storage path.
UNDATED_TYPES = {"Carte d'identité", "Passeport", "RIB", "Bail", "Contrat", "Santé"}
UNDATED_PATH = "Sans année"
# The classifier also gives this path to new documents with no type yet: those
# go to "À classer", as PAPERLESS_FILENAME_FORMAT does, not the archive root.
UNDATED_FORMAT = (
    '{% if document_type == "none" %}À classer{% else %}{{ document_type }}{% endif %}'
    "/{{ title }}"
)

UNCLASSIFIED = "Non classé"

# The Paperless import id Papra appended to every migrated name: "bill__419.pdf".
_IMPORT_SUFFIX = re.compile(r"__\d+(?=\.[A-Za-z0-9]+$|$)")


@dataclass(frozen=True)
class Rules:
    names: tuple = ()
    undated: frozenset = frozenset()


def load_rules(path):
    """Filename rules (agenix: the names they match are personal), JSON:
    {"rules": [[regex, type], …], "undated": [type, …]}. Missing file = none."""
    if not path or not os.path.exists(path):
        return Rules()
    with open(path) as fh:
        data = json.load(fh)
    return Rules(
        names=tuple((re.compile(rx, re.I), folder) for rx, folder in data["rules"]),
        undated=frozenset(data.get("undated", ())),
    )


@dataclass(frozen=True)
class Config:
    papra_db: str = "/var/lib/papra/db.sqlite"
    docs_root: str = "/mnt/data/papra/documents"
    rules_file: str = ""
    url: str = "http://127.0.0.1:8220"
    user: str = "nsimon"
    password_file: str = ""
    state: str = "/var/lib/paperless-import-papra/imported.json"
    apply: bool = False

    @classmethod
    def from_env(cls, env=None):
        d = cls()
        return cls(
            papra_db=env_str("PAPRA_DB", d.papra_db, env),
            docs_root=env_str("PAPRA_DOCUMENTS_ROOT", d.docs_root, env),
            rules_file=env_str("PAPRA_ARCHIVE_RULES_FILE", d.rules_file, env),
            url=env_str("PAPERLESS_URL", d.url, env),
            user=env_str("PAPERLESS_USER", d.user, env),
            password_file=env_str("PAPERLESS_PASSWORD_FILE", d.password_file, env),
            state=env_str("PAPERLESS_IMPORT_STATE", d.state, env),
            apply=env_str("PAPERLESS_IMPORT_APPLY", "", env) == "1",
        )

    @property
    def complete(self):
        return os.path.join(os.path.dirname(self.state), "complete")


def read_documents(papra_db):
    """{doc_id: {name, key, date, tags}} for live documents."""
    con = sqlite3.connect(f"file:{papra_db}?mode=ro", uri=True)
    try:
        docs = {
            did: {"name": name, "key": key, "date": ddate, "tags": []}
            for did, name, key, ddate in con.execute(
                "SELECT id, original_name, original_storage_key, document_date "
                "FROM documents WHERE is_deleted = 0 AND deleted_at IS NULL"
            )
        }
        for did, tag in con.execute(
            "SELECT dt.document_id, t.name FROM documents_tags dt "
            "JOIN tags t ON t.id = dt.tag_id ORDER BY t.name"
        ):
            if did in docs:
                docs[did]["tags"].append(tag)
        return docs
    finally:
        con.close()


def doc_type(doc, rules=Rules()):
    """(document type, undated?)"""
    tags = set(doc["tags"])
    name = doc.get("name") or ""
    folder = (
        next((f for rx, f in rules.names if rx.search(name)), None)
        or next((t for t in TYPE_TAGS if t in tags), None)
        or next((f for t, f in FALLBACK_TAGS.items() if t in tags), UNCLASSIFIED)
    )
    return folder, folder in UNDATED_TYPES or folder in rules.undated


def title_of(name, fallback):
    name = unicodedata.normalize("NFC", name or "").strip()
    stem = os.path.splitext(_IMPORT_SUFFIX.sub("", name))[0].strip()
    return stem[:128] or fallback


def created_of(ms):
    if not ms:
        return None
    return datetime.datetime.fromtimestamp(ms // 1000, datetime.UTC).date().isoformat()


def upload_fields(doc, did, tag_ids, type_id, path_id, no_ai=None):
    fields = [
        ("title", title_of(doc["name"], did)),
        ("created", created_of(doc["date"])),
    ]
    fields += [("tags", tag_ids[t]) for t in doc["tags"]]
    if no_ai is not None:
        fields.append(("tags", no_ai))  # Papra's metadata wins over the LLM
    fields += [("document_type", type_id), ("storage_path", path_id)]
    return fields


def entry(value):
    """State entries were bare task ids before the confirmation step."""
    return value if isinstance(value, dict) else {"task": value, "ok": False}


def stale(task, now):
    started = task.get("date_started") or task.get("date_created")
    if not started:
        return False
    when = datetime.datetime.fromisoformat(started.replace("Z", "+00:00"))
    return now - when > datetime.timedelta(hours=STALE_HOURS)


def confirm(client, done, log, now):
    """Mark finished uploads ok; forget lost or failed ones so they go again."""
    tasks = {t["task_id"]: t for t in client.all(TASKS)}
    for did, e in list(done.items()):
        if e["ok"]:
            continue
        task = tasks.get(e["task"])
        status = (task or {}).get("status", "").lower()
        result = json.dumps((task or {}).get("result_data")).lower()
        if status == "success" or (status == "failure" and "duplicate" in result):
            e["ok"] = True
        elif (
            task is None
            or status in ("failure", "revoked")
            or (status == "started" and stale(task, now))
        ):
            log(f"[{did}] task {e['task']} {status or 'lost'}, uploading again")
            del done[did]


def run(cfg, client, log, now=None):
    docs = read_documents(cfg.papra_db)
    done = {did: entry(v) for did, v in load_json(cfg.state, {}).items()}
    if cfg.apply and any(not e["ok"] for e in done.values()):
        confirm(client, done, log, now or datetime.datetime.now(datetime.UTC))
        save_json(cfg.state, done)
    todo = {did: d for did, d in sorted(docs.items()) if did not in done}
    waiting = sum(not e["ok"] for e in done.values())
    log(
        f"{len(docs)} Papra documents: {len(done) - waiting} imported, "
        f"{waiting} processing, {len(todo)} to upload"
    )
    if not todo:
        if cfg.apply and not waiting:
            open(cfg.complete, "w").close()
            log("import complete")
        return 0
    rules = load_rules(cfg.rules_file)
    typed = {did: doc_type(d, rules) for did, d in todo.items()}
    if not cfg.apply:
        for did, d in todo.items():
            log(f"[dry-run] {d['name']} -> {typed[did][0]} {d['tags']}")
        return 0

    tag_ids = {
        t: client.ensure("/api/tags/", t, matching_algorithm=MATCH_AUTO)
        for t in sorted({t for d in todo.values() for t in d["tags"]})
    }
    type_ids = {
        f: client.ensure("/api/document_types/", f, matching_algorithm=MATCH_AUTO)
        for f in sorted({f for f, _ in typed.values()})
    }
    no_ai = no_ai_tag(client)
    undated_id = client.ensure(
        "/api/storage_paths/",
        UNDATED_PATH,
        path=UNDATED_FORMAT,
        matching_algorithm=MATCH_AUTO,
    )

    failed = 0
    for did, doc in todo.items():
        src = os.path.join(cfg.docs_root, doc["key"] or "")
        if not doc["key"] or not os.path.isfile(src):
            # Nothing to retry: recorded so the import can still complete.
            log(f"[{did}] blob missing ({doc['key']!r}), skipped for good")
            done[did] = {"task": None, "ok": True, "missing": doc["key"]}
            save_json(cfg.state, done)
            failed += 1
            continue
        folder, undated = typed[did]
        with open(src, "rb") as fh:
            data = fh.read()
        fields = upload_fields(
            doc,
            did,
            tag_ids,
            type_ids[folder],
            undated_id if undated else None,
            no_ai,
        )
        try:
            task = client.upload(doc["name"] or f"{did}.pdf", data, fields)
        except Exception as e:  # noqa: BLE001 - one bad file must not stop the rest
            log(f"[{did}] upload failed: {e}")
            failed += 1
            continue
        done[did] = {"task": task, "ok": False}
        save_json(cfg.state, done)
    log(f"queued {len(todo) - failed} uploads, {failed} failed")
    return 1 if failed else 0


def main(env=None, client=None, log=None):
    cfg = Config.from_env(env)
    log = log or logger("paperless-import-papra")
    if not os.path.exists(cfg.papra_db):
        log(f"no Papra database at {cfg.papra_db}, nothing to import")
        return 0
    if client is None:
        client = Paperless(cfg.url, cfg.user, read_secret(cfg.password_file))
    os.makedirs(os.path.dirname(cfg.state), exist_ok=True)
    return run(cfg, client, log)


if __name__ == "__main__":
    sys.exit(main())
