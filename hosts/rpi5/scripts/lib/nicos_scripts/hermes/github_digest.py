#!/usr/bin/env python3
"""
hermes-github-digest: the daily GitHub digest, as one Telegram Rich Message.

- Upstream: PRs and issues opened by Nico or his bot in other people's repos.
- Followed: unread notifications of nSimonFR on threads he subscribed to or joined.
- Releases of the repos he watches, nic-os (to approve, auto-merged, failed units), blogs.

His notifications come through a OneCLI session of their own (GITHUB_NSIMONFR_PROXY),
which reaches no other endpoint. Nothing is marked read, and a thread comes back when it
moves again. Everything else is read as the bot. Trusk, and PRs in his own repos, are left out.

Each run covers the time since the last one Telegram accepted.

Env: GITHUB_NSIMONFR_PROXY, GITHUB_DIGEST_STATE, TELEGRAM_SEND, TELEGRAM_CHAT_ID.
"""

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

from ..httpjson import http_json
from ..logs import logger
from ..secrets import env_str
from ..state import ensure_dir, load_json, save_json

log = logger("hermes-github-digest", lambda: sys.stderr)

API = "https://api.github.com"
DEFAULT_STATE = "~/.hermes/workspace/github-digest/state.json"
ME = ("nSimonFR", "nSimonFR-ai")
WORK = "trusk-official"
INFRA = "nSimonFR/nic-os"
FIRST_RUN_DAYS = 7
WAITING_DAYS = 365
FOLD_AT = 5
MAX_ITEMS = 50
TITLE_MAX = 90
SNIPPET_MAX = 140

COMMENT = "author { login __typename } createdAt bodyText"
FIELDS = f"""
  __typename
  ... on PullRequest {{
    url title number state updatedAt mergedAt closedAt isDraft reviewDecision mergeable
    repository {{ nameWithOwner }}
    commits(last: 1) {{ nodes {{ commit {{ statusCheckRollup {{ state }} }} }} }}
    comments(last: 5) {{ nodes {{ {COMMENT} }} }}
    reviews(last: 5) {{ nodes {{ {COMMENT} state }} }}
  }}
  ... on Issue {{
    url title number state stateReason updatedAt closedAt
    repository {{ nameWithOwner }}
    comments(last: 5) {{ nodes {{ {COMMENT} }} }}
  }}
"""
DISCUSSION = f"""
  __typename url title number updatedAt closedAt isAnswered
  repository {{ nameWithOwner }}
  comments(last: 5) {{ nodes {{ {COMMENT} }} }}
"""


@dataclass(frozen=True)
class Config:
    inbox_proxy: str = ""
    state_file: str = DEFAULT_STATE
    telegram_send: str = "telegram-send"
    chat_id: str = ""

    @classmethod
    def from_env(cls, env=None):
        return cls(
            inbox_proxy=env_str("GITHUB_NSIMONFR_PROXY", "", env),
            state_file=os.path.expanduser(
                env_str("GITHUB_DIGEST_STATE", DEFAULT_STATE, env)
            ),
            telegram_send=env_str("TELEGRAM_SEND", "telegram-send", env),
            chat_id=env_str("TELEGRAM_CHAT_ID", "", env),
        )


# ---------------------------------------------------------------- GitHub


def request(path, method="GET", payload=None):
    # The gateway replaces this header; GitHub refuses a request without one.
    headers = {
        "Accept": "application/vnd.github+json",
        "Authorization": "Bearer onecli",
        "User-Agent": "github-digest",
    }
    data = json.dumps(payload).encode() if payload is not None else None
    return urllib.request.Request(API + path, data, headers, method=method)


def proxied(proxy):
    handler = urllib.request.ProxyHandler({"https": proxy})
    return urllib.request.build_opener(handler).open


def iso(when):
    return when.strftime("%Y-%m-%dT%H:%M:%SZ")


def parse(stamp):
    return datetime.fromisoformat(stamp.replace("Z", "+00:00"))


def inbox(since, opener=None):
    out = []
    for page in range(1, 41):
        req = request(f"/notifications?per_page=50&page={page}&since={iso(since)}")
        batch = http_json(req, opener=opener)
        out += batch
        if len(batch) < 50:
            return out
    raise ValueError("notifications: more than 2000 in the window")


def wanted(note):
    """Outside repos, plus what others open in his own. His PRs there have their own flow."""
    owner = note["repository"]["owner"]["login"]
    kind = note["subject"]["type"]
    if owner == WORK or kind not in ("Issue", "PullRequest", "Discussion", "Release"):
        return False
    return owner not in ME or kind in ("Issue", "Discussion")


