"""messaging-mcp: the Matrix calls it makes and what the model gets back."""

import json
import urllib.parse

import pytest
from conftest import FakeOpener, FakeResponse
from nicos_scripts import mcpstdio
from nicos_scripts.messaging import mcp
from nicos_scripts.messaging.matrix import Matrix, token_from_env_file

NICO = "@nico:rpi5.example"


def _reply(payload):
    # A fresh body per call: the last reply repeats, and a read one is empty.
    return lambda: FakeResponse(json.dumps(payload).encode())


def _matrix(*payloads):
    opener = FakeOpener([_reply(p) for p in payloads])
    return Matrix("http://hs", NICO, "tok", opener=opener), opener


def _room(name, network, ts, unread=0, body="salut"):
    state = [{"type": "m.room.name", "content": {"name": name}}]
    if network:
        state.append({"type": "m.bridge", "content": {"protocol": {"id": network}}})
    return {
        "state": {"events": state},
        "timeline": {
            "events": [
                {
                    "type": "m.room.message",
                    "sender": "@whatsapp_33600:rpi5.example",
                    "origin_server_ts": ts,
                    "content": {"msgtype": "m.text", "body": body},
                }
            ]
        },
        "unread_notifications": {"notification_count": unread},
    }


def _handlers(matrix, now=3):
    return mcp.Handlers(matrix, now=lambda: now)


SYNC = {
    "rooms": {
        "join": {
            "!old:x": _room("Maman", "whatsapp", 1_000),
            "!new:x": _room("Léa", "signal", 2_000, unread=3, body="tu viens ?"),
            "!bot:x": _room("WhatsApp bridge bot", None, 3_000),
        }
    }
}


def test_every_call_masquerades_as_nico_with_the_appservice_token():
    m, opener = _matrix({})
    m.sync()
    req = opener.requests[0]
    assert req.get_header("Authorization") == "Bearer tok"
    query = urllib.parse.parse_qs(urllib.parse.urlparse(req.full_url).query)
    assert query["user_id"] == [NICO]


def test_list_chats_keeps_bridged_rooms_newest_first():
    m, _ = _matrix(SYNC)
    chats = _handlers(m).list_chats()["chats"]
    assert [c["room_id"] for c in chats] == ["!new:x", "!old:x"]
    assert chats[0] == {
        "room_id": "!new:x",
        "name": "Léa",
        "network": "signal",
        "unread": 3,
        "last": {
            "sender": "@whatsapp_33600:rpi5.example",
            "time": "1970-01-01T00:00:02+00:00",
            "body": "tu viens ?",
            "type": "m.text",
        },
    }


def test_list_chats_filters_by_network_and_unread():
    h = _handlers(_matrix(SYNC)[0])
    assert [c["name"] for c in h.list_chats(network="whatsapp")["chats"]] == ["Maman"]
    assert [c["name"] for c in h.list_chats(unread_only=True)["chats"]] == ["Léa"]


def test_read_chat_is_oldest_first_with_display_names():
    members = {"joined": {"@whatsapp_33600:rpi5.example": {"display_name": "Maman"}}}
    chunk = {
        "chunk": [
            {
                "sender": "@whatsapp_33600:rpi5.example",
                "origin_server_ts": 2_000,
                "content": {"body": "2"},
            },
            {"sender": NICO, "origin_server_ts": 1_000, "content": {"body": "1"}},
        ]
    }
    m, opener = _matrix(members, chunk)
    out = _handlers(m).read_chat("!r:x", limit=500)
    assert [(x["sender"], x["body"]) for x in out["messages"]] == [
        (NICO, "1"),
        ("Maman", "2"),
    ]
    query = urllib.parse.parse_qs(
        urllib.parse.urlparse(opener.requests[1].full_url).query
    )
    assert query["limit"] == ["200"] and query["dir"] == ["b"]


