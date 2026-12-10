/*
 * NASDAQ-on-Kintex dashboard page: receives a snapshot and then batched updates from
 * server.py over server-sent events, draws the charts on canvas, fills the tables, and
 * sends commands (docs/protocol.md "Control API") through /api/cmd.
 */
"use strict";

const STATE_NAMES = ["IDLE", "BUY_WORKING", "CANCEL_BUY", "LONG", "SELL_WORKING", "CANCEL_SELL"];
const FAULT_NAMES = ["none", "SEQ_GAP", "BAD_CRC", "OVERRUN", "HASH_FULL", "NEGATIVE",
  "MINI_OVERFLOW", "ACK_TIMEOUT", "CLAIM_TIMEOUT", "QUEUE_IDENTITY", "EXEC_BEHIND",
  "CROSSED", "EMPTY_SIDE"];
const OUCH_NAMES = { O: "Enter order", X: "Cancel order", A: "Accepted", E: "Executed", C: "Canceled" };
const ITCH_ROWS = 200, OUCH_ROWS = 500, LOG_ROWS = 200;
const TELEM_STALE_MS = 30000;   // the virtual FPGA's heartbeat is ~18 s

// ---------------------------------------------------------------- state

const S = {
  series: [],      // [ts, bid, ask, before, after, pos, flags, fault, state]
  ouch: [],
  stats: null,
  telem: null,
  telemSeenAt: 0,
  telemSeq: -1,
  connected: false,
  demo: false,
  range: 0,
  controlsFilled: false,
};

const $ = (id) => document.getElementById(id);

/** Format ns after midnight as HH:MM:SS (with milliseconds if ms is true). */
function fmtTs(ns, ms) {
  if (ns == null) return "–";
  const t = Math.floor(ns / 1e6), h = Math.floor(t / 3600000), m = Math.floor(t / 60000) % 60;
  const s = Math.floor(t / 1000) % 60, f = t % 1000;
  const p = (v, n) => String(v).padStart(n, "0");
  return `${p(h, 2)}:${p(m, 2)}:${p(s, 2)}` + (ms ? `.${p(f, 3)}` : "");
}

/** Format a price in 1/10000 dollars. */
function fmtPx(p, digits = 2) {
  return p ? (p / 1e4).toFixed(digits) : "–";
}

/** Format an integer with thousands separators. */
function fmtInt(v) {
  return v == null ? "–" : Number(v).toLocaleString("en-US");
}

/** Read a CSS custom property of the page. */
function cssVar(name) {
  return getComputedStyle(document.querySelector(".viz-root")).getPropertyValue(name).trim();
}

// ---------------------------------------------------------------- chart

/** A time-series chart on a canvas: lines, step lines, markers, hover crosshair + tooltip. */
class Chart {
  /** Set up the chart on canvas; opts.yfmt formats values, opts.zero draws a 0 line. */
  constructor(canvas, opts) {
    this.c = canvas;
    this.opts = opts;
    this.series = [];
    this.markers = [];
    this.hoverX = null;
    canvas.addEventListener("mousemove", (e) => this.onMove(e));
    canvas.addEventListener("mouseleave", () => { this.hoverX = null; $("tip").hidden = true; this.draw(); });
  }

  /** Replace the data: series [{name, color, step, pts:[[x,y|null]]}], markers [{x,y,shape,filled,color,label}]. */
  set(series, markers) {
    this.series = series;
    this.markers = markers || [];
  }

  /** Work out the x and y ranges of the visible data. */
  ranges(xr) {
    let y0 = Infinity, y1 = -Infinity;
    for (const s of this.series)
      for (const [x, y] of s.pts)
        if (y != null && x >= xr[0] && x <= xr[1]) { y0 = Math.min(y0, y); y1 = Math.max(y1, y); }
    for (const m of this.markers)
      if (m.x >= xr[0] && m.x <= xr[1]) { y0 = Math.min(y0, m.y); y1 = Math.max(y1, m.y); }
    if (this.opts.zero) { y0 = Math.min(y0, 0); y1 = Math.max(y1, 0); }
    if (!isFinite(y0)) { y0 = 0; y1 = 1; }
    if (y1 - y0 < 1e-9) { y0 -= 1; y1 += 1; }
    const pad = (y1 - y0) * 0.08;
    return [y0 - pad, y1 + pad];
  }

