// The View button sends Escape (Steam's web browser layout): open or close the menu.
let panel, first, before;
function build() {
  panel = document.createElement("div"); panel.id = "deck-panel";
  const add = (tag, text, f, to = panel) => { const e = document.createElement(tag); e.textContent = text; if (f) e.onclick = f; to.append(e); return e; };
  add("strong", "Menu"); add("span", location.hostname);
  const i = add("input", ""); i.placeholder = "Search or enter an address";
  i.onkeydown = (e) => { if (e.key !== "Enter") return; const q = i.value.trim(); if (!q) return; location.href = /^(https?:\/\/)?[^\s.]+\.\S+$/i.test(q) ? (/^https?:/i.test(q) ? q : "https://" + q) : "https://www.google.com/search?q=" + encodeURIComponent(q); };
  const home = add("button", "Home", () => { if (HOME_URL) location.href = HOME_URL; else chrome.runtime.sendMessage("home"); });
  add("button", "ChatGPT", () => { location.href = "https://chatgpt.com/"; });
  const row = add("div", ""); add("button", "Back", () => history.back(), row); add("button", "Forward", () => history.forward(), row);
  add("button", "Reload", () => location.reload()); add("button", "Close menu", close);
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
// Full screen has no tabs: open "new tab" links in place, so Back still works.
addEventListener("click", (e) => {
  const a = e.composedPath().find((n) => n.tagName === "A" && n.href);
  if (a && a.target && a.target !== "_self" && /^https?:/.test(a.href)) a.target = "_self";
}, true);
