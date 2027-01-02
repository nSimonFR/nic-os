import importlib.util
import json
import pathlib

spec = importlib.util.spec_from_file_location(
    "review_gate", pathlib.Path(__file__).with_name("review_gate.py")
)
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

HEAD = "a" * 40
PR = {"user": {"login": "nSimonFR-ai"}, "head": {"sha": HEAD}}


def review(login, state, commit=HEAD, at="2026-12-01T10:00:00Z"):
    return {
        "user": {"login": login},
        "state": state,
        "commit_id": commit,
        "submitted_at": at,
    }


def test_nico_approving_the_head_passes():
    d = gate.decide(PR, [review("nSimonFR", "APPROVED")])
    assert d == {
        "head": HEAD,
        "state": "success",
        "description": "Nico approved this commit",
    }


def test_no_status_until_nico_approves():
    for login in ["nSimonFR-ai", "nic-os-renovate[bot]"]:
        d = gate.decide({**PR, "user": {"login": login}}, [])
        assert d == {"head": HEAD, "state": None, "description": ""}, login


def test_a_push_voids_the_approval():
    assert (
        gate.decide(PR, [review("nSimonFR", "APPROVED", commit="b" * 40)])["state"]
        is None
    )


def test_a_later_verdict_replaces_the_approval():
    reviews = [
        review("nSimonFR", "APPROVED", at="2026-12-01T10:00:00Z"),
        review("nSimonFR", "CHANGES_REQUESTED", at="2026-12-01T11:00:00Z"),
    ]
    assert gate.decide(PR, reviews)["state"] is None


def test_a_plain_comment_does_not_withdraw_the_approval():
    reviews = [
        review("nSimonFR", "APPROVED", at="2026-12-01T10:00:00Z"),
        review("nSimonFR", "COMMENTED", at="2026-12-01T11:00:00Z"),
    ]
    assert gate.decide(PR, reviews)["state"] == "success"


def test_only_nico_counts():
    for login in ["nSimonFR-ai", "coderabbitai[bot]", "someone"]:
        assert gate.decide(PR, [review(login, "APPROVED")])["state"] is None, login


def test_any_author_passes_on_nicos_approval():
    pr = {**PR, "user": {"login": "someone"}}
    assert gate.decide(pr, [review("nSimonFR", "APPROVED")])["state"] == "success"


def test_main_reads_the_two_files(tmp_path, capsys):
    (tmp_path / "pr.json").write_text(json.dumps(PR))
    (tmp_path / "reviews.json").write_text(
        json.dumps([[review("nSimonFR", "APPROVED")]])
    )
    assert (
        gate.main(["x", str(tmp_path / "pr.json"), str(tmp_path / "reviews.json")]) == 0
    )
    assert json.loads(capsys.readouterr().out)["state"] == "success"
