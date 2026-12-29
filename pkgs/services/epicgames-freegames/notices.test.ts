import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { after, test } from 'node:test';

import type { AddressInfo } from 'node:net';

const calls: { method: string; body: Record<string, any> }[] = [];
const refused = new Set<string>();
const server = createServer((req, res) => {
  let raw = '';
  req.on('data', (chunk) => (raw += chunk));
  req.on('end', () => {
    const method = req.url!.split('/').pop()!;
    calls.push({ method, body: JSON.parse(raw) });
    res.writeHead(refused.has(method) ? 400 : 200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ description: 'refused by test' }));
  });
});
await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
after(() => {
  server.close();
  server.closeAllConnections();
});

const token = `1:${'a'.repeat(35)}`;
process.env.CONFIG_DIR = mkdtempSync(path.join(tmpdir(), 'notices-'));
writeFileSync(
  path.join(process.env.CONFIG_DIR, 'config.json'),
  JSON.stringify({
    accounts: [{ email: 'someone@example.com' }],
    notifiers: [
      {
        type: 'telegram',
        token,
        chatId: '42',
        apiUrl: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
      },
    ],
  }),
);
const { notifyFreeGames } = await import('./notices.ts');

const run = async (offer: object, now: string) => {
  calls.length = 0;
  await notifyFreeGames(
    [{ offerNamespace: 'ns', offerId: 'id', productName: 'Some Game', ...offer }],
    new Date(now),
  );
  return calls.map((call) => call.method);
};
const endDate = '2026-12-31T16:00:00.000Z';
const imageUrl = 'https://example.com/game.jpg';

test('a week-long offer: announced once, reminded once on its last day', async () => {
  const offer = { offerId: 'week', endDate, imageUrl };
  assert.deepEqual(await run(offer, '2026-12-25T11:30:00Z'), ['sendPhoto']);
  assert.equal(calls[0]!.body.photo, `${imageUrl}?w=1280&resize=1`);
  assert.match(calls[0]!.body.caption, /^🎮 Some Game\nFree on Epic until Thursday.*17:00$/);
  assert.match(calls[0]!.body.reply_markup.inline_keyboard[0][0].url, /1-ns-week/);
  assert.deepEqual(await run(offer, '2026-12-26T11:30:00Z'), []);
  assert.deepEqual(await run(offer, '2026-12-31T11:30:00Z'), ['sendPhoto']);
  assert.match(calls[0]!.body.caption, /^⏰ Last chance/);
  assert.deepEqual(await run(offer, '2026-12-31T12:30:00Z'), []);
});

test('a one-day offer is announced without a second reminder', async () => {
  const offer = { offerId: 'day', endDate, imageUrl };
  assert.deepEqual(await run(offer, '2026-12-31T11:30:00Z'), ['sendPhoto']);
  assert.deepEqual(await run(offer, '2026-12-31T12:30:00Z'), []);
});

test('a game given away again later is new', async () => {
  const later = { offerId: 'day', endDate: '2027-06-10T15:00:00.000Z' };
  assert.deepEqual(await run(later, '2027-06-04T10:30:00Z'), ['sendMessage']);
  assert.match(calls[0]!.body.text, /^🎮/);
});

test('an offer without an end date is announced once', async () => {
  assert.deepEqual(await run({ offerId: 'open' }, '2026-12-01T11:30:00Z'), ['sendMessage']);
  assert.deepEqual(await run({ offerId: 'open' }, '2027-12-01T11:30:00Z'), []);
});

test('a refused picture falls back to text; a failed send is retried and hides the token', async () => {
  const offer = { offerId: 'refused', endDate, imageUrl };
  refused.add('sendPhoto').add('sendMessage');
  await assert.rejects(run(offer, '2026-12-25T11:30:00Z'), (error: Error) => {
    assert.match(error.message, /refused by test/);
    assert.ok(!`${error.stack}${JSON.stringify(error)}`.includes(token));
    return true;
  });
  refused.delete('sendMessage');
  assert.deepEqual(await run(offer, '2026-12-26T11:30:00Z'), ['sendPhoto', 'sendMessage']);
});
