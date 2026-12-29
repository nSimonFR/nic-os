// One Telegram message per free game, with its picture: once when it appears, once more in its
// last 24 hours (a game first seen in its last 24 hours gets only that one).
//
// Loaded with `node --import`, so upstream needs no patch: it takes over the list of unclaimed
// games and hands upstream an empty one, which then sends nothing itself.
import { readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';

import { config, CONFIG_DIR } from './common/config/index.ts';
import { FREE_GAMES_PROMOTIONS_ENDPOINT } from './common/constants.ts';
import PuppetFreeGames from './puppet/free-games.ts';
import { generateCheckoutUrl } from './purchase.ts';

import type { PromotionsQueryResponse } from './interfaces/promotions-response.ts';
import type { OfferInfo } from './interfaces/types.ts';

const stateFile = path.join(CONFIG_DIR, 'sent-notices.json');

const notify = async (offers: OfferInfo[]): Promise<void> => {
  const telegram = config.notifiers?.find((notifier) => notifier.type === 'telegram');
  if (!telegram) throw new Error('No Telegram notifier configured');
  const sent = JSON.parse(await readFile(stateFile, 'utf8').catch(() => '[]')) as string[];
  const response = await fetch(`${FREE_GAMES_PROMOTIONS_ENDPOINT}?country=US`);
  const feed = (await response.json()) as PromotionsQueryResponse;
  const now = Date.now();

  for (const offer of offers) {
    // By title: the feed's ids can be placeholders. No match means no picture and no end date.
    const game = feed.data.Catalog.searchStore.elements.find((g) => g.title === offer.productName);
    const image = game?.keyImages.find((i) => i.type === 'OfferImageWide')?.url;
    const promotion = game?.promotions?.promotionalOffers
      .flatMap((group) => group.promotionalOffers)
      .find((p) => p.discountSetting.discountPercentage === 0 && +new Date(p.endDate) > now);
    const end = promotion && new Date(promotion.endDate);
    // The end date is in the key: the same game given away again later is announced again.
    const firstKey = `${offer.offerId} ${end?.toISOString() ?? ''}`;
    const isLastDay = end && +end - now <= 24 * 60 * 60 * 1000;
    const key = isLastDay ? `${firstKey} last day` : firstKey;
    if (sent.includes(key)) continue;

    const until = end?.toLocaleString('en-GB', {
      dateStyle: 'full',
      timeStyle: 'short',
      timeZone: 'Europe/Paris',
    });
    const title = `${sent.includes(firstKey) ? '⏰ Last chance:' : '🎮'} ${offer.productName}`;
    const reply = await fetch(`${telegram.apiUrl}/bot${telegram.token}/sendMessage`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        chat_id: telegram.chatId,
        text: `${title}\nFree on Epic${until ? ` until ${until}` : ''}`,
        link_preview_options: image
          ? { url: image, prefer_large_media: true, show_above_text: true }
          : { is_disabled: true },
        reply_markup: {
          inline_keyboard: [[{ text: 'Claim it', url: generateCheckoutUrl([offer]) }]],
        },
      }),
    });
    if (!reply.ok) throw new Error(`Telegram refused: ${await reply.text()}`);
    sent.push(key);
    await writeFile(stateFile, JSON.stringify(sent));
  }
};

const listUnclaimed = PuppetFreeGames.prototype.getAllFreeGames;
PuppetFreeGames.prototype.getAllFreeGames = async function getAllFreeGames() {
  await notify(await listUnclaimed.call(this));
  return [];
};
