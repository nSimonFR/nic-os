#!/usr/bin/env python3
"""paperless-ai: bench Ollama models on the archive, re-type documents with the
best one, and audit the archive's quality.

  paperless-ai bench [MODEL…]          score models on the verified documents
  paperless-ai retype [--scope S]      propose types and dates (writes a file)
  paperless-ai apply FILE [--dates]    apply a reviewed proposals file
  paperless-ai audit                   list what looks wrong in the archive
  paperless-ai check                   monthly: pull candidates, audit, propose,
                                       bench when due; prints a summary, applies nothing

Ground truth is a typed document with the VERIFIED_TAG (a human approved its
type; `apply` adds it) or the no-ai tag (Papra import, woob bills). `bench`
samples those, so the benchmark grows with every reviewed batch and needs no
labels in this repo.

The prompt sends the allowed types as a JSON-schema enum, so a model can only
answer with an existing type; Paperless's own AI step has no such constraint.

Env: PAPERLESS_URL  PAPERLESS_USER  PAPERLESS_PASSWORD_FILE
     PAPERLESS_AI_LLM_ENDPOINT (Ollama)  PAPERLESS_AI_LLM_MODEL (current model)
     PAPERLESS_IGNORE_DATES (comma list, never answered as a document date)
     PAPERLESS_AI_STATE (where reports and proposals go)
     PAPERLESS_AI_CANDIDATES (space list of models `check` pulls and benches)
"""

import argparse
import datetime as dt
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.request
from collections import Counter
from dataclasses import dataclass, field

from ..httpjson import http_json
from ..logs import logger
from ..secrets import env_str, read_secret
from .api import NO_AI_TAG, Paperless

VERIFIED_TAG = "type-verified"
UNTYPED = "À classer"
SYSTEM = (
    "You file French personal documents. Read the OCR text and answer with the "
    "single best document type from the allowed list, and the document's own date "
    "(issue or invoice date, or travel date for a ticket) as YYYY-MM-DD. Never "
    "answer a date of birth."
)
TEXT_CHARS = 4000
# A model wins the bench only by this many points of type accuracy.
WIN_MARGIN = 3.0
DATE_SLACK_DAYS = 31
# Models answer 1900-01-01 or the Unix epoch when a document shows no date.
OLDEST_YEAR = 1950
PLACEHOLDER_DATES = {"1970-01-01"}
SKIP_MODELS = ("embed",)
PULL_TIMEOUT = 3 * 3600
# `check` benches every quarter even with no new candidate: the verified set
# grows with each reviewed batch, so scores drift.
BENCH_MONTHS = {1, 4, 7, 10}
# The timer fires daily from the 1st to this day; past it, an unreachable
# Ollama is reported instead of retried.
CHECK_LAST_DAY = 7
UNREACHABLE = 75  # EX_TEMPFAIL: the timer tries again tomorrow


@dataclass
class Config:
    url: str = ""
    user: str = ""
    password_file: str = ""
    ollama: str = "http://127.0.0.1:11434"
    model: str = ""
    ignore_dates: frozenset = field(default_factory=frozenset)
    state: str = "/var/lib/paperless-ai"
    candidates: tuple = ()

    @classmethod
    def from_env(cls, env=None):
        def get(name, default=""):
            return env_str(name, default, env)

        ignore = {d.strip() for d in get("PAPERLESS_IGNORE_DATES").split(",")}
        return cls(
            url=get("PAPERLESS_URL"),
            user=get("PAPERLESS_USER"),
            password_file=get("PAPERLESS_PASSWORD_FILE"),
            ollama=get("PAPERLESS_AI_LLM_ENDPOINT", cls.ollama).rstrip("/"),
            model=get("PAPERLESS_AI_LLM_MODEL"),
            ignore_dates=frozenset(d for d in ignore if d),
            state=get("PAPERLESS_AI_STATE", cls.state),
            candidates=tuple(get("PAPERLESS_AI_CANDIDATES").split()),
        )


