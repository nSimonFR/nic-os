// The ☰ button sends Escape (Steam's web browser layout): open or close the menu.
let panel, first, before;
function build() {
  panel = document.createElement("div"); panel.id = "deck-panel";
  const add = (tag, text, f, to = panel) => { const e = document.createElement(tag); e.textContent = text; if (f) e.onclick = f; to.append(e); return e; };
  add("strong", "Menu"); add("span", location.hostname);
  const i = add("input", ""); i.placeholder = "Search or enter an address";
  i.onkeydown = (e) => { if (e.key !== "Enter") return; const q = i.value.trim(); if (!q) return; location.href = /^(https?:\/\/)?[^\s.]+\.\S+$/i.test(q) ? (/^https?:/i.test(q) ? q : "https://" + q) : "https://www.google.com/search?q=" + encodeURIComponent(q); };
  const row = (...buttons) => { const to = add("div", ""); return buttons.map(([text, f]) => add("button", text, f, to))[0]; };
  const home = row(["Home", () => { if (HOME_URL) location.href = HOME_URL; else chrome.runtime.sendMessage("home"); }], ["ChatGPT", () => { location.href = "https://chatgpt.com/"; }]);
  row(["Back", () => history.back()], ["Forward", () => history.forward()]);
  if (PAD) row(["New tab", () => { close(); chrome.runtime.sendMessage({ open: HOME_URL }); }], ["Close tab", () => chrome.runtime.sendMessage("close")]);
  row(["Reload", () => location.reload()], ["Close menu", close]);
  if (PAD) for (const t of ["L1 / R1: change tab", "Y: open the link in a new tab", "Hold View: close the tab", "Left stick: scroll"]) add("span", t).style.margin = 0;
  document.documentElement.append(panel); return home;
}
function close() { panel.classList.remove("open"); before?.focus?.(); }
addEventListener("keydown", (e) => {
  if (e.key !== "Escape" || !e.isTrusted) return;
  if (!panel) first = build();
  e.preventDefault(); e.stopPropagation();
  if (panel.classList.contains("open")) return close();
  before = document.activeElement; panel.classList.add("open"); first.focus();
}, true);
// An app window has no tabs: open "new tab" links in place, so Back still works.
if (!PAD) addEventListener("click", (e) => {
  const a = e.composedPath().find((n) => n.tagName === "A" && n.href);
  if (a && a.target && a.target !== "_self" && /^https?:/.test(a.href)) a.target = "_self";
}, true);
// Controller mode: B on a tab's first page closes that tab and returns to the one before.
if (PAD) addEventListener("mouseup", (e) => { if (e.button === 3 && e.isTrusted && !navigation.canGoBack) chrome.runtime.sendMessage("back"); }, true);
let toast, hide;
if (PAD) chrome.runtime.onMessage.addListener((m) => {
  if (!m.tab) return;
  if (!toast) { toast = document.createElement("div"); toast.id = "deck-toast"; document.documentElement.append(toast); }
  toast.textContent = `${m.tab}   ${document.title}`; toast.className = "on";
  clearTimeout(hide); hide = setTimeout(() => { toast.className = ""; }, 1800);
});
