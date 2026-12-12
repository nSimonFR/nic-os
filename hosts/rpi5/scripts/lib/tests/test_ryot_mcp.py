"""ryot-mcp: workout payloads follow the exercise kind; refusals surface."""

import pytest

from nicos_scripts import ryot_mcp


class FakeClient:
    def __init__(self, rows=None):
        self.rows = rows or []
        self.ops = []
        self.requests = []

    def query(self, queries):
        return {"q": {"items": self.rows}}

    def operation(self, package, slug, payload, idempotency_key=None):
        self.ops.append((package, slug, payload))
        return {"kind": "saved", "entityId": "ent_1"}

    def request(self, method, path, payload=None):
        self.requests.append((method, path, payload))
        return {}

    def import_entity(self, provider_id, external_id):
        return "met_9"


BENCH = {"id": "Barbell Bench Press - Medium Grip", "kind": "reps_and_weight"}
PLANK = {"id": "Plank", "kind": "duration"}


def log(client, exercises):
    return ryot_mcp.Handlers(client).ryot_log_workout(
        "Morning", "2026-12-10T08:00:00Z", "2026-12-10T08:35:00Z", exercises
    )


def test_a_workout_carries_only_the_measurements_of_each_kind():
    c = FakeClient([BENCH, PLANK])
    out = log(
        c,
        [
            {
                "exercise_id": BENCH["id"],
                "sets": [
                    {"set_type": "warm_up", "reps": 10, "weight": 40},
                    {"reps": 8, "weight": 70, "rpe": 8},
                ],
            },
            {"exercise_id": "Plank", "sets": [{"duration": 60}]},
        ],
    )
    assert out["kind"] == "saved"
    package, slug, payload = c.ops[0]
    assert (package, slug) == ("ryot/fitness", "workout-editor-save")
    assert payload["submissionId"] and payload["submittedAt"]
    data = payload["data"]
    assert data["activeDuration"] == {"kind": "set", "seconds": 2100}
    first, second = data["occurrences"]
    assert [s["setLot"] for s in first["sets"]] == ["warm_up", "normal"]
    assert first["sets"][1]["measurements"] == {"reps": 8, "weight": 70}
    assert first["sets"][1]["rpe"] == 8
    assert second["sets"][0]["measurements"] == {"duration": 60}
    ids = [s["clientId"] for o in data["occurrences"] for s in o["sets"]]
    assert len(set(ids)) == len(ids)


def test_a_missing_measurement_is_refused_before_anything_is_sent():
    c = FakeClient([BENCH])
    with pytest.raises(ValueError, match="lacks .*weight"):
        log(c, [{"exercise_id": BENCH["id"], "sets": [{"reps": 8}]}])
    assert not c.ops


def test_an_unknown_exercise_id_is_refused():
    c = FakeClient([BENCH])
    with pytest.raises(ValueError, match="unknown exercise_id"):
        log(c, [{"exercise_id": "Bench Press", "sets": [{"reps": 8, "weight": 1}]}])
    assert not c.ops


def test_a_wishlist_import_adds_to_the_watchlist_then_marks_backlog():
    c = FakeClient([{"id": "col_1"}])
    out = ryot_mcp.Handlers(c).ryot_wishlist_add(
        provider="book.openlibrary", external_id="OL1W"
    )
    assert out["entityId"] == "met_9"
    assert c.requests == [
        (
            "POST",
            "/collections/memberships",
            {"entityId": "met_9", "collectionId": "col_1"},
        )
    ]
    package, slug, payload = c.ops[0]
    assert (package, slug) == ("ryot/media", "media-activity-log")
    assert payload["entry"] == {
        "kind": "status",
        "status": "backlog",
        "entityId": "met_9",
    }


def test_the_tool_schema_names_exist_on_the_handlers():
    for name in ryot_mcp.TOOLS:
        assert callable(getattr(ryot_mcp.Handlers(FakeClient()), name))
