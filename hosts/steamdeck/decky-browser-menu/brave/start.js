const t = document.querySelector("time"), day = document.createElement("small"), clock = document.createTextNode("");
t.append(clock, day);
const tick = () => { const d = new Date(); clock.data = d.toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" }); day.textContent = d.toLocaleDateString("en-GB", { weekday: "long", day: "numeric", month: "long" }); };
tick(); setInterval(tick, 5000);
document.querySelector("form").onsubmit = (e) => {
  e.preventDefault();
  const q = document.querySelector("input").value.trim(); if (!q) return;
  location.href = /^(https?:\/\/)?[^\s.]+\.\S+$/i.test(q) ? (/^https?:/i.test(q) ? q : "https://" + q) : "https://www.google.com/search?q=" + encodeURIComponent(q);
};
for (const b of document.querySelectorAll("button")) b.onclick = () => { location.href = b.dataset.url; };
document.querySelector("button").focus();
if (PAD) document.getElementById("view").innerHTML = "<b>Hold View</b>Close tab";
