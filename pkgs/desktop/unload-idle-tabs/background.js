const IDLE_MS = @IDLE_MINUTES@ * 60_000;

browser.alarms.create("unload", { periodInMinutes: 1 });
browser.alarms.onAlarm.addListener(async () => {
  // A match pattern without a port matches every port, so every app.
  const tabs = await browser.tabs.query({
    url: "*://@HOST@/*",
    active: false,
    audible: false,
    discarded: false,
  });
  const idle = tabs.filter((t) => Date.now() - t.lastAccessed > IDLE_MS);
  // Zen skips a tab whose page asks before closing (beforeunload).
  await browser.tabs.discard(idle.map((t) => t.id));
});