# ── the model ────────────────────────────────────────────────────────────────


class Ollama:
    def __init__(self, url, opener=None, timeout=900):
        self.url, self.opener, self.timeout = url, opener, timeout

    def _post(self, path, body):
        req = urllib.request.Request(
            f"{self.url}{path}",
            json.dumps(body).encode(),
            {"Content-Type": "application/json"},
        )
        return http_json(req, timeout=self.timeout, opener=self.opener)

    def models(self):
        req = urllib.request.Request(f"{self.url}/api/tags")
        tags = http_json(req, timeout=30, opener=self.opener)
        names = [m["name"] for m in tags.get("models", [])]
        return [n for n in names if not any(s in n for s in SKIP_MODELS)]

    def pull(self, model):
        req = urllib.request.Request(
            f"{self.url}/api/pull",
            json.dumps({"model": model, "stream": False}).encode(),
            {"Content-Type": "application/json"},
        )
        return http_json(req, timeout=PULL_TIMEOUT, opener=self.opener)

    def classify(self, model, types, doc):
        """{"document_type", "date"} for one document; the type is one of `types`."""
        body = {
            "model": model,
            "stream": False,
            "think": False,
            "keep_alive": "10m",
            "format": schema(types),
            "options": {"temperature": 0, "num_ctx": 8192},
            "messages": [
                {"role": "system", "content": SYSTEM},
                {"role": "user", "content": prompt(types, doc)},
            ],
        }
        try:
            out = self._post("/api/chat", body)
        except urllib.error.HTTPError as e:
            # Models without a thinking mode reject the flag.
            if e.code != 400:
                raise
            body.pop("think")
            out = self._post("/api/chat", body)
        return json.loads(out["message"]["content"])


def schema(types):
    return {
        "type": "object",
        "properties": {
            "document_type": {"type": "string", "enum": sorted(types)},
            "date": {"type": "string"},
        },
        "required": ["document_type", "date"],
    }


def prompt(types, doc):
    text = (doc.get("content") or "")[:TEXT_CHARS]
    return (
        f"Allowed types: {', '.join(sorted(types))}\n\n"
        f"Filename: {doc.get('original_file_name') or ''}\n\nText:\n{text}"
    )


# ── the archive ──────────────────────────────────────────────────────────────

DOC_FIELDS = "id,title,content,created,added,document_type,tags,original_file_name"


class Archive:
    """The documents, types and tags, fetched once."""

    def __init__(self, client):
        self.client = client
        self.types = {t["id"]: t["name"] for t in client.all("/api/document_types/")}
        self.tags = {t["name"]: t["id"] for t in client.all("/api/tags/")}
        self.docs = client.all(f"/api/documents/?fields={DOC_FIELDS}")

    def type_of(self, doc):
        return self.types.get(doc.get("document_type"))

    def has_tag(self, doc, name):
        return self.tags.get(name) in (doc.get("tags") or [])

    def verified(self):
        """Typed documents whose type a human or a fixed rule gave: the
        verified tag, or the no-ai tag (Papra import, woob bills)."""
        return [
            d
            for d in self.docs
            if self.type_of(d)
            and (self.has_tag(d, VERIFIED_TAG) or self.has_tag(d, NO_AI_TAG))
        ]

    def scope(self, name):
        """untyped: no type. ai: filed by the AI (no no-ai tag), not verified.
        all: every document not verified."""
        out = [d for d in self.docs if not self.has_tag(d, VERIFIED_TAG)]
        if name == "untyped":
            return [d for d in out if not self.type_of(d)]
        if name == "ai":
            return [d for d in out if not self.has_tag(d, NO_AI_TAG)]
        return out


def sample(docs, per_type, type_of):
    """Up to `per_type` documents of each type, the same ones on every run."""
    by_type = {}
    for d in sorted(docs, key=lambda d: hashlib.md5(str(d["id"]).encode()).hexdigest()):
        group = by_type.setdefault(type_of(d), [])
        if len(group) < per_type:
            group.append(d)
    return [d for group in by_type.values() for d in group]


