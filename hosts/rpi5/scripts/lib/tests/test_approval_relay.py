"""pr-approval-relay: which approvals reach which thread, once.

GitHub is a fake `gh` reply and T3 a fake with the four tools the relay calls, so
the tests state the contract with both: the GraphQL shape, and the tool arguments.
"""

import json
import subprocess
import time
from types import SimpleNamespace

import pytest
from conftest import FakeOpener, FakeResponse

from nicos_scripts.claude import approval_relay as ar

NOW = 1_800_000_000
MAC, BEAST = "env-mac", "env-beast"
HEAD = "a" * 40
URL = "https://github.com/nSimonFR/nic-os/pull/7"
OTHER = "https://github.com/x/y/pull/1"


def stamp(age_s):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - age_s))


def pr(number, head=HEAD, reviews=(("nSimonFR", "APPROVED", None, 60),)):
    """A PR node; each review is (login, state, commit or None for the head, age)."""
    return {
        "number": number,
        "url": f"https://github.com/nSimonFR/nic-os/pull/{number}",
        "headRefOid": head,
        "latestOpinionatedReviews": {
            "nodes": [
                {
                    "author": {"login": login},
                    "state": state,
                    "submittedAt": stamp(age),
                    "commit": {"oid": commit or head},
                }
                for login, state, commit, age in reviews
            ]
        },
    }


def gh(*nodes):
    def run(cmd, **kw):
        assert cmd[:3] == ["gh", "api", "graphql"]
        assert "owner=nSimonFR" in cmd and "name=nic-os" in cmd
        # A comment after the approval must not hide it: GitHub's "opinionated" list.
        assert "latestOpinionatedReviews" in cmd[-1]
        body = {"data": {"repository": {"pullRequests": {"nodes": list(nodes)}}}}
        return SimpleNamespace(stdout=json.dumps(body))

    return run


class FakeT3:
    """`owners`: host -> {thread: [linked PR urls]}. `down` hosts are linked but not
    reachable; `broken` ones say reachable and fail; `refuse` fails every send."""

    def __init__(self, owners=None, down=(), broken=(), refuse=(), page=100):
        self.owners = owners or {}
        self.down, self.broken, self.refuse = set(down), set(broken), set(refuse)
        self.page, self.calls = page, []

    def call(self, tool, host=ar.LOCAL, **args):
        self.calls.append((tool, host, args))
        if tool == "t3_environment_links":
            return {
                "links": [
                    {
                        "environmentId": h,
                        "status": "unreachable" if h in self.down else "reachable",
                    }
                    for h in (MAC, BEAST)
                ]
            }
        if host in self.down | self.broken:
            raise RuntimeError("boom")
        if tool == "t3_thread_search":
            # Search also returns threads that only mention the PR.
            return {"matches": [{"threadId": t} for t in self.owners.get(host, {})]}
        if tool == "list_thread_pull_requests":
            urls = self.owners[host][args["threadId"]]
            start = int(args.get("cursor", 0))
            more = start + self.page < len(urls)
            return {
                "pullRequests": [
                    {"url": u.lower()} for u in urls[start : start + self.page]
                ],
                "nextCursor": str(start + self.page) if more else None,
            }
        if tool == "t3_thread_send":
            if args["threadId"] in self.refuse:
                raise RuntimeError("thread is waiting on a question")
            return {"delivery": "started"}
        raise AssertionError(tool)

    def sent(self):
        return [(h, a) for t, h, a in self.calls if t == "t3_thread_send"]

    def asked(self):
        return [h for t, h, _ in self.calls if t == "t3_thread_search"]


@pytest.fixture
def env(tmp_path):
    return {"RELAY_STATE": str(tmp_path / "state.json"), "RELAY_DRY_RUN": "0"}


def go(env, t3, *nodes, log=print, now=NOW):
    return ar.main(env, run=gh(*nodes), t3=t3, now=lambda: now, log=log)


def started(env):
    """Past the first run: an empty state, so approvals are new."""
    go(env, FakeT3())
    return env


def entry(env, url=URL, head=HEAD):
    return json.loads(open(env["RELAY_STATE"]).read())[f"{url}@{head}"]


def test_only_the_reviewers_approval_of_the_current_head_counts():
    cfg = ar.Config(repos=("nSimonFR/nic-os",), state=None)
    nodes = [
        pr(1),
        pr(2, reviews=[("nSimonFR", "APPROVED", "b" * 40, 60)]),  # head moved since
        pr(3, reviews=[("someone", "APPROVED", None, 60)]),
        pr(4, reviews=[("nSimonFR", "CHANGES_REQUESTED", None, 60)]),
        pr(5, reviews=[("nSimonFR", "APPROVED", None, 4 * 86400)]),  # too old
        pr(
            6,
            reviews=[
                ("x", "CHANGES_REQUESTED", None, 60),
                ("nSimonFR", "APPROVED", None, 9),
            ],
        ),
    ]
    got = ar.approvals(cfg, run=gh(*nodes), now=lambda: NOW)
    assert [a.number for a in got] == [1, 6]
    assert got[0].url == "https://github.com/nSimonFR/nic-os/pull/1"