def graphql(query, opener=None):
    """`data`, keeping what resolved when one thread of the batch was deleted or moved."""
    out = http_json(request("/graphql", "POST", {"query": query}), opener=opener)
    data = out.get("data")
    if not data or not any(data.values()):
        raise ValueError(f"graphql: {str(out.get('errors'))[:200]}")
    return data


def upstream(since, now, opener=None):
    """(open, closed since) PRs and issues of his two accounts in others' repos."""
    who = " ".join(f"author:{a}" for a in ME)
    who += "".join(f" -user:{a}" for a in ME) + f" -org:{WORK} is:public"
    recent = iso(now - timedelta(days=WAITING_DAYS))
    search = "{}: search(type: ISSUE, first: 50, query: {}) {{ nodes {{ {} }} }}"
    data = graphql(
        "{"
        + search.format(
            "open",
            json.dumps(f"is:open archived:false {who} updated:>={recent}"),
            FIELDS,
        )
        + search.format(
            "closed", json.dumps(f"is:closed {who} closed:>={iso(since)}"), FIELDS
        )
        + "}",
        opener,
    )
    if not data.get("open") or not data.get("closed"):
        raise ValueError("graphql: incomplete search")
    return data["open"]["nodes"], data["closed"]["nodes"]


def threads(notes, opener=None):
    """{notification id: details} of issue, PR and discussion notifications."""
    parts = []
    for i, n in enumerate(notes):
        owner, name = n["repository"]["full_name"].split("/")
        number = (n["subject"]["url"] or "").rsplit("/", 1)[-1]
        if not number.isdigit():
            continue
        field = (
            f"item: discussion(number: {number}) {{ {DISCUSSION} }}"
            if n["subject"]["type"] == "Discussion"
            else f"item: issueOrPullRequest(number: {number}) {{ {FIELDS} }}"
        )
        repo = f"owner: {json.dumps(owner)}, name: {json.dumps(name)}"
        parts.append(f"n{i}: repository({repo}) {{ {field} }}")
    if not parts:
        return {}
    data = graphql("{" + " ".join(parts) + "}", opener)
    return {
        n["id"]: data[f"n{i}"]["item"]
        for i, n in enumerate(notes)
        if (data.get(f"n{i}") or {}).get("item")
    }


def releases(notes, opener=None):
    """One entry per repo: its newest stable release, else its newest pre-release."""
    by_repo = {}
    for n in notes:
        # The subject ends in a numeric id, which is not a tag: only the API knows the link.
        try:
            rel = http_json(
                request(n["subject"]["url"].removeprefix(API)), opener=opener
            )
        except (OSError, ValueError) as e:
            log(f"release {n['subject']['title']}: {e}")
            continue
        by_repo.setdefault(n["repository"]["full_name"], []).append(
            {
                "url": rel["html_url"],
                "title": rel.get("tag_name") or n["subject"]["title"],
                "pre": bool(rel.get("prerelease")),
                "at": rel.get("published_at") or n["updated_at"],
            }
        )
    out = []
    for repo, found in sorted(by_repo.items(), key=lambda kv: kv[0].lower()):
        found.sort(key=lambda r: (not r["pre"], r["at"]), reverse=True)
        out.append({"repo": repo, "all": found})
    return out


def infra(since, opener=None):
    """(open PRs to approve, Renovate PRs merged since) of nic-os."""
    node = "nodes { ... on PullRequest { url title number headRefName } }"
    search = "{}: search(type: ISSUE, first: 50, query: {}) {{ {} }}"
    base = f"repo:{INFRA} is:pr"
    data = graphql(
        "{"
        + search.format("open", json.dumps(f"{base} is:open draft:false"), node)
        + search.format("merged", json.dumps(f"{base} merged:>={iso(since)}"), node)
        + "}",
        opener,
    )
    # By branch: Renovate adopts PRs that other identities opened.
    merged = [
        p for p in data["merged"]["nodes"] if p["headRefName"].startswith("renovate/")
    ]
    return data["open"]["nodes"], merged


# ---------------------------------------------------------------- the Pi


def failed_units(run=None):
    run = run or subprocess.run
    out = set()
    for scope in ("system", "user"):
        cmd = ["systemctl", f"--{scope}", "--failed", "--no-legend", "--plain"]
        proc = run(cmd, capture_output=True, text=True, timeout=30)
        if proc.returncode:
            raise ValueError(f"{scope} manager: {proc.stderr.strip()[:120]}")
        out |= {line.split()[0] for line in proc.stdout.splitlines() if line.strip()}
    return sorted(out)


