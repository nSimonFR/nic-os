"""calendar-guard — pre_tool_call veto for calendar writes that would invite people.

Hermes may create and update Nico's own events unasked (the `aperture-calendar` MCP
server is trusted), but an event with `attendees` makes Nextcloud mail invitations in
his name. This hook blocks exactly that; the block message becomes the tool result, so
the model tells Nico instead of retrying. Everything else on `aperture-send` keeps the
server-level Telegram approval.
"""

from __future__ import annotations

import re

GUARDED = re.compile(r"nextcloud_nc_calendar_(create|update)_event$")
MESSAGE = (
    "BLOCKED: this event has attendees, and Nextcloud would email them invitations as Nico. "
    "Create it without attendees and tell Nico who to invite, or ask him to do it."
)


def _has_attendees(args) -> bool:
    return isinstance(args, dict) and bool(str(args.get("attendees") or "").strip())


def _check(tool_name, args):
    # The model batches calls in a `tool_call` wrapper: look inside it too.
    if isinstance(tool_name, str) and tool_name.endswith("tool_call") and isinstance(args, dict):
        for call in args.get("calls") or []:
            if isinstance(call, dict) and _check(call.get("name"), call.get("arguments")):
                return True
        return False
    return bool(GUARDED.search(str(tool_name))) and _has_attendees(args)


def guard(tool_name=None, args=None, **_):
    if _check(tool_name, args):
        return {"action": "block", "message": MESSAGE}
    return None


def register(ctx):
    ctx.register_hook("pre_tool_call", guard)