def test_first_run_tells_nobody(env):
    t3 = FakeT3({ar.LOCAL: {"t1": [URL]}})
    assert go(env, t3, pr(7)) == 0
    assert t3.calls == []
    assert entry(env)["done"] == "baseline"
    # ... and stays quiet about them afterwards.
    assert go(env, t3, pr(7)) == 0
    assert t3.calls == []


def test_tells_the_thread_that_linked_the_pr_once(env):
    started(env)
    # t0 mentions the PR and is found first, but only t1 linked it.
    t3 = FakeT3({MAC: {"t0": [OTHER], "t1": [URL]}})
    assert go(env, t3, pr(7)) == 0
    [(host, args)] = t3.sent()
    assert host == MAC and args["threadId"] == "t1" and args["mode"] == "auto"
    assert args["clientRequestId"] == f"pr-approved-7-{HEAD}"
    assert URL in args["message"] and "aaaaaaaa" in args["message"]
    assert entry(env)["done"] == f"told t1 on {MAC}"
    # BeAsT comes after the Mac: an owner found ends the search.
    assert t3.asked() == [ar.LOCAL, MAC]
    again = FakeT3({MAC: {"t1": [URL]}})
    assert go(env, again, pr(7)) == 0
    assert again.calls == []


def test_a_link_on_a_later_page_still_makes_the_owner(env):
    started(env)
    t3 = FakeT3({ar.LOCAL: {"t1": [OTHER, OTHER, URL]}}, page=2)
    assert go(env, t3, pr(7)) == 0
    assert len(t3.sent()) == 1
    pages = [a for t, _, a in t3.calls if t == "list_thread_pull_requests"]
    assert pages == [{"threadId": "t1"}, {"threadId": "t1", "cursor": "2"}]


def test_a_new_head_approved_again_is_a_new_approval(env):
    started(env)
    go(env, FakeT3({ar.LOCAL: {"t1": [URL]}}), pr(7))
    t3 = FakeT3({ar.LOCAL: {"t1": [URL]}})
    go(env, t3, pr(7, head="c" * 40))
    assert len(t3.sent()) == 1


def test_two_prs_on_one_head_are_two_approvals(env):
    started(env)
    url8 = URL[:-1] + "8"
    t3 = FakeT3({ar.LOCAL: {"t7": [URL]}, MAC: {"t8": [url8]}})
    assert go(env, t3, pr(7), pr(8)) == 0
    assert [a["threadId"] for _, a in t3.sent()] == ["t7", "t8"]
    assert entry(env)["done"] == "told t7 on local"


def test_a_host_that_is_down_is_asked_when_it_is_back(env):
    started(env)
    t3 = FakeT3({MAC: {"t1": [URL]}}, down={MAC})
    assert go(env, t3, pr(7)) == 0
    assert t3.sent() == [] and "done" not in entry(env)
    assert entry(env)["asked"] == [ar.LOCAL, BEAST]
    # Back: only the Mac is asked, the two that answered are not asked again.
    t3 = FakeT3({MAC: {"t1": [URL]}})
    assert go(env, t3, pr(7)) == 0
    assert t3.asked() == [MAC]
    assert len(t3.sent()) == 1


def test_no_owner_closes_once_every_host_answered(env):
    started(env)
    t3 = FakeT3({ar.LOCAL: {"t0": [OTHER]}})
    assert go(env, t3, pr(7)) == 0
    assert t3.sent() == []
    assert entry(env)["done"] == "no owner"


def test_a_host_that_fails_is_asked_again_and_said_once(env, logged):
    lines, log = logged
    started(env)
    for _ in range(3):
        t3 = FakeT3({MAC: {"t1": [URL]}}, broken={MAC})
        assert go(env, t3, pr(7), log=log) == 0  # a refusal is not a failed unit
        assert MAC in t3.asked() and "done" not in entry(env)
    assert [line for line in lines if "boom" in line] == [
        f"{URL}: retrying at each run: {MAC}: boom"
    ]
    t3 = FakeT3({MAC: {"t1": [URL]}})
    assert go(env, t3, pr(7), log=log) == 0
    assert len(t3.sent()) == 1 and "trouble" not in entry(env)


def test_a_refused_send_does_not_stop_the_other_approvals(env, logged):
    lines, log = logged
    started(env)
    url8 = URL[:-1] + "8"
    owners = {MAC: {"t7": [URL]}, ar.LOCAL: {"t8": [url8]}}
    t3 = FakeT3(owners, refuse={"t7"})
    assert go(env, t3, pr(7), pr(8, head="b" * 40), log=log) == 0
    assert "done" not in entry(env)
    assert entry(env, url8, "b" * 40)["done"] == "told t8 on local"
    assert any("waiting on a question" in line for line in lines)
    # Answered: the thread is told, and the other one is not told twice.
    t3 = FakeT3(owners)
    assert go(env, t3, pr(7), pr(8, head="b" * 40), log=log) == 0
    assert [a["threadId"] for _, a in t3.sent()] == ["t7"]


