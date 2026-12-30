"""messaging-mcp: Streamable HTTP MCP over Nico's bridged chats, for Aperture's
`messaging` connector. Messages older than RECENT_HOURS come only from the *_history
tools, which ask Nico first, like the send tools: by name (shared/aperture-send-tools.nix).
Env: MATRIX_HOMESERVER, MATRIX_USER_ID, MATRIX_TOKEN_FILE, MESSAGING_MCP_HOST/PORT;
the bearer token comes from LoadCredential=token.
"""

import sys
import time
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone

from .. import mcpstdio
from ..logs import logger
from ..secrets import env_int, env_str
from .matrix import (
    BRIDGE_TYPES,
    POLL_RESPONSE,
    POLL_START,
    POLL_TEXT,
    Matrix,
    token_from_env_file,
)

log = logger("messaging-mcp", lambda: sys.stderr)
SERVER = {"name": "messaging", "version": "0.1.0"}

_STR = {"type": "string"}
_INT = {"type": "integer"}
RECENT_HOURS = 24
# Fetched before the age filter: backfilled old matches can come first.
SEARCH_PAGE = 100
# WhatsApp's limits; its bridge refuses a longer poll.
POLL_NETWORK = "whatsapp"
POLL_MAX_OPTIONS = 12
POLL_OPTION_LENGTH = 100


def _schema(props, required=()):
    return {"type": "object", "properties": props, "required": list(required)}


READ_TOOLS = {
    "list_chats": {
        "description": (
            "Conversations of Nico's on every bridged network (WhatsApp, Signal, Telegram, "
            "Instagram, Slack, Discord, LinkedIn, X), "
            "most recent first, with the unread count and the last message "
            f"(only its time if older than {RECENT_HOURS} h)."
        ),
        "inputSchema": _schema(
            {
                "network": {
                    **_STR,
                    "description": "whatsapp, signal, telegram, instagram, slack, discord, linkedin, twitter. Default: all.",
                },
                "unread_only": {"type": "boolean"},
                "limit": {**_INT, "description": "Default 30"},
            }
        ),
    },
    "read_chat": {
        "description": (
            f"Messages of the last {RECENT_HOURS} h of one conversation (room_id from "
            "list_chats), oldest first; `older_hidden` says older ones exist (read_history). "
            "A poll has `event_id` and `options`; each vote has `poll` (that event_id) and "
            "`votes`, the voter's whole current choice: their latest one replaces the others."
        ),
        "inputSchema": _schema(
            {"room_id": _STR, "limit": {**_INT, "description": "Default 30, max 200"}},
            ["room_id"],
        ),
    },
    "search_messages": {
        "description": (
            f"Full-text search across the last {RECENT_HOURS} h of every bridged "
            "conversation, most recent first. Older matches need search_history."
        ),
        "inputSchema": _schema(
            {"query": _STR, "limit": {**_INT, "description": "Default 20"}},
            ["query"],
        ),
    },
}

# The same reads without the age limit. Nico approves each call.
HISTORY_TOOLS = {
    "read_history": {
        "description": (
            f"Like read_chat, including messages older than {RECENT_HOURS} h. Nico "
            "approves each call: use it only when the recent messages are not enough. "
            "`chat` is the conversation's name from list_chats, which he reads."
        ),
        "inputSchema": _schema(
            {"chat": _STR, **READ_TOOLS["read_chat"]["inputSchema"]["properties"]},
            ["chat", "room_id"],
        ),
    },
    "search_history": {
        "description": (
            f"Like search_messages, including messages older than {RECENT_HOURS} h. "
            "Nico approves each call."
        ),
        "inputSchema": READ_TOOLS["search_messages"]["inputSchema"],
    },
}

SEND_TOOLS = {
    "send_message": {
        "description": (
            "Send a text message as Nico in one conversation (room_id from list_chats). "
            "It goes out on the real network: the recipient sees it from Nico."
        ),
        "inputSchema": _schema({"room_id": _STR, "text": _STR}, ["room_id", "text"]),
    },
    "send_poll": {
        "description": (
            "Send a WhatsApp poll as Nico in one WhatsApp conversation (room_id from "
            "list_chats): 2 to 12 distinct options of at most 100 characters. The recipient "
            f"sees it from Nico; read the votes with read_chat (read_history for votes "
            f"older than {RECENT_HOURS} h)."
        ),
        "inputSchema": _schema(
            {
                "room_id": _STR,
                "question": _STR,
                "options": {"type": "array", "items": _STR},
                "multiple": {
                    "type": "boolean",
                    "description": "Several choices allowed. Default false.",
                },
            },
            ["room_id", "question", "options"],
        ),
    },
}


