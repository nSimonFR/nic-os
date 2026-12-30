"""send-guard — pre_tool_call approval for the tools that act as Nico.

`aperture-send` is a trusted MCP server; this hook is the gate. A call to one of the
tools in tools.json (generated from shared/aperture-send-tools.nix, the list Code
Mode hides) returns `approve`: Hermes asks Nico on Telegram (once / session /
always / deny, fail-closed on timeout). This needs approvals.mode other than "off",
which skips the gate. One exception: creating or updating a calendar event on his own
calendar passes unasked, unless it has attendees, since Nextcloud then mails
invitations as him.
"""

from __future__ import annotations

import json
import logging
import re
from pathlib import Path

logger = logging.getLogger("hermes_plugins.send_guard")


def load_tools(path):
    """The guarded tools, or None when the list is missing, broken or empty."""
    try:
        tools = json.loads(path.read_text())
        if tools and isinstance(tools, list) and all(isinstance(t, str) for t in tools):
            return frozenset(tools)
        problem = "not a non-empty list of names"
    except (OSError, ValueError) as e:
        problem = e
    logger.error("tools.json: %s; every aperture-send call now asks", problem)
    return None


TOOLS = load_tools(Path(__file__).parent / "tools.json")

SEND_SERVER = re.compile(r"aperture[-_]send(?![a-z])")
OWN_CALENDAR = re.compile(r"nextcloud_nc_calendar_(create|update)_event$")


def _tool(name) -> str | None:
    """The bare tool a (server-prefixed) Hermes tool name refers to, if guarded."""
    name = str(name or "")
    for tool in TOOLS:
        if name == tool or name.endswith("_" + tool):
            return tool
    return None


def _verdict(name, args):
    if TOOLS is None:
        if SEND_SERVER.search(str(name or "")):
            return f"{name}: send-guard has lost its tool list, so every call asks."
        return None
    tool = _tool(name)
    if tool is None:
        return None
    if OWN_CALENDAR.search(tool):
        if not (isinstance(args, dict) and str(args.get("attendees") or "").strip()):
            return None
        return f"{tool}: this event invites people, so Nextcloud emails them as Nico."
    return f"{tool} acts as Nico (sends, deletes, shares, books) or reads old chats."


def _approve(reason):
    # rule_key = the tool name: "always" then covers that tool only.
    return {
        "action": "approve",
        "message": reason,
        "rule_key": reason.split(":")[0].split(" ")[0],
    }


def guard(tool_name=None, args=None, **_):
    name = str(tool_name or "")
    # The model batches calls in a `tool_call` wrapper: judge what is inside.
    if name.endswith("tool_call") and isinstance(args, dict):
        for call in args.get("calls") or []:
            if isinstance(call, dict):
                reason = _verdict(call.get("name"), call.get("arguments"))
                if reason:
                    return _approve(reason)
        return None
    reason = _verdict(name, args)
    return _approve(reason) if reason else None


def register(ctx):
    ctx.register_hook("pre_tool_call", guard)