  /** Size the canvas backing store to its CSS size. */
  fit() {
    const dpr = window.devicePixelRatio || 1, w = this.c.clientWidth;
    const h = Number(this.c.getAttribute("height"));
    if (this.c.width !== Math.round(w * dpr)) {
      this.c.width = Math.round(w * dpr);
      this.c.height = Math.round(h * dpr);
      this.c.style.height = h + "px";
    }
    return { dpr, w, h };
  }

  /** Draw everything for the x range xr (ns). */
  draw(xr) {
    if (xr) this.xr = xr;
    if (!this.xr) return;
    const { dpr, w, h } = this.fit();
    const g = this.c.getContext("2d");
    g.setTransform(dpr, 0, 0, dpr, 0, 0);
    g.clearRect(0, 0, w, h);
    const L = 58, R = 74, T = 8, B = 22;
    const [y0, y1] = this.ranges(this.xr);
    const X = (x) => L + (x - this.xr[0]) / Math.max(1, this.xr[1] - this.xr[0]) * (w - L - R);
    const Y = (y) => T + (1 - (y - y0) / (y1 - y0)) * (h - T - B);
    this.geom = { L, R, T, B, w, h, X, Y, y0, y1 };
    this.drawAxes(g);
    for (const s of this.series) this.drawLine(g, s);
    for (const m of this.markers) if (m.x >= this.xr[0] && m.x <= this.xr[1]) this.drawMarker(g, m);
    this.drawEndLabels(g);
    if (this.hoverX != null) this.drawCrosshair(g);
  }

  /** Draw the recessive grid and the axis labels. */
  drawAxes(g) {
    const { L, R, T, B, w, h, X, Y, y0, y1 } = this.geom;
    g.font = "11px system-ui, sans-serif";
    g.fillStyle = cssVar("--text-secondary");
    g.strokeStyle = cssVar("--grid");
    g.lineWidth = 1;
    for (let i = 0; i <= 4; i++) {
      const v = y0 + (y1 - y0) * i / 4, y = Math.round(Y(v)) + 0.5;
      g.beginPath(); g.moveTo(L, y); g.lineTo(w - R, y); g.stroke();
      g.textAlign = "right"; g.fillText(this.opts.yfmt(v), L - 6, y + 4);
    }
    if (this.opts.zero && y0 < 0 && y1 > 0) {
      g.strokeStyle = cssVar("--axis");
      g.beginPath(); g.moveTo(L, Math.round(Y(0)) + 0.5); g.lineTo(w - R, Math.round(Y(0)) + 0.5); g.stroke();
    }
    g.textAlign = "center";
    for (let i = 0; i <= 4; i++) {
      const x = this.xr[0] + (this.xr[1] - this.xr[0]) * i / 4;
      g.fillText(fmtTs(x), X(x), h - 6);
    }
  }

  /** Draw one series as a 2px line (or step line); null values break the line. */
  drawLine(g, s) {
    const { X, Y } = this.geom;
    g.strokeStyle = s.color;
    g.lineWidth = 2;
    g.lineJoin = "round";
    g.beginPath();
    let pen = false, lastY = null;
    for (const [x, y] of s.pts) {
      if (x < this.xr[0] && !s.step) continue;
      if (x > this.xr[1]) break;
      if (y == null) { pen = false; continue; }
      const px = X(Math.max(x, this.xr[0])), py = Y(y);
      if (!pen) { g.moveTo(px, py); pen = true; }
      else if (s.step) { g.lineTo(px, lastY); g.lineTo(px, py); }
      else g.lineTo(px, py);
      lastY = py;
    }
    if (s.step && pen) g.lineTo(X(this.xr[1]), lastY);
    g.stroke();
  }