TOOLS = {**READ_TOOLS, **HISTORY_TOOLS, **SEND_TOOLS}


@dataclass(frozen=True)
class Config:
    homeserver: str
    user_id: str
    token_file: str
    host: str = "127.0.0.1"
    port: int = 0

    @classmethod
    def from_env(cls, env=None):
        return cls(
            homeserver=env_str("MATRIX_HOMESERVER", "http://127.0.0.1:6167", env),
            user_id=env_str("MATRIX_USER_ID", "", env),
            token_file=env_str(
                "MATRIX_TOKEN_FILE",
                "/var/lib/matrix-doublepuppet/doublepuppet.env",
                env,
            ),
            host=env_str("MESSAGING_MCP_HOST", "127.0.0.1", env),
            port=env_int("MESSAGING_MCP_PORT", 0, env),
        )


def _ts(ms):
    return datetime.fromtimestamp(ms / 1000, timezone.utc).isoformat(timespec="seconds")


def _state(room, etype):
    for ev in (room.get("state") or {}).get("events", []):
        if ev.get("type") == etype:
            return ev.get("content") or {}
    return None


def network_of(room):
    for etype in BRIDGE_TYPES:
        content = _state(room, etype)
        if content and (content.get("protocol") or {}).get("id"):
            return content["protocol"]["id"]
    return None


def _name(room, room_id):
    named = _state(room, "m.room.name") or {}
    if named.get("name"):
        return named["name"]
    heroes = (room.get("summary") or {}).get("m.heroes") or []
    return ", ".join(heroes) or room_id


def _poll(ev, options):
    """The poll fields of a message; `options` maps a poll's id to its option texts."""
    content = ev.get("content") or {}
    if ev.get("type") == POLL_START:
        start = content.get(POLL_START) or {}
        return {
            "body": (start.get("question") or {}).get(POLL_TEXT, ""),
            "type": "poll",
            "event_id": ev.get("event_id"),
            "options": list(options.get(ev.get("event_id"), {}).values()),
        }
    if ev.get("type") == POLL_RESPONSE:
        poll = (content.get("m.relates_to") or {}).get("event_id")
        texts = options.get(poll, {})
        answers = (content.get(POLL_RESPONSE) or {}).get("answers") or []
        return {
            "type": "poll_vote",
            "poll": poll,
            "votes": [texts.get(a, a) for a in answers],
        }
    return {}


def _poll_options(events):
    return {
        ev.get("event_id"): {
            a.get("id"): a.get(POLL_TEXT, "")
            for a in ((ev.get("content") or {}).get(POLL_START) or {}).get("answers")
            or []
        }
        for ev in events
        if ev.get("type") == POLL_START
    }


def _message(ev, names=None):
    content = ev.get("content") or {}
    return {
        "sender": (names or {}).get(ev.get("sender"), ev.get("sender")),
        "time": _ts(ev.get("origin_server_ts", 0)),
        "body": content.get("body", ""),
        "type": content.get("msgtype", ""),
    }


def _hit(ev):
    return {"room_id": ev.get("room_id"), **_message(ev)}