def test_search_returns_room_and_body():
    hit = {
        "room_id": "!r:x",
        "sender": NICO,
        "origin_server_ts": 0,
        "content": {"body": "loyer"},
    }
    m, opener = _matrix(
        {"search_categories": {"room_events": {"results": [{"result": hit}]}}}
    )
    out = _handlers(m).search_messages("loyer")
    assert out["results"][0]["room_id"] == "!r:x"
    assert (
        json.loads(opener.requests[0].data)["search_categories"]["room_events"][
            "search_term"
        ]
        == "loyer"
    )


def test_send_puts_a_text_event_and_refuses_an_empty_one():
    m, opener = _matrix({"event_id": "$e"})
    h = _handlers(m)
    assert h.send_message("!r:x", "j'arrive") == {"event_id": "$e"}
    req = opener.requests[0]
    assert req.get_method() == "PUT"
    assert "/rooms/%21r%3Ax/send/m.room.message/" in req.full_url
    assert json.loads(req.data) == {"msgtype": "m.text", "body": "j'arrive"}
    reply = mcpstdio.handle(
        {
            "id": 1,
            "method": "tools/call",
            "params": {
                "name": "send_message",
                "arguments": {"room_id": "!r:x", "text": " "},
            },
        },
        mcp.SEND_TOOLS,
        h,
        mcp.SERVER,
        lambda _m: None,
    )
    assert reply["result"]["isError"] is True


def test_send_poll_puts_a_poll_whose_option_ids_are_their_texts():
    m, opener = _matrix(SYNC, {"event_id": "$p"})
    sent = _handlers(m).send_poll(
        "!old:x", "Quels jours ?", ["mer. 6", "mer. 13"], multiple=True
    )
    assert sent == {"event_id": "$p"}
    req = opener.requests[1]
    assert "/rooms/%21old%3Ax/send/org.matrix.msc3381.poll.start/" in req.full_url
    start = json.loads(req.data)["org.matrix.msc3381.poll.start"]
    assert start["max_selections"] == 2
    assert start["question"] == {"org.matrix.msc1767.text": "Quels jours ?"}
    assert [a["id"] for a in start["answers"]] == ["mer. 6", "mer. 13"]


@pytest.mark.parametrize(
    "room, question, options",
    [
        ("!old:x", " ", ["a", "b"]),
        ("!old:x", "?", ["a"]),
        ("!old:x", "?", ["a", "a"]),
        ("!old:x", "?", [str(i) for i in range(13)]),
        ("!old:x", "?", ["a", "b" * 101]),
        ("!new:x", "?", ["a", "b"]),  # Signal
        ("!unknown:x", "?", ["a", "b"]),
    ],
)
def test_send_poll_refuses_what_whatsapp_would(room, question, options):
    m, opener = _matrix(SYNC)
    with pytest.raises(ValueError):
        _handlers(m).send_poll(room, question, options)
    assert all(r.get_method() == "GET" for r in opener.requests)


def test_read_chat_shows_polls_and_the_text_of_each_vote():
    def vote(ts, *answers):
        return {
            "type": "org.matrix.msc3381.poll.response",
            "sender": NICO,
            "origin_server_ts": ts,
            "content": {
                "m.relates_to": {"rel_type": "m.reference", "event_id": "$p"},
                "org.matrix.msc3381.poll.response": {"answers": list(answers)},
            },
        }

    poll = {
        "type": "org.matrix.msc3381.poll.start",
        "event_id": "$p",
        "sender": NICO,
        "origin_server_ts": 0,
        "content": {
            "org.matrix.msc3381.poll.start": {
                "question": {"org.matrix.msc1767.text": "Quels jours ?"},
                "answers": [{"id": "h1", "org.matrix.msc1767.text": "mer. 6"}],
            }
        },
    }
    chunk = {"chunk": [vote(2_000, "h1", "mer. 13"), vote(1_000), poll]}
    m, opener = _matrix({"joined": {}}, chunk)
    out = _handlers(m).read_chat("!r:x")["messages"]
    assert out[0]["type"] == "poll" and out[0]["body"] == "Quels jours ?"
    assert out[0]["event_id"] == "$p" and out[0]["options"] == ["mer. 6"]
    assert [x["votes"] for x in out[1:]] == [[], ["mer. 6", "mer. 13"]]
    assert {x["poll"] for x in out[1:]} == {"$p"}
    query = urllib.parse.parse_qs(
        urllib.parse.urlparse(opener.requests[1].full_url).query
    )
    assert "org.matrix.msc3381.poll.response" in json.loads(query["filter"][0])["types"]


