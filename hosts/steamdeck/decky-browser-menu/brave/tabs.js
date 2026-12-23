chrome.runtime.onMessage.addListener((m, s) => {
  const id = s.tab.id, home = chrome.runtime.getURL("start.html");
  const send = (msg, to) => chrome.tabs.sendMessage(id, msg, to).catch(() => {});
  if (m === "home") chrome.tabs.update(id, { url: home });
  // Controller mode (pad.js, panel.js).
  if (m === "close") chrome.tabs.remove(id);
  if (m === "back") chrome.tabs.query({ windowId: s.tab.windowId }).then((t) => t.length > 1 && chrome.tabs.remove(id));
  if (m.open !== undefined) chrome.tabs.create({ url: m.open || home, openerTabId: id });
  if (m.scroll) send(m);
  if (m.rest) send(m, { frameId: 0 });
});
// Full screen hides the tab strip: the page says which tab it is.
async function announce(id) {
  const tab = await chrome.tabs.get(id), count = (await chrome.tabs.query({ windowId: tab.windowId })).length;
  if (count > 1) chrome.tabs.sendMessage(id, { tab: `${tab.index + 1} / ${count}` }, { frameId: 0 }).catch(() => {});
}
chrome.tabs.onActivated.addListener(({ tabId }) => announce(tabId));
chrome.tabs.onUpdated.addListener((id, change, tab) => { if (change.status === "complete" && tab.active) announce(id); });
