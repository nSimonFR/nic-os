"""door — ``/door [on] [30m|2h|off|status]``: an auto-open window for the hall door.

Writes the window's end to ``sensor.door_auto_open_until`` in Home Assistant; the HA
automation ``door_auto_open`` unlocks the Intratone door on a ring while it is in the
future and reports a failed unlock; the window closes itself once the door has opened
(the lock changed after the arming); ``door_auto_open_shutdown`` warns when an HA
restart closes an open window (a REST-set state is not restored). Both are in
hosts/rpi5/home-assistant/automations/door.yaml.
The window is also kept in a file here: HA is killed by psi-oom now and then, and a
thread re-pushes it once HA is back (resync_loop). A ring while HA is down still fails.
Arrival: automations/door-arrival.yaml opens a second 15 min window when Dawarich says Nico
entered the approach ring; ``/door auto [on|off]`` is its switch (input_boolean.door_arrival_auto)
and ``/door off`` closes it too.
Nico's DM and the group with Alfie only; « Alfie Postule ! » (her job-search group) stays out.
Doorbell button: HA's telegram_bot entry is send-only (broadcast), so the "Open the door" tap
(callback_data ``/door_open <ring>``, automations/doorbell-approval.yaml) reaches Hermes, which
polls the bot. relay_callback fires it into HA as the ``telegram_callback`` event HA would have
fired itself; HA checks chat, user and ring, answers the tap and opens.
"""

from __future__ import annotations

import fcntl
import json
import logging
import os
import re
import threading
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

logger = logging.getLogger("hermes_plugins.door")

ALLOWED_CHATS = {
    "82389391",  # Nico's DM (a DM's chat_id == user id)
    "-1003356011841",  # group "nSimon, ServaTilis and Alfie"
}
SENSOR = "sensor.door_auto_open_until"
# Agent Vault (HTTP_PROXY) swaps the placeholder for the real token.
TOKEN = "__ha_token__"
# Everything the window depends on, as a JSON list of problems. A rotated push
# token leaves push_channel_connected "on": only the repair says rings stopped.
#
# go2rtc_unreachable is left out: rpi5 runs no go2rtc, so the repair is always
# there, and opening the door never waits for go2rtc (ha-intratone PR #9).
HEALTH = """{%- set ns = namespace(p=[]) -%}
{%- for i in issues() | list | map('join', '/') | select('match', 'intratone/')
     | reject('match', 'intratone/go2rtc_unreachable') -%}
  {%- set ns.p = ns.p + ['repair:' ~ i.split('/')[1]] -%}
{%- endfor -%}
{%- if not is_state('binary_sensor.intratone_push_channel_connected', 'on') -%}
  {%- set ns.p = ns.p + ['push:' ~ states('binary_sensor.intratone_push_channel_connected')] -%}
{%- endif -%}
{%- if states('lock.intratone_door') in ['unavailable', 'unknown'] -%}
  {%- set ns.p = ns.p + ['entity:lock.intratone_door'] -%}
{%- endif -%}
{#- An event entity reads "unknown" until its first ring, e.g. after a restart. -#}
{%- if states.event.intratone_doorbell is none or is_state('event.intratone_doorbell', 'unavailable') -%}
  {%- set ns.p = ns.p + ['entity:event.intratone_doorbell'] -%}
{%- endif -%}
{%- if not is_state('automation.door_auto_open_window', 'on') -%}
  {%- set ns.p = ns.p + ['automation:' ~ states('automation.door_auto_open_window')] -%}
{%- endif -%}
{{ ns.p | to_json }}"""


def describe(problem: str) -> str:
    kind, _, detail = problem.partition(":")
    if kind == "repair" and detail.startswith("fcm_token_stale"):
        return "Rings no longer reach Home Assistant (Intratone push token rotated). Re-pair: HA → Settings → Repairs."
    if kind == "repair":
        return f"Intratone repair pending ({detail}): HA → Settings → Repairs."
    if kind == "push":
        return f"Intratone push channel is {detail}: rings won't reach Home Assistant."
    if kind == "entity":
        return f"{detail} is unavailable: the Intratone integration isn't running."
    if kind == "automation":
        return f"HA automation door_auto_open is {detail}: nothing will open on a ring."
    return problem