  /** Draw a marker (triangle up/down or a cross) with a 2px surface ring. */
  drawMarker(g, m) {
    const { X, Y } = this.geom, x = X(m.x), y = Y(m.y), r = 5;
    g.lineWidth = 2;
    g.beginPath();
    if (m.shape === "x") {
      g.strokeStyle = cssVar("--surface-1"); g.lineWidth = 4;
      g.moveTo(x - r, y - r); g.lineTo(x + r, y + r); g.moveTo(x + r, y - r); g.lineTo(x - r, y + r); g.stroke();
      g.strokeStyle = m.color; g.lineWidth = 2; g.beginPath();
      g.moveTo(x - r, y - r); g.lineTo(x + r, y + r); g.moveTo(x + r, y - r); g.lineTo(x - r, y + r); g.stroke();
      return;
    }
    const d = m.shape === "up" ? -1 : 1;
    g.moveTo(x, y + d * r); g.lineTo(x - r, y - d * r * 0.8); g.lineTo(x + r, y - d * r * 0.8); g.closePath();
    g.strokeStyle = cssVar("--surface-1"); g.lineWidth = 4; g.stroke();
    g.lineWidth = 2; g.strokeStyle = m.color;
    if (m.filled) { g.fillStyle = m.color; g.fill(); } else { g.fillStyle = cssVar("--surface-1"); g.fill(); }
    g.stroke();
  }

  /** Label each series at its last visible point, in text ink beside a colour dash. */
  drawEndLabels(g) {
    const { w, R, Y } = this.geom;
    const used = [];
    for (const s of this.series) {
      if (!s.label) continue;
      let last = null;
      for (const p of s.pts) if (p[0] <= this.xr[1] && p[1] != null) last = p;
      if (!last) continue;
      let y = Y(last[1]);
      while (used.some((u) => Math.abs(u - y) < 13)) y += 13;
      used.push(y);
      g.fillStyle = s.color; g.fillRect(w - R + 6, y - 1, 8, 3);
      g.fillStyle = cssVar("--text-primary"); g.textAlign = "left";
      g.fillText(s.label, w - R + 18, y + 4);
    }
  }

  /** Draw the hover crosshair and dots on each series. */
  drawCrosshair(g) {
    const { T, B, h, X, Y } = this.geom;
    const x = X(this.hoverX);
    g.strokeStyle = cssVar("--axis"); g.lineWidth = 1;
    g.beginPath(); g.moveTo(Math.round(x) + 0.5, T); g.lineTo(Math.round(x) + 0.5, h - B); g.stroke();
    for (const s of this.series) {
      const p = valueAt(s, this.hoverX);
      if (!p || p[1] == null) continue;
      g.beginPath(); g.arc(x, Y(p[1]), 4, 0, 7);
      g.fillStyle = s.color; g.fill();
      g.strokeStyle = cssVar("--surface-1"); g.lineWidth = 2; g.stroke();
    }
  }

  /** Track the mouse: crosshair, nearest values and nearby markers in the tooltip. */
  onMove(e) {
    if (!this.geom) return;
    const { L, R, w, X, Y } = this.geom, rect = this.c.getBoundingClientRect();
    const mx = e.clientX - rect.left, my = e.clientY - rect.top;
    if (mx < L || mx > w - R) { this.hoverX = null; $("tip").hidden = true; this.draw(); return; }
    this.hoverX = this.xr[0] + (mx - L) / (w - L - R) * (this.xr[1] - this.xr[0]);
    let html = `<b>${fmtTs(this.hoverX, true)}</b>`;
    for (const s of this.series) {
      const p = valueAt(s, this.hoverX);
      if (p && p[1] != null) html += `<br>${s.name}: <b>${this.opts.yfmt(p[1], true)}</b>`;
    }
    for (const m of this.markers)
      if (Math.abs(X(m.x) - mx) < 8 && Math.abs(Y(m.y) - my) < 10) html += `<br>${m.label}`;
    const tip = $("tip");
    tip.innerHTML = html;
    tip.hidden = false;
    tip.style.left = Math.min(e.clientX + 14, window.innerWidth - tip.offsetWidth - 8) + "px";
    tip.style.top = (e.clientY + 14) + "px";
    this.draw();
  }
}

