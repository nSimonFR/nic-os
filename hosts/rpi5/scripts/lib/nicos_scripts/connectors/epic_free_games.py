#!/usr/bin/env python3
"""epic-free-games: one Telegram message per Epic Games Store giveaway.

Env: TELEGRAM_CHAT_ID, STATE_DIRECTORY and CREDENTIALS_DIRECTORY (set by systemd).
A changed feed raises, so the unit fails and alerts.
"""

import os
import sys
from datetime import datetime, timezone
from zoneinfo import ZoneInfo

from ..httpjson import get_json, post_json
from ..logs import logger
from ..secrets import read_secret
from ..state import load_json, save_json

FEED = (
    "https://store-site-backend-static.ak.epicgames.com/freeGamesPromotions"
    "?locale=en-US&country=FR&allowCountries=FR"
)
log = logger("epic-free-games")


def current_games(feed, now):
    """(game, end) for each game that is free right now."""
    games = feed["data"]["Catalog"]["searchStore"]["elements"]
    if not games:
        raise ValueError("Epic's feed is empty")
    for game in games:
        for group in (game["promotions"] or {}).get("promotionalOffers", []):
            for promo in group["promotionalOffers"]:
                start = datetime.fromisoformat(promo["startDate"])
                end = datetime.fromisoformat(promo["endDate"])
                # The percentage is what is left to pay.
                free = promo["discountSetting"]["discountPercentage"] == 0
                if free and start <= now < end:
                    yield game, end


def store_url(game):
    pages = (game["catalogNs"]["mappings"] or []) + (game["offerMappings"] or [])
    slug = pages[0]["pageSlug"] if pages else game["productSlug"]
    if not slug:
        return "https://store.epicgames.com/free-games"
    kind = "bundles" if game["offerType"] == "BUNDLE" else "p"
    return f"https://store.epicgames.com/{kind}/{slug.removesuffix('/home')}"


def message(game, end):
    until = end.astimezone(ZoneInfo("Europe/Paris")).strftime("%A %-d %B at %H:%M")
    images = {i["type"]: i["url"] for i in game["keyImages"]}
    image = images.get("OfferImageWide")
    return {
        "text": f"🎮 {game['title']}\nFree on Epic until {until}",
        # A preview, not a photo: a broken picture can't block the message.
        "link_preview_options": {
            "url": image,
            "prefer_large_media": True,
            "show_above_text": True,
        }
        if image
        else {"is_disabled": True},
        "reply_markup": {
            "inline_keyboard": [[{"text": "Claim it", "url": store_url(game)}]]
        },
    }


def run(token, chat_id, state_file, now, opener=None):
    sent = load_json(state_file, [])
    for game, end in current_games(get_json(FEED, opener=opener), now):
        key = f"{game['id']} {end.isoformat()}"
        if key in sent:
            continue
        post_json(
            f"https://api.telegram.org/bot{token}/sendMessage",
            {"chat_id": chat_id, **message(game, end)},
            opener=opener,
        )
        sent.append(key)
        save_json(state_file, sent)
        log(f"announced {game['title']}")


def main():
    env = os.environ
    run(
        read_secret(f"{env['CREDENTIALS_DIRECTORY']}/telegram-token"),
        env["TELEGRAM_CHAT_ID"],
        f"{env['STATE_DIRECTORY']}/sent.json",
        datetime.now(timezone.utc),
    )


if __name__ == "__main__":
    sys.exit(main())