def articles(run=None):
    run = run or subprocess.run
    run(["blogwatcher", "scan"], capture_output=True, text=True, timeout=300)
    proc = run(["blogwatcher", "articles"], capture_output=True, text=True, timeout=60)
    if proc.returncode:
        raise ValueError(proc.stderr.strip()[:120])
    out = []
    for line in proc.stdout.splitlines():
        if m := re.match(r"\s*\[(\d+)\]\s+\[[^]]+\]\s+(.*)", line):
            out.append({"id": m[1], "title": m[2], "blog": "", "url": ""})
        elif out and (m := re.match(r"\s*(Blog|URL):\s*(.*)", line)):
            out[-1][m[1].lower()] = m[2].strip()
    return out


# ---------------------------------------------------------------- rendering


def clean(text, limit):
    """One line of someone else's text, unable to open Markdown or HTML of its own."""
    s = re.sub(r"\s+", " ", text or "").strip()
    if len(s) > limit:
        s = s[: limit - 1].rstrip() + "…"
    s = s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    return re.sub(r"([\\`*_\[\]|~$])", r"\\\1", s)


def link(label, url):
    return f"[{clean(label, TITLE_MAX)}]({url.replace('(', '%28').replace(')', '%29')})"


def age(stamp, now):
    days = (now - parse(stamp)).days
    return f"{days} d" if days else "today"


def replies(item, since=None):
    """Comments and reviews by other humans, oldest first."""
    found = [
        *item["comments"]["nodes"],
        *(item.get("reviews") or {"nodes": []})["nodes"],
    ]
    return sorted(
        (
            c
            for c in found
            if c["author"]
            and c["author"]["__typename"] != "Bot"
            and c["author"]["login"] not in ME
            and (c["bodyText"].strip() or c.get("state") in VERDICTS)
            and (since is None or parse(c["createdAt"]) >= since)
        ),
        key=lambda c: c["createdAt"],
    )


VERDICTS = {"APPROVED": "✅ approved", "CHANGES_REQUESTED": "🔴 requested changes"}


def outcome(item):
    if item.get("mergedAt"):
        return "🟣 merged"
    if item.get("isAnswered"):
        return "✅ answered"
    if item.get("closedAt"):
        reason = item.get("stateReason")
        return "✅ done" if reason == "COMPLETED" else "⚪ closed"
    return ""


def blockers(item):
    if item["__typename"] != "PullRequest" or item["state"] != "OPEN":
        return []
    commits = item["commits"]["nodes"]
    checks = (commits and commits[0]["commit"]["statusCheckRollup"]) or {}
    return [
        label
        for on, label in (
            (item["isDraft"], "draft"),
            (item["reviewDecision"] == "CHANGES_REQUESTED", "changes requested"),
            (item["reviewDecision"] == "APPROVED", "approved"),
            (checks.get("state") in ("FAILURE", "ERROR"), "CI failing"),
            (item["mergeable"] == "CONFLICTING", "conflicts"),
        )
        if on
    ]


def entry(item, now, since=None, reply=True):
    """`- **repo #1** title`, then its state and the last reply on a second line."""
    name = f"{item['repository']['nameWithOwner']} #{item['number']}"
    line = f"- {link(name, item['url'])} {clean(item['title'], TITLE_MAX)}"
    facts = [outcome(item), *blockers(item)]
    said = replies(item, since) if reply else []
    if said:
        last = said[-1]
        verdict = VERDICTS.get(last.get("state"), "")
        text = clean(last["bodyText"], SNIPPET_MAX)
        who = f"**{clean(last['author']['login'], 40)}**"
        facts.append(
            " ".join(filter(None, (who, verdict, f"“{text}”" if text else "")))
        )
    if not reply:
        facts.append(f"last activity {age(item['updatedAt'], now)}")
    facts = [f for f in facts if f]
    return line + ("  \n  " + " · ".join(facts) if facts else "")


def fold(title, rows):
    return [
        f"<details><summary>{title} ({len(rows)})</summary>",
        "",
        *rows,
        "",
        "</details>",
        "",
    ]


def section(title, rows, folded=False):
    """Past FOLD_AT rows, the first ones stay in sight and the rest fold."""
    if not rows:
        return []
    if folded:
        return fold(title, rows)
    out = [f"## {title}", "", *rows[:FOLD_AT], ""]
    return out + (fold("More", rows[FOLD_AT:]) if rows[FOLD_AT:] else [])


def release_row(r):
    top, rest = r["all"][0], r["all"][1:]
    more = f" · +{len(rest)} more" if rest else ""
    pre = " · pre-release" if top["pre"] else ""
    return f"- {link(r['repo'] + ' ' + top['title'], top['url'])}{pre}{more}"


def pr_row(p):
    return f"- {link('#' + str(p['number']), p['url'])} {clean(p['title'], TITLE_MAX)}"