/** Return the last point of series s at or before x (binary search). */
function valueAt(s, x) {
  let lo = 0, hi = s.pts.length - 1, best = null;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (s.pts[mid][0] <= x) { best = s.pts[mid]; lo = mid + 1; } else hi = mid - 1;
  }
  return best;
}

const charts = {
  price: new Chart($("ch-price"), { yfmt: (v, tip) => "$" + v.toFixed(tip ? 4 : 2) }),
  pos: new Chart($("ch-pos"), { yfmt: (v) => Math.round(v).toLocaleString("en-US"), zero: true }),
  pnl: new Chart($("ch-pnl"), { yfmt: (v) => "$" + v.toFixed(2), zero: true }),
  queue: new Chart($("ch-queue"), { yfmt: (v) => Math.round(v).toLocaleString("en-US"), zero: true }),
};

// ---------------------------------------------------------------- chart data

/** Build the price chart's bid/ask lines and order markers. */
function priceData() {
  const bid = [], ask = [];
  for (const p of S.series) {
    bid.push([p[0], p[6] & 2 ? p[1] / 1e4 : null]);
    ask.push([p[0], p[6] & 4 ? p[2] / 1e4 : null]);
  }
  const series = [
    { name: "Best bid", label: "bid", color: cssVar("--series-1"), pts: bid },
    { name: "Best ask", label: "ask", color: cssVar("--series-2"), pts: ask },
  ];
  const col = cssVar("--series-3"), markers = [];
  for (const o of S.ouch) {
    if (!o.price || o.type === "X" || o.type === "A") continue;
    const side = o.side === "B" ? "buy" : "sell";
    const shape = o.type === "C" ? "x" : (o.side === "B" ? "up" : "down");
    const what = o.type === "O" ? "entered" : o.type === "E" ? "executed" : "canceled";
    markers.push({ x: o.ts, y: o.price / 1e4, shape, filled: o.type === "E", color: col,
      label: `#${o.token} ${side} ${fmtInt(o.qty)} @ $${fmtPx(o.price, 4)} ${what}` });
  }
  return [series, markers];
}

/** Build position (FPGA telemetry vs exchange), P&L and queue series. */
function otherData() {
  const fpgaPos = S.series.map((p) => [p[0], p[5]]);
  const exPos = [], pnl = [], before = [], after = [];
  const fills = S.ouch.filter((o) => o.dir === "tx" && o.type === "E");
  let k = 0, pos = 0, cash = 0;
  for (const f of fills) exPos.push([f.ts, f.pos]);
  for (const p of S.series) {
    while (k < fills.length && fills[k].ts <= p[0]) { pos = fills[k].pos; cash = fills[k].cash_px4; k++; }
    const mid = (p[6] & 6) === 6 ? (p[1] + p[2]) / 2 : null;
    pnl.push([p[0], mid == null ? null : (cash + pos * mid) / 1e4]);
    before.push([p[0], p[3]]);
    after.push([p[0], p[4]]);
  }
  return {
    pos: [{ name: "FPGA (telemetry)", label: "FPGA", color: cssVar("--series-1"), step: true, pts: fpgaPos },
          { name: "Exchange (fills)", label: "exch.", color: cssVar("--series-2"), step: true, pts: exPos }],
    pnl: [{ name: "P&L", color: cssVar("--series-1"), pts: pnl }],
    queue: [{ name: "Shares ahead", label: "ahead", color: cssVar("--series-1"), step: true, pts: before },
            { name: "Shares behind", label: "behind", color: cssVar("--series-2"), step: true, pts: after }],
  };
}

