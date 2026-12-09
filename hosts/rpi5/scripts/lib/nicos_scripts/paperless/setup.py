#!/usr/bin/env python3
"""Reconcile Paperless' database-only config from nic-os: mail accounts, mail
rules and the AI-suggestions workflow. Objects are matched by name and updated
in place; anything else made in the UI is left alone.

PAPERLESS_MAIL_FILE (agenix: the senders are personal), JSON:
  {"accounts": [{"name", "imap_server", "imap_port", "imap_security",
                 "username", "password_file"}],
   "rules": [{"account", "name", "filter_from", "document_type"?,
              …any MailRule field}]}
A rule's "document_type" is a type name (default MAIL_TYPE; null for none).

Env: PAPERLESS_URL  PAPERLESS_USER  PAPERLESS_PASSWORD_FILE  PAPERLESS_MAIL_FILE
"""

import base64
import imaplib
import json
import os
import re
import sys

from ..logs import logger
from ..secrets import env_str, read_secret
from .api import MATCH_AUTO, Paperless, no_ai_tag

# Every rule defaults to: the account's all-mail folder (see all_mail_folder),
# attachments only, title from the filename, tag the mail "paperless" (a Gmail
# label; the rule skips mail that already has it), and no age limit, so the first
# pass backfills every past bill.
FALLBACK_FOLDER = "INBOX"
RULE_DEFAULTS = {
    "maximum_age": 0,  # no limit: the first fetch backfills the whole mailbox
    "action": 5,  # TAG
    "action_parameter": "paperless",
    "attachment_type": 1,  # attachments only, no inline images
    "consumption_scope": 1,
    "assign_title_from": 2,  # filename
    "assign_correspondent_from": 3,  # sender name
    "enabled": True,
}

# Every mail rule matches a sender's bills: the rule types them, so the LLM
# never has to guess (it often returned no type for them).
MAIL_TYPE = "Facture"

AI_WORKFLOW = "AI suggestions for new documents"
# Not "created": the LLM gave four different invoices the same day, while the
# consumer's own parser reads the date printed on the bill.
AI_FIELDS = ["title", "tags", "document_type", "correspondent"]


def ai_workflow(no_ai):
    """On every new document, ask the LLM for title, tags, type and
    correspondent, unless it carries the no-AI tag (Papra import, woob bills). Only
    existing tags/types are applied, so the taxonomy cannot sprawl.

    The trigger must be DOCUMENT_ADDED: the AI action is ignored on CONSUMPTION
    (no text yet), and DOCUMENT_ADDED ignores `sources`, so the tag is the only
    way to keep API uploads out."""
    return {
        "name": AI_WORKFLOW,
        "order": 0,
        "enabled": True,
        "triggers": [{"type": 2, "filter_has_not_tags": [no_ai]}],  # DOCUMENT_ADDED
        "actions": [
            {
                "type": 8,  # APPLY_AI_SUGGESTIONS
                "ai_suggestion_fields": AI_FIELDS,
                "ai_create_missing": False,
                "ai_overwrite_existing": True,
            }
        ],
    }


LIST_LINE = re.compile(rb'\((?P<flags>[^)]*)\) (?:"[^"]*"|NIL) (?P<name>.+)$')


def all_mail_folder(acc):
    """The folder flagged \\All (RFC 6154): Gmail localises its name ("[Gmail]/All
    Mail", "[Gmail]/Tous les messages"…). INBOX when the server has none."""
    imap = imaplib.IMAP4_SSL(acc["imap_server"], int(acc.get("imap_port", 993)))
    try:
        imap.login(acc["username"], acc["password"])
        _typ, lines = imap.list()
    finally:
        try:
            imap.logout()
        except Exception:  # noqa: BLE001
            pass
    return parse_all_folder(lines or [])


def parse_all_folder(lines):
    for line in lines:
        m = LIST_LINE.match(line if isinstance(line, bytes) else line.encode())
        if m and b"\\all" in m["flags"].lower().split():
            name = m["name"].decode()
            return utf7_decode(name[1:-1] if name.startswith('"') else name)
    return FALLBACK_FOLDER


