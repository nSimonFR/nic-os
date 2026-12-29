// One Telegram message per free game, with its picture, instead of upstream's daily link to
// everything still unclaimed. A game is announced once, then once more in its last 24 hours.
import { readFile, rename, writeFile } from 'node:fs/promises';
import path from 'node:path';

import { isAxiosError } from 'axios';

import axios from './axios-base.ts';
import { config, CONFIG_DIR } from './common/config/index.ts';
import logger from './common/logger.ts';
import { generateCheckoutUrl } from './purchase.ts';

import type { OfferInfo } from './interfaces/types.ts';

interface SentNotice {
  endDate?: string;
  reminded: boolean;
}

const stateFile = path.join(CONFIG_DIR, 'sent-notices.json');
const dayMs = 24 * 60 * 60 * 1000;

const readState = async (): Promise<Record<string, SentNotice>> => {
  try {
    return JSON.parse(await readFile(stateFile, 'utf8')) as Record<string, SentNotice>;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') return {};
    throw error;
  }
};

const writeState = async (state: Record<string, SentNotice>): Promise<void> => {
  await writeFile(`${stateFile}.tmp`, JSON.stringify(state, undefined, 2));
  await rename(`${stateFile}.tmp`, stateFile);
};

const telegram = async (method: string, body: object): Promise<void> => {
  const target = config.notifiers?.find((notifier) => notifier.type === 'telegram');
  if (!target) throw new Error('No Telegram notifier configured');
  try {
    await axios.post(`${target.apiUrl}/bot${target.token}/${method}`, {
      chat_id: target.chatId,
      ...body,
    });
  } catch (error) {
    // The axios error holds the bot token in its URL: keep only Telegram's own words.
    const reason = isAxiosError(error)
      ? ((error.response?.data as { description?: string } | undefined)?.description ?? error.code)
      : 'unknown error';
    throw new Error(`Telegram ${method} failed: ${reason ?? 'unknown error'}`);
  }
};

const send = async (offer: OfferInfo, isReminder: boolean): Promise<void> => {
  const until = offer.endDate
    ? new Date(offer.endDate).toLocaleString('en-GB', {
        weekday: 'long',
        day: 'numeric',
        month: 'long',
        hour: '2-digit',
        minute: '2-digit',
        timeZone: 'Europe/Paris',
      })
    : undefined;
  const text = [
    isReminder ? `⏰ Last chance: ${offer.productName}` : `🎮 ${offer.productName}`,
    until ? `Free on Epic until ${until}` : 'Free on Epic',
  ].join('\n');
  const button = {
    reply_markup: {
      inline_keyboard: [[{ text: 'Claim it', url: generateCheckoutUrl([offer]) }]],
    },
  };
  if (offer.imageUrl) {
    try {
      await telegram('sendPhoto', {
        photo: `${offer.imageUrl}?w=1280&resize=1`,
        caption: text,
        ...button,
      });
      return;
    } catch (error) {
      logger.warn({ reason: (error as Error).message }, 'Picture refused, sending text only');
    }
  }
  await telegram('sendMessage', { text, ...button });
};

export const notifyFreeGames = async (offers: OfferInfo[], now = new Date()): Promise<void> => {
  const state = await readState();
  for (const offer of offers) {
    const key = `${offer.offerNamespace}:${offer.offerId}`;
    const sent = state[key];
    // A game given away again after an earlier offer ended counts as new.
    const isNew = !sent || (sent.endDate !== undefined && new Date(sent.endDate) <= now);
    const isLastDay =
      offer.endDate !== undefined && new Date(offer.endDate).getTime() - now.getTime() <= dayMs;
    if (isNew || (isLastDay && !sent.reminded)) {
      /* eslint-disable no-await-in-loop */
      await send(offer, !isNew);
      // Announced on its last day: that message is the reminder too.
      state[key] = { endDate: offer.endDate, reminded: isLastDay };
      await writeState(state);
      /* eslint-enable no-await-in-loop */
      logger.info({ game: offer.productName, reminder: !isNew }, 'Sent free game notice');
    }
  }
};