/** Fill a legend element from a series list (only for two or more series). */
function legend(el, series) {
  el.innerHTML = series.length < 2 ? "" :
    series.map((s) => `<span><i style="background:${s.color}"></i>${s.name}</span>`).join("");
}

/** Return the visible x range for the selected time range. */
function xRange() {
  let x0 = Infinity, x1 = -Infinity;
  if (S.series.length) { x0 = S.series[0][0]; x1 = S.series[S.series.length - 1][0]; }
  for (const o of [S.ouch[0], S.ouch[S.ouch.length - 1]]) if (o) { x0 = Math.min(x0, o.ts); x1 = Math.max(x1, o.ts); }
  if (!isFinite(x0)) return [34200e9, 57600e9];
  if (S.range) x0 = Math.max(x0, x1 - S.range * 1e9);
  return [x0, Math.max(x1, x0 + 1e9)];
}

/** Rebuild and redraw all charts. */
function drawCharts() {
  const [ps, pm] = priceData(), o = otherData(), xr = xRange();
  charts.price.set(ps, pm); legend($("leg-price"), ps);
  charts.pos.set(o.pos); legend($("leg-pos"), o.pos);
  charts.pnl.set(o.pnl);
  charts.queue.set(o.queue); legend($("leg-queue"), o.queue);
  for (const c of Object.values(charts)) c.draw(xr);
}

// ---------------------------------------------------------------- panels

/** Show the connection, FPGA, state and fault pills. */
function drawPills() {
  const set = (id, text, cls) => { const e = $(id); e.textContent = text; e.className = "pill " + (cls || ""); };
  set("pill-replay", S.connected ? "itch-replay: connected" : "itch-replay: not connected", S.connected ? "good" : "bad");
  const age = Date.now() - S.telemSeenAt;
  if (!S.telem) set("pill-fpga", "FPGA: no telemetry yet", "warn");
  else set("pill-fpga", age < TELEM_STALE_MS ? "FPGA: telemetry live" : "FPGA: telemetry stale", age < TELEM_STALE_MS ? "good" : "warn");
  const st = S.stats ? S.stats.state : "empty";
  set("pill-state", "replay: " + st, st === "running" ? "good" : "");
  if (S.telem && (S.telem.flags & 8)) set("pill-fault", "⚠ fault: " + (FAULT_NAMES[S.telem.fault] || S.telem.fault), "bad");
  else set("pill-fault", S.telem ? "✓ no fault" : "fault: –", S.telem ? "good" : "");
}

/** Show the FPGA telemetry as a key/value list. */
function drawFpga() {
  const t = S.telem;
  const rows = !t ? [["Telemetry", "none yet (send HELLO: start or Reset)"]] : [
    ["Trading", t.flags & 16 ? "ON" : "off"],
    ["Decision state", STATE_NAMES[t.state] || t.state],
    ["Position", fmtInt(t.pos) + " sh"],
    ["Best bid / ask", `${t.flags & 2 ? fmtPx(t.bid, 4) : "–"} / ${t.flags & 4 ? fmtPx(t.ask, 4) : "–"}`],
    ["Spread", t.spread ? fmtPx(t.spread, 4) : "–"],
    ["Ahead / behind our order", `${fmtInt(t.before)} / ${fmtInt(t.after)}`],
    ["Volume last interval", fmtInt(t.vol)],
    ["Fault", t.flags & 8 ? `⚠ ${FAULT_NAMES[t.fault] || t.fault} (code ${t.fault})` : "✓ none"],
    ["ITCH time", fmtTs(t.ts, true)],
    ["Telemetry seq / dropped", `${fmtInt(t.seq)} / ${fmtInt(t.drops)}`],
    ["Bad frames on SFP 2", fmtInt(t.rx_bad)],
  ];
  $("fpga-kv").innerHTML = rows.map(([k, v]) => `<dt>${k}</dt><dd>${v}</dd>`).join("");
}

