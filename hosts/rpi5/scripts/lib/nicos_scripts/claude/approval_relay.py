#!/usr/bin/env python3
"""pr-approval-relay — tell the T3 thread that owns a PR when its head gets approved.

A thread hands a PR back for review and stops; nothing tells it the approval came,
so the merge and the deploy go unwatched. Each run asks GitHub for the PRs whose
current head the reviewer approved, finds the thread that linked each one, on this
host or on a linked T3 host, through T3's MCP endpoint, and sends it one message.
No agent runs here and no thread is kept: that message is all T3 shows.

An approval is closed once its thread was told, or once every linked host answered
that it has no such thread. A host that is asleep is asked when it is back; a host
that answered is not asked again. One still open after RELAY_DAYS is given up.
The first run closes every approval already given, and tells nobody.

Config via environment:
  RELAY_REPOS          owner/name, space-separated  (default nSimonFR/nic-os)
  RELAY_REVIEWER       whose approval counts         (default nSimonFR)
  RELAY_DAYS           how old an approval may be    (default 3)
  RELAY_STATE          (default ~/.local/state/pr-approval-relay/state.json)
  RELAY_T3_MCP         T3's MCP endpoint             (default http://127.0.0.1:3773/mcp)
  RELAY_T3_TOKEN_FILE  its bearer token              (default /var/lib/t3-mcp-token/token)
  RELAY_GH             gh binary                     (default gh)
  RELAY_DRY_RUN        "0" to send and record        (default dry run)
"""

import json
import subprocess
import sys
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path

from ..httpjson import _urlopen
from ..logs import logger
from ..secrets import env_int, env_str, read_secret
from ..state import ensure_dir, load_json, save_json

log = logger("pr-approval-relay")

# 100 PRs by last update: more than RELAY_DAYS of this repo (56 in 3 days), so an
# approval whose host was asleep is still listed when the host is back.
# Opinionated reviews: a comment after the approval does not replace it, as in the gate.
QUERY = """
query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) {
  pullRequests(first: 100, states: [OPEN, MERGED], orderBy: {field: UPDATED_AT, direction: DESC}) {
    nodes { number url headRefOid
      latestOpinionatedReviews(first: 10) {
        nodes { author { login } state submittedAt commit { oid } } } } } } }
"""

MESSAGE = (
    "Approved: {reviewer} approved {url} at {sha8} (relayed by pr-approval-relay; "
    '`gh pr view` is the proof). Follow the `pr` skill, step 5 "Approved": see it '
    "merged, deployed and checked live, then report once."
)

# This host, among the hosts asked: seen from here it has no environment id.
LOCAL = "local"


@dataclass(frozen=True)
class Config:
    repos: tuple
    state: Path
    reviewer: str = "nSimonFR"
    days: int = 3
    mcp: str = "http://127.0.0.1:3773/mcp"
    token_file: str = "/var/lib/t3-mcp-token/token"
    gh: str = "gh"
    dry_run: bool = True

    @classmethod
    def from_env(cls, env=None):
        home = Path(env_str("HOME", "", env) or Path.home())
        return cls(
            repos=tuple(env_str("RELAY_REPOS", "nSimonFR/nic-os", env).split()),
            state=Path(
                env_str("RELAY_STATE", "", env)
                or home / ".local/state/pr-approval-relay/state.json"
            ),
            reviewer=env_str("RELAY_REVIEWER", "nSimonFR", env),
            days=env_int("RELAY_DAYS", 3, env),
            mcp=env_str("RELAY_T3_MCP", "http://127.0.0.1:3773/mcp", env),
            token_file=env_str(
                "RELAY_T3_TOKEN_FILE", "/var/lib/t3-mcp-token/token", env
            ),
            gh=env_str("RELAY_GH", "gh", env),
            dry_run=env_str("RELAY_DRY_RUN", "1", env) != "0",
        )


@dataclass(frozen=True)
class Approval:
    number: int
    sha: str
    url: str