def day(value):
    try:
        return dt.date.fromisoformat(str(value)[:10])
    except ValueError:
        return None


def usable_date(value, ignore, today=None):
    """A date worth writing: real, not ignored, not a placeholder, not future."""
    got = day(value)
    today = today or dt.date.today()
    if not got or str(value)[:10] in ignore | PLACEHOLDER_DATES:
        return None
    return str(got) if OLDEST_YEAR <= got.year and got <= today else None


def date_ok(answer, expected, ignore):
    got, want = day(answer), day(expected)
    if not got or not want or str(answer)[:10] in ignore:
        return False
    return abs((got - want).days) <= DATE_SLACK_DAYS


# ── bench ────────────────────────────────────────────────────────────────────


def bench(archive, ollama, models, per_type, ignore, log, clock=time.monotonic):
    docs = sample(archive.verified(), per_type, archive.type_of)
    types = set(archive.types.values())
    log(f"bench: {len(docs)} verified documents, {len(models)} models")
    report = {}
    for model in models:
        rows = []
        for d in docs:
            t0 = clock()
            try:
                ans = ollama.classify(model, types, d)
            except (urllib.error.URLError, OSError, ValueError, KeyError) as e:
                rows.append({"id": d["id"], "error": str(e)})
                continue
            rows.append(
                {
                    "id": d["id"],
                    "type_ok": ans.get("document_type") == archive.type_of(d),
                    "date_ok": date_ok(ans.get("date"), d.get("created"), ignore),
                    "secs": round(clock() - t0, 1),
                }
            )
        report[model] = summarize(rows)
        log(f"bench: {model} {report[model]}")
    return report


