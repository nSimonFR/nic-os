import importlib.util
import json
from pathlib import Path

import pytest

SOURCE = Path(__file__).parent / "__init__.py"
MAIL = "mcp__aperture_send__mail_send_email"
EVENT = "mcp__aperture_send__nextcloud_nc_calendar_create_event"


def load(tmp_path, tools):
    """The plugin as installed, next to `tools` as its tools.json (None: no file)."""
    (tmp_path / "__init__.py").write_text(SOURCE.read_text())
    if tools is not None:
        (tmp_path / "tools.json").write_text(tools)
    spec = importlib.util.spec_from_file_location("guard", tmp_path / "__init__.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.fixture
def plugin(tmp_path):
    return load(
        tmp_path,
        json.dumps(["mail_send_email", "nextcloud_nc_calendar_create_event"]),
    )


def test_asks_for_a_listed_tool_only(plugin):
    verdict = plugin.guard(MAIL, {})
    assert verdict["action"] == "approve"
    assert verdict["rule_key"] == "mail_send_email"
    assert plugin.guard("mcp__aperture__search", {}) is None


def test_looks_inside_a_batched_call(plugin):
    calls = [{"name": "read_file"}, {"name": MAIL, "arguments": {}}]
    assert plugin.guard("tool_call", {"calls": calls})["action"] == "approve"
    assert plugin.guard("tool_call", {"calls": calls[:1]}) is None


def test_calendar_event_asks_only_with_attendees(plugin):
    assert plugin.guard(EVENT, {"title": "Dentist"}) is None
    assert plugin.guard(EVENT, {"attendees": "a@example.com"})["action"] == "approve"


@pytest.mark.parametrize("tools", [None, "", "{", "[]", "{}", "[1]"])
def test_a_lost_list_asks_for_every_send_tool(tmp_path, caplog, tools):
    plugin = load(tmp_path, tools)
    assert "tools.json" in caplog.text
    assert plugin.guard(MAIL, {})["action"] == "approve"
    assert plugin.guard(EVENT, {})["action"] == "approve"
    wrapped = {"calls": [{"name": MAIL, "arguments": {}}]}
    assert plugin.guard("tool_call", wrapped)["action"] == "approve"
    assert plugin.guard("mcp__aperture__search", {}) is None
