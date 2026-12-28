---
name: immich-random-album-photo
description: "Use when sending a random photo from a named Immich album."
version: 2.0.0
---

# Random Immich Album Photo

Use when Nico asks for a random photo from an Immich album, to send it in Telegram.

## Workflow

1. Find the album with Code Mode (`search` for `immich`): list albums and match the name
   case-insensitively, exact first, then substring. No unique match: ask which one. Do not guess.
2. Get its assets with the search-by-metadata tool and `albumIds: ["<id>"]` (**plural**:
   singular `albumId` is ignored and returns the whole library), `size: 1000`. Check
   `assets.count` equals the album's `assetCount`; if `assets.nextPage` is set, fetch the next pages too.
3. Pick an item with `type == "IMAGE"` at random (`secrets.choice`). No image: say so, no video.
4. Send the preview to the **current** chat (`$HERMES_SESSION_CHAT_ID`, never a hard-coded id;
   unset: stop and ask) with the Bot API: stream
   `http://immich.home.arpa:2283/api/assets/<id>/thumbnail?size=preview` into a multipart
   `sendPhoto` in memory. The image never goes to disk, and the bot token stays in
   `/run/agenix/telegram-bot-token`. Immich requests carry the placeholder `x-api-key: __immich_api_key__`
   (OneCLI swaps it). Check `result.chat.id` equals the chat id.
5. Without direct delivery, ask before using a temporary file, and delete it after delivery.

Never disclose keys, tokens or private paths.