def summarize(rows):
    done = [r for r in rows if "error" not in r]
    n = len(done) or 1
    secs = sorted(r["secs"] for r in done) or [0]
    return {
        "docs": len(rows),
        "errors": len(rows) - len(done),
        "type_pct": round(100 * sum(r["type_ok"] for r in done) / n, 1),
        "date_pct": round(100 * sum(r["date_ok"] for r in done) / n, 1),
        "median_secs": secs[len(secs) // 2],
    }


def winner(report, current):
    """The model to switch to, or None: it must beat the current one by
    WIN_MARGIN points with no errors."""
    base = report.get(current, {}).get("type_pct", 0)
    best = None
    for model, s in report.items():
        if model == current or s["errors"] or s["type_pct"] < base + WIN_MARGIN:
            continue
        if best is None or s["type_pct"] > report[best]["type_pct"]:
            best = model
    return best


# ── retype / apply ───────────────────────────────────────────────────────────


def propose(archive, ollama, model, docs, ignore, log):
    types = set(archive.types.values())
    out = []
    for d in docs:
        try:
            ans = ollama.classify(model, types, d)
        except (urllib.error.URLError, OSError, ValueError, KeyError) as e:
            log(f"retype: {d['id']} failed: {e}")
            continue
        out.append(
            {
                "id": d["id"],
                "title": d.get("title"),
                "type": archive.type_of(d) or UNTYPED,
                "new_type": ans.get("document_type"),
                "date": str(d.get("created", ""))[:10],
                "new_date": usable_date(ans.get("date"), ignore),
            }
        )
    return out


def changes(proposals):
    return [
        p
        for p in proposals
        if p["new_type"] != p["type"] or (p["new_date"] and p["new_date"] != p["date"])
    ]


def apply(client, archive, proposals, dates, log):
    """PATCH each proposal's type (and date with `dates`), and tag it verified."""
    ids = {name: i for i, name in archive.types.items()}
    verified = client.ensure("/api/tags/", VERIFIED_TAG, matching_algorithm=0)
    current = {d["id"]: d for d in archive.docs}
    for p in proposals:
        doc = current.get(p["id"])
        if doc is None or p["new_type"] not in ids:
            log(f"apply: skip {p['id']} (unknown document or type)")
            continue
        payload = {
            "document_type": ids[p["new_type"]],
            "tags": sorted(set(doc.get("tags") or []) | {verified}),
        }
        if dates and p.get("new_date"):
            payload["created"] = p["new_date"]
        client.patch(f"/api/documents/{p['id']}/", payload)
    log(f"apply: {len(proposals)} documents")


# ── audit ────────────────────────────────────────────────────────────────────


def audit(archive, ignore, today):
    """Counts of what looks wrong; each list holds document ids."""
    found = {
        "untyped": [],
        "date_is_added_day": [],
        "ignored_date": [],
        "implausible_year": [],
    }
    for d in archive.docs:
        created, added = day(d.get("created")), day(d.get("added"))
        if not archive.type_of(d):
            found["untyped"].append(d["id"])
        if created and added and created == added:
            found["date_is_added_day"].append(d["id"])
        if str(d.get("created", ""))[:10] in ignore:
            found["ignored_date"].append(d["id"])
        if created and (created.year < 1990 or created > today):
            found["implausible_year"].append(d["id"])
    used = Counter(archive.type_of(d) for d in archive.docs)
    found["unused_types"] = sorted(t for t in archive.types.values() if not used[t])
    found["tags_named_like_types"] = sorted(
        set(archive.tags) & set(archive.types.values())
    )
    return found


# ── cli ──────────────────────────────────────────────────────────────────────


# ── check ────────────────────────────────────────────────────────────────────


def check(cfg, archive, ollama, log, today):
    """The monthly maintenance pass. Returns its result, or None when this
    month already ran. Raises OSError (URLError) when Ollama is unreachable."""
    path = f"{cfg.state}/check-{today:%Y-%m}.json"
    if os.path.exists(path):
        return None
    installed = ollama.models()
    candidates = sorted(set(cfg.candidates) | {cfg.model})
    pulled = []
    for m in candidates:
        if m not in installed:
            log(f"check: pulling {m}")
            ollama.pull(m)
            pulled.append(m)

    found = audit(archive, cfg.ignore_dates, today)
    rows = changes(
        propose(
            archive, ollama, cfg.model, archive.scope("untyped"), cfg.ignore_dates, log
        )
    )
    proposals = None
    if rows:
        proposals = f"{cfg.state}/proposals-{stamp()}.json"
        write_json(proposals, rows)

    seen_path = f"{cfg.state}/benched.json"
    seen = set(read_json(seen_path, []))
    new = [m for m in candidates if m not in seen]
    report = best = None
    if new or today.month in BENCH_MONTHS:
        report = bench(archive, ollama, candidates, 4, cfg.ignore_dates, log)
        best = winner(report, cfg.model)
        write_json(
            f"{cfg.state}/bench-{stamp()}.json",
            {"current": cfg.model, "winner": best, "report": report},
        )
        write_json(seen_path, sorted(seen | set(candidates)))

    result = {
        "month": f"{today:%Y-%m}",
        "model": cfg.model,
        "pulled": pulled,
        "audit": {k: len(v) for k, v in found.items() if isinstance(v, list)},
        "unused_types": found["unused_types"],
        "proposals": proposals,
        "proposal_count": len(rows),
        "bench": report,
        "winner": best,
    }
    write_json(path, result)
    return result


def summary(r):
    """The Telegram text for one check result."""
    a = r["audit"]
    lines = [f"Paperless monthly check ({r['month']}, {r['model']})", ""]
    if r["pulled"]:
        lines.append(f"- pulled: {', '.join(r['pulled'])}")
    lines.append(
        f"- audit: {a['untyped']} untyped, {a['date_is_added_day']} dated on their "
        f"added day, {a['ignored_date']} on an ignored date, "
        f"{a['implausible_year']} implausible years"
    )
    if r["unused_types"]:
        lines.append(f"- unused types: {', '.join(r['unused_types'])}")
    if r["proposals"]:
        lines.append(
            f"- {r['proposal_count']} proposals for untyped documents, review then: "
            f"sudo paperless-ai apply {r['proposals']} --dates"
        )
    if r["bench"]:
        scores = ", ".join(
            f"{m} {s['type_pct']}%/{s['date_pct']}%"
            for m, s in sorted(r["bench"].items())
        )
        lines.append(f"- bench (type/date): {scores}")
        lines.append(
            f"- better model: {r['winner']} (set PAPERLESS_AI_LLM_MODEL in nic-os, "
            f"then retype --scope ai)"
            if r["winner"]
            else "- current model stays the best"
        )
    return "\n".join(lines)


def read_json(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def stamp(now=None):
    return (now or dt.datetime.now()).strftime("%Y%m%d-%H%M%S")


def write_json(path, data):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=1)


def table(rows):
    return "\n".join(
        f"{p['id']:>5}  {p['type']} -> {p['new_type']}"
        + (
            f"  date {p['date']} -> {p['new_date']}"
            if p["new_date"] != p["date"]
            else ""
        )
        for p in rows
    )


def parse(argv):
    ap = argparse.ArgumentParser(prog="paperless-ai")
    sub = ap.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("bench")
    b.add_argument("models", nargs="*", help="default: every Ollama chat model")
    b.add_argument("--per-type", type=int, default=4)
    r = sub.add_parser("retype")
    r.add_argument("--scope", choices=["untyped", "ai", "all"], default="ai")
    r.add_argument("--model", help="default: PAPERLESS_AI_LLM_MODEL")
    a = sub.add_parser("apply")
    a.add_argument("file")
    a.add_argument("--dates", action="store_true", help="also set the created date")
    sub.add_parser("audit")
    sub.add_parser("check")
    return ap.parse_args(argv)


def main(argv=None, env=None, client=None, ollama=None, log=None):
    args = parse(sys.argv[1:] if argv is None else argv)
    cfg = Config.from_env(env)
    log = log or logger("paperless-ai")
    if client is None:
        client = Paperless(cfg.url, cfg.user, read_secret(cfg.password_file))
    ollama = ollama or Ollama(cfg.ollama)
    archive = Archive(client)

    if args.cmd == "bench":
        models = args.models or ollama.models()
        report = bench(archive, ollama, models, args.per_type, cfg.ignore_dates, log)
        best = winner(report, cfg.model)
        write_json(
            f"{cfg.state}/bench-{stamp()}.json",
            {"current": cfg.model, "winner": best, "report": report},
        )
        print(
            json.dumps(
                {"current": cfg.model, "winner": best, "report": report}, indent=1
            )
        )
    elif args.cmd == "retype":
        model = args.model or cfg.model
        docs = archive.scope(args.scope)
        log(f"retype: {len(docs)} documents ({args.scope}) with {model}")
        rows = changes(propose(archive, ollama, model, docs, cfg.ignore_dates, log))
        path = f"{cfg.state}/proposals-{stamp()}.json"
        write_json(path, rows)
        print(table(rows))
        print(
            f"\n{len(rows)} changes in {path}; review, then: paperless-ai apply {path}"
        )
    elif args.cmd == "check":
        today = dt.date.today()
        try:
            result = check(cfg, archive, ollama, log, today)
        except (urllib.error.URLError, OSError) as e:
            log(f"check: Ollama unreachable: {e}")
            if today.day < CHECK_LAST_DAY:
                return UNREACHABLE
            print(f"Paperless monthly check skipped: Ollama unreachable all week ({e})")
            return 0
        if result:
            print(summary(result))
    elif args.cmd == "apply":
        with open(args.file, encoding="utf-8") as f:
            apply(client, archive, json.load(f), args.dates, log)
    else:
        found = audit(archive, cfg.ignore_dates, dt.date.today())
        write_json(f"{cfg.state}/audit-{stamp()}.json", found)
        print(json.dumps({k: len(v) for k, v in found.items()}, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
