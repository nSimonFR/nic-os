import json
import subprocess
from datetime import datetime, timezone

import pytest

from conftest import FakeResponse
from nicos_scripts.hermes import github_digest as mod

NOW = datetime(2027, 1, 2, 12, tzinfo=timezone.utc)
SINCE = datetime(2027, 1, 1, 12, tzinfo=timezone.utc)


def note(i, repo, kind, url, title="t"):
    return {
        "id": str(i),
        "updated_at": "2027-01-02T00:00:00Z",
        "subject": {"type": kind, "url": mod.API + url, "title": title},
        "repository": {"full_name": repo, "owner": {"login": repo.split("/")[0]}},
    }


def comment(login, text, at="2027-01-02T01:00:00Z", kind="User", **extra):
    who = {"login": login, "__typename": kind}
    return {"author": who, "createdAt": at, "bodyText": text, **extra}


def pr(number, repo="up/stream", comments=(), reviews=(), **extra):
    return {
        "__typename": "PullRequest",
        "url": f"https://github.com/{repo}/pull/{number}",
        "title": f"PR {number}",
        "number": number,
        "state": "OPEN",
        "updatedAt": "2026-12-20T12:00:00Z",
        "mergedAt": None,
        "closedAt": None,
        "isDraft": False,
        "reviewDecision": None,
        "mergeable": "MERGEABLE",
        "repository": {"nameWithOwner": repo},
        "commits": {"nodes": [{"commit": {"statusCheckRollup": None}}]},
        "comments": {"nodes": list(comments)},
        "reviews": {"nodes": list(reviews)},
        **extra,
    }


def issue(number, repo, comments=(), **extra):
    return {
        "__typename": "Issue",
        "url": f"https://github.com/{repo}/issues/{number}",
        "title": f"Issue {number}",
        "number": number,
        "state": "OPEN",
        "updatedAt": "2027-01-02T00:00:00Z",
        "closedAt": None,
        "repository": {"nameWithOwner": repo},
        "comments": {"nodes": list(comments)},
        **extra,
    }


class World:
    """GitHub, systemctl, blogwatcher and telegram-send, in memory."""

    def __init__(self):
        self.notes, self.releases, self.threads = [], {}, {}
        self.open, self.closed, self.infra, self.merged = [], [], [], []
        self.units, self.sent, self.calls = "", [], []
        self.ok, self.down = True, set()

    def inbox(self, req, timeout=None):
        assert req.get_method() == "GET"
        assert req.full_url.startswith(mod.API + "/notifications?")
        if "inbox" in self.down:
            raise OSError("inbox down")
        self.since = req.full_url.rsplit("since=", 1)[1]
        return FakeResponse(json.dumps(self.notes).encode())

    def github(self, req, timeout=None):
        if req.get_method() == "GET":
            return FakeResponse(json.dumps(self.releases[req.full_url]).encode())
        if "graphql" in self.down:
            raise OSError("graphql down")
        query = json.loads(req.data)["query"]
        if "repository(" in query:
            data = {k: v for k, v in self.threads.items() if f"{k}: " in query}
        elif mod.INFRA in query:
            data = {"open": {"nodes": self.infra}, "merged": {"nodes": self.merged}}
        else:
            data = {"open": {"nodes": self.open}, "closed": {"nodes": self.closed}}
        return FakeResponse(json.dumps({"data": data}).encode())

    def run(self, cmd, **kw):
        self.calls.append(cmd)
        out = ""
        if cmd[0] == "systemctl":
            out = self.units
        elif cmd[1] == "articles":
            out = "  [7] [new] A post\n       Blog: Zen\n       URL: https://z.app/p\n"
        elif cmd[0] == "tg":
            self.sent.append(kw["input"])
            out = '{"ok":true}' if self.ok else '{"ok":false}'
        return subprocess.CompletedProcess(cmd, 0, out, "")

    def main(self, tmp_path, *argv):
        env = {
            "GITHUB_DIGEST_STATE": str(tmp_path / "d" / "state.json"),
            "TELEGRAM_SEND": "tg",
            "TELEGRAM_CHAT_ID": "1",
        }
        return mod.main(list(argv), env, self.github, self.inbox, self.run, NOW)


@pytest.fixture
def world():
    return World()


def test_scope():
    def keep(repo, kind):
        return mod.wanted(note(1, repo, kind, "/x"))

    assert keep("up/stream", "PullRequest") and keep("up/stream", "Release")
    assert keep("nSimonFR/for-sure", "Issue")
    assert not keep("nSimonFR/nic-os", "PullRequest")
    assert not keep("trusk-official/frontend", "Issue")
    assert not keep("up/stream", "CheckSuite")