def approvals(cfg, run=subprocess.run, now=time.time):
    """The reviewer's approvals of a PR's current head: a later push voids one, and
    auto-merge usually lands the PR before this runs, so merged PRs count."""
    since = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now() - cfg.days * 86400))
    out = []
    for repo in cfg.repos:
        owner, _, name = repo.partition("/")
        res = run(
            [cfg.gh, "api", "graphql", "-f", f"owner={owner}", "-f", f"name={name}"]
            + ["-f", f"query={QUERY}"],
            capture_output=True,
            text=True,
            timeout=60,
            check=True,
        )
        for pr in json.loads(res.stdout)["data"]["repository"]["pullRequests"]["nodes"]:
            if any(
                (r.get("author") or {}).get("login") == cfg.reviewer
                and r["state"] == "APPROVED"
                and (r.get("commit") or {}).get("oid") == pr["headRefOid"]
                and r["submittedAt"] > since
                for r in pr["latestOpinionatedReviews"]["nodes"]
            ):
                out.append(Approval(pr["number"], pr["headRefOid"], pr["url"]))
    return out


class T3:
    """T3's MCP endpoint over HTTP: just enough to call a tool."""

    def __init__(self, url, token, opener=None):
        self.url, self.token, self.opener, self.session = url, token, opener, None

    def rpc(self, method, params=None, reply=True):
        body = {"jsonrpc": "2.0", "method": method, "params": params or {}}
        if reply:
            body["id"] = 1
        headers = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "Authorization": f"Bearer {self.token}",
        }
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        req = urllib.request.Request(
            self.url, data=json.dumps(body).encode(), headers=headers, method="POST"
        )
        with _urlopen(self.opener)(req, timeout=60) as resp:
            self.session = resp.headers.get("Mcp-Session-Id") or self.session
            raw = resp.read().decode()
        if not reply:
            return None
        # One JSON object, or a server-sent event stream carrying it.
        frames = [raw] + [
            line[5:] for line in raw.splitlines() if line.startswith("data:")
        ]
        for frame in frames:
            try:
                msg = json.loads(frame)
            except ValueError:
                continue
            if "error" in msg:
                raise RuntimeError(f"{method}: {msg['error']}")
            if "result" in msg:
                return msg["result"]
        raise RuntimeError(f"{method}: no result in {raw[:200]!r}")

    def call(self, tool, host=LOCAL, **args):
        if not self.session:
            self.rpc(
                "initialize",
                {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {},
                    "clientInfo": {"name": "pr-approval-relay", "version": "1"},
                },
            )
            self.rpc("notifications/initialized", reply=False)
        if host != LOCAL:
            args["environmentId"] = host
        res = self.rpc("tools/call", {"name": tool, "arguments": args})
        text = "".join(c.get("text", "") for c in res.get("content") or [])
        if res.get("isError"):
            raise RuntimeError(f"{tool}: {text[:300]}")
        return json.loads(text)


def owner(t3, host, url):
    """The thread on `host` that linked the PR, or None. Several linked it: T3's first
    hit. T3 searches neither archived threads nor delegated children, so a PR only
    they linked ends with no owner."""
    hits = t3.call("t3_thread_search", host, query=url, limit=20).get("matches") or []
    for hit in hits:
        cursor = {}
        while True:
            page = t3.call(
                "list_thread_pull_requests", host, threadId=hit["threadId"], **cursor
            )
            if any(
                (pr.get("url") or "").lower() == url.lower()
                for pr in page.get("pullRequests") or []
            ):
                return hit["threadId"]
            if not page.get("nextCursor"):
                break
            cursor = {"cursor": page["nextCursor"]}
    return None