/** Show the totals tiles and the replay progress bar. */
function drawTiles() {
  const s = S.stats || {};
  const pos = s.pos || 0, t = S.telem;
  const mid = t && (t.flags & 6) === 6 ? (t.bid + t.ask) / 2 : 0;
  const pnl = s.cash_px4 != null && mid ? (s.cash_px4 + pos * mid) / 1e4 : null;
  const tiles = [
    ["ITCH msgs/s", fmtInt((s.tick_msgs || 0) * 10)],
    ["ITCH time", fmtTs(s.ts)],
    ["Injected by exchange", fmtInt(s.injected)],
    ["Orders (enter)", fmtInt(s.enters)],
    ["Fills", fmtInt(s.fills)],
    ["Cancels", fmtInt(s.cancels)],
    ["Position", fmtInt(pos)],
    ["P&L (mid)", pnl == null ? "–" : "$" + pnl.toFixed(2)],
    ["ITCH→order", s.lat_n ? (s.lat_avg / 1000).toFixed(1) + " µs" : "–"],
  ];
  $("tiles").innerHTML = tiles.map(([k, v]) => `<div class="tile"><div class="v">${v}</div><div class="k">${k}</div></div>`).join("");
  const frac = s.records ? s.rec / s.records : 0;
  $("replay-progress").firstElementChild.style.width = (frac * 100).toFixed(1) + "%";
  $("replay-progress").lastElementChild.textContent = s.records ?
    `${fmtInt(s.rec)} / ${fmtInt(s.records)} records (${(frac * 100).toFixed(1)}%)` : "no file loaded";
}

/** Fill the controls from the replay's settings once, after connecting. */
function fillControls() {
  const s = S.stats;
  if (!s || S.controlsFilled) return;
  S.controlsFilled = true;
  const sp = $("speed");
  if ([...sp.options].some((o) => Number(o.value) === s.speed)) sp.value = String(s.speed);
  $("maxpps").value = s.max_pps || 0;
  if (s.open_ts) $("openat").value = fmtTs(s.open_ts);
}

/** Prepend rows to a table body, keeping at most max rows. */
function prependRows(tbody, html, max) {
  if (!html) return;
  tbody.insertAdjacentHTML("afterbegin", html);
  while (tbody.rows.length > max) tbody.deleteRow(-1);
}

/** Render ITCH stream events as table rows (newest first). */
function itchRows(list) {
  return list.slice().reverse().map((e) =>
    `<tr class="${e.inj ? "inj" : ""}"><td>${e.inj ? "inj" : fmtInt(e.i)}</td><td>${fmtTs(e.ts, true)}</td>` +
    `<td>${e.type}${e.event ? " " + e.event : ""}</td><td>${e.ref ?? ""}</td><td>${e.side ?? ""}</td>` +
    `<td class="num">${e.shares != null ? fmtInt(e.shares) : ""}</td><td class="num">${e.price ? fmtPx(e.price, 4) : ""}</td></tr>`).join("");
}

/** Render OUCH events as table rows (newest first). */
function ouchRows(list) {
  return list.slice().reverse().map((o) =>
    `<tr><td class="dir-${o.dir}"></td><td>${fmtTs(o.ts, true)}</td><td>${o.type} ${OUCH_NAMES[o.type] || ""}</td>` +
    `<td class="num">${o.token}</td><td>${o.side === "-" ? "" : o.side}</td><td class="num">${fmtInt(o.qty)}</td>` +
    `<td class="num">${o.price ? fmtPx(o.price, 4) : ""}</td><td class="num">${fmtInt(o.pos)}</td></tr>`).join("");
}

/** Add a line to the messages log. */
function log(text, err) {
  const t = new Date().toLocaleTimeString();
  prependRows($("t-log").tBodies[0], `<tr class="${err ? "err" : ""}"><td>${t}</td><td>${text}</td></tr>`, LOG_ROWS);
}

