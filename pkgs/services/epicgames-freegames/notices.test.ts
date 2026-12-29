import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';

process.env.CONFIG_DIR = mkdtempSync(path.join(tmpdir(), 'notices-'));
writeFileSync(
  path.join(process.env.CONFIG_DIR, 'config.json'),
  JSON.stringify({
    accounts: [{ email: 'someone@example.com' }],
    notifiers: [{ type: 'telegram', token: `1:${'a'.repeat(35)}`, chatId: '42' }],
  }),
);
const { notifyFreeGames } = await import('./notices.ts');

let ok = true;
let texts: string[] = [];
globalThis.fetch = async (_url, init) => {
  texts.push(JSON.parse(init!.body as string).text);
  return new Response('', { status: ok ? 200 : 400 });
};
const run = async (offerId: string, now: string, endDate?: string) => {
  texts = [];
  await notifyFreeGames(
    [{ offerNamespace: 'ns', offerId, productName: 'Game', endDate }],
    new Date(now),
  );
  return texts.join();
};
const end = '2026-12-31T16:00:00.000Z';

test('announced once, reminded once on the last day, announced again if given again', async () => {
  assert.match(
    await run('week', '2026-12-25T11:30Z', end),
    /^🎮 Game\nFree .* 31 December.*17:00$/,
  );
  assert.equal(await run('week', '2026-12-26T11:30Z', end), '');
  assert.match(await run('week', '2026-12-31T11:30Z', end), /^⏰ Last chance: Game/);
  assert.equal(await run('week', '2026-12-31T12:30Z', end), '');
  assert.match(await run('week', '2027-06-04T10:30Z', '2027-06-10T15:00:00.000Z'), /^🎮/);
});

test('one message for a one-day offer or one without an end date', async () => {
  assert.match(await run('day', '2026-12-31T11:30Z', end), /^🎮/);
  assert.equal(await run('day', '2026-12-31T12:30Z', end), '');
  assert.equal(await run('open', '2026-12-01T11:30Z'), '🎮 Game\nFree on Epic');
  assert.equal(await run('open', '2027-12-01T11:30Z'), '');
});

test('a refused message is sent again on the next run', async () => {
  ok = false;
  await assert.rejects(run('refused', '2026-12-25T11:30Z', end), /Telegram refused/);
  ok = true;
  assert.match(await run('refused', '2026-12-26T11:30Z', end), /^🎮/);
});