def test_one_http_server_serves_read_and_send_with_the_credential_token(tmp_path):
    (tmp_path / "token").write_text("secret\n")
    served = {}

    def serve(dispatch, _log, host, port, token):
        served.update(host=host, port=port, token=token)
        served["tools"] = {
            t["name"]
            for t in dispatch({"id": 1, "method": "tools/list"})["result"]["tools"]
        }

    env = {"MESSAGING_MCP_PORT": "13364", "CREDENTIALS_DIRECTORY": str(tmp_path)}
    assert mcp.main([], env=env, matrix=_matrix({})[0], serve=serve) == 0
    assert served == {
        "host": "127.0.0.1",
        "port": 13364,
        "token": "secret",
        "tools": {
            "list_chats",
            "read_chat",
            "search_messages",
            "read_history",
            "search_history",
            "send_message",
            "send_poll",
        },
    }


DAY = 24 * 3600


def _event(body, ts_s):
    return {
        "room_id": "!r:x",
        "sender": NICO,
        "origin_server_ts": ts_s * 1000,
        "content": {"body": body},
    }


def test_only_history_tools_give_messages_older_than_a_day():
    chunk = {"chunk": [_event("new", DAY), _event("old", DAY - 1)]}
    now = 2 * DAY  # "new" is exactly 24 h old, "old" a second more
    recent = _handlers(_matrix({"joined": {}}, chunk)[0], now).read_chat("!r:x")
    assert [x["body"] for x in recent["messages"]] == ["new"]
    assert recent["older_hidden"] is True
    m = _matrix(SYNC, {"joined": {}}, chunk)[0]
    full = _handlers(m, now).read_history("Maman", "!old:x")
    assert [x["body"] for x in full["messages"]] == ["old", "new"]

    found = {
        "search_categories": {
            "room_events": {"results": [{"result": e} for e in chunk["chunk"]]}
        }
    }
    recent = _handlers(_matrix(found)[0], now).search_messages("x")
    assert [x["body"] for x in recent["results"]] == ["new"]
    assert set(recent) == {"results"}
    full = _handlers(_matrix(found)[0], now).search_history("x")
    assert [x["body"] for x in full["results"]] == ["new", "old"]


def test_read_history_refuses_a_name_that_is_not_the_room_it_reads():
    m, opener = _matrix(SYNC)
    with pytest.raises(ValueError, match="Léa"):
        _handlers(m).read_history("Maman", "!new:x")
    assert len(opener.requests) == 1


def test_list_chats_shows_only_the_time_of_an_old_last_message():
    chats = _handlers(_matrix(SYNC)[0], now=2 * DAY).list_chats()["chats"]
    assert [c["last"] for c in chats] == [
        {"time": "1970-01-01T00:00:02+00:00"},
        {"time": "1970-01-01T00:00:01+00:00"},
    ]


def test_token_is_read_from_the_setup_env_file(tmp_path):
    f = tmp_path / "doublepuppet.env"
    f.write_text("DOUBLEPUPPET_TOKEN=abc\nDOUBLEPUPPET_HS_TOKEN=def\n")
    assert token_from_env_file(f) == "abc"


def test_config_without_env_has_no_user():
    assert mcp.Config.from_env({}).user_id == ""
    assert mcp.main([], env={}) == 2