/** Show an "other" event: replies, state changes, loads, imports, control frames. */
function onOther(e) {
  const bar = $("load-progress");
  switch (e.ev) {
    case "reply": if (!e.ok) log(`${e.cmd}: ${e.error}`, true); else if (e.cmd !== "status") log(`${e.cmd}: ok`); break;
    case "state": log(`replay ${e.state}`); break;
    case "conn": S.connected = e.up; log(e.up ? "connected to itch-replay" : "lost itch-replay", !e.up); break;
    case "ctrl": log(`sent ${["", "HELLO", "RESET", "TRADE"][e.cmd] || e.cmd}${e.cmd === 3 ? (e.arg ? " on" : " off") : ""} to the FPGA`); break;
    case "loaded":
      bar.hidden = true;
      $("loaded-info").textContent = `${e.path}: ${fmtInt(e.records)} records of ${e.ticker} ` +
        `(locate ${e.locate}) from ${fmtTs(e.first_ts)} to ${fmtTs(e.last_ts)}`;
      log(`loaded ${fmtInt(e.records)} records`); break;
    case "load": case "import": showProgress(e); break;
    case "clear": S.series = []; S.ouch = []; $("t-ouch").tBodies[0].innerHTML = ""; break;
    default: break;
  }
}

/** Show load/import progress, and log import results. */
function showProgress(e) {
  const bar = $("load-progress");
  if (e.state === "error") { bar.hidden = true; log("import: " + e.error, true); return; }
  if (e.state === "done") { log(`import done: ${fmtInt(e.records)} records in ${e.out}`); loadFiles(); return; }
  bar.hidden = false;
  bar.firstElementChild.style.width = ((e.progress || 0) * 100).toFixed(1) + "%";
  bar.lastElementChild.textContent = `${e.ev === "import" ? "importing" : "loading"} ` +
    `${((e.progress || 0) * 100).toFixed(0)}% · ${fmtInt(e.in_msgs)} read, ${fmtInt(e.out_msgs)} kept`;
}

// ---------------------------------------------------------------- data flow

/** Take a telemetry event as the latest FPGA view. */
function takeTelem(t) {
  if (!t) return;
  if (t.seq !== S.telemSeq) { S.telemSeq = t.seq; S.telemSeenAt = Date.now(); }
  S.telem = t;
}

/** Start from the server's snapshot. */
function onSnapshot(d) {
  S.series = d.series; S.ouch = d.ouch; S.connected = d.connected; S.demo = d.demo;
  S.stats = d.last.stats || null;
  takeTelem(d.last.telem);
  $("demo-flag").hidden = !S.demo;
  document.querySelectorAll("#card-source button, #card-fpga button").forEach((b) => { b.disabled = S.demo; });
  $("t-itch").tBodies[0].innerHTML = itchRows(d.itch.slice(-ITCH_ROWS));
  $("t-ouch").tBodies[0].innerHTML = ouchRows(d.ouch.slice(-OUCH_ROWS));
  if (d.last.loaded) onOther(d.last.loaded);
  fillControls();
  redraw();
}

/** Apply one batch of updates. */
function onBatch(b) {
  b.other.forEach(onOther);
  for (const p of b.telem) S.series.push(p);
  for (const o of b.ouch) S.ouch.push(o);
  if (b.stats) S.stats = b.stats;
  takeTelem(b.telem_last);
  if (!$("hold-itch").checked) prependRows($("t-itch").tBodies[0], itchRows(b.itch), ITCH_ROWS);
  if (!$("hold-ouch").checked) prependRows($("t-ouch").tBodies[0], ouchRows(b.ouch), OUCH_ROWS);
  fillControls();
  redraw();
}

let drawPending = false;
/** Redraw panels and charts at most once per animation frame. */
function redraw() {
  if (drawPending) return;
  drawPending = true;
  requestAnimationFrame(() => {
    drawPending = false;
    drawPills(); drawFpga(); drawTiles(); drawCharts();
  });
}

