"""paperless-ai: bench, retype/apply and audit, on a fake archive and model."""

import datetime as dt
import io
import json
import urllib.error

from conftest import json_reply

from nicos_scripts.paperless import ai

TYPES = [
    {"id": 1, "name": "Facture"},
    {"id": 2, "name": "Billets"},
    {"id": 3, "name": "Bail"},
]
TAGS = [
    {"id": 10, "name": ai.VERIFIED_TAG},
    {"id": 11, "name": "no-ai"},
    {"id": 12, "name": "Facture"},
]


def doc(i, type_id=None, tags=(), created="2024-03-01", added="2024-03-05", text="x"):
    return {
        "id": i,
        "title": f"doc {i}",
        "content": text,
        "created": created,
        "added": added,
        "document_type": type_id,
        "tags": list(tags),
        "original_file_name": f"{created} doc.pdf",
    }


class FakeClient:
    def __init__(self, docs):
        self.docs, self.patches = docs, []

    def all(self, path):
        if path.startswith("/api/document_types/"):
            return TYPES
        if path.startswith("/api/tags/"):
            return TAGS
        return self.docs

    def ensure(self, endpoint, name, **extra):
        return {t["name"]: t["id"] for t in TAGS}[name]

    def patch(self, path, payload):
        self.patches.append((path, payload))


class FakeModel:
    """Answers from a per-model table {doc id: (type, date)}; missing id = error."""

    def __init__(self, answers):
        self.answers, self.calls = answers, []

    def models(self):
        return list(self.answers)

    def classify(self, model, types, d):
        self.calls.append((model, d["id"], sorted(types)))
        if d["id"] not in self.answers[model]:
            raise urllib.error.URLError("down")
        t, date = self.answers[model][d["id"]]
        return {"document_type": t, "date": date}


def archive(docs):
    return ai.Archive(FakeClient(docs))


def test_config_reads_the_ignored_dates_as_a_set():
    cfg = ai.Config.from_env(
        {
            "PAPERLESS_IGNORE_DATES": "2000-01-02, 2001-02-03,",
            "PAPERLESS_AI_LLM_ENDPOINT": "http://h:1/",
        }
    )
    assert cfg.ignore_dates == {"2000-01-02", "2001-02-03"}
    assert cfg.ollama == "http://h:1"


def test_verified_means_a_type_and_the_verified_or_no_ai_tag():
    a = archive([doc(1, 1, [10]), doc(2, 2, [11]), doc(3, 1), doc(4, None, [10])])
    assert [d["id"] for d in a.verified()] == [1, 2]


def test_scopes_skip_verified_documents():
    a = archive([doc(1, 1, [10]), doc(2, None), doc(3, 2), doc(4, 2, [11])])
    assert [d["id"] for d in a.scope("untyped")] == [2]
    assert [d["id"] for d in a.scope("ai")] == [2, 3]
    assert [d["id"] for d in a.scope("all")] == [2, 3, 4]


def test_sample_is_stable_and_capped_per_type():
    docs = [doc(i, 1 + i % 2, [10]) for i in range(20)]
    a = archive(docs)
    first = ai.sample(a.verified(), 3, a.type_of)
    assert len(first) == 6
    assert first == ai.sample(list(reversed(a.verified())), 3, a.type_of)


def test_date_ok_needs_closeness_and_never_an_ignored_date():
    assert ai.date_ok("2024-03-20", "2024-03-01", set())
    assert not ai.date_ok("2024-06-01", "2024-03-01", set())
    assert not ai.date_ok("2024-03-01", "2024-03-01", {"2024-03-01"})
    assert not ai.date_ok("n/a", "2024-03-01", set())