class Handlers:
    """Tool bodies. `matrix` is the seam."""

    def __init__(self, matrix, now=time.time):
        self.matrix = matrix
        self.now = now

    def _recent(self, ev):
        age_ms = self.now() * 1000 - ev.get("origin_server_ts", 0)
        return age_ms <= RECENT_HOURS * 3_600_000

    def list_chats(self, network=None, unread_only=False, limit=30):
        rooms = (self.matrix.sync().get("rooms") or {}).get("join") or {}
        chats = []
        for room_id, room in rooms.items():
            net = network_of(room)
            if net is None or (network and net != network):
                continue  # management rooms (bridge bots, spaces) carry no m.bridge
            unread = (room.get("unread_notifications") or {}).get(
                "notification_count", 0
            )
            if unread_only and not unread:
                continue
            events = (room.get("timeline") or {}).get("events") or []
            last = events[-1] if events else None
            chats.append(
                {
                    "room_id": room_id,
                    "name": _name(room, room_id),
                    "network": net,
                    "unread": unread,
                    "last": self._preview(last) if last else None,
                    "_ts": last.get("origin_server_ts", 0) if last else 0,
                }
            )
        chats.sort(key=lambda c: c["_ts"], reverse=True)
        for c in chats:
            del c["_ts"]
        return {"chats": chats[: max(1, int(limit))]}

    def _preview(self, ev):
        if self._recent(ev):
            return _message(ev)
        return {"time": _ts(ev.get("origin_server_ts", 0))}

    def read_chat(self, room_id, limit=30):
        return self._read(room_id, limit, self._recent)

    def read_history(self, chat, room_id, limit=30):
        # The approval shows `chat`: it must be the room that gets read.
        name = _name(self._room(room_id) or {}, room_id)
        if chat != name:
            raise ValueError(f"cette conversation s'appelle {name!r}, pas {chat!r}")
        return self._read(room_id, limit, lambda _ev: True)

    def _room(self, room_id):
        return ((self.matrix.sync().get("rooms") or {}).get("join") or {}).get(room_id)

    def _read(self, room_id, limit, keep):
        limit = min(max(1, int(limit)), 200)
        names = {
            uid: (m.get("display_name") or uid)
            for uid, m in (self.matrix.members(room_id).get("joined") or {}).items()
        }
        events = self.matrix.messages(room_id, limit).get("chunk") or []
        # Before filtering: a recent vote may answer an older poll.
        options = _poll_options(events)
        shown = [ev for ev in events if keep(ev)]
        out = {
            "room_id": room_id,
            "messages": [
                {**_message(ev, names), **_poll(ev, options)} for ev in reversed(shown)
            ],
        }
        if len(shown) < len(events):
            out["older_hidden"] = True
        return out

    def search_messages(self, query, limit=20):
        # Nothing about older matches, not even a count: it would answer "did he
        # ever write X?" without asking.
        found = self._search(query, max(int(limit), SEARCH_PAGE))
        shown = [ev for ev in found if self._recent(ev)]
        return {"results": [_hit(ev) for ev in shown[: int(limit)]]}

    def search_history(self, query, limit=20):
        return {"results": [_hit(ev) for ev in self._search(query, limit)]}

    def _search(self, query, limit):
        found = (
            (
                (
                    self.matrix.search(query, int(limit)).get("search_categories") or {}
                ).get("room_events")
            )
            or {}
        ).get("results") or []
        return [r["result"] for r in found if r.get("result")]

    def send_message(self, room_id, text):
        if not text.strip():
            raise ValueError("message vide")
        return {"event_id": self.matrix.send_text(room_id, text).get("event_id")}

    def send_poll(self, room_id, question, options, multiple=False):
        question = question.strip()
        options = [o.strip() for o in options]
        if not question:
            raise ValueError("question vide")
        if not 2 <= len(options) <= POLL_MAX_OPTIONS:
            raise ValueError(f"il faut 2 à {POLL_MAX_OPTIONS} options")
        if len(set(options)) != len(options) or not all(options):
            raise ValueError("options vides ou en double")
        if any(len(o) > POLL_OPTION_LENGTH for o in options):
            raise ValueError(f"option de plus de {POLL_OPTION_LENGTH} caractères")
        room = self._room(room_id)
        if room is None or network_of(room) != POLL_NETWORK:
            raise ValueError("les sondages ne partent que vers WhatsApp")
        sent = self.matrix.send_poll(
            room_id, question, options, len(options) if multiple else 1
        )
        return {"event_id": sent.get("event_id")}


def main(argv=None, env=None, matrix=None, serve=mcpstdio.serve_dispatch):
    del argv
    cfg = Config.from_env(env)
    if matrix is None:
        if not cfg.user_id or not cfg.port:
            log("FATAL: MATRIX_USER_ID or MESSAGING_MCP_PORT unset")
            return 2
        # Loopback: never through a proxy.
        direct = urllib.request.build_opener(urllib.request.ProxyHandler({})).open
        matrix = Matrix(
            cfg.homeserver,
            cfg.user_id,
            token_from_env_file(cfg.token_file),
            opener=direct,
        )
    handlers = Handlers(matrix)
    serve(
        lambda msg: mcpstdio.handle(msg, TOOLS, handlers, SERVER, log),
        log,
        cfg.host,
        cfg.port,
        mcpstdio.credential_token(env),
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