/** Connect to the server's event stream (the browser reconnects by itself). */
function connect() {
  const es = new EventSource("/events");
  es.addEventListener("snapshot", (m) => onSnapshot(JSON.parse(m.data)));
  es.addEventListener("batch", (m) => onBatch(JSON.parse(m.data)));
  es.onerror = () => { S.connected = false; drawPills(); };
}

// ---------------------------------------------------------------- controls

/** POST a JSON body to the server and log any error. */
async function post(url, body) {
  try {
    const r = await fetch(url, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
    const j = await r.json();
    if (j.error) log(`${body.cmd || "import"}: ${j.error}`, true);
  } catch (e) {
    log("server unreachable: " + e, true);
  }
}

/** Send one command to itch-replay. */
const cmd = (c, extra) => post("/api/cmd", Object.assign({ cmd: c }, extra || {}));

/** Fill the file selectors from the data folders. */
async function loadFiles() {
  const r = await fetch("/api/files").then((x) => x.json()).catch(() => ({ files: [] }));
  const opts = (fs) => fs.map((f) => `<option value="${f.path}">${f.name}  (${(f.size / 1e6).toFixed(1)} MB)</option>`).join("");
  $("file").innerHTML = opts(r.files) || "<option value=''>no files in the data folders</option>";
  $("imp-file").innerHTML = opts(r.files.filter((f) => f.name.endsWith(".gz"))) ||
    "<option value=''>no .gz files (put NASDAQ day files in ~/itch)</option>";
}

/** Convert an HH:MM[:SS] input value to seconds after midnight (0 when empty). */
function timeToSec(v) {
  if (!v) return 0;
  const [h, m, s] = v.split(":").map(Number);
  return h * 3600 + m * 60 + (s || 0);
}

/** Wire up the buttons. */
function bindControls() {
  $("btn-load").onclick = () => cmd("load", {
    path: $("file").value, ticker: $("ticker").value.trim().toUpperCase(),
    whole_market: $("wholemkt").checked ? 1 : 0, start_at: timeToSec($("startat").value),
  });
  $("btn-start").onclick = () => cmd("start");
  $("btn-pause").onclick = () => cmd("pause");
  $("btn-resume").onclick = () => cmd("resume");
  $("btn-stop").onclick = () => cmd("stop");
  $("btn-apply").onclick = () => {
    cmd("speed", { value: Number($("speed").value) });
    cmd("max_pps", { value: Number($("maxpps").value) || 0 });
    cmd("open_at", { value: timeToSec($("openat").value) });
  };
  $("speed").onchange = () => cmd("speed", { value: Number($("speed").value) });
  $("btn-trade-on").onclick = () => cmd("trade", { on: 1 });
  $("btn-trade-off").onclick = () => cmd("trade", { on: 0 });
  $("btn-reset").onclick = () => cmd("reset");
  $("refresh").onclick = loadFiles;
  $("btn-import").onclick = () => $("dlg-import").showModal();
  $("dlg-import").addEventListener("close", () => {
    if ($("dlg-import").returnValue === "ok" && $("imp-file").value)
      post("/api/import", { path: $("imp-file").value, ticker: $("imp-ticker").value.trim().toUpperCase() });
  });
  document.querySelectorAll("#range button").forEach((b) => b.onclick = () => {
    document.querySelectorAll("#range button").forEach((x) => x.classList.toggle("on", x === b));
    S.range = Number(b.dataset.r);
    redraw();
  });
  $("theme").onclick = () => {
    const dark = getComputedStyle(document.querySelector(".viz-root")).colorScheme === "dark";
    document.documentElement.dataset.theme = dark ? "light" : "dark";
    redraw();
  };
  window.addEventListener("resize", redraw);
  setInterval(drawPills, 2000);
}

bindControls();
loadFiles();
connect();