def test_bench_scores_each_model_and_counts_errors():
    a = archive([doc(1, 1, [10]), doc(2, 2, [10])])
    model = FakeModel(
        {
            "good": {1: ("Facture", "2024-03-01"), 2: ("Billets", "2024-03-02")},
            "bad": {1: ("Billets", "1990-01-01")},
        }
    )
    report = ai.bench(a, model, ["good", "bad"], 4, set(), log=lambda m: None)
    assert report["good"]["type_pct"] == 100.0 and report["good"]["date_pct"] == 100.0
    assert report["bad"] == {
        "docs": 2,
        "errors": 1,
        "type_pct": 0.0,
        "date_pct": 0.0,
        "median_secs": report["bad"]["median_secs"],
    }
    # The model only ever sees the archive's own types.
    assert model.calls[0][2] == ["Bail", "Billets", "Facture"]


def test_winner_needs_the_margin_and_no_errors():
    r = {
        "cur": {"type_pct": 80, "errors": 0},
        "close": {"type_pct": 82, "errors": 0},
        "flaky": {"type_pct": 95, "errors": 1},
        "better": {"type_pct": 90, "errors": 0},
    }
    assert ai.winner(r, "cur") == "better"
    assert ai.winner({"cur": r["cur"], "close": r["close"]}, "cur") is None


def test_retype_proposes_only_changes_and_drops_ignored_dates():
    a = archive([doc(1, None), doc(2, 1, created="2024-03-01"), doc(3, 2)])
    model = FakeModel(
        {
            "m": {
                1: ("Facture", "2000-01-02"),  # ignored date: no date proposal
                2: ("Facture", "2024-03-01"),  # same type and date: no change
                3: ("Bail", "2023-05-06"),
            }
        }
    )
    rows = ai.changes(
        ai.propose(a, model, "m", a.docs, {"2000-01-02"}, log=lambda m: None)
    )
    assert [(r["id"], r["type"], r["new_type"], r["new_date"]) for r in rows] == [
        (1, ai.UNTYPED, "Facture", None),
        (3, "Billets", "Bail", "2023-05-06"),
    ]


def test_apply_sets_type_adds_the_verified_tag_and_dates_only_when_asked():
    client = FakeClient([doc(1, None, [12]), doc(2, 2)])
    a = ai.Archive(client)
    props = [
        {"id": 1, "new_type": "Facture", "new_date": "2023-01-01"},
        {"id": 2, "new_type": "Nope", "new_date": None},
        {"id": 9, "new_type": "Facture", "new_date": None},
    ]
    ai.apply(client, a, props, dates=False, log=lambda m: None)
    assert client.patches == [
        ("/api/documents/1/", {"document_type": 1, "tags": [10, 12]})
    ]
    client.patches.clear()
    ai.apply(client, a, props[:1], dates=True, log=lambda m: None)
    assert client.patches[0][1]["created"] == "2023-01-01"


def test_audit_flags_dates_types_and_tags():
    a = archive(
        [
            doc(1, None),
            doc(2, 1, created="2024-03-05", added="2024-03-05"),
            doc(3, 1, created="2000-01-02"),
            doc(4, 2, created="1920-01-01"),
            doc(5, 2, created="2030-01-01"),
        ]
    )
    found = ai.audit(a, {"2000-01-02"}, dt.date(2026, 1, 1))
    assert found["untyped"] == [1]
    assert found["date_is_added_day"] == [2]
    assert found["ignored_date"] == [3]
    assert found["implausible_year"] == [4, 5]
    assert found["unused_types"] == ["Bail"]
    assert found["tags_named_like_types"] == ["Facture"]


def test_ollama_retries_without_think_on_a_400():
    err = urllib.error.HTTPError("u", 400, "think unsupported", {}, io.BytesIO(b""))
    calls = []

    def opener(req, timeout):
        calls.append(json.loads(req.data))
        if len(calls) == 1:
            raise err
        return json_reply(
            {
                "message": {
                    "content": json.dumps(
                        {"document_type": "Facture", "date": "2024-01-01"}
                    )
                }
            }
        )()

    out = ai.Ollama("http://o", opener=opener).classify("gemma", {"Facture"}, doc(1))
    assert out["document_type"] == "Facture"
    assert "think" in calls[0] and "think" not in calls[1]
    assert calls[1]["format"]["properties"]["document_type"]["enum"] == ["Facture"]


