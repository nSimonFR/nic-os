// One Telegram message per free game, with its picture: once when it appears, once more in its
// last 24 hours (a game first seen in its last 24 hours gets only that one).
import { readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';

import { config, CONFIG_DIR } from './common/config/index.ts';
import { generateCheckoutUrl } from './purchase.ts';

import type { OfferInfo } from './interfaces/types.ts';

const stateFile = path.join(CONFIG_DIR, 'sent-notices.json');

export const notifyFreeGames = async (offers: OfferInfo[], now = new Date()): Promise<void> => {
  const telegram = config.notifiers?.find((notifier) => notifier.type === 'telegram');
  if (!telegram) throw new Error('No Telegram notifier configured');
  const sent = JSON.parse(await readFile(stateFile, 'utf8').catch(() => '[]')) as string[];

  for (const offer of offers) {
    const end = offer.endDate ? new Date(offer.endDate) : undefined;
    const isLastDay = end !== undefined && end.getTime() - now.getTime() <= 24 * 60 * 60 * 1000;
    // The end date is in the key: the same game given away again later is announced again.
    const firstKey = `${offer.offerId} ${offer.endDate ?? ''}`;
    const key = isLastDay ? `${firstKey} last day` : firstKey;
    if (!sent.includes(key)) {
      const until = end?.toLocaleString('en-GB', {
        dateStyle: 'full',
        timeStyle: 'short',
        timeZone: 'Europe/Paris',
      });
      const title = `${sent.includes(firstKey) ? '⏰ Last chance:' : '🎮'} ${offer.productName}`;
      /* eslint-disable no-await-in-loop */
      const response = await fetch(`${telegram.apiUrl}/bot${telegram.token}/sendMessage`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({
          chat_id: telegram.chatId,
          text: `${title}\nFree on Epic${until ? ` until ${until}` : ''}`,
          link_preview_options: offer.imageUrl
            ? { url: offer.imageUrl, prefer_large_media: true, show_above_text: true }
            : { is_disabled: true },
          reply_markup: {
            inline_keyboard: [[{ text: 'Claim it', url: generateCheckoutUrl([offer]) }]],
          },
        }),
      });
      if (!response.ok) throw new Error(`Telegram refused: ${await response.text()}`);
      sent.push(key);
      await writeFile(stateFile, JSON.stringify(sent));
      /* eslint-enable no-await-in-loop */
    }
  }
};