DEFAULT = timedelta(minutes=30)
MAX = timedelta(hours=12)


def parse_duration(arg: str) -> timedelta | None:
    """``""`` → 30m; ``30m``, ``2h``, ``1h30m``, ``45`` (minutes). None if unparseable."""
    arg = arg.strip().lower()
    if not arg:
        return DEFAULT
    if arg.isdigit():
        return timedelta(minutes=int(arg))
    m = re.fullmatch(r"(?:(\d+)h)?(?:(\d+)m(?:in)?)?", arg)
    if not m or not any(m.groups()):
        return None
    return timedelta(hours=int(m[1] or 0), minutes=int(m[2] or 0))


def _ha(
    method: str, path: str, body: dict | None = None, opener=urllib.request.urlopen
):
    req = urllib.request.Request(
        os.environ.get("HA_URL", "http://ha.home.arpa:8123") + path,
        method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={
            "Authorization": f"Bearer {TOKEN}",
            "Content-Type": "application/json",
        },
    )
    with opener(req, timeout=15) as r:
        return json.load(r)


def _set_until(until: datetime | None, opener, chat_id: str = "") -> None:
    _ha(
        "POST",
        f"/api/states/{SENSOR}",
        {
            "state": until.isoformat() if until else "unknown",
            "attributes": {
                "friendly_name": "Door auto-open until",
                "device_class": "timestamp",
                "icon": "mdi:door-open",
                # HA's door automations reply here; the chat must be an allowed
                # chat of HA's telegram_bot entry or the send fails.
                "chat_id": chat_id,
            },
        },
        opener,
    )


ARRIVAL_UNTIL = "input_datetime.door_arrival_until"
ARRIVAL_SWITCH = "input_boolean.door_arrival_auto"


def _service(domain: str, service: str, data: dict, opener) -> None:
    _ha("POST", f"/api/services/{domain}/{service}", data, opener)


