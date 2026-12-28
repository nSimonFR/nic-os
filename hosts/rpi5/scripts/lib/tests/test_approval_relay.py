"""pr-approval-relay: which approvals reach which thread, once.

GitHub is a fake `gh` reply and T3 a fake with the three tools the relay calls, so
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


def stamp(age_s):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(NOW - age_s))


def pr(number, head="a" * 40, reviews=(("nSimonFR", "APPROVED", None, 60),)):
    """A PR node; each review is (login, state, commit or None for the head, age)."""
    return {
        "number": number,
        "url": f"https://github.com/nSimonFR/nic-os/pull/{number}",
        "headRefOid": head,
        "latestReviews": {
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
        body = {"data": {"repository": {"pullRequests": {"nodes": list(nodes)}}}}
        return SimpleNamespace(stdout=json.dumps(body))

    return run


class FakeT3:
    """`owners`: host -> {thread: [linked PR urls]}; `down`: linked but unreachable."""

    def __init__(self, owners=None, down=(), watching=(), fail_send=False):
        self.owners = owners or {}
        self.down, self.watching, self.fail_send = set(down), set(watching), fail_send
        self.calls = []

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
        if host in self.down:
            raise RuntimeError("unreachable")
        if tool == "t3_thread_search":
            # Search also returns threads that only mention the PR.
            return {"matches": [{"threadId": t} for t in self.owners.get(host, {})]}
        if tool == "list_thread_pull_requests":
            urls = self.owners[host][args["threadId"]]
            return {
                "pullRequests": [
                    {"url": u.lower(), "watching": args["threadId"] in self.watching}
                    for u in urls
                ],
                "nextCursor": None,
            }
        if tool == "t3_thread_send":
            if self.fail_send:
                raise RuntimeError("send failed")
            return {"ok": True}
        raise AssertionError(tool)

    def sent(self):
        return [(h, a) for t, h, a in self.calls if t == "t3_thread_send"]

    def asked(self):
        return [h for t, h, _ in self.calls if t == "t3_thread_search"]


@pytest.fixture
def env(tmp_path):
    return {"RELAY_STATE": str(tmp_path / "state.json"), "RELAY_DRY_RUN": "0"}


def go(env, t3, *nodes, log=print):
    return ar.main(env, run=gh(*nodes), t3=t3, now=lambda: NOW, log=log)


def started(env):
    """Past the first run: an empty state, so approvals are new."""
    go(env, FakeT3())
    return env


def state(env):
    return json.loads(open(env["RELAY_STATE"]).read())


URL = "https://github.com/nSimonFR/nic-os/pull/7"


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
                ("ghost", "COMMENTED", None, 60),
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
    assert state(env)["a" * 40]["done"] == "baseline"
    # ... and stays quiet about them afterwards.
    assert go(env, t3, pr(7)) == 0
    assert t3.calls == []


def test_tells_the_thread_that_linked_the_pr_once(env):
    started(env)
    # t0 mentions the PR and is found first, but only t1 linked it.
    t3 = FakeT3({MAC: {"t0": ["https://github.com/x/y/pull/1"], "t1": [URL]}})
    assert go(env, t3, pr(7)) == 0
    [(host, args)] = t3.sent()
    assert host == MAC and args["threadId"] == "t1" and args["mode"] == "auto"
    assert args["clientRequestId"] == f"pr-approved-7-{'a' * 40}"
    assert URL in args["message"] and "aaaaaaaa" in args["message"]
    assert state(env)["a" * 40]["done"] == f"told t1 on {MAC}"
    # BeAsT comes after the Mac: an owner found ends the search.
    assert t3.asked() == [ar.LOCAL, MAC]
    again = FakeT3({MAC: {"t1": [URL]}})
    assert go(env, again, pr(7)) == 0
    assert again.calls == []


def test_a_new_head_approved_again_is_a_new_approval(env):
    started(env)
    go(env, FakeT3({ar.LOCAL: {"t1": [URL]}}), pr(7))
    t3 = FakeT3({ar.LOCAL: {"t1": [URL]}})
    go(env, t3, pr(7, head="c" * 40))
    assert len(t3.sent()) == 1


def test_a_host_that_is_down_is_asked_when_it_is_back(env):
    started(env)
    t3 = FakeT3({MAC: {"t1": [URL]}}, down={MAC})
    assert go(env, t3, pr(7)) == 0
    assert t3.sent() == [] and "done" not in state(env)["a" * 40]
    assert state(env)["a" * 40]["asked"] == [ar.LOCAL, BEAST]
    # Back: only the Mac is asked, the two that answered are not asked again.
    t3 = FakeT3({MAC: {"t1": [URL]}})
    assert go(env, t3, pr(7)) == 0
    assert t3.asked() == [MAC]
    assert len(t3.sent()) == 1


def test_no_owner_closes_once_every_host_answered(env):
    started(env)
    t3 = FakeT3({ar.LOCAL: {"t0": ["https://github.com/x/y/pull/1"]}})
    assert go(env, t3, pr(7)) == 0
    assert t3.sent() == []
    assert state(env)["a" * 40]["done"] == "no owner"


def test_a_watched_pr_is_left_to_t3(env):
    started(env)
    t3 = FakeT3({ar.LOCAL: {"t1": [URL]}}, watching={"t1"})
    assert go(env, t3, pr(7)) == 0
    assert t3.sent() == []
    assert state(env)["a" * 40]["done"] == f"watched by t1 on {ar.LOCAL}"


def test_a_failed_send_is_tried_again(env, logged):
    lines, log = logged
    started(env)
    assert go(env, FakeT3({MAC: {"t1": [URL]}}, fail_send=True), pr(7), log=log) == 1
    assert any("not sent" in line for line in lines)
    t3 = FakeT3({MAC: {"t1": [URL]}})
    assert go(env, t3, pr(7)) == 0
    assert len(t3.sent()) == 1


def test_dry_run_sends_and_records_nothing(env, logged, tmp_path):
    lines, log = logged
    started(env)
    before = open(env["RELAY_STATE"]).read()
    t3 = FakeT3({ar.LOCAL: {"t1": [URL]}})
    assert go({**env, "RELAY_DRY_RUN": "1"}, t3, pr(7), log=log) == 0
    assert t3.sent() == []
    assert open(env["RELAY_STATE"]).read() == before
    assert any("would tell t1" in line for line in lines)
    # Without a state it shows what a real run would have had to do, and writes none.
    fresh = {"RELAY_STATE": str(tmp_path / "none.json")}
    assert go(fresh, FakeT3({ar.LOCAL: {"t1": [URL]}}), pr(7), log=log) == 0
    assert not (tmp_path / "none.json").exists()


def test_entries_leave_the_state_after_the_window(env):
    started(env)
    go(env, FakeT3({ar.LOCAL: {"t1": [URL]}}), pr(7))
    later = NOW + 5 * 86400
    fresh = pr(8, head="d" * 40, reviews=[("nSimonFR", "APPROVED", None, NOW - later)])
    ar.main(env, run=gh(fresh), t3=FakeT3(), now=lambda: later)
    assert list(state(env)) == ["d" * 40]


def test_github_down_fails_the_run_without_touching_t3(env, logged):
    def run(cmd, **kw):
        raise subprocess.CalledProcessError(1, cmd, stderr="HTTP 502")

    lines, log = logged
    t3 = FakeT3()
    assert ar.main(env, run=run, t3=t3, now=lambda: NOW, log=log) == 1
    assert t3.calls == [] and "HTTP 502" in lines[0]


def test_mcp_client_reads_json_and_event_stream_replies():
    def reply(result, sse=False):
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": result})
        raw = f"event: message\ndata: {body}\n\n" if sse else body

        def make():
            r = FakeResponse(raw.encode())
            r.headers = {"Mcp-Session-Id": "s1"}
            return r

        return make

    tool = {"content": [{"type": "text", "text": json.dumps({"links": []})}]}
    opener = FakeOpener([reply({}), reply({}), reply(tool, sse=True), reply(tool)])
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


def test_mcp_client_raises_on_a_tool_error():
    def make():
        body = {
            "result": {"isError": True, "content": [{"type": "text", "text": "no"}]}
        }
        r = FakeResponse(json.dumps(body).encode())
        r.headers = {}
        return r

    t3 = ar.T3("http://t3/mcp", "tok", opener=FakeOpener([make]))
    t3.session = "s1"
    with pytest.raises(RuntimeError, match="t3_thread_send: no"):
        t3.call("t3_thread_send", threadId="t", message="m")