def relay(cfg, t3, a, entry, every, up, log=log):
    """Ask the hosts not asked yet and tell the owner; entry["done"] closes the
    approval. -> what went wrong, "" when nothing did."""
    trouble = []
    for host in up:
        if host in entry["asked"]:
            continue
        try:
            thread = owner(t3, host, a.url)
            if thread and not cfg.dry_run:
                t3.call(
                    "t3_thread_send",
                    host,
                    threadId=thread,
                    mode="auto",
                    # T3 delivers a request id once: a retry after a lost reply is safe.
                    clientRequestId=f"pr-approved-{a.number}-{a.sha}",
                    message=MESSAGE.format(
                        reviewer=cfg.reviewer, url=a.url, sha8=a.sha[:8]
                    ),
                )
        except Exception as e:  # noqa: BLE001
            trouble.append(f"{host}: {e}")
            continue
        if not thread:
            entry["asked"].append(host)
        elif cfg.dry_run:
            log(f"DRY RUN — would tell {thread} on {host}: {a.url}")
            return ""
        else:
            entry["done"] = f"told {thread} on {host}"
            break
    else:
        if set(every) <= set(entry["asked"]):
            entry["done"] = "no owner"
    if entry.get("done"):
        log(f"{a.url}: {entry['done']}")
        return ""
    return "; ".join(trouble)


def patiently(ask, sleep):
    """ask(), again after 30 s and 2 min: the next run is an hour away, and a unit
    left failed that long pages."""
    for wait in (30, 120):
        try:
            return ask()
        except Exception:  # noqa: BLE001
            sleep(wait)
    return ask()


def main(
    env=None, run=subprocess.run, t3=None, now=time.time, log=log, sleep=time.sleep
):
    """Exit 1 only when GitHub or T3 is out of reach. A host or a thread that refuses
    can last for days: it is logged and asked again at the next run."""
    cfg = Config.from_env(env)
    try:
        found = patiently(lambda: approvals(cfg, run=run, now=now), sleep)
    except (subprocess.SubprocessError, OSError, ValueError, KeyError, TypeError) as e:
        log(f"GitHub did not answer: {getattr(e, 'stderr', None) or e}")
        return 1

    def save():
        if not cfg.dry_run:
            ensure_dir(str(cfg.state.parent))
            save_json(str(cfg.state), state, indent=1)

    # Two PRs can share a head: the PR is part of the key.
    todo = {f"{a.url}@{a.sha}": a for a in found}
    state = load_json(str(cfg.state), None)
    if state is None and not cfg.dry_run:
        # No state yet (or lost): the approvals already given were followed without
        # the relay. Telling their threads now would wake days of finished work.
        state = {
            k: {"pr": a.url, "at": now(), "done": "baseline"} for k, a in todo.items()
        }
        log(f"first run: {len(state)} earlier approvals taken as handled")
        save()
        return 0
    state = state or {}
    # An approval older than RELAY_DAYS is no longer listed: its entry can go.
    keep = now() - (cfg.days + 1) * 86400
    for key in [k for k, e in state.items() if e.get("at", 0) <= keep]:
        gone = state.pop(key)
        if not gone.get("done"):
            log(f"{gone['pr']}: given up, only {gone['asked']} answered")
        save()
    todo = {k: a for k, a in todo.items() if not state.get(k, {}).get("done")}
    if not todo:
        return 0
    try:
        t3 = t3 or T3(cfg.mcp, read_secret(cfg.token_file))
        links = (
            patiently(lambda: t3.call("t3_environment_links"), sleep).get("links") or []
        )
    except Exception as e:  # noqa: BLE001
        log(f"T3 did not answer: {e}")
        return 1
    every = [LOCAL] + [link["environmentId"] for link in links]
    up = [LOCAL] + [
        link["environmentId"] for link in links if link.get("status") == "reachable"
    ]
    for key, a in todo.items():
        entry = state.setdefault(key, {"pr": a.url, "at": now(), "asked": []})
        before = json.dumps(entry)
        trouble = relay(cfg, t3, a, entry, every, up, log=log)
        # Said once, not at every run it lasts: a thread waiting on a question
        # refuses messages for as long as nobody answers it.
        if trouble and trouble != entry.get("trouble"):
            log(f"{a.url}: retrying at each run: {trouble}")
        entry.pop("trouble", None)
        if trouble:
            entry["trouble"] = trouble
        if json.dumps(entry) != before:
            save()
    return 0


if __name__ == "__main__":
    sys.exit(main())