def test_dry_run_sends_and_records_nothing(env, logged, tmp_path):
    lines, log = logged
    started(env)
    before = open(env["RELAY_STATE"]).read()
    t3 = FakeT3({ar.LOCAL: {"t1": [URL]}})
    assert go({**env, "RELAY_DRY_RUN": "1"}, t3, pr(7), log=log) == 0
    assert t3.sent() == []
    assert open(env["RELAY_STATE"]).read() == before
    assert any("would tell t1" in line for line in lines)
    # Without a state it lists every approval in the window, and writes no baseline.
    fresh = {"RELAY_STATE": str(tmp_path / "none.json")}
    assert go(fresh, FakeT3({ar.LOCAL: {"t1": [URL]}}), pr(7), log=log) == 0
    assert not (tmp_path / "none.json").exists()


def test_an_approval_no_host_closed_is_given_up_after_the_window(env, logged):
    lines, log = logged
    started(env)
    go(env, FakeT3(down={MAC}), pr(7), log=log)
    # Still listed and still open one day before the entry expires...
    go(env, FakeT3(down={MAC}), pr(7), log=log, now=NOW + 3 * 86400)
    assert entry(env)["asked"] == [ar.LOCAL, BEAST]
    # ... then gone, said once, with the approval no longer listed.
    later = NOW + 5 * 86400
    go(env, FakeT3(), log=log, now=later)
    go(env, FakeT3(), log=log, now=later)
    assert json.loads(open(env["RELAY_STATE"]).read()) == {}
    assert [line for line in lines if "given up" in line] == [
        f"{URL}: given up, only ['local', '{BEAST}'] answered"
    ]


def test_github_down_fails_the_run_without_touching_t3(env, logged):
    def run(cmd, **kw):
        raise subprocess.CalledProcessError(1, cmd, stderr="HTTP 502")

    lines, log = logged
    t3 = FakeT3()
    waits = []
    args = {"t3": t3, "now": lambda: NOW, "log": log, "sleep": waits.append}
    assert ar.main(env, run=run, **args) == 1
    assert waits == [30, 120]
    assert t3.calls == [] and "HTTP 502" in lines[0]


def test_a_github_hiccup_does_not_cost_the_run(env):
    started(env)
    answers = [subprocess.TimeoutExpired("gh", 60), None]

    def run(cmd, **kw):
        if error := answers.pop(0):
            raise error
        return gh(pr(7))(cmd, **kw)

    t3 = FakeT3({ar.LOCAL: {"t1": [URL]}})
    args = {"t3": t3, "now": lambda: NOW, "log": print, "sleep": lambda s: None}
    assert ar.main(env, run=run, **args) == 0
    assert len(t3.sent()) == 1


def reply(body, sse=False):
    raw = json.dumps(body)
    raw = f"event: message\ndata: {raw}\n\n" if sse else raw

    def make():
        r = FakeResponse(raw.encode())
        r.headers = {"Mcp-Session-Id": "s1"}
        return r

    return make


def test_mcp_client_reads_json_and_event_stream_replies():
    tool = {
        "result": {"content": [{"type": "text", "text": json.dumps({"links": []})}]}
    }
    ok = reply({"result": {}})
    opener = FakeOpener([ok, ok, reply(tool, sse=True), reply(tool)])
    t3 = ar.T3("http://t3/mcp", "tok", opener=opener)
    assert t3.call("t3_environment_links") == {"links": []}
    assert t3.call("t3_thread_search", "env-mac", query="q") == {"links": []}
    methods = [json.loads(r.data)["method"] for r in opener.requests]
    assert methods == [
        "initialize",
        "notifications/initialized",
        "tools/call",
        "tools/call",
    ]
    assert opener.requests[2].get_header("Authorization") == "Bearer tok"
    assert opener.requests[2].get_header("Mcp-session-id") == "s1"
    assert opener.body_of(3)["params"]["arguments"] == {
        "query": "q",
        "environmentId": "env-mac",
    }


@pytest.mark.parametrize(
    "body, message",
    [
        (
            {"result": {"isError": True, "content": [{"type": "text", "text": "no"}]}},
            "t3_thread_send: no",
        ),
        ({"error": {"code": -32000, "message": "bad session"}}, "bad session"),
        ({"neither": 1}, "no result"),
    ],
)
def test_mcp_client_raises_on_a_refusal(body, message):
    t3 = ar.T3("http://t3/mcp", "tok", opener=FakeOpener([reply(body)]))
    t3.session = "s1"
    with pytest.raises(RuntimeError, match=message):
        t3.call("t3_thread_send", threadId="t", message="m")
