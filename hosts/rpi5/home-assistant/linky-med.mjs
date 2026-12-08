// Daily Linky import: MyElectricalData v2 load curve -> HA long-term statistics `linky:<prm>`
// (+ `_cost`), in ha-linky's format, so the Energy dashboard history continues unchanged.
//
// ONE gateway request per run (Basic auth on the data call, no token call, no retry): the last
// WINDOW_DAYS of the 15-min curve. Re-importing those days is idempotent. conso.boris.sh banned
// this IP for bulk fetching (2026-12-05); never loop or retry here.
//
// Env: MED_CLIENT_ID, MED_CLIENT_SECRET, LINKY_PRM, HA_TOKEN, KWH_PRICE. `--dry-run` writes nothing.
const env = (k) => {
  const v = process.env[k];
  if (!v) throw new Error(`missing ${k}`);
  return v.trim();
};
const DRY = process.argv.includes('--dry-run');
const WINDOW_DAYS = 10;
const API = process.env.MED_API_URL ?? 'https://www.v2.myelectricaldata.fr/api'; // override: tests only
const PRM = env('LINKY_PRM');
const PRICE = Number(env('KWH_PRICE'));
const SID = `linky:${PRM}`;
const SID_COST = `${SID}_cost`;

const pad = (n) => String(n).padStart(2, '0');
const dayKey = (d) => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
const round2 = (x) => Math.round(100 * x) / 100;
const today = new Date();
const start = new Date(today);
start.setDate(start.getDate() - WINDOW_DAYS);

// ---- the one gateway call ---------------------------------------------------------------
const url = `${API}/enedis/consumption/detail/${PRM}?start=${dayKey(start)}&end=${dayKey(today)}`;
const auth = Buffer.from(`${env('MED_CLIENT_ID')}:${env('MED_CLIENT_SECRET')}`).toString('base64');
const r = await fetch(url, { headers: { Authorization: `Basic ${auth}`, 'User-Agent': 'nic-os-linky-med' } });
const body = await r.text();
if (!r.ok) throw new Error(`gateway HTTP ${r.status}: ${body.slice(0, 300)}`);
const res = JSON.parse(body);
if (!res.success && !res.data) throw new Error(`gateway refused: ${JSON.stringify(res.error)}`);
if (res.error) console.log(`gateway warning: ${JSON.stringify(res.error)}`);
const points = (res.data?.grandeur ?? []).flatMap((g) => g.points ?? []);
console.log(`${points.length} curve points for ${dayKey(start)}..${dayKey(today)} (end excluded)`);

// ---- hourly rows, as ha-linky writes them -----------------------------------------------
// MED shifts curve points to the interval START (conso.boris.sh used the end).
// energy = mean W over the hour (= Wh), cost = mean of round(price*W)/1000; both 2 decimals.
const byHour = new Map();
for (const p of points) {
  const ms = new Date(String(p.d).replace(' ', 'T')).getTime();
  if (!Number.isFinite(ms)) continue;
  const ts = Math.floor(ms / 3600000) * 3600;
  const w = Number(p.v ?? 0);
  const e = byHour.get(ts) ?? { w: [], c: [] };
  e.w.push(w);
  e.c.push(Math.round(PRICE * w) / 1000);
  byHour.set(ts, e);
}
const mean = (a) => a.reduce((s, x) => s + x, 0) / a.length;
// Only whole hours (4 quarter-hours, or 2 half-hours on 30-min meters); a partial last hour waits.
const hours = [...byHour.entries()]
  .filter(([, e]) => e.w.length >= 2)
  .sort((a, b) => a[0] - b[0])
  .map(([ts, e]) => ({ ts, e: round2(mean(e.w)), c: round2(mean(e.c)) }));
if (!hours.length) {
  console.log('no complete hour returned: nothing to do');
  process.exit(0);
}

// ---- HA websocket ------------------------------------------------------------------------
const ws = new WebSocket('ws://127.0.0.1:8123/api/websocket');
let seq = 0;
const pending = new Map();
await new Promise((ok, ko) => {
  ws.onerror = () => ko(new Error('HA websocket error'));
  ws.onmessage = (m) => {
    const d = JSON.parse(m.data);
    if (d.type === 'auth_required') ws.send(JSON.stringify({ type: 'auth', access_token: env('HA_TOKEN') }));
    else if (d.type === 'auth_ok') ok();
    else if (d.type === 'auth_invalid') ko(new Error('HA auth_invalid'));
    else pending.get(d.id)?.(d);
  };
});
const call = (msg) =>
  new Promise((ok, ko) => {
    const id = ++seq;
    pending.set(id, (d) => (d.success ? ok(d.result) : ko(new Error(JSON.stringify(d.error)))));
    ws.send(JSON.stringify({ id, ...msg }));
  });

// Stored rows from one hour before the window to now (sums are cumulative).
const from = hours[0].ts - 3600;
const stored = await call({
  type: 'recorder/statistics_during_period',
  start_time: new Date(from * 1000).toISOString(),
  statistic_ids: [SID, SID_COST],
  period: 'hour',
  types: ['state', 'sum'],
});
const toMap = (rows = []) => new Map(rows.map((x) => [Math.round(x.start / 1000), x]));
const old = { [SID]: toMap(stored[SID]), [SID_COST]: toMap(stored[SID_COST]) };

function rebuild(sid, field) {
  const fresh = new Map(hours.map((h) => [h.ts, h[field]]));
  const all = [...new Set([...fresh.keys(), ...[...old[sid].keys()].filter((t) => t >= hours[0].ts)])].sort(
    (a, b) => a - b,
  );
  return { fresh, all };
}

const out = {};
for (const [sid, field, isCost] of [
  [SID, 'e', false],
  [SID_COST, 'c', true],
]) {
  const prev = old[sid].get(from);
  if (!prev) {
    // The hour before the window is missing: refuse rather than restart the cumulative sum at 0.
    throw new Error(`${sid}: no stored row at ${new Date(from * 1000).toISOString()}; widen the window by hand`);
  }
  const { fresh, all } = rebuild(sid, field);
  let sum = prev.sum;
  let changed = 0;
  const rows = [];
  for (const ts of all) {
    const state = fresh.has(ts) ? fresh.get(ts) : old[sid].get(ts).state;
    const was = old[sid].get(ts);
    if (!was || Math.abs(was.state - state) > 0.005) changed++;
    sum += state;
    rows.push({ start: new Date(ts * 1000).toISOString(), state, sum: Math.round(sum * 1000) / 1000 });
  }
  out[sid] = { rows, changed, isCost };
  console.log(`${sid}: ${rows.length} rows from ${rows[0].start}, ${changed} new or changed`);
}

if (DRY) {
  console.log('dry run: nothing written');
} else {
  for (const [sid, { rows, changed, isCost }] of Object.entries(out)) {
    if (!changed) continue;
    await call({
      type: 'recorder/import_statistics',
      metadata: {
        has_mean: false,
        mean_type: 0,
        has_sum: true,
        name: isCost ? 'Linky consumption (costs)' : 'Linky consumption',
        source: 'linky',
        statistic_id: sid,
        unit_of_measurement: isCost ? '€' : 'Wh',
        unit_class: isCost ? null : 'energy',
      },
      stats: rows,
    });
    console.log(`${sid}: imported`);
  }
}
ws.close();
