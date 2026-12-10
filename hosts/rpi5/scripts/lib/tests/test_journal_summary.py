import json
from datetime import date

from conftest import FakeOpener, json_reply
from nicos_scripts.connectors import journal_summary as js

MEMO = """☁️ Couvert · 9-21 °C

### 📷 Photos - 2

- [12:28](https://immich/photos/a) · Rome

### 💼 Travail - 1 réunion (15min) 3 personnes

<details>
<summary>Réunions</summary>

- **09:20-09:35** Secret meeting · 3 personnes

</details>

### 🕰 Souvenirs

- [Il y a 4 ans · 2022](https://immich/memories/x) · Bordeaux

### 🌳 Généalogie - 1 événement

- 🕯 Il y a 175 ans s'éteignait François

___________

#photos #work
"""


def test_visible_drops_links_collapsed_blocks_past_sections_and_tags():
    v = js.visible(MEMO)
    assert "12:28 · Rome" in v and "https://" not in v
    assert "Secret meeting" not in v and "Bordeaux" not in v and "François" not in v
    assert "#photos" not in v and "### 💼 Travail" in v


def test_visible_drops_the_open_in_dawarich_line():
    assert "Voir" not in js.visible(
        "### 🚲 Vélo - 1 trajet\n\n- a\n\n[Voir la journée dans Dawarich](https://d)\n"
    )


def test_a_new_prompt_means_a_new_sentence():
    before = js.source_hash(MEMO)
    js.PROMPT, saved = js.PROMPT + " ", js.PROMPT
    try:
        assert js.source_hash(MEMO) != before
    finally:
        js.PROMPT = saved


def test_summarize_sends_the_visible_text_and_cleans_the_answer():
    op = FakeOpener(
        [
            json_reply(
                {"choices": [{"message": {"content": " *« Une journée à Rome. »* \n"}}]}
            )
        ]
    )
    assert js.summarize("http://gate", "gpt-6-luna", MEMO, op) == "Une journée à Rome."
    sent = json.loads(op.last.data)
    assert (
        op.last.full_url == "http://gate/v1/chat/completions"
        and sent["model"] == "gpt-6-luna"
    )
    assert "Secret meeting" not in sent["messages"][1]["content"]


def test_summarize_is_none_when_the_gate_is_down():
    def down(req, timeout=None):
        import urllib.error

        raise urllib.error.URLError("refused")

    assert js.summarize("http://gate", "m", MEMO, down) is None


def test_source_hash_ignores_collapsed_detail():
    assert js.source_hash(MEMO) == js.source_hash(
        MEMO.replace("Secret meeting", "Other")
    )
    assert js.source_hash(MEMO) != js.source_hash(MEMO.replace("Rome", "Paris"))


def test_birthdays_are_not_shown_to_the_model():
    v = js.visible(
        "### 📅 Agenda\n\n- **Journée** Anniversaire de Léa\n\n### 🎂 Anniversaires\n\n- Paul a 40 ans\n"
    )
    assert "Anniversaire de Léa" in v and "Paul" not in v


def test_project_notes_are_not_shown_to_the_model():
    v = js.visible(
        "### 🎵 Musique - 1 titre\n\n### 🛠 Projets perso\n\nJournée sur nic-os.\n"
    )
    assert "Musique" in v and "nic-os" not in v


def test_summarize_sends_the_collage_with_the_text():
    op = FakeOpener(
        [json_reply({"choices": [{"message": {"content": "Pique-nique au parc."}}]})]
    )
    assert (
        js.summarize("http://gate", "gpt-6-luna", MEMO, op, image=b"\xff\xd8jpeg")
        == "Pique-nique au parc."
    )
    text, img = json.loads(op.last.data)["messages"][1]["content"]
    assert text["type"] == "text" and "Rome" in text["text"]
    assert img["image_url"]["url"].startswith("data:image/jpeg;base64,/9hqcGVn")
    assert js.source_hash(MEMO, "a,b") != js.source_hash(MEMO, "a")


def _entry(agenda=(), places=(), summary=""):
    lines = ["### 📅 Agenda", "", *[f"- **18:00-20:30** {a}" for a in agenda], ""]
    lines += [
        "### 🧭 Déplacements - 1 trajet",
        "",
        *[f"- **08:53** 🚲 🏡 {p} → 💼 Work · 6,9 km" for p in places],
    ]
    return {"text": "\n".join(lines) + "\n", "summary": summary}


def test_day_context_finds_home_weekly_events_and_the_day_before():
    state = {
        "2026-12-09": _entry(["AfterWork", "Dentiste"], ["Rue A"], "Pizzas au bureau."),
        "2026-12-02": _entry(["AfterWork", "Airbnb · Guest"], ["Rue A"]),
        "2026-11-25": _entry(["AfterWork", "Airbnb · Guest"], ["Maman"]),
        "2026-11-18": _entry(["Airbnb · Guest"], ["Rue A"]),
        "2026-10-01": _entry(["Dentiste"] * 3, ["Maman"] * 3),  # past the window
        "_dispatch": {},
    }
    ctx = js.day_context(date(2026, 12, 10), state)
    assert ctx == {
        "date": "jeudi 10 décembre 2026",
        "prev": "Pizzas au bureau.",
        "home": "Rue A",
        "weekly": ["AfterWork"],
    }
    assert js.day_context(date(2026, 12, 10), {})["home"] == ""


def test_prompt_text_relabels_home_and_marks_weekly_events():
    memo = (
        "### 📅 Agenda\n\n- **18:00-20:30** AfterWork\n- **Journée** Un an\n\n"
        "### 🧭 Déplacements - 2 trajets\n\n- **08:53** 🚲 🏡 Rue A → 🏡 Rue AB · 1 km\n"
        "- **19:00** 🚲 Paris 18e → 🏡 Rue A\n"
    )
    ctx = {
        "date": "jeudi 10 décembre 2026",
        "prev": "",
        "home": "Rue A",
        "weekly": ["AfterWork"],
    }
    t = js.prompt_text(memo, ctx)
    assert t.startswith("Date : jeudi 10 décembre 2026\nTitre de la veille : -\n\n")
    assert "AfterWork (hebdo)" in t and "Un an (hebdo)" not in t
    assert "🏡 Chez moi → 🏡 Rue AB" in t and t.rstrip().endswith("→ 🏡 Chez moi")
    assert js.prompt_text(memo) == js.visible(memo)


def test_the_context_is_part_of_the_cache_key():
    ctx = {"date": "jeudi 10 décembre 2026", "prev": "", "home": "", "weekly": []}
    assert js.source_hash(MEMO, ctx=ctx) != js.source_hash(
        MEMO, ctx={**ctx, "prev": "Ski."}
    )


def test_the_day_before_title_gets_home_relabelled_too():
    ctx = {
        "date": "",
        "prev": "Entretien, puis soirée chez Rue A.",
        "home": "Rue A",
        "weekly": [],
    }
    assert "Titre de la veille : Entretien, puis soirée chez moi." in js.prompt_text(
        "### 📷 Photos - 1\n\n- 12:00\n", ctx
    )