def article_row(a):
    title = link(a["title"], a["url"]) if a["url"] else clean(a["title"], TITLE_MAX)
    return f"- {title} · {clean(a['blog'], 40)}"


# ---------------------------------------------------------------- the digest


def build(cfg, since, now, opener=None, inbox_opener=None, run=None):
    """(markdown, article ids shown, complete)."""
    warnings = []

    complete = True

    def part(label, default, fn, *args):
        nonlocal complete
        try:
            return fn(*args)
        except (
            OSError,
            ValueError,
            KeyError,
            TypeError,
            subprocess.SubprocessError,
        ) as e:
            log(f"{label}: {e!r}")
            warnings.append(f"{label}: {clean(str(e), 160)}")
            complete = False
            return default

    if not inbox_opener:
        inbox_opener = proxied(cfg.inbox_proxy) if cfg.inbox_proxy else None
    if inbox_opener:
        notes = part("notifications", [], inbox, since, inbox_opener)
    else:
        notes = []
        complete = False
        warnings.append("notifications: GITHUB_NSIMONFR_PROXY is not set")
    notes = [n for n in notes if wanted(n)]
    if len(notes) > MAX_ITEMS:
        warnings.append(f"{len(notes) - MAX_ITEMS} older notifications not shown")
        notes = notes[:MAX_ITEMS]
    talk = [n for n in notes if n["subject"]["type"] != "Release"]
    shipped = [n for n in notes if n["subject"]["type"] == "Release"]

    opened, closed = part("upstream", ([], []), upstream, since, now, opener)
    news = closed + [i for i in opened if replies(i, since)]
    news_urls = {i["url"] for i in news}
    waiting = [i for i in opened if i["url"] not in news_urls]
    mine = {i["url"] for i in opened + closed}

    details = part("followed threads", {}, threads, talk, opener)
    followed = [details[n["id"]] for n in talk if n["id"] in details]
    followed = [i for i in followed if i["url"] not in mine]
    shipped = part("releases", [], releases, shipped, opener)
    to_approve, merged = part("nic-os", ([], []), infra, since, opener)
    units = part("failed units", [], failed_units, run)
    posts = part("blogs", [], articles, run)[:MAX_ITEMS]

    body = section(
        "🔀 My PRs and issues upstream", [entry(i, now, since) for i in news]
    )
    body += section(
        "⏳ Still waiting upstream",
        [entry(i, now, reply=False) for i in waiting],
        folded=True,
    )
    body += section("🔔 Threads I follow", [entry(i, now) for i in followed])
    body += section("📦 Releases", [release_row(r) for r in shipped])
    body += section("🔴 Failed units on rpi5", [f"- `{u}`" for u in units])
    body += section(
        "🛠 nic-os PRs to approve", [pr_row(p) for p in to_approve], folded=True
    )
    body += section(
        "🤖 nic-os updates auto-merged", [pr_row(p) for p in merged], folded=True
    )
    body += section("📰 Articles", [article_row(a) for a in posts], folded=True)

    lines = [f"# 🐙 Daily GitHub — {now.astimezone():%A %-d %B}", ""]
    for w in warnings:
        lines += [f"> ⚠️ {w}", ""]
    lines += body or ["Nothing new."]
    return "\n".join(lines), [a["id"] for a in posts], complete


def send(cfg, text, run=None):
    cmd = [cfg.telegram_send, "-m", "rich"]
    if cfg.chat_id:
        cmd += ["-c", cfg.chat_id]
    proc = (run or subprocess.run)(
        cmd, input=text, capture_output=True, text=True, timeout=60
    )
    return proc.returncode == 0 and '"ok":true' in (proc.stdout or "")


def main(argv=None, env=None, opener=None, inbox_opener=None, run=None, now=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[1])
    ap.add_argument(
        "--dry-run",
        action="store_true",
        help="print it; send nothing and keep the state",
    )
    args = ap.parse_args(argv)
    cfg = Config.from_env(env)
    now = now or datetime.now(timezone.utc)
    last = load_json(cfg.state_file, {}).get("sent")
    since = parse(last) if last else now - timedelta(days=FIRST_RUN_DAYS)

    text, posts, complete = build(cfg, since, now, opener, inbox_opener, run)
    if args.dry_run:
        print(text)
        return 0
    if not send(cfg, text, run):
        log("FATAL: telegram send rejected")
        return 1
    # A part that failed is looked up again from the same date tomorrow.
    if complete:
        ensure_dir(os.path.dirname(cfg.state_file))
        save_json(cfg.state_file, {"sent": iso(now)})
    for i in posts:
        (run or subprocess.run)(["blogwatcher", "read", i], capture_output=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