def utf7_decode(name):
    """IMAP's modified UTF-7 (RFC 3501): `&AOk-` is "é", `&-` is "&"."""

    def chunk(m):
        b64 = m[1].replace(",", "/")
        if not b64:
            return "&"
        return base64.b64decode(b64 + "=" * (-len(b64) % 4)).decode("utf-16-be")

    return re.sub(r"&([A-Za-z0-9+,]*)-", chunk, name)


def outdated(flow, no_ai):
    """True while the workflow lacks the no-AI filter or still asks for other
    fields than AI_FIELDS: the two things nic-os must enforce."""
    triggers_ok = all(
        no_ai in t.get("filter_has_not_tags", []) for t in flow.get("triggers", [])
    )
    fields_ok = all(
        sorted(a.get("ai_suggestion_fields") or []) == sorted(AI_FIELDS)
        for a in flow.get("actions", [])
        if a.get("type") == 8
    )
    return not (triggers_ok and fields_ok)


def upsert(client, path, existing, payload, log):
    name = payload["name"]
    if name in existing:
        client.patch(f"{path}{existing[name]['id']}/", payload)
        log(f"updated {path} {name!r}")
        return existing[name]["id"]
    obj = client.post(path, payload)
    log(f"created {path} {name!r}")
    return obj["id"]


def reconcile(client, mail, log, find_folder=all_mail_folder):
    accounts = client.by_name("/api/mail_accounts/")
    account_ids, folders = {}, {}
    rules_spec = mail.get("rules", [])
    for acc in mail.get("accounts", []):
        acc = dict(acc)
        acc["password"] = read_secret(acc.pop("password_file"))
        account_ids[acc["name"]] = upsert(
            client, "/api/mail_accounts/", accounts, acc, log
        )
        if any(r["account"] == acc["name"] and "folder" not in r for r in rules_spec):
            try:
                folders[acc["name"]] = find_folder(acc)
            except Exception as e:  # noqa: BLE001 - a rule on INBOX beats no rule
                log(
                    f"{acc['name']}: folder lookup failed ({e}), using {FALLBACK_FOLDER}"
                )
                folders[acc["name"]] = FALLBACK_FOLDER

    rules = client.by_name("/api/mail_rules/")
    for i, rule in enumerate(rules_spec):
        folder = folders.get(rule["account"], FALLBACK_FOLDER)
        payload = {**RULE_DEFAULTS, "folder": folder, "order": i, **rule}
        payload["account"] = account_ids[payload["account"]]
        type_name = payload.pop("document_type", MAIL_TYPE)
        payload["assign_document_type"] = type_name and client.ensure(
            "/api/document_types/", type_name, matching_algorithm=MATCH_AUTO
        )
        upsert(client, "/api/mail_rules/", rules, payload, log)

    # Created once, then only rewritten while outdated(): a PATCH replaces the nested trigger and action rows, and a tweak
    # made in the UI should survive the next deploy.
    no_ai = no_ai_tag(client)
    flow = client.by_name("/api/workflows/").get(AI_WORKFLOW)
    if flow is None:
        client.post("/api/workflows/", ai_workflow(no_ai))
        log(f"created workflow {AI_WORKFLOW!r}")
    elif outdated(flow, no_ai):
        client.patch(f"/api/workflows/{flow['id']}/", ai_workflow(no_ai))
        log(f"updated workflow {AI_WORKFLOW!r}")
    return 0


def main(env=None, client=None, log=None):
    log = log or logger("paperless-setup")
    mail_file = env_str("PAPERLESS_MAIL_FILE", "", env)
    mail = {}
    if mail_file and os.path.exists(mail_file):
        with open(mail_file) as fh:
            mail = json.load(fh)
    if client is None:
        client = Paperless(
            env_str("PAPERLESS_URL", "http://127.0.0.1:8220", env),
            env_str("PAPERLESS_USER", "nsimon", env),
            read_secret(env_str("PAPERLESS_PASSWORD_FILE", "", env)),
        )
    return reconcile(client, mail, log)


if __name__ == "__main__":
    sys.exit(main())
