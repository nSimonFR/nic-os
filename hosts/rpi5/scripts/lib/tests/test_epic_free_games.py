from datetime import datetime

import pytest
from conftest import json_reply

from nicos_scripts.connectors import epic_free_games as epic

NOW = datetime.fromisoformat("2026-12-28T16:15:00Z")


def game(
    id="g", start="2026-12-28T16:00:00.000Z", end="2026-12-29T16:00:00.000Z", pct=0
):
    promo = {
        "startDate": start,
        "endDate": end,
        "discountSetting": {"discountPercentage": pct},
    }
    return {
        "id": id,
        "title": "Alien: Isolation",
        "offerType": "OTHERS",
        "productSlug": "alien-isolation/home",
        "catalogNs": {"mappings": []},
        "offerMappings": [],
        "keyImages": [{"type": "OfferImageWide", "url": "https://img"}],
        "promotions": {"promotionalOffers": [{"promotionalOffers": [promo]}]},
    }


def feed(*games):
    return json_reply({"data": {"Catalog": {"searchStore": {"elements": games}}}})


def test_each_giveaway_is_announced_once(opener, tmp_path):
    state = str(tmp_path / "sent.json")
    again = game(end="2026-12-30T16:00:00.000Z")
    fake = opener(
        [feed(game()), json_reply({}), feed(game()), feed(again), json_reply({})]
    )
    for _ in range(3):
        epic.run("T", "42", state, NOW, opener=fake)

    # feed, send / feed / feed, send: the same game with a new end date is a new giveaway
    assert [bool(r.data) for r in fake.requests] == [False, True, False, False, True]
    body = fake.body_of(1)
    assert body["text"] == (
        "🎮 Alien: Isolation\nFree on Epic until Tuesday 29 December at 17:00"
    )
    assert body["link_preview_options"]["url"] == "https://img"
    button = body["reply_markup"]["inline_keyboard"][0][0]
    assert button["url"] == "https://store.epicgames.com/p/alien-isolation"


def test_only_games_free_right_now():
    upcoming = game(start="2026-12-29T16:00:00.000Z", end="2026-12-30T16:00:00.000Z")
    no_promo = {**game(), "promotions": None}
    games = [game("yes"), upcoming, game(pct=50), no_promo]
    data = {"data": {"Catalog": {"searchStore": {"elements": games}}}}
    assert [g["id"] for g, _ in epic.current_games(data, NOW)] == ["yes"]


def test_store_url():
    mapped = {**game(), "catalogNs": {"mappings": [{"pageSlug": "alien-1a2b"}]}}
    assert epic.store_url(mapped).endswith("/p/alien-1a2b")
    assert epic.store_url({**game(), "offerType": "BUNDLE"}).endswith(
        "/bundles/alien-isolation"
    )
    assert epic.store_url({**game(), "productSlug": None}).endswith("/free-games")


def test_failures_are_loud_and_retried(opener, tmp_path):
    def refuse():
        raise OSError("telegram down")

    state = str(tmp_path / "sent.json")
    with pytest.raises(OSError):
        epic.run("T", "42", state, NOW, opener=opener([feed(game()), refuse]))
    fake = opener([feed(game()), json_reply({})])
    epic.run("T", "42", state, NOW, opener=fake)
    assert len(fake.requests) == 2
    with pytest.raises(ValueError):
        epic.run("T", "42", state, NOW, opener=opener([feed()]))