def test_main_retype_writes_a_proposals_file(tmp_path, capsys):
    client = FakeClient([doc(1, None)])
    model = FakeModel({"cur": {1: ("Facture", "2024-02-02")}})
    env = {"PAPERLESS_AI_LLM_MODEL": "cur", "PAPERLESS_AI_STATE": str(tmp_path)}
    assert (
        ai.main(
            ["retype", "--scope", "untyped"],
            env=env,
            client=client,
            ollama=model,
            log=lambda m: None,
        )
        == 0
    )
    files = list(tmp_path.glob("proposals-*.json"))
    assert (
        len(files) == 1 and json.loads(files[0].read_text())[0]["new_type"] == "Facture"
    )
    assert "paperless-ai apply" in capsys.readouterr().out


def test_usable_date_drops_placeholders_and_future():
    today = dt.date(2026, 1, 1)
    assert ai.usable_date("2024-03-01", set(), today) == "2024-03-01"
    for bad in ("1900-01-01", "1970-01-01", "2027-05-01", "2024-03-02", "n/a", None):
        assert ai.usable_date(bad, {"2024-03-02"}, today) is None


class PullingModel(FakeModel):
    def __init__(self, answers, installed):
        super().__init__(answers)
        self.installed, self.pulled = list(installed), []

    def models(self):
        return self.installed

    def pull(self, model):
        self.pulled.append(model)


def check_setup(tmp_path, installed=("cur", "new")):
    docs = [doc(1, 1, tags=[10]), doc(2, 2, tags=[11]), doc(3, None)]
    answers = {
        "cur": {
            1: ("Facture", "2024-03-01"),
            2: ("Facture", "2024-03-01"),
            3: ("Bail", "2024-01-01"),
        },
        "new": {1: ("Facture", "2024-03-01"), 2: ("Billets", "2024-03-01")},
    }
    cfg = ai.Config(model="cur", state=str(tmp_path), candidates=("new",))
    return cfg, archive(docs), PullingModel(answers, installed)


def test_check_pulls_proposes_benches_new_models_and_runs_once_a_month(tmp_path):
    cfg, arch, model = check_setup(tmp_path, installed=("cur",))
    may = dt.date(2026, 5, 1)
    r = ai.check(cfg, arch, model, lambda m: None, may)
    assert model.pulled == ["new"]
    assert r["proposal_count"] == 1 and r["audit"]["untyped"] == 1
    assert r["winner"] == "new" and set(r["bench"]) == {"cur", "new"}
    text = ai.summary(r)
    assert "better model: new" in text and "paperless-ai apply" in text
    assert ai.check(cfg, arch, model, lambda m: None, may) is None


def test_check_benches_only_new_models_or_each_quarter(tmp_path):
    cfg, arch, model = check_setup(tmp_path)
    (tmp_path / "benched.json").write_text('["cur", "new"]')
    assert (
        ai.check(cfg, arch, model, lambda m: None, dt.date(2026, 5, 1))["bench"] is None
    )
    assert ai.check(cfg, arch, model, lambda m: None, dt.date(2026, 7, 1))["bench"]


def test_main_check_asks_for_a_retry_while_ollama_sleeps(tmp_path, capsys, monkeypatch):
    class Down:
        def models(self):
            raise urllib.error.URLError("asleep")

    env = {"PAPERLESS_AI_LLM_MODEL": "cur", "PAPERLESS_AI_STATE": str(tmp_path)}
    run = lambda: ai.main(
        ["check"], env=env, client=FakeClient([]), ollama=Down(), log=lambda m: None
    )
    monkeypatch.setattr(
        ai.dt,
        "date",
        type("D", (dt.date,), {"today": staticmethod(lambda: dt.date(2026, 5, 2))}),
    )
    assert run() == ai.UNREACHABLE and capsys.readouterr().out == ""
    monkeypatch.setattr(
        ai.dt,
        "date",
        type("D", (dt.date,), {"today": staticmethod(lambda: dt.date(2026, 5, 7))}),
    )
    assert run() == 0 and "unreachable" in capsys.readouterr().out
