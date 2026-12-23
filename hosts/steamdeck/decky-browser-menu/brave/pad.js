// Controller mode: the left stick scrolls smoothly. Only the top page reads the stick; when an
// embedded page has the focus, tabs.js hands it the distance, and it returns what it can't scroll.
const canMove = (e, dy) => dy < 0 ? e.scrollTop > 0 : e.scrollTop + e.clientHeight < e.scrollHeight - 1;
function scroller(from, dy) {
  for (let e = from; e; e = e.assignedSlot ?? e.parentElement ?? e.getRootNode().host)
    if (e !== document.body && e !== document.documentElement && canMove(e, dy) && /auto|scroll/.test(getComputedStyle(e).overflowY)) return e;
}
function scrollPage(dy) {
  // The focused element's list first, then what fills the screen (chats scroll an inner box).
  const e = scroller(document.activeElement, dy) ?? scroller(document.elementFromPoint(innerWidth / 2, innerHeight / 2), dy) ?? document.scrollingElement;
  if (!e || !canMove(e, dy)) return false;
  e.scrollBy({ top: dy, behavior: "instant" });
  return true;
}
if (PAD && window === top) {
  let last = 0;
  const tick = (now) => {
    requestAnimationFrame(tick);
    const dt = Math.min(now - last, 50); last = now;
    if (!document.hasFocus()) return;
    const y = navigator.getGamepads().reduce((m, p) => (p?.connected && Math.abs(p.axes[1]) > Math.abs(m) ? p.axes[1] : m), 0);
    if (Math.abs(y) < 0.15) return;
    const dy = Math.sign(y) * ((Math.abs(y) - 0.15) / 0.85) ** 1.7 * 2.2 * dt;
    if (/^I?FRAME$/.test(document.activeElement?.tagName)) chrome.runtime.sendMessage({ scroll: dy }); else scrollPage(dy);
  };
  requestAnimationFrame(tick);
}
if (PAD) chrome.runtime.onMessage.addListener((m) => {
  if (m.scroll && window !== top && document.hasFocus() && !/^I?FRAME$/.test(document.activeElement?.tagName) && !scrollPage(m.scroll)) chrome.runtime.sendMessage({ rest: m.scroll });
  if (m.rest && window === top) scrollPage(m.rest);
});