def _arrival_left(opener, now: datetime) -> int:
    """Minutes left of the arrival window, 0 when closed or unknown."""
    try:
        ts = float(
            _ha("GET", f"/api/states/{ARRIVAL_UNTIL}", opener=opener)["attributes"][
                "timestamp"
            ]
        )
    except Exception:  # noqa: BLE001 — helper missing before the first deploy
        return 0
    return max(0, int((ts - now.timestamp()) // 60))


def _get_until(opener) -> datetime | None:
    try:
        state = _ha("GET", f"/api/states/{SENSOR}", opener=opener)["state"]
        return datetime.fromisoformat(state)
    except Exception:  # noqa: BLE001 — 404 before the first /door, or "unknown"
        return None


# True while the window is armed and the door has not opened since: the same test as
# the door_auto_open automation (hosts/rpi5/home-assistant/automations/door.yaml).
WINDOW_OPEN = """{%- set until = states('sensor.door_auto_open_until') | as_datetime(none) -%}
{%- set lock = states.lock.intratone_door -%}
{{ until is not none and now() < until
   and (lock is none or lock.last_changed <= states.sensor.door_auto_open_until.last_updated) }}"""


def _window_open(opener, until: datetime, now: datetime) -> bool:
    """Has the door opened since the arming? Falls back to the clock if HA can't say."""
    try:
        req = urllib.request.Request(
            os.environ.get("HA_URL", "http://ha.home.arpa:8123") + "/api/template",
            method="POST",
            data=json.dumps({"template": WINDOW_OPEN}).encode(),
            headers={
                "Authorization": f"Bearer {TOKEN}",
                "Content-Type": "application/json",
            },
        )
        with opener(req, timeout=15) as r:
            return r.read().decode().strip().lower() == "true"
    except Exception:  # noqa: BLE001
        logger.warning("door: window check failed", exc_info=True)
        return until > now


STATE = (
    Path(os.environ.get("HERMES_HOME", Path.home() / ".hermes")) / "door-window.json"
)
LOCK = STATE.with_suffix(".lock")
RESYNC_SEC = 30


def _save_window(until: datetime, chat_id: str) -> None:
    STATE.parent.mkdir(parents=True, exist_ok=True)
    tmp = STATE.with_suffix(".tmp")
    tmp.write_text(json.dumps({"until": until.isoformat(), "chat_id": chat_id}))
    tmp.replace(STATE)


def _clear_window() -> None:
    STATE.unlink(missing_ok=True)


def _load_window() -> tuple[datetime, str] | None:
    try:
        data = json.loads(STATE.read_text())
        return datetime.fromisoformat(data["until"]), str(data.get("chat_id", ""))
    except (OSError, ValueError, KeyError):
        return None


def _sensor_missing(opener) -> bool:
    """True when HA has no window: 404 (restarted) or "unknown". Other errors raise."""
    try:
        state = _ha("GET", f"/api/states/{SENSOR}", opener=opener)["state"]
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return True
        raise
    return state in ("unknown", "unavailable")


def resync(opener=urllib.request.urlopen, now: datetime | None = None) -> str:
    """Re-arm HA from the file when its sensor is gone (HA restarted).

    Returns what it did: "", "expired", "used" (the door opened: window closed) or "pushed".
    """
    now = now or datetime.now(timezone.utc)
    saved = _load_window()
    if saved is None:
        return ""
    until, chat_id = saved
    if until <= now:
        _clear_window()
        return "expired"
    if _sensor_missing(opener):
        _set_until(until, opener, chat_id)
        return "pushed"
    if not _window_open(opener, until, now):
        _clear_window()
        return "used"
    return ""


def resync_loop(opener=urllib.request.urlopen) -> None:
    """Every RESYNC_SEC; the flock lets only one Hermes process work per tick."""
    stop = threading.Event()
    while not stop.wait(RESYNC_SEC):
        try:
            with open(LOCK, "w") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except OSError:
                    continue
                done = resync(opener)
                if done == "pushed":
                    logger.warning("door: HA lost the window, pushed it again")
        except Exception:  # noqa: BLE001 — HA is down or starved: try again next tick
            logger.debug("door: resync failed", exc_info=True)


def _health_warning(opener) -> str:
    """ "" when healthy; otherwise one ⚠️ line per problem, prefixed by a newline."""
    try:
        req = urllib.request.Request(
            os.environ.get("HA_URL", "http://ha.home.arpa:8123") + "/api/template",
            method="POST",
            data=json.dumps({"template": HEALTH}).encode(),
            headers={
                "Authorization": f"Bearer {TOKEN}",
                "Content-Type": "application/json",
            },
        )
        with opener(req, timeout=15) as r:
            problems = json.loads(r.read().decode())
    except Exception as e:  # noqa: BLE001 — a failed check must not block arming
        logger.warning("door: health check failed", exc_info=True)
        return f"\n⚠️ Couldn't check the intercom's health ({e}): the door may not open."
    if not problems:
        return ""
    lines = [describe(p) for p in problems]
    return (
        "".join(f"\n⚠️ {line}" for line in lines) + "\nThe door will NOT open on a ring."
    )


def _hhmm(t: datetime) -> str:
    return t.astimezone().strftime("%H:%M")


def handle(raw_args: str, source=None, now=None, opener=urllib.request.urlopen) -> str:
    if source is None or str(getattr(source, "chat_id", "")) not in ALLOWED_CHATS:
        return "🚫 /door only works in Nico's DM and the group with Alfie."
    now = now or datetime.now(timezone.utc)
    arg = (raw_args or "").strip().lower()
    try:
        if arg in ("status", "?"):
            until = _get_until(opener)
            if until and until > now and _window_open(opener, until, now):
                left = int((until - now).total_seconds() // 60)
                return f"🚪 Auto-open ON until {_hhmm(until)} ({left} min left).{_health_warning(opener)}"
            left = _arrival_left(opener, now)
            if left:
                return f"🚪 Arrival window open ({left} min left).{_health_warning(opener)}"
            closed = (
                " (the door opened: window closed)" if until and until > now else ""
            )
            return f"🔒 Auto-open is off{closed}.{_health_warning(opener)}"
        if arg == "auto" or arg.startswith("auto "):
            mode = arg[4:].strip()
            if mode in ("on", "off"):
                _service(
                    "input_boolean",
                    f"turn_{mode}",
                    {"entity_id": ARRIVAL_SWITCH},
                    opener,
                )
            on = (
                _ha("GET", f"/api/states/{ARRIVAL_SWITCH}", opener=opener)["state"]
                == "on"
            )
            left = _arrival_left(opener, now)
            return (
                f"📍 Arrival auto-open is {'ON' if on else 'OFF'}: entering the 500 m ring around home "
                "after over an hour away opens the door on the next ring for 15 min."
                + (f"\nWindow open now: {left} min left." if left else "")
                + "\n/door auto on|off."
            )
        if arg in ("off", "stop", "cancel", "close"):
            _clear_window()
            _set_until(None, opener)
            try:
                _service(
                    "input_datetime",
                    "set_datetime",
                    {"entity_id": ARRIVAL_UNTIL, "timestamp": 0},
                    opener,
                )
            except Exception:  # noqa: BLE001 — the manual window is already off
                logger.warning(
                    "door: could not close the arrival window", exc_info=True
                )
            return "🔒 Auto-open off."
        if arg == "on" or arg.startswith("on "):
            arg = arg[2:].strip()
        dur = parse_duration(arg)
        if dur is None or dur <= timedelta(0):
            return "Usage: /door [on] [30m|2h|1h30m|off|status] — default 30m."
        dur = min(dur, MAX)
        until = now + dur
        _save_window(until, str(source.chat_id))
        _set_until(until, opener, str(source.chat_id))
        return (
            f"🚪 Auto-open ON until {_hhmm(until)}: the next ring opens the hall door, then the window closes. /door off to cancel."
            + _health_warning(opener)
        )
    except Exception as e:  # noqa: BLE001
        logger.exception("door: Home Assistant call failed")
        return f"⚠️ /door failed: {e}"


CALLBACK_COMMAND = "/door_open"


def callback_event(
    query_id: str,
    data: str,
    chat_id: int,
    user_id: int,
    from_first: str,
    from_last: str,
    message_id: int,
    chat_instance: str = "",
) -> dict:
    """The ``telegram_callback`` event data HA's polling bot would fire for this tap."""
    command, *args = data.split(" ")
    return {
        "id": query_id,
        "chat_instance": chat_instance,
        "data": data,
        "command": command,
        "args": args,
        "chat_id": chat_id,
        "user_id": user_id,
        "from_first": from_first,
        "from_last": from_last,
        "message": {"message_id": message_id, "chat": {"id": chat_id}},
    }


def relay_callback(event: dict, opener=urllib.request.urlopen) -> None:
    """Fire the tap into HA; raises when HA is unreachable."""
    _ha("POST", "/api/events/telegram_callback", event, opener)


def _wire_telegram(app, adapter) -> None:
    """Take ``/door_open`` taps before Hermes's catch-all callback handler (which drops them)."""
    import asyncio

    from telegram.ext import CallbackQueryHandler

    async def on_tap(update, context) -> None:
        q = update.callback_query
        msg, user = q.message, q.from_user
        event = callback_event(
            q.id,
            q.data or "",
            msg.chat_id if msg else 0,
            user.id,
            user.first_name or "",
            user.last_name or "",
            msg.message_id if msg else 0,
            q.chat_instance or "",
        )
        try:
            await asyncio.to_thread(relay_callback, event)
        except Exception:  # noqa: BLE001 — HA down: say so, the door stays locked
            logger.warning("door: could not relay the doorbell tap to HA", exc_info=True)
            await q.answer(
                "Home Assistant is unreachable: the door stays locked.",
                show_alert=True,
            )
        # On success HA answers the tap itself (answer_callback_query).

    app.add_handler(
        CallbackQueryHandler(on_tap, pattern=rf"^{re.escape(CALLBACK_COMMAND)}(?: |$)")
    )


def register(ctx):
    threading.Thread(target=resync_loop, name="door-resync", daemon=True).start()
    ctx.register_command(
        "door",
        handle,
        description="Auto-open the hall door on the next ring (default 30m)",
        args_hint="[on] [30m|2h|off|status|auto]",
    )
    ctx.register_platform_handler("telegram", _wire_telegram)
