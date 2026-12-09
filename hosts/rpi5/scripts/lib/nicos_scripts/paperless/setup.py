#!/usr/bin/env python3
"""Reconcile Paperless' database-only config from nic-os: mail accounts, mail
rules and the AI-suggestions workflow. Objects are matched by name and updated
in place; anything else made in the UI is left alone.

PAPERLESS_MAIL_FILE (agenix: the senders are personal), JSON:
  {"accounts": [{"name", "imap_server", "imap_port", "imap_security",
                 "username", "password_file"}],
   "rules": [{"account", "name", "filter_from", …any MailRule field}]}

Env: PAPERLESS_URL  PAPERLESS_USER  PAPERLESS_PASSWORD_FILE  PAPERLESS_MAIL_FILE
"""

import json
import os
import sys

from ..logs import logger
from ..secrets import env_str, read_secret
from .api import Paperless

# Every rule defaults to: attachments only, title from the filename, tag the
# mail "paperless" (a Gmail label; the rule skips mail that already has it),
# two years back so the first pass picks up past bills.
RULE_DEFAULTS = {
    "folder": "[Gmail]/All Mail",
    "maximum_age": 730,
    "action": 5,  # TAG
    "action_parameter": "paperless",
    "attachment_type": 1,  # attachments only, no inline images
    "consumption_scope": 1,
    "assign_title_from": 2,  # filename
    "assign_correspondent_from": 3,  # sender name
    "enabled": True,
}

AI_WORKFLOW = "AI suggestions for new documents"


def ai_workflow():
    """On every new document from the consume folder, mail or the web UI (not
    the Papra import, an API upload), ask the LLM for title, tags, type,
    correspondent and date. Only existing tags/types are applied, so the
    taxonomy cannot sprawl."""
    return {
        "name": AI_WORKFLOW,
        "order": 0,
        "enabled": True,
        "triggers": [{"type": 2, "sources": [1, 3, 4]}],  # DOCUMENT_ADDED
        "actions": [
            {
                "type": 8,  # APPLY_AI_SUGGESTIONS
                "ai_suggestion_fields": [
                    "title",
                    "tags",
                    "document_type",
                    "correspondent",
                    "created",
                ],
                "ai_create_missing": False,
                "ai_overwrite_existing": True,
            }
        ],
    }


def upsert(client, path, existing, payload, log):
    name = payload["name"]
    if name in existing:
        client.patch(f"{path}{existing[name]['id']}/", payload)
        log(f"updated {path} {name!r}")
        return existing[name]["id"]
    obj = client.post(path, payload)
    log(f"created {path} {name!r}")
    return obj["id"]


def reconcile(client, mail, log):
    accounts = client.by_name("/api/mail_accounts/")
    account_ids = {}
    for acc in mail.get("accounts", []):
        acc = dict(acc)
        acc["password"] = read_secret(acc.pop("password_file"))
        account_ids[acc["name"]] = upsert(
            client, "/api/mail_accounts/", accounts, acc, log
        )

    rules = client.by_name("/api/mail_rules/")
    for i, rule in enumerate(mail.get("rules", [])):
        payload = {**RULE_DEFAULTS, "order": i, **rule}
        payload["account"] = account_ids[payload["account"]]
        upsert(client, "/api/mail_rules/", rules, payload, log)

    # Create-only: a PATCH replaces the nested trigger and action rows, and a
    # tweak made in the UI should survive the next deploy.
    if AI_WORKFLOW not in client.by_name("/api/workflows/"):
        client.post("/api/workflows/", ai_workflow())
        log(f"created workflow {AI_WORKFLOW!r}")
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
