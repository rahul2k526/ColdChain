"use strict";
/* Live map with time replay. Data: /map/data (only the trips the logged-in user may see).
   A marker is one trip (shipment leg). Its position is estimated between the two stops. */
(() => {
  const $ = id => document.getElementById(id);
  const stage = $("stage"), map = $("map"), strip = $("strip"), slider = $("time"), tip = $("tip");
  const COLOR = { good: "#34d399", warn: "#fbbf24", bad: "#f87171", none: "#8494ab" };
  const LABEL = { good: "In range", warn: "Near the limit, or one odd reading", bad: "Confirmed excursion", none: "No reading" };
  const RANK = { bad: 0, warn: 1, good: 2, none: 3 };
  const DAY = 86400, IST = 19800;

  // Hand-simplified outline of India, [lon, lat]
  const INDIA = [[68.2,23.7],[68.6,23.2],[69.2,22.85],[70.2,22.95],[70.4,22.6],[69.1,22.4],[69,22.2],[69.6,21.64],[70.35,20.9],[71,20.72],
    [71.6,20.95],[72.15,21.3],[72.3,21.9],[72.5,22.25],[72.65,21.7],[72.65,21.1],[72.85,20.6],[72.7,20],[72.75,19.3],[72.82,18.93],[73,18.1],
    [73.25,17.2],[73.45,16.2],[73.8,15.4],[74.1,14.85],[74.4,14.2],[74.7,13.3],[74.85,12.8],[75.3,11.95],[75.75,11.25],[76,10.5],[76.22,9.9],
    [76.5,8.95],[76.95,8.4],[77.55,8.08],[78.1,8.45],[78.2,8.95],[78.95,9.25],[79.3,9.2],[79,9.65],[79.3,10.28],[79.85,10.3],[79.85,11.2],
    [79.8,11.95],[80.27,12.9],[80.33,13.4],[80.1,14],[80.15,15.1],[80.35,15.8],[80.9,15.75],[81.25,16.3],[82.2,16.6],[82.3,17],[83.3,17.65],
    [84.1,18.3],[85.1,19.3],[86,19.8],[86.5,20.2],[86.75,20.65],[87,21.35],[87.7,21.65],[88.1,21.75],[88.9,21.65],[89.05,21.7],[89,22.3],
    [88.9,23],[88.7,23.3],[88.75,24],[88.15,24.45],[88.1,24.8],[88.45,25.2],[88.95,25.2],[88.5,25.6],[88.15,25.85],[88.45,26.35],[88.75,26.3],
    [89,26.15],[89.7,26.15],[89.85,25.95],[89.85,25.3],[90.5,25.17],[92,25.15],[92.45,24.95],[92.2,24.5],[91.9,24.2],[91.6,24.1],[91.2,23.75],
    [91.3,23.2],[91.6,22.98],[91.85,23.4],[92.15,23.7],[92.3,23.4],[92.4,22.6],[92.6,21.98],[93,22],[93.2,22.3],[93.15,23.05],[93.4,23.9],
    [94.15,23.85],[94.6,24.7],[94.7,25.4],[95.15,26.05],[95.2,26.7],[96.2,27.25],[97,27.1],[97.35,27.9],[97,28.3],[96.5,28.5],[96.2,29.2],
    [95.3,29.05],[94.6,29.3],[94,29.05],[93.2,28.65],[92.5,27.9],[91.65,27.75],[92.1,26.9],[90.4,26.87],[89.1,26.8],[88.9,27.3],[88.75,28.05],
    [88.15,27.95],[88,27.2],[88.05,26.45],[87.2,26.4],[86,26.6],[84.7,27],[84.1,27.5],[83.3,27.35],[82.7,27.5],[81.9,27.9],[81.1,28.35],
    [80.5,28.65],[80.1,28.85],[80.4,29.75],[81,30.2],[80.2,30.6],[79.3,31],[78.75,31.35],[78.5,32.2],[79.2,32.5],[79.1,33.2],[79.6,34.2],
    [80.25,35.4],[79.6,35.9],[78.2,35.6],[77.8,35.5],[76.8,36.1],[76,36.6],[75.3,37],[74.6,37],[73.7,36.9],[72.6,36.3],[73,35.8],[73.9,35.2],
    [73.5,34.6],[73.6,33.9],[73.7,33.1],[74.1,32.9],[74.6,32.75],[75.3,32.35],[74.6,31.9],[74.55,31],[73.9,30.4],[73.4,29.95],[72.9,29],
    [72,28.2],[70.7,27.8],[69.55,27],[70.15,26.5],[70.1,25.7],[70.65,25.3],[71.05,24.6],[70.6,24.25],[69.7,24.2],[68.75,24.3]];

  let places = {}, trips = [], t0 = 0, t1 = 1, now = 0, playing = false, last = 0, lastList = 0;
  let selected = null, hover = null, view = null, ctx, shown = [];

  // ---------------------------------------------------------------- helpers
  const el = (tag, text, cls) => { const e = document.createElement(tag); if (text != null) e.textContent = text; if (cls) e.className = cls; return e; };
  const fmt = (s, opt) => new Intl.DateTimeFormat("en-GB", { timeZone: "Asia/Kolkata", ...opt }).format(new Date(s * 1000));
  const when = s => fmt(s, { day: "2-digit", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit" });
  const setup = c => {                                            // crisp canvas at any screen density
    const r = c.getBoundingClientRect(), d = window.devicePixelRatio || 1;
    c.width = Math.round(r.width * d); c.height = Math.round(r.height * d);
    const x = c.getContext("2d"); x.setTransform(d, 0, 0, d, 0, 0);
    return { x, w: r.width, h: r.height };
  };

  // ---------------------------------------------------------------- trip logic
  function prepare(t) {
    t.from = places[t.a]; t.to = places[t.b];
    t.open = t.arr == null;                                       // arrival not recorded: use the planned time
    t.end = t.arr ?? (t.plan > t.dep ? t.plan : t.dep + 11 * 3600);
    t.minutes = t.minutes || []; t.temps = t.temps || [];
    const near = (t.hi - t.lo) * 0.1;
    t.state = t.temps.map((v, i) => {
      if (t.excursions.some(e => t.minutes[i] >= e.from && t.minutes[i] < e.to)) return "bad";
      return v < t.lo + near || v > t.hi - near ? "warn" : "good";
    });
    t.firstBad = t.state.indexOf("bad");
    return t;
  }
  function reading(t, at) {                                       // last reading at or before this moment (max 45 min old)
    const m = (at - t.dep) / 60; let lo = 0, hi = t.minutes.length - 1, i = -1;
    while (lo <= hi) { const k = (lo + hi) >> 1; if (t.minutes[k] <= m) { i = k; lo = k + 1; } else hi = k - 1; }
    if (i < 0) i = t.minutes.length && t.minutes[0] - m <= 15 ? 0 : -1;
    return i >= 0 && m - t.minutes[i] <= 45 ? i : -1;
  }
  const stateAt = (t, at) => { const i = reading(t, at); return i < 0 ? "none" : t.state[i]; };
  const moving = at => trips.filter(t => t.dep <= at && at <= t.end);
  const waiting = at => trips.filter(t => t.open && at > t.end);  // should have arrived, nobody recorded it

  // ---------------------------------------------------------------- drawing the map
  function layout() {
    const s = setup(map); ctx = s.x;
    const side = s.w > 760 ? 336 : 0, pad = 24, W = s.w - side - pad * 2, H = s.h - pad * 2, k = Math.cos(22.5 * Math.PI / 180);
    const scale = Math.min(W / (29.2 * k), H / 29);
    const ox = pad + (W - 29.2 * k * scale) / 2, oy = pad + (H - 29 * scale) / 2;
    view = { w: s.w, h: s.h, scale, xy: (lon, lat) => [ox + (lon - 68.2) * k * scale, oy + (37 - lat) * scale] };
  }
  function path(t) {                                              // gently curved route so return trips do not overlap
    const [x1, y1] = view.xy(t.from.lon, t.from.lat), [x2, y2] = view.xy(t.to.lon, t.to.lat);
    return [x1, y1, (x1 + x2) / 2 + (y2 - y1) * 0.12, (y1 + y2) / 2 - (x2 - x1) * 0.12, x2, y2];
  }
  function position(t, at) {
    const [x1, y1, cx, cy, x2, y2] = path(t), p = Math.min(1, Math.max(0, (at - t.dep) / (t.end - t.dep || 1))), q = 1 - p;
    return [q * q * x1 + 2 * q * p * cx + p * p * x2, q * q * y1 + 2 * q * p * cy + p * p * y2];
  }
  function draw() {
    if (!view) return;
    const x = ctx; x.clearRect(0, 0, view.w, view.h);
    x.beginPath(); INDIA.forEach((p, i) => { const [a, b] = view.xy(...p); i ? x.lineTo(a, b) : x.moveTo(a, b); }); x.closePath();
    x.fillStyle = "#13203a"; x.fill(); x.strokeStyle = "#35507d"; x.lineWidth = 1.2; x.lineJoin = "round"; x.stroke();

    const act = moving(now), wait = waiting(now);
    const route = (t, color, width) => { const p = path(t); x.beginPath(); x.moveTo(p[0], p[1]); x.quadraticCurveTo(p[2], p[3], p[4], p[5]); x.strokeStyle = color; x.lineWidth = width; x.stroke(); };
    act.forEach(t => route(t, "rgba(125,160,215,.28)", 1));
    if (selected) route(selected, "#93b4e8", 2);

    x.font = "11px 'Segoe UI', Arial, sans-serif"; x.textBaseline = "middle";
    const boxes = Object.values(places).map(p => { const [a, b] = view.xy(p.lon, p.lat); return [a - 4, b, 8]; });   // keep labels off the dots
    Object.values(places).forEach(p => {
      const [a, b] = view.xy(p.lon, p.lat), plant = p.type === "manufacturing_plant";
      x.fillStyle = plant ? "#a5c4ff" : "#6f86ab";
      if (plant) x.fillRect(a - 3.5, b - 3.5, 7, 7); else { x.beginPath(); x.arc(a, b, 3, 0, 7); x.fill(); }
      const w = x.measureText(p.city).width, spot = [[a + 7, b], [a - 7 - w, b], [a - w / 2, b + 12], [a - w / 2, b - 12]]
        .find(([l, m]) => !boxes.some(o => l < o[0] + o[2] && l + w > o[0] && Math.abs(m - o[1]) < 11));
      if (spot) { boxes.push([spot[0], spot[1], w]); x.fillStyle = "#93a5c1"; x.fillText(p.city, spot[0], spot[1]); }
    });

    shown = [...wait.map(t => ({ t, s: "none" })), ...act.map(t => ({ t, s: stateAt(t, now) }))]
      .sort((m, n) => RANK[n.s] - RANK[m.s]);                     // problems are drawn on top
    const slots = {};
    shown.forEach(m => {
      [m.x, m.y] = position(m.t, now);
      if (now > m.t.end) { const n = slots[m.t.b] = (slots[m.t.b] || 0) + 1; m.y -= 9 * n; }   // stack overdue ones above the stop
      if (m.s === "bad") { x.beginPath(); x.arc(m.x, m.y, 12, 0, 7); x.fillStyle = "rgba(248,113,113,.28)"; x.fill(); }
      x.beginPath(); x.arc(m.x, m.y, m.s === "bad" ? 7 : 5.5, 0, 7); x.fillStyle = COLOR[m.s]; x.fill();
      x.lineWidth = 1.5; x.strokeStyle = "#0b1220"; x.stroke();
      if (m.t === selected || m.t === hover) { x.beginPath(); x.arc(m.x, m.y, 11, 0, 7); x.strokeStyle = "#fff"; x.lineWidth = 2; x.stroke(); }
    });
    return { act, wait };
  }

  // ---------------------------------------------------------------- text around the map
  function refresh(force) {
    const r = draw(); if (!r) return;
    $("clock").textContent = when(now);
    const bad = shown.filter(m => m.s === "bad").length;
    $("summary").textContent = `${r.act.length} on the road` + (bad ? ` · ${bad} too warm or too cold` : "") + (r.wait.length ? ` · ${r.wait.length} arrival not recorded` : "");
    slider.value = Math.round(now); slider.setAttribute("aria-valuetext", when(now));
    if (selected) chart();
    const ms = performance.now();
    if (force || ms - lastList > 300) { lastList = ms; list(); }
  }
  function list() {
    const items = [...shown].reverse(), ul = $("list");
    const focusId = ul.contains(document.activeElement) ? document.activeElement.dataset.id : null;
    ul.replaceChildren(...items.slice(0, 30).map(({ t, s }) => {
      const li = el("li"), b = el("button", null, "trip"), i = reading(t, now); b.type = "button"; b.dataset.id = t.id;
      b.append(el("i", null, "dot " + s), `${t.from.city} to ${t.to.city}`,
        el("small", now > t.end ? "Arrival not recorded" : i < 0 ? "No reading" : `${t.temps[i].toFixed(1)} °C · ${LABEL[s]}`));
      b.onclick = () => select(t); li.append(b); return li;
    }));
    if (!items.length) ul.append(el("li", "No trips at this moment. Press Play or move the slider."));
    if (focusId) ul.querySelector(`[data-id="${focusId}"]`)?.focus();
  }
  function select(t) {
    selected = t; const d = $("detail"); d.hidden = !t;
    if (!t) return refresh(true);
    play(false);
    const head = el("div", null, "detail-head"), x = el("button", "×", "close"); x.type = "button"; x.setAttribute("aria-label", "Close trip details"); x.onclick = () => select(null);
    head.append(el("h2", `${t.from.city} to ${t.to.city}`), x);
    const c = el("canvas"); c.id = "chart"; c.setAttribute("role", "img");
    const worst = t.temps.length ? `Temperature from ${Math.min(...t.temps)} to ${Math.max(...t.temps)} °C, allowed ${t.lo} to ${t.hi} °C` : "No temperature readings for this trip";
    c.setAttribute("aria-label", worst); c.onmousemove = e => chart(e.offsetX); c.onmouseleave = () => chart();
    const cargo = el("ul", null, "cargo");
    t.cargo.forEach(b => { const li = el("li", b.product); li.append(el("br"), el("span", `${b.code} · ${b.qty.toLocaleString("en-IN")} units`)); cargo.append(li); });
    if (!t.cargo.length) cargo.append(el("li", "No cargo visible to you"));
    const mins = t.excursions.reduce((n, e) => n + Math.min(e.to, (t.end - t.dep) / 60) - Math.max(e.from, 0), 0);
    d.replaceChildren(head, el("p", `${t.code}, leg ${t.leg_no} · ${t.carrier}`), el("p", t.truck),
      el("p", `Left ${when(t.dep)}`), el("p", t.open ? `Expected ${when(t.end)} (arrival not recorded)` : `Arrived ${when(t.arr)}`),
      c, el("p", null), el("p", mins > 0 ? `Out of range for about ${Math.round(mins)} minutes on this trip` : t.temps.length ? "No confirmed excursion on this trip" : ""),
      el("p", t.temps.length ? `Coldest ${Math.min(...t.temps).toFixed(1)} °C, warmest ${Math.max(...t.temps).toFixed(1)} °C` : ""),
      el("h2", "Cargo"), cargo);
    d.scrollTop = 0; refresh(true);
  }
  function chart(mx) {
    const c = $("chart"); if (!c) return;
    const t = selected, { x, w, h } = setup(c), L = 30, R = 6, T = 8, B = 18, out = c.nextElementSibling;
    x.clearRect(0, 0, w, h); x.font = "11px 'Segoe UI', Arial, sans-serif"; x.textBaseline = "middle";
    if (!t.temps.length) { x.fillStyle = "#9fb0c8"; x.fillText("No temperature readings for this trip", 4, h / 2); out.textContent = ""; return; }
    const span = (t.end - t.dep) / 60 || 1, pad = (t.hi - t.lo) * 0.15;
    const lo = Math.min(t.lo, ...t.temps) - pad, hi = Math.max(t.hi, ...t.temps) + pad;
    const X = m => L + m / span * (w - L - R), Y = v => T + (hi - v) / (hi - lo) * (h - T - B);
    x.fillStyle = "rgba(52,211,153,.13)"; x.fillRect(L, Y(t.hi), w - L - R, Y(t.lo) - Y(t.hi));
    x.strokeStyle = "#3f6b62"; x.lineWidth = 1; x.fillStyle = "#9fb0c8"; x.textAlign = "right";
    [t.hi, t.lo].forEach(v => { x.beginPath(); x.moveTo(L, Y(v)); x.lineTo(w - R, Y(v)); x.stroke(); x.fillText(v + "°", L - 4, Y(v)); });
    x.textAlign = "left"; x.fillText(fmt(t.dep, { hour: "2-digit", minute: "2-digit" }), L, h - 6);
    x.textAlign = "right"; x.fillText(fmt(t.end, { hour: "2-digit", minute: "2-digit" }), w - R, h - 6); x.textAlign = "left";
    x.lineWidth = 2; x.lineJoin = "round";
    for (let i = 1; i < t.temps.length; i++) {
      if (t.minutes[i] - t.minutes[i - 1] > 45) continue;         // leave gaps where readings are missing
      x.beginPath(); x.moveTo(X(t.minutes[i - 1]), Y(t.temps[i - 1])); x.lineTo(X(t.minutes[i]), Y(t.temps[i]));
      x.strokeStyle = t.state[i] === "bad" || t.state[i - 1] === "bad" ? COLOR.bad : "#7fb0ff"; x.stroke();
    }
    const at = mx == null ? now : t.dep + Math.max(0, (mx - L) / (w - L - R)) * span * 60, i = reading(t, Math.min(at, t.end));
    if (i >= 0) {
      const a = X(t.minutes[i]), b = Y(t.temps[i]);
      x.strokeStyle = "rgba(255,255,255,.45)"; x.lineWidth = 1; x.beginPath(); x.moveTo(a, T); x.lineTo(a, h - B); x.stroke();
      x.beginPath(); x.arc(a, b, 4.5, 0, 7); x.fillStyle = COLOR[t.state[i]]; x.fill(); x.strokeStyle = "#111b2e"; x.lineWidth = 2; x.stroke();
      out.textContent = `${t.temps[i].toFixed(1)} °C at ${fmt(t.dep + t.minutes[i] * 60, { hour: "2-digit", minute: "2-digit" })} · allowed ${t.lo} to ${t.hi} °C`;
    } else out.textContent = `Allowed ${t.lo} to ${t.hi} °C`;
  }
  function drawStrip() {                                          // trips per day; days with a confirmed excursion in red
    const { x, w, h } = setup(strip), n = Math.ceil((t1 - t0) / DAY), all = Array(n).fill(0), bad = Array(n).fill(0);
    trips.forEach(t => { all[Math.min(n - 1, Math.floor((t.dep - t0) / DAY))]++;
      if (t.firstBad >= 0) bad[Math.min(n - 1, Math.floor((t.dep + t.minutes[t.firstBad] * 60 - t0) / DAY))]++; });
    const top = Math.max(...all, ...bad, 1), step = (w - 16) / n;                       // 8px: the slider thumb's half width
    all.forEach((v, i) => { const y = v / top * (h - 4), r = bad[i] ? Math.max(4, bad[i] / top * (h - 4)) : 0, bw = Math.max(1, step - 1);
      x.fillStyle = "#35507d"; x.fillRect(8 + i * step, h - y, bw, y); x.fillStyle = COLOR.bad; x.fillRect(8 + i * step, h - r, bw, r); });
  }

  // ---------------------------------------------------------------- time
  function play(on) {
    if (on && now >= t1) now = t0;
    if (on && !playing) { last = performance.now(); requestAnimationFrame(tick); }
    playing = on; $("play").textContent = on ? "Pause" : "Play";
  }
  function tick(ms) {
    if (!playing) return;
    now += Math.min(0.25, (ms - last) / 1000) * +$("speed").value; last = ms;
    const next = trips.find(t => t.dep > now);                    // skip long stretches without any trip
    if (next && next.dep - now > DAY / 2 && !moving(now).length) now = next.dep;
    if (now >= t1) { now = t1; play(false); }
    refresh(!playing); if (playing) requestAnimationFrame(tick);
  }
  function nextProblem() {
    const p = trips.filter(t => t.firstBad >= 0).map(t => ({ t, at: t.dep + t.minutes[t.firstBad] * 60 })).sort((a, b) => a.at - b.at);
    const n = p.find(e => e.at > now || (e.at === now && selected && p.indexOf(e) > p.findIndex(o => o.t === selected))) || p[0];
    if (n) { now = n.at; select(n.t); }
  }
  function hit(e) {
    const r = map.getBoundingClientRect(), a = e.clientX - r.left, b = e.clientY - r.top; let best = null, d = 16;
    shown.forEach(m => { const k = Math.hypot(m.x - a, m.y - b); if (k <= d) { d = k; best = m; } });
    return { m: best, a, b };
  }
  map.onmousemove = e => {
    const { m, a, b } = hit(e); map.style.cursor = m ? "pointer" : "default"; tip.hidden = !m;
    if ((m && m.t) !== hover) { hover = m && m.t; if (!playing) draw(); }
    if (m) { const i = reading(m.t, now); tip.textContent = `${m.t.from.city} to ${m.t.to.city}: ` + (now > m.t.end ? "arrival not recorded" : i < 0 ? "no reading" : m.t.temps[i].toFixed(1) + " °C");
      tip.style.left = Math.min(a + 14, view.w - 250) + "px"; tip.style.top = b + 14 + "px"; }
  };
  map.onmouseleave = () => { hover = null; tip.hidden = true; if (!playing) draw(); };
  map.onclick = e => { const { m } = hit(e); if (m) select(m.t); };
  $("play").onclick = () => play(!playing);
  $("next").onclick = nextProblem;
  slider.oninput = () => { now = +slider.value; refresh(true); };
  let wait; window.addEventListener("resize", () => { clearTimeout(wait); wait = setTimeout(() => { if (trips.length) { layout(); drawStrip(); refresh(true); } }, 80); });

  // ---------------------------------------------------------------- start
  fetch(stage.dataset.url, { headers: { Accept: "application/json" } })
    .then(r => { if (r.redirected) { location.reload(); return new Promise(() => {}); } if (!r.ok) throw new Error(r.status); return r.json(); })
    .then(d => {
      d.places.forEach(p => { places[p.id] = p; });
      trips = d.trips.filter(t => places[t.a] && places[t.b]).map(prepare);
      if (!trips.length) { layout(); draw(); $("clock").textContent = "No trips yet"; $("summary").textContent = "Trips appear here once a truck has departed."; return; }
      t0 = Math.floor((trips[0].dep + IST) / DAY) * DAY - IST; t1 = Math.max(trips[trips.length - 1].dep + 1, Math.min(Date.now() / 1000, Math.max(...trips.map(t => t.end))));   // never show the future
      now = trips[0].dep + 1; slider.min = t0; slider.max = Math.ceil(t1);
      [slider, $("play"), $("next")].forEach(e => { e.disabled = false; });
      $("next").disabled = !trips.some(t => t.firstBad >= 0);
      layout(); drawStrip(); refresh(true);
    })
    .catch(() => { $("clock").textContent = "The map could not be loaded"; $("summary").textContent = "Reload the page to try again."; });
})();
