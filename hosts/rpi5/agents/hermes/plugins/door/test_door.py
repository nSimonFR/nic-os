import importlib.util
import io
import json
import urllib.error
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

spec = importlib.util.spec_from_file_location(
    "door", Path(__file__).parent / "__init__.py"
)
door = importlib.util.module_from_spec(spec)
spec.loader.exec_module(door)

NOW = datetime(2026, 12, 8, 0, 0, tzinfo=timezone.utc)


class Resp(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


class FakeHA:
    """sensor: None = 404, else its state; template: answer of the WINDOW_OPEN template."""

    def __init__(self, sensor=None, template="true", fail=None):
        self.sensor, self.template, self.fail, self.posts = sensor, template, fail, []
        self.services, self.switch, self.arrival_min = [], "off", 0

    def __call__(self, req, timeout=0):
        if self.fail:
            raise self.fail
        url = req.full_url
        if url.endswith("/api/template"):
            return Resp(self.template.encode())
        if "/api/services/" in url:
            self.services.append(
                (url.rsplit("/api/services/", 1)[1], json.loads(req.data))
            )
            return Resp(b"[]")
        if url.endswith(door.ARRIVAL_SWITCH):
            return Resp(json.dumps({"state": self.switch}).encode())
        if url.endswith(door.ARRIVAL_UNTIL):
            ts = (NOW + timedelta(minutes=self.arrival_min)).timestamp()
            return Resp(json.dumps({"attributes": {"timestamp": ts}}).encode())
        if req.method == "POST":
            self.posts.append(json.loads(req.data))
            self.sensor = self.posts[-1]["state"]
            return Resp(b"{}")
        if self.sensor is None:
            raise urllib.error.HTTPError(url, 404, "nf", {}, None)
        return Resp(json.dumps({"state": self.sensor}).encode())


@pytest.fixture(autouse=True)
def state_file(tmp_path, monkeypatch):
    monkeypatch.setattr(door, "STATE", tmp_path / "door-window.json")


def test_arm_writes_file_and_sensor():
    ha = FakeHA()
    src = type("S", (), {"chat_id": "82389391"})()
    door.handle("30m", src, now=NOW, opener=ha)
    until, chat = door._load_window()
    assert until == NOW + timedelta(minutes=30) and chat == "82389391"
    assert ha.posts[0]["attributes"]["chat_id"] == "82389391"


def test_off_clears_file():
    door._save_window(NOW + timedelta(minutes=5), "1")
    src = type("S", (), {"chat_id": "82389391"})()
    door.handle("off", src, now=NOW, opener=FakeHA(sensor="x"))
    assert door._load_window() is None


def test_resync_pushes_when_ha_lost_the_sensor():
    door._save_window(NOW + timedelta(minutes=20), "-100")
    ha = FakeHA(sensor=None)
    assert door.resync(ha, NOW) == "pushed"
    assert ha.posts[0]["state"] == (NOW + timedelta(minutes=20)).isoformat()
    assert ha.posts[0]["attributes"]["chat_id"] == "-100"


def test_resync_leaves_a_live_window_alone():
    until = NOW + timedelta(minutes=20)
    door._save_window(until, "1")
    ha = FakeHA(sensor=until.isoformat(), template="true")
    assert door.resync(ha, NOW) == ""
    assert ha.posts == [] and door._load_window() is not None


def test_resync_forgets_a_window_the_door_used():
    until = NOW + timedelta(minutes=20)
    door._save_window(until, "1")
    ha = FakeHA(sensor=until.isoformat(), template="false")
    assert door.resync(ha, NOW) == "used"
    assert door._load_window() is None


def test_resync_forgets_an_expired_window():
    door._save_window(NOW - timedelta(minutes=1), "1")
    assert door.resync(FakeHA(), NOW) == "expired"
    assert door._load_window() is None


def test_resync_does_not_rearm_when_ha_is_only_slow():
    # A timeout on the GET must not look like a missing sensor: re-pushing would
    # reopen a window the door already used.
    door._save_window(NOW + timedelta(minutes=20), "1")
    ha = FakeHA(fail=TimeoutError("timed out"))
    with pytest.raises(TimeoutError):
        door.resync(ha, NOW)
    assert ha.posts == []


def test_resync_without_file_does_nothing():
    ha = FakeHA()
    assert door.resync(ha, NOW) == "" and ha.posts == []


def src():
    return type("S", (), {"chat_id": "82389391"})()


def test_off_also_closes_the_arrival_window():
    ha = FakeHA()
    door.handle("off", src(), now=NOW, opener=ha)
    assert (
        "input_datetime/set_datetime",
        {"entity_id": door.ARRIVAL_UNTIL, "timestamp": 0},
    ) in ha.services


def test_auto_switch_and_report():
    ha = FakeHA()
    out = door.handle("auto on", src(), now=NOW, opener=ha)
    assert ("input_boolean/turn_on", {"entity_id": door.ARRIVAL_SWITCH}) in ha.services
    assert "Arrival auto-open is OFF" in out  # the fake switch state did not move
    ha.switch, ha.arrival_min = "on", 12
    out = door.handle("auto", src(), now=NOW, opener=ha)
    assert "ON" in out and "12 min left" in out


def test_status_shows_an_arrival_window():
    ha = FakeHA(sensor="unknown", template="[]")
    ha.arrival_min = 7
    assert "Arrival window open (7 min left)" in door.handle(
        "status", src(), now=NOW, opener=ha
    )


def test_callback_event_matches_ha_shape():
    e = door.callback_event("q1", "/door_open 1796945452", -1003356011841, 82389391, "Nico", "", 42, "ci")
    assert e["command"] == "/door_open"
    assert e["args"] == ["1796945452"]
    assert e["chat_id"] == -1003356011841 and e["user_id"] == 82389391
    assert e["message"]["message_id"] == 42 and e["from_first"] == "Nico" and e["id"] == "q1"


def test_relay_callback_fires_ha_event():
    seen = []

    def opener(req, timeout=0):
        seen.append((req.get_method(), req.full_url, json.loads(req.data)))
        return Resp(b"{}")

    door.relay_callback({"command": "/door_open", "args": ["1"]}, opener)
    method, url, body = seen[0]
    assert method == "POST" and url.endswith("/api/events/telegram_callback")
    assert body["command"] == "/door_open"


def test_relay_callback_raises_when_ha_down():
    def opener(req, timeout=0):
        raise urllib.error.URLError("down")

    with pytest.raises(urllib.error.URLError):
        door.relay_callback({}, opener)
