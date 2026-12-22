// Home: this account's own homepage (home.txt, written by launch.sh), or the tiles.
chrome.runtime.onMessage.addListener((m, s) => {
  if (m !== "home") return;
  const go = (url) => chrome.tabs.update(s.tab.id, { url });
  const tiles = chrome.runtime.getURL("start.html");
  fetch(chrome.runtime.getURL("home.txt")).then((r) => r.text()).then((u) => go(u.trim() || tiles), () => go(tiles));
});
