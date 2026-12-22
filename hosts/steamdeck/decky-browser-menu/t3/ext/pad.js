// Links from T3 open in a second window: B goes back, or returns to T3; the right stick scrolls.
let held = true; // B may still be down from the press before this page
setInterval(() => {
  if (!document.hasFocus()) return void (held = true);
  const pads = navigator.getGamepads().filter((p) => p?.connected && p.buttons.length >= 16);
  if (!pads.length) return;
  const b = pads.some((p) => p.buttons[1].pressed);
  if (b && !held) { if (history.length > 1) history.back(); else chrome.runtime.sendMessage("close"); }
  held = b;
  const y = pads.map((p) => p.axes[3] ?? 0).sort((a, c) => Math.abs(c) - Math.abs(a))[0];
  if (Math.abs(y) > 0.18) scrollBy(0, Math.sign(y) * Math.abs(y) ** 1.7 * 35);
}, 16);
