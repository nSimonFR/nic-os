#!/usr/bin/env bash
# The daily GitHub digest. Self-sending, so stdout is dropped; the file keeps its first
# name because the job in cron/jobs.json is bound to it.
export TELEGRAM_CHAT_ID=@chatId@
export TELEGRAM_SEND=@tgSend@
exec @bin@/hermes-github-digest >/dev/null