def test_upstream_news_waiting_and_blockers(world, tmp_path):
    world.open = [
        pr(
            1,
            comments=[
                comment("codecov", "noise", kind="Bot"),
                comment("nSimonFR-ai", "done"),
            ],
            reviews=[comment("ann", "fix x", state="CHANGES_REQUESTED")],
            reviewDecision="CHANGES_REQUESTED",
            commits={
                "nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE"}}}]
            },
        ),
        pr(
            2,
            comments=[comment("bob", "old", at="2026-12-20T00:00:00Z")],
            mergeable="CONFLICTING",
        ),
    ]
    world.closed = [pr(3, state="MERGED", mergedAt="2027-01-02T00:00:00Z")]
    assert world.main(tmp_path, "--dry-run") == 0
    text, *_ = mod.build(mod.Config(), SINCE, NOW, world.github, world.inbox, world.run)
    news, waiting = text.split("<details><summary>⏳ Still waiting upstream (1)")
    assert "#3](https://github.com/up/stream/pull/3) PR 3  \n  🟣 merged" in news
    assert (
        "changes requested · CI failing · **ann** 🔴 requested changes “fix x”" in news
    )
    assert "noise" not in text and "done" not in text
    assert "PR 2  \n  conflicts · last activity 13 d" in waiting
    assert "bob" not in waiting


def test_followed_threads_skip_mine_and_deleted(world):
    world.open = [pr(1)]
    world.notes = [
        note(10, "up/stream", "PullRequest", "/repos/up/stream/pulls/1"),
        note(11, "o/r", "Issue", "/repos/o/r/issues/5"),
        note(12, "o/gone", "Issue", "/repos/o/gone/issues/6"),
        note(13, "o/r", "Discussion", "/repos/o/r/discussions/8"),
    ]
    world.threads = {
        "n0": {"item": pr(1)},
        "n1": {
            "item": issue(
                5,
                "o/r",
                [comment("eve", "fixed in 2.0")],
                closedAt="2027-01-02T00:00:00Z",
                stateReason="COMPLETED",
            )
        },
        "n2": None,
        "n3": {"item": issue(8, "o/r") | {"__typename": "Discussion"}},
    }
    text, _, complete = mod.build(
        mod.Config(), SINCE, NOW, world.github, world.inbox, world.run
    )
    followed = text.split("## 🔔 Threads I follow")[1]
    assert "Issue 5  \n  ✅ done · **eve** “fixed in 2.0”" in followed
    assert "Issue 8" in followed and "PR 1" not in followed
    assert complete


def test_releases_use_the_api_link_and_prefer_stable(world):
    base = "/repos/a/b/releases/"
    world.notes = [
        note(20, "a/b", "Release", base + "1"),
        note(21, "a/b", "Release", base + "2"),
    ]
    page = "https://github.com/a/b/releases/tag/"
    for i, tag, pre in ((1, "v1.0", False), (2, "v1.1-rc1", True)):
        world.releases[f"{mod.API}{base}{i}"] = {
            "html_url": page + tag,
            "tag_name": tag,
            "prerelease": pre,
            "published_at": f"2027-01-02T0{i}:00:00Z",
        }
    text, *_ = mod.build(mod.Config(), SINCE, NOW, world.github, world.inbox, world.run)
    assert f"- [a/b v1.0]({page}v1.0) · +1 more" in text
    assert "/releases/tag/1)" not in text


def test_others_text_cannot_open_markup():
    assert mod.clean("a <details> [x](http://e) *b*\n`c`", 99) == (
        "a &lt;details&gt; \\[x\\](http://e) \\*b\\* \\`c\\`"
    )


def test_state_moves_only_after_a_complete_accepted_send(world, tmp_path):
    state = tmp_path / "d" / "state.json"
    assert world.main(tmp_path, "--dry-run") == 0
    assert not state.exists() and not world.sent

    world.ok = False
    assert world.main(tmp_path) == 1
    assert not state.exists() and ["blogwatcher", "read", "7"] not in world.calls

    world.ok, world.down = True, {"inbox"}
    assert world.main(tmp_path) == 0
    assert "⚠️ notifications: inbox down" in world.sent[-1]
    assert not state.exists()

    world.down = set()
    assert world.main(tmp_path) == 0
    assert json.loads(state.read_text()) == {"sent": "2027-01-02T12:00:00Z"}
    assert ["blogwatcher", "read", "7"] in world.calls
    world.main(tmp_path, "--dry-run")
    assert world.since == "2027-01-02T12:00:00Z"


def test_infra_and_units(world):
    world.units = "x.service loaded failed failed X\n"
    row = {"url": "https://g/1", "title": "bump", "number": 1}
    world.infra = [row | {"headRefName": "feat/x"}]
    world.merged = [
        row | {"number": 2, "headRefName": "renovate/y"},
        row | {"number": 3, "headRefName": "feat/z"},
    ]
    text, *_ = mod.build(mod.Config(), SINCE, NOW, world.github, world.inbox, world.run)
    assert "- `x.service`" in text
    assert "to approve (1)" in text and "auto-merged (1)" in text
    assert "[#2](" in text and "[#3](" not in text
