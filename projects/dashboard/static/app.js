/*
 * Goonberg Terminal · NASDAQ-on-Kintex Light-Mode Editorial Quant Dashboard (D3.js v7)
 */
"use strict";

const STATE_NAMES = ["IDLE", "BUY_WORKING", "CANCEL_BUY", "LONG", "SELL_WORKING", "CANCEL_SELL"];
const STATE_SHORT = ["IDLE", "BUY", "CXL_B", "LONG", "SELL", "CXL_S"];
const FAULT_NAMES = ["none", "SEQ_GAP", "BAD_CRC", "OVERRUN", "HASH_FULL", "NEGATIVE",
  "MINI_OVERFLOW", "ACK_TIMEOUT", "CLAIM_TIMEOUT", "QUEUE_IDENTITY", "EXEC_BEHIND",
  "CROSSED", "EMPTY_SIDE"];
const OUCH_NAMES = { O: "Enter", X: "Cancel req", A: "Accepted", E: "Executed", C: "Canceled" };
const ITCH_ROWS = 150, OUCH_ROWS = 400, LOG_ROWS = 150;
const TELEM_STALE_MS = 30000;

const S = {
  series: [],       // [ts, bid, ask, before, after, pos, flags, fault, state]
  ouch: [],
  stats: null,
  telem: null,
  telemSeenAt: 0,
  telemSeq: -1,
  connected: false,
  demo: false,
  range: 0,
  ticker: "—",
  bounds: null,
  controlsFilled: false,
};

const $ = (id) => document.getElementById(id);

function fmtTs(ns, ms) {
  if (ns == null) return "–";
  const t = Math.floor(ns / 1e6);
  const h = Math.floor(t / 3600000), m = Math.floor(t / 60000) % 60;
  const s = Math.floor(t / 1000) % 60, f = t % 1000;
  const p = (v, n) => String(v).padStart(n, "0");
  return `${p(h, 2)}:${p(m, 2)}:${p(s, 2)}` + (ms ? `.${p(f, 3)}` : "");
}

function fmtHm(ns) {
  if (ns == null) return "";
  const t = Math.floor(ns / 1e6);
  const h = Math.floor(t / 3600000), m = Math.floor(t / 60000) % 60;
  return `${String(h).padStart(2, "0")}:${String(m).padStart(2, "0")}`;
}

function fmtPx(p, digits = 2) {
  return p ? (p / 1e4).toFixed(digits) : "–";
}

function fmtInt(v) {
  return v == null ? "–" : Number(v).toLocaleString("en-US");
}

function fmtUsd(v, decimals = 2) {
  if (v == null || !isFinite(v)) return "–";
  return (v >= 0 ? "+$" : "-$") + Math.abs(v).toFixed(decimals);
}

function cssVar(name) {
  return getComputedStyle(document.querySelector(".viz-root")).getPropertyValue(name).trim();
}

function showTip(evt, html) {
  const tip = $("tip");
  tip.innerHTML = html;
  tip.hidden = false;
  const left = Math.min(evt.clientX + 14, window.innerWidth - tip.offsetWidth - 12);
  const top = Math.min(evt.clientY + 14, window.innerHeight - tip.offsetHeight - 12);
  tip.style.left = left + "px";
  tip.style.top = top + "px";
}

function hideTip() { $("tip").hidden = true; }

function decimate(arr, maxPts) {
  if (arr.length <= maxPts) return arr;
  const step = (arr.length - 1) / (maxPts - 1);
  const out = [];
  for (let i = 0; i < maxPts; i++) out.push(arr[Math.round(i * step)]);
  return out;
}

/** Deterministic fixed-time-bucket reduction: historical buckets NEVER shift when new points arrive. */
function bucketByTime(series, xr, nBuckets) {
  const span = Math.max(1, xr[1] - xr[0]);
  const bw = span / nBuckets;
  const out = [];
  let curB = -1;
  for (let i = 0; i < series.length; i++) {
    const p = series[i];
    if (p[0] < xr[0] || p[0] > xr[1]) continue;
    if ((p[6] & 6) !== 6 || p[1] <= 0 || p[2] <= p[1]) continue;
    const b = Math.floor((p[0] - xr[0]) / bw);
    const pt = { ts: p[0], bid: p[1] / 1e4, ask: p[2] / 1e4 };
    if (b === curB && out.length) {
      out[out.length - 1] = pt;
    } else {
      curB = b;
      out.push(pt);
    }
  }
  return out;
}

function xRange() {
  if (S.bounds && S.range === 0) {
    return [S.bounds.x0, S.bounds.x1];
  }
  let x0 = Infinity, x1 = -Infinity;
  if (S.series.length) {
    x0 = S.series[0][0];
    x1 = S.series[S.series.length - 1][0];
  }
  for (const o of [S.ouch[0], S.ouch[S.ouch.length - 1]]) {
    if (o) { x0 = Math.min(x0, o.ts); x1 = Math.max(x1, o.ts); }
  }
  if (!isFinite(x0)) return [34200e9, 57600e9];
  if (S.range) x0 = Math.max(x0, x1 - S.range * 1e9);
  return [x0, Math.max(x1, x0 + 1e9)];
}

function initSvg(id, fallbackH = 200) {
  const box = $(id);
  const rect = box.getBoundingClientRect();
  const w = Math.max(200, Math.floor(rect.width) || 400);
  const h = Math.max(24, Math.floor(rect.height) || fallbackH);
  box.innerHTML = "";
  const svg = d3.select(box).append("svg").attr("viewBox", `0 0 ${w} ${h}`);
  return { svg, w, h };
}

function drawEmpty(svg, w, h, msg) {
  svg.append("text").attr("x", w / 2).attr("y", h / 2)
    .attr("text-anchor", "middle").attr("class", "axis-text").text(msg);
}

// ---------------------------------------------------------------- D3 Chart 1: Persistent 60fps Feathered Execution Tape

const FEATHER_PX = 46; // Soft LLM-style leading-edge fade width (px)

const priceTape = {
  key: "",
  svg: null, w: 0, h: 0, M: { l: 68, r: 66, t: 12, b: 22 },
  x: null, y: null,
  maskSolid: null, maskFade: null,
  ribbonPath: null, bidPath: null, askPath: null,
  gFills: null, seenFills: new Set(),
  leadAsk: null, leadBid: null, dotAsk: null, dotBid: null, lblAsk: null, lblBid: null,
  pts: [], fills: [],
  revealX: null, targetX: null,
  curAskY: null, targetAskY: null,
  curBidY: null, targetBidY: null,
  lastFrameT: 0,
  rafId: null,
};

function startPriceAnimLoop() {
  if (priceTape.rafId) return;
  priceTape.lastFrameT = performance.now();
  const bisect = d3.bisector((d) => d.ts).left;
  const step = (now) => {
    const pt = priceTape;
    if (!pt.svg || pt.targetX == null) { pt.rafId = null; return; }
    const dt = Math.min(0.05, Math.max(0.001, (now - pt.lastFrameT) / 1000));
    pt.lastFrameT = now;

    // Reset smoothly if demo looped back to start of day
    if (pt.revealX == null || pt.targetX < pt.revealX - 24) {
      pt.revealX = pt.targetX;
      pt.curAskY = pt.targetAskY;
      pt.curBidY = pt.targetBidY;
    } else {
      // Frame-rate-independent smooth exponential chase (never snaps or pauses abruptly)
      const alphaX = 1 - Math.exp(-3.4 * dt);
      const alphaY = 1 - Math.exp(-6.0 * dt);
      pt.revealX += (pt.targetX - pt.revealX) * alphaX;
      if (Math.abs(pt.targetX - pt.revealX) < 0.15) pt.revealX = pt.targetX;

      // Sample ask/bid at the exact current revealX tip so playhead stays glued to the fading edge
      let tipAskY = pt.targetAskY, tipBidY = pt.targetBidY;
      if (pt.pts.length) {
        const tsAt = pt.x.invert(pt.revealX);
        const idx = Math.min(pt.pts.length - 1, Math.max(0, bisect(pt.pts, tsAt) - 1));
        tipAskY = pt.y(pt.pts[idx].ask);
        tipBidY = pt.y(pt.pts[idx].bid);
      }
      pt.curAskY += (tipAskY - pt.curAskY) * alphaY;
      pt.curBidY += (tipBidY - pt.curBidY) * alphaY;
    }

    // Keep the soft LLM-style fade smoothly active throughout live replay (dissolves cleanly at market close)
    const tipX = pt.revealX + 6;
    const isLive = !S.stats || S.stats.state === "running";
    const targetFeather = isLive ? Math.min(FEATHER_PX, Math.max(14, tipX - pt.M.l)) : 0;
    pt.curFeather = pt.curFeather == null ? targetFeather : pt.curFeather + (targetFeather - pt.curFeather) * (1 - Math.exp(-5 * dt));
    const feather = pt.curFeather;
    const solidW = Math.max(0, tipX - feather - pt.M.l);
    pt.maskSolid.attr("x", pt.M.l).attr("width", solidW);
    pt.maskFade.attr("x", pt.M.l + solidW).attr("width", feather);

    // Position playhead dots, leader lines & right-edge tags smoothly
    const sepY = Math.abs(pt.curBidY - pt.curAskY) < 14 ? 7 : 0;
    const rx = pt.w - pt.M.r;
    const headX = Math.max(pt.M.l, pt.revealX);
    pt.leadAsk.attr("x1", headX).attr("x2", rx + 4).attr("y1", pt.curAskY).attr("y2", pt.curAskY);
    pt.leadBid.attr("x1", headX).attr("x2", rx + 4).attr("y1", pt.curBidY).attr("y2", pt.curBidY);
    pt.dotAsk.attr("cx", headX).attr("cy", pt.curAskY);
    pt.dotBid.attr("cx", headX).attr("cy", pt.curBidY);
    pt.lblAsk.attr("y", pt.curAskY - sepY + 3.5);
    pt.lblBid.attr("y", pt.curBidY + sepY + 3.5);

    const stillMoving = Math.abs(pt.targetX - pt.revealX) >= 0.15 ||
      Math.abs(pt.targetAskY - pt.curAskY) >= 0.15 ||
      Math.abs(pt.targetBidY - pt.curBidY) >= 0.15;
    if (stillMoving) {
      pt.rafId = requestAnimationFrame(step);
    } else {
      pt.rafId = null;
    }
  };
  priceTape.rafId = requestAnimationFrame(step);
}

function drawPriceRibbon(xr) {
  const box = $("ch-price");
  const rect = box.getBoundingClientRect();
  const w = Math.max(200, Math.floor(rect.width) || 400);
  const h = Math.max(120, Math.floor(rect.height) || 310);
  const M = priceTape.M;
  const iw = w - M.l - M.r, ih = h - M.t - M.b;

  const bidCol = cssVar("--bid"), askCol = cssVar("--ask");
  const gainCol = cssVar("--gain"), lossCol = cssVar("--loss");
  const theme = document.documentElement.dataset.theme || "light";

  $("leg-price").innerHTML =
    `<span><svg width="14" height="10"><rect x="0" y="2" width="14" height="6" rx="1" fill="${askCol}" opacity="0.22"/><line x1="0" y1="2" x2="14" y2="2" stroke="${askCol}" stroke-width="1.5"/><line x1="0" y1="8" x2="14" y2="8" stroke="${bidCol}" stroke-width="1.5"/></svg>Bid–Ask</span>` +
    `<span><svg width="10" height="10"><polygon points="5,1 9.5,9 0.5,9" fill="${gainCol}"/></svg>Buy Fill</span>` +
    `<span><svg width="10" height="10"><polygon points="5,9 9.5,1 0.5,1" fill="${lossCol}"/></svg>Sell Fill</span>`;

  const pts = bucketByTime(S.series, xr, 650);
  if (!pts.length) {
    priceTape.key = "";
    priceTape.svg = null;
    priceTape.revealX = null;
    box.innerHTML = "";
    const s = d3.select(box).append("svg").attr("viewBox", `0 0 ${w} ${h}`);
    $("live-quote").textContent = "";
    drawEmpty(s, w, h, "Waiting for live quotes…");
    return;
  }

  let y0, y1;
  if (S.bounds && S.range === 0) {
    y0 = S.bounds.px_min;
    y1 = S.bounds.px_max;
  } else {
    const allBids = pts.map((d) => d.bid).sort((a, b) => a - b);
    const allAsks = pts.map((d) => d.ask).sort((a, b) => a - b);
    y0 = d3.quantileSorted(allBids, 0.01);
    y1 = d3.quantileSorted(allAsks, 0.99);
  }
  const span = Math.max(y1 - y0, 0.5);
  const domKey = `${w}|${h}|${theme}|${xr[0]}|${xr[1]}|${y0.toFixed(3)}|${y1.toFixed(3)}`;

  if (priceTape.key !== domKey) {
    priceTape.key = domKey;
    priceTape.w = w;
    priceTape.h = h;
    priceTape.seenFills = new Set();
    priceTape.revealX = null;
    box.innerHTML = "";

    const svg = d3.select(box).append("svg").attr("viewBox", `0 0 ${w} ${h}`);
    const x = d3.scaleLinear().domain(xr).range([M.l, w - M.r]);
    const y = d3.scaleLinear().domain([y0 - span * 0.22, y1 + span * 0.12]).range([h - M.b, M.t]).clamp(true);
    priceTape.svg = svg;
    priceTape.x = x;
    priceTape.y = y;

    const yTicks = y.ticks(5);
    svg.selectAll(".gy").data(yTicks).join("line")
      .attr("class", "grid-line").attr("x1", M.l).attr("x2", w - M.r)
      .attr("y1", (d) => y(d)).attr("y2", (d) => y(d));
    svg.selectAll(".yt").data(yTicks).join("text")
      .attr("class", "axis-text").attr("x", M.l - 10).attr("y", (d) => y(d) + 3.5)
      .attr("text-anchor", "end").text((d) => "$" + d.toFixed(2));
    svg.selectAll(".xt").data(x.ticks(6)).join("text")
      .attr("class", "axis-text").attr("x", (d) => x(d)).attr("y", h - 4)
      .attr("text-anchor", "middle").text((d) => fmtHm(d));

    const defs = svg.append("defs");

    // Soft feathered reveal gradient (LLM-style smooth fade-in at leading edge)
    const fadeG = defs.append("linearGradient").attr("id", "priceFadeMaskGrad").attr("x1", "0%").attr("y1", "0%").attr("x2", "100%").attr("y2", "0%");
    fadeG.append("stop").attr("offset", "0%").attr("stop-color", "#ffffff").attr("stop-opacity", 1);
    fadeG.append("stop").attr("offset", "60%").attr("stop-color", "#ffffff").attr("stop-opacity", 0.55);
    fadeG.append("stop").attr("offset", "100%").attr("stop-color", "#ffffff").attr("stop-opacity", 0);

    const mask = defs.append("mask").attr("id", "mask-price-reveal").attr("maskUnits", "userSpaceOnUse")
      .attr("x", 0).attr("y", 0).attr("width", w).attr("height", h);
    priceTape.maskSolid = mask.append("rect").attr("x", M.l).attr("y", M.t - 12).attr("width", 0).attr("height", ih + 24).attr("fill", "#ffffff");
    priceTape.maskFade = mask.append("rect").attr("x", M.l).attr("y", M.t - 12).attr("width", 0).attr("height", ih + 24).attr("fill", "url(#priceFadeMaskGrad)");

    const grad = defs.append("linearGradient").attr("id", "ribbonGrad").attr("x1", 0).attr("y1", 0).attr("x2", 0).attr("y2", 1);
    grad.append("stop").attr("offset", "0%").attr("stop-color", askCol).attr("stop-opacity", 0.22);
    grad.append("stop").attr("offset", "100%").attr("stop-color", bidCol).attr("stop-opacity", 0.06);

    const gPlot = svg.append("g").attr("mask", "url(#mask-price-reveal)");
    priceTape.ribbonPath = gPlot.append("path").attr("fill", "url(#ribbonGrad)");
    priceTape.bidPath = gPlot.append("path").attr("fill", "none").attr("stroke", bidCol).attr("stroke-width", 1.5);
    priceTape.askPath = gPlot.append("path").attr("fill", "none").attr("stroke", askCol).attr("stroke-width", 1.5);
    priceTape.gFills = gPlot.append("g");

    priceTape.leadAsk = svg.append("line").attr("stroke", askCol).attr("stroke-width", 1).attr("stroke-dasharray", "2 3").attr("opacity", 0.45);
    priceTape.leadBid = svg.append("line").attr("stroke", bidCol).attr("stroke-width", 1).attr("stroke-dasharray", "2 3").attr("opacity", 0.32);
    priceTape.dotAsk = svg.append("circle").attr("r", 3).attr("fill", askCol).attr("stroke", cssVar("--canvas")).attr("stroke-width", 1.2);
    priceTape.dotBid = svg.append("circle").attr("r", 3).attr("fill", bidCol).attr("stroke", cssVar("--canvas")).attr("stroke-width", 1.2);
    priceTape.lblAsk = svg.append("text").attr("x", w - M.r + 8).attr("class", "val-label").attr("fill", askCol);
    priceTape.lblBid = svg.append("text").attr("x", w - M.r + 8).attr("class", "val-label").attr("fill", bidCol);

    const bisect = d3.bisector((d) => d.ts).left;
    const vline = svg.append("line").attr("y1", M.t).attr("y2", h - M.b)
      .attr("stroke", cssVar("--rule-strong")).attr("stroke-dasharray", "3 3").style("display", "none");
    const hDotB = svg.append("circle").attr("r", 3.5).attr("fill", bidCol).style("display", "none");
    const hDotA = svg.append("circle").attr("r", 3.5).attr("fill", askCol).style("display", "none");

    svg.append("rect").attr("x", M.l).attr("y", M.t).attr("width", iw).attr("height", ih)
      .attr("fill", "transparent")
      .on("mousemove", (evt) => {
        const curPts = priceTape.pts;
        if (!curPts.length) return;
        const [mx, my] = d3.pointer(evt);
        const i = Math.min(curPts.length - 1, Math.max(0, bisect(curPts, x.invert(mx))));
        const d = curPts[i];
        if (!d) return;
        const px = x(d.ts);
        vline.style("display", null).attr("x1", px).attr("x2", px);
        hDotB.style("display", null).attr("cx", px).attr("cy", y(d.bid));
        hDotA.style("display", null).attr("cx", px).attr("cy", y(d.ask));
        let html = `<div class="tip-title">${fmtTs(d.ts, true)}</div>` +
          `Bid <b>$${d.bid.toFixed(2)}</b> · Ask <b>$${d.ask.toFixed(2)}</b> · ${((d.ask - d.bid) * 100).toFixed(0)}¢`;
        for (const f of priceTape.fills) {
          if (Math.abs(x(f.ts) - mx) < 10 && Math.abs(y(f.price) - my) < 14) {
            html += `<br>${f.side === "B" ? "▲ BUY" : "▼ SELL"} ${f.qty} @ <b>$${f.price.toFixed(2)}</b> (#${f.token})`;
          }
        }
        showTip(evt, html);
      })
      .on("mouseleave", () => { vline.style("display", "none"); hDotB.style("display", "none"); hDotA.style("display", "none"); hideTip(); });
  }

  const { x, y } = priceTape;
  priceTape.pts = pts;
  const last = pts[pts.length - 1];
  $("live-quote").textContent = `$${last.bid.toFixed(2)} / $${last.ask.toFixed(2)}`;

  const ribbon = d3.area().curve(d3.curveStepAfter).x((d) => x(d.ts)).y0((d) => y(d.bid)).y1((d) => y(d.ask));
  const bidLine = d3.line().curve(d3.curveStepAfter).x((d) => x(d.ts)).y((d) => y(d.bid));
  const askLine = d3.line().curve(d3.curveStepAfter).x((d) => x(d.ts)).y((d) => y(d.ask));
  priceTape.ribbonPath.datum(pts).attr("d", ribbon);
  priceTape.bidPath.datum(pts).attr("d", bidLine);
  priceTape.askPath.datum(pts).attr("d", askLine);

  const fills = [];
  for (const o of S.ouch) {
    if (o.type === "E" && o.dir === "tx" && o.price && o.ts >= xr[0] && o.ts <= xr[1]) {
      fills.push({ ts: o.ts, price: o.price / 1e4, side: o.side, qty: o.qty, token: o.token });
    }
  }
  if (fills.length < priceTape.seenFills.size) {
    priceTape.seenFills.clear();
    priceTape.gFills.selectAll("*").remove();
  }
  priceTape.fills = fills;
  for (const f of fills) {
    if (priceTape.seenFills.has(f.token)) continue;
    priceTape.seenFills.add(f.token);
    const cx = x(f.ts), cy = y(f.price);
    const col = f.side === "B" ? gainCol : lossCol;
    const tri = f.side === "B"
      ? `M${cx},${cy - 7.5}L${cx - 6.5},${cy + 5}L${cx + 6.5},${cy + 5}Z`
      : `M${cx},${cy + 7.5}L${cx - 6.5},${cy - 5}L${cx + 6.5},${cy - 5}Z`;
    priceTape.gFills.append("path")
      .attr("class", "fill-marker")
      .attr("d", tri).attr("fill", col)
      .attr("stroke", cssVar("--canvas")).attr("stroke-width", 1.6);
  }

  priceTape.lblAsk.text("$" + last.ask.toFixed(2));
  priceTape.lblBid.text("$" + last.bid.toFixed(2));
  priceTape.targetX = x(last.ts);
  priceTape.targetAskY = y(last.ask);
  priceTape.targetBidY = y(last.bid);
  startPriceAnimLoop();
}

// ---------------------------------------------------------------- D3 Chart 2: Persistent 60fps Feathered Equity Horizon

function bucketPnlByTime(series, fills, xr, nBuckets) {
  const span = Math.max(1, xr[1] - xr[0]);
  const bw = span / nBuckets;
  const out = [];
  let k = 0, pos = 0, cash = 0, curB = -1;
  for (let i = 0; i < series.length; i++) {
    const p = series[i];
    while (k < fills.length && fills[k].ts <= p[0]) { pos = fills[k].pos; cash = fills[k].cash_px4; k++; }
    if (p[0] < xr[0] || p[0] > xr[1] || (p[6] & 6) !== 6) continue;
    const b = Math.floor((p[0] - xr[0]) / bw);
    const mid = (p[1] + p[2]) / 2;
    const pt = { ts: p[0], pnl: (cash + pos * mid) / 1e4 };
    if (b === curB && out.length) out[out.length - 1] = pt;
    else { curB = b; out.push(pt); }
  }
  return out;
}

const eqHorizon = {
  key: "", svg: null, w: 0, h: 0, M: { l: 52, r: 58, t: 14, b: 24 },
  x: null, y: null, y0: 0,
  maskSolid: null, maskFade: null,
  areaPos: null, areaNeg: null, linePos: null, lineNeg: null,
  dot: null, lbl: null, pts: [],
  revealX: null, targetX: null, curY: null, targetY: null,
  lastFrameT: 0, rafId: null,
};

function startEqAnimLoop() {
  if (eqHorizon.rafId) return;
  eqHorizon.lastFrameT = performance.now();
  const bisect = d3.bisector((d) => d.ts).left;
  const step = (now) => {
    const eq = eqHorizon;
    if (!eq.svg || eq.targetX == null) { eq.rafId = null; return; }
    const dt = Math.min(0.05, Math.max(0.001, (now - eq.lastFrameT) / 1000));
    eq.lastFrameT = now;

    if (eq.revealX == null || eq.targetX < eq.revealX - 24) {
      eq.revealX = eq.targetX;
      eq.curY = eq.targetY;
    } else {
      const alphaX = 1 - Math.exp(-3.4 * dt);
      const alphaY = 1 - Math.exp(-6.0 * dt);
      eq.revealX += (eq.targetX - eq.revealX) * alphaX;
      if (Math.abs(eq.targetX - eq.revealX) < 0.15) eq.revealX = eq.targetX;

      let tipY = eq.targetY;
      if (eq.pts.length) {
        const tsAt = eq.x.invert(eq.revealX);
        const idx = Math.min(eq.pts.length - 1, Math.max(0, bisect(eq.pts, tsAt) - 1));
        tipY = eq.y(eq.pts[idx].pnl);
      }
      eq.curY += (tipY - eq.curY) * alphaY;
    }

    const tipX = eq.revealX + 5;
    const isLive = !S.stats || S.stats.state === "running";
    const targetFeather = isLive ? Math.min(38, Math.max(12, tipX - eq.M.l)) : 0;
    eq.curFeather = eq.curFeather == null ? targetFeather : eq.curFeather + (targetFeather - eq.curFeather) * (1 - Math.exp(-5 * dt));
    const feather = eq.curFeather;
    const solidW = Math.max(0, tipX - feather - eq.M.l);
    eq.maskSolid.attr("x", eq.M.l).attr("width", solidW);
    eq.maskFade.attr("x", eq.M.l + solidW).attr("width", feather);

    const headX = Math.max(eq.M.l, eq.revealX);
    eq.dot.attr("cx", headX).attr("cy", eq.curY);
    eq.lbl.attr("x", Math.min(headX + 10, eq.w - eq.M.r + 6)).attr("y", eq.curY + 3.5);

    if (Math.abs(eq.targetX - eq.revealX) >= 0.15 || Math.abs(eq.targetY - eq.curY) >= 0.15) {
      eq.rafId = requestAnimationFrame(step);
    } else {
      eq.rafId = null;
    }
  };
  eqHorizon.rafId = requestAnimationFrame(step);
}

function drawPnlHorizon(xr) {
  const box = $("ch-pnl");
  const rect = box.getBoundingClientRect();
  const w = Math.max(200, Math.floor(rect.width) || 400);
  const h = Math.max(100, Math.floor(rect.height) || 210);
  const M = eqHorizon.M;
  const iw = w - M.l - M.r, ih = h - M.t - M.b;
  const theme = document.documentElement.dataset.theme || "light";

  const fills = S.ouch.filter((o) => o.dir === "tx" && o.type === "E");
  const pts = bucketPnlByTime(S.series, fills, xr, 500);
  if (!pts.length) {
    eqHorizon.key = ""; eqHorizon.svg = null; eqHorizon.revealX = null;
    box.innerHTML = "";
    const s = d3.select(box).append("svg").attr("viewBox", `0 0 ${w} ${h}`);
    drawEmpty(s, w, h, "No equity curve yet");
    return;
  }

  const peak = d3.max(pts, (d) => d.pnl);
  const last = pts[pts.length - 1];
  $("pnl-peak-tag").textContent = `Peak ${fmtUsd(peak, 0)}`;

  const yMin = S.bounds && S.range === 0 ? Math.min(0, S.bounds.pnl_min) : Math.min(0, d3.min(pts, (d) => d.pnl));
  const yMax = S.bounds && S.range === 0 ? Math.max(0, S.bounds.pnl_max) : Math.max(0, d3.max(pts, (d) => d.pnl));
  const pad = Math.max((yMax - yMin) * 0.14, 15);
  const domKey = `${w}|${h}|${theme}|${xr[0]}|${xr[1]}|${yMin.toFixed(1)}|${yMax.toFixed(1)}`;
  const gain = cssVar("--gain"), loss = cssVar("--loss");

  if (eqHorizon.key !== domKey) {
    eqHorizon.key = domKey; eqHorizon.w = w; eqHorizon.h = h; eqHorizon.revealX = null;
    box.innerHTML = "";
    const svg = d3.select(box).append("svg").attr("viewBox", `0 0 ${w} ${h}`);
    const x = d3.scaleLinear().domain(xr).range([M.l, w - M.r]);
    const y = d3.scaleLinear().domain([yMin - pad, yMax + pad]).nice().range([h - M.b, M.t]);
    const y0 = y(0);
    eqHorizon.svg = svg; eqHorizon.x = x; eqHorizon.y = y; eqHorizon.y0 = y0;

    const defs = svg.append("defs");
    const eqFadeG = defs.append("linearGradient").attr("id", "eqFadeMaskGrad").attr("x1", "0%").attr("y1", "0%").attr("x2", "100%").attr("y2", "0%");
    eqFadeG.append("stop").attr("offset", "0%").attr("stop-color", "#ffffff").attr("stop-opacity", 1);
    eqFadeG.append("stop").attr("offset", "60%").attr("stop-color", "#ffffff").attr("stop-opacity", 0.55);
    eqFadeG.append("stop").attr("offset", "100%").attr("stop-color", "#ffffff").attr("stop-opacity", 0);

    const mask = defs.append("mask").attr("id", "mask-eq-reveal").attr("maskUnits", "userSpaceOnUse")
      .attr("x", 0).attr("y", 0).attr("width", w).attr("height", h);
    eqHorizon.maskSolid = mask.append("rect").attr("x", M.l).attr("y", M.t - 8).attr("width", 0).attr("height", ih + 16).attr("fill", "#ffffff");
    eqHorizon.maskFade = mask.append("rect").attr("x", M.l).attr("y", M.t - 8).attr("width", 0).attr("height", ih + 16).attr("fill", "url(#eqFadeMaskGrad)");

    defs.append("clipPath").attr("id", "clip-eq-pos").append("rect")
      .attr("x", M.l).attr("y", M.t).attr("width", iw).attr("height", Math.max(0, y0 - M.t));
    defs.append("clipPath").attr("id", "clip-eq-neg").append("rect")
      .attr("x", M.l).attr("y", y0).attr("width", iw).attr("height", Math.max(0, h - M.b - y0));

    const gP = defs.append("linearGradient").attr("id", "grad-eq-pos").attr("x1", 0).attr("y1", 0).attr("x2", 0).attr("y2", 1);
    gP.append("stop").attr("offset", "0%").attr("stop-color", gain).attr("stop-opacity", 0.25);
    gP.append("stop").attr("offset", "100%").attr("stop-color", gain).attr("stop-opacity", 0.02);

    const gN = defs.append("linearGradient").attr("id", "grad-eq-neg").attr("x1", 0).attr("y1", 0).attr("x2", 0).attr("y2", 1);
    gN.append("stop").attr("offset", "0%").attr("stop-color", loss).attr("stop-opacity", 0.02);
    gN.append("stop").attr("offset", "100%").attr("stop-color", loss).attr("stop-opacity", 0.24);

    const yTicks = y.ticks(5);
    svg.selectAll(".gy").data(yTicks).join("line")
      .attr("class", "grid-line").attr("x1", M.l).attr("x2", w - M.r)
      .attr("y1", (d) => y(d)).attr("y2", (d) => y(d));
    svg.selectAll(".yt").data(yTicks).join("text")
      .attr("class", "axis-text").attr("x", M.l - 8).attr("y", (d) => y(d) + 3.5)
      .attr("text-anchor", "end").text((d) => (d < 0 ? "-$" : "$") + Math.abs(d).toFixed(0));
    svg.append("line").attr("class", "zero-line").attr("x1", M.l).attr("x2", w - M.r).attr("y1", y0).attr("y2", y0);
    svg.selectAll(".xt").data(x.ticks(5)).join("text")
      .attr("class", "axis-text").attr("x", (d) => x(d)).attr("y", h - 5)
      .attr("text-anchor", "middle").text((d) => fmtHm(d));

    const gRev = svg.append("g").attr("mask", "url(#mask-eq-reveal)");
    eqHorizon.areaPos = gRev.append("path").attr("fill", "url(#grad-eq-pos)").attr("clip-path", "url(#clip-eq-pos)");
    eqHorizon.areaNeg = gRev.append("path").attr("fill", "url(#grad-eq-neg)").attr("clip-path", "url(#clip-eq-neg)");
    eqHorizon.linePos = gRev.append("path").attr("fill", "none").attr("stroke", gain).attr("stroke-width", 2).attr("clip-path", "url(#clip-eq-pos)");
    eqHorizon.lineNeg = gRev.append("path").attr("fill", "none").attr("stroke", loss).attr("stroke-width", 2).attr("clip-path", "url(#clip-eq-neg)");

    eqHorizon.dot = svg.append("circle").attr("r", 3.8).attr("stroke", cssVar("--canvas")).attr("stroke-width", 1.5);
    eqHorizon.lbl = svg.append("text").attr("class", "val-label");

    const bisect = d3.bisector((d) => d.ts).left;
    const vline = svg.append("line").attr("y1", M.t).attr("y2", h - M.b).attr("stroke", cssVar("--rule-strong")).attr("stroke-dasharray", "3 3").style("display", "none");
    svg.append("rect").attr("x", M.l).attr("y", M.t).attr("width", iw).attr("height", ih).attr("fill", "transparent")
      .on("mousemove", (evt) => {
        const cp = eqHorizon.pts;
        if (!cp.length) return;
        const [mx] = d3.pointer(evt);
        const i = Math.min(cp.length - 1, Math.max(0, bisect(cp, x.invert(mx))));
        const d = cp[i];
        if (!d) return;
        vline.style("display", null).attr("x1", x(d.ts)).attr("x2", x(d.ts));
        showTip(evt, `<div class="tip-title">${fmtTs(d.ts, true)}</div>Equity: <b>${fmtUsd(d.pnl)}</b>`);
      })
      .on("mouseleave", () => { vline.style("display", "none"); hideTip(); });
  }

  const { x, y, y0 } = eqHorizon;
  eqHorizon.pts = pts;
  const area = d3.area().x((d) => x(d.ts)).y0(y0).y1((d) => y(d.pnl));
  const line = d3.line().x((d) => x(d.ts)).y((d) => y(d.pnl));
  eqHorizon.areaPos.datum(pts).attr("d", area);
  eqHorizon.areaNeg.datum(pts).attr("d", area);
  eqHorizon.linePos.datum(pts).attr("d", line);
  eqHorizon.lineNeg.datum(pts).attr("d", line);

  const col = last.pnl >= 0 ? gain : loss;
  eqHorizon.dot.attr("fill", col);
  eqHorizon.lbl.attr("fill", col).text(fmtUsd(last.pnl, 0));
  eqHorizon.targetX = x(last.ts);
  eqHorizon.targetY = y(last.pnl);
  startEqAnimLoop();
}

// ---------------------------------------------------------------- D3 Chart 3: True Financial Waterfall (Cumulative Bars + Centered Nodes)

let rtPrevKey = "";
let rtPrevCount = 0;

function drawRoundTripWaterfall() {
  const fills = S.ouch.filter((o) => o.dir === "tx" && o.type === "E");
  const trips = [];
  let openBuy = null, running = 0;
  for (const f of fills) {
    if (f.side === "B") openBuy = f;
    else if (f.side === "S" && openBuy) {
      const prevCum = running;
      const pnl = ((f.price - openBuy.price) * f.qty) / 1e4;
      running += pnl;
      trips.push({
        idx: trips.length + 1, buyPx: openBuy.price / 1e4, sellPx: f.price / 1e4,
        qty: f.qty, pnl, prevCum, cum: running, ts: f.ts,
      });
      openBuy = null;
    }
  }

  const box = $("ch-fills");
  const rect = box.getBoundingClientRect();
  const rw = Math.floor(rect.width) || 400;
  const rh = Math.floor(rect.height) || 210;
  const theme = document.documentElement.dataset.theme || "light";
  const key = `${rw}|${rh}|${theme}|${trips.length}|${trips.length ? trips[trips.length - 1].ts : 0}`;
  if (key === rtPrevKey) return;
  const newlyAdded = trips.length > rtPrevCount ? trips.length : -1;
  rtPrevKey = key;
  rtPrevCount = trips.length;

  const { svg, w, h } = initSvg("ch-fills", 210);
  const M = { l: 50, r: 54, t: 24, b: 28 };

  const gain = cssVar("--gain"), loss = cssVar("--loss"), cumCol = cssVar("--cum");
  const gainSoft = cssVar("--gain-soft"), lossSoft = cssVar("--loss-soft");

  $("leg-rt").innerHTML =
    `<span><svg width="10" height="10"><rect x="1" y="1" width="8" height="8" rx="1.5" fill="${gainSoft}" stroke="${gain}" stroke-width="1.4"/></svg>Win</span>` +
    `<span><svg width="10" height="10"><rect x="1" y="1" width="8" height="8" rx="1.5" fill="${lossSoft}" stroke="${loss}" stroke-width="1.4"/></svg>Loss</span>` +
    `<span><svg width="14" height="10"><line x1="0" y1="5" x2="14" y2="5" stroke="${cumCol}" stroke-width="1.6"/><circle cx="7" cy="5" r="2.6" fill="${cssVar("--canvas")}" stroke="${cumCol}" stroke-width="1.5"/></svg>Cumulative</span>`;

  $("rt-summary-tag").textContent = trips.length ? `${trips.length} trades` : "";
  if (!trips.length) { drawEmpty(svg, w, h, "Awaiting completed Buy → Sell cycles"); return; }

  const totalSlots = Math.max(9, S.bounds && S.bounds.rt_count > 0 ? S.bounds.rt_count : 0, trips.length);
  const xDomain = d3.range(1, totalSlots + 1);
  const x = d3.scaleBand().domain(xDomain).range([M.l, w - M.r]).padding(0.38);

  const allVals = trips.flatMap((d) => [d.prevCum, d.cum, 0]);
  const yMin = S.bounds ? Math.min(0, S.bounds.rt_min) : d3.min(allVals);
  const yMax = S.bounds ? Math.max(0, S.bounds.rt_max) : d3.max(allVals);
  const pad = Math.max((yMax - yMin) * 0.22, 45);
  const y = d3.scaleLinear().domain([yMin - pad, yMax + pad]).nice().range([h - M.b, M.t]);
  const y0 = y(0);

  const yTicks = y.ticks(5);
  svg.selectAll(".gy").data(yTicks).join("line")
    .attr("class", "grid-line").attr("x1", M.l).attr("x2", w - M.r)
    .attr("y1", (d) => y(d)).attr("y2", (d) => y(d));
  svg.selectAll(".yt").data(yTicks).join("text")
    .attr("class", "axis-text").attr("x", M.l - 8).attr("y", (d) => y(d) + 3.5)
    .attr("text-anchor", "end").text((d) => (d < 0 ? "-$" : "$") + Math.abs(d).toFixed(0));
  svg.append("line").attr("class", "zero-line").attr("x1", M.l).attr("x2", w - M.r).attr("y1", y0).attr("y2", y0);

  // Subtle horizontal bridge connectors from each bar's end (cum) to the next bar's start (prevCum)
  for (let i = 0; i < trips.length - 1; i++) {
    const a = trips[i], b = trips[i + 1];
    svg.append("line")
      .attr("x1", x(a.idx) + x.bandwidth())
      .attr("x2", x(b.idx))
      .attr("y1", y(a.cum))
      .attr("y2", y(a.cum))
      .attr("stroke", cssVar("--rule-strong"))
      .attr("stroke-dasharray", "2 2")
      .attr("stroke-width", 1);
  }

  // Floating waterfall bars: each bar spans [prevCum -> cum] so the dot sits dead-center on its ending edge!
  const gBars = svg.selectAll(".rt-bar").data(trips).join("g").style("cursor", "pointer");

  gBars.append("rect")
    .attr("class", (d) => (d.idx === newlyAdded ? "rt-bar-anim" : null))
    .attr("x", (d) => x(d.idx))
    .attr("width", x.bandwidth())
    .attr("y", (d) => Math.min(y(d.prevCum), y(d.cum)))
    .attr("height", (d) => Math.max(3, Math.abs(y(d.cum) - y(d.prevCum))))
    .attr("rx", 3)
    .attr("fill", (d) => (d.pnl >= 0 ? gainSoft : lossSoft))
    .attr("stroke", (d) => (d.pnl >= 0 ? gain : loss))
    .attr("stroke-width", 1.25);

  // Clean cumulative polyline connecting the exact center of each bar's ending edge
  const cumLine = d3.line()
    .x((d) => x(d.idx) + x.bandwidth() / 2)
    .y((d) => y(d.cum));
  svg.append("path").datum(trips).attr("d", cumLine)
    .attr("fill", "none").attr("stroke", cumCol).attr("stroke-width", 1.5).attr("opacity", 0.55);

  // Centered cumulative nodes sitting directly on each bar's ending edge (cum)
  svg.selectAll(".cum-dot").data(trips).join("circle")
    .attr("cx", (d) => x(d.idx) + x.bandwidth() / 2)
    .attr("cy", (d) => y(d.cum))
    .attr("r", 3.6)
    .attr("fill", cssVar("--canvas"))
    .attr("stroke", cumCol)
    .attr("stroke-width", 1.8);

  // Per-trade delta labels cleanly positioned outside the ending edge (zero collision with dots or bars!)
  if (totalSlots <= 14) {
    gBars.append("text")
      .attr("x", (d) => x(d.idx) + x.bandwidth() / 2)
      .attr("y", (d) => (d.pnl >= 0 ? y(d.cum) - 10 : y(d.cum) + 17))
      .attr("text-anchor", "middle")
      .attr("class", "val-label")
      .attr("fill", (d) => (d.pnl >= 0 ? gain : loss))
      .text((d) => (d.pnl >= 0 ? "+" : "-") + "$" + Math.abs(Math.round(d.pnl)));
  }

  gBars
    .on("mousemove", (evt, d) => {
      showTip(evt, `<div class="tip-title">Round Trip #${d.idx} · ${fmtTs(d.ts)}</div>` +
        `Buy $${d.buyPx.toFixed(2)} → Sell $${d.sellPx.toFixed(2)}<br>` +
        `Trade: <b>${fmtUsd(d.pnl)}</b> · Cumulative: <b>${fmtUsd(d.cum)}</b>`);
    })
    .on("mouseleave", hideTip);

  // Right-edge cumulative total tag hugging the terminal node (with right-margin clamp)
  const lastT = trips[trips.length - 1];
  const lastNodeX = x(lastT.idx) + x.bandwidth() / 2;
  svg.append("text").attr("x", lastNodeX + 12).attr("y", y(lastT.cum) + 3.5)
    .attr("class", "val-label").attr("fill", cumCol).text(fmtUsd(lastT.cum, 0));

  // Unclipped X-axis trip labels across full constant day domain
  const step = Math.max(1, Math.ceil(totalSlots / 12));
  svg.selectAll(".xt").data(xDomain.filter((_, i) => i % step === 0)).join("text")
    .attr("class", "axis-text")
    .attr("x", (d) => x(d) + x.bandwidth() / 2)
    .attr("y", h - 6).attr("text-anchor", "middle").text((d) => "#" + d);
}

// ---------------------------------------------------------------- Compact Inline FPGA State Bar

function drawStateResidence(xr) {
  const { svg, w, h } = initSvg("ch-states", 28);
  const vis = S.series.filter((p) => p[0] >= xr[0] && p[0] <= xr[1]);
  if (!vis.length) return;

  const palette = [
    "#cbd5e1", // IDLE
    "#0d9488", // BUY_WORKING
    "#d97706", // CANCEL_BUY
    "#059669", // LONG
    "#e11d48", // SELL_WORKING
    "#dc2626", // CANCEL_SELL
  ];

  const counts = new Array(6).fill(0);
  for (const p of vis) { const st = p[8] || 0; if (st >= 0 && st < 6) counts[st]++; }
  const total = vis.length;
  const lastSt = vis[vis.length - 1][8] || 0;
  $("state-now-tag").textContent = STATE_NAMES[lastSt] || String(lastSt);

  const segs = counts.map((c, i) => ({ state: i, name: STATE_SHORT[i], full: STATE_NAMES[i], count: c, pct: (c / total) * 100 }))
    .filter((d) => d.count > 0);

  const barY = Math.floor((h - 10) / 2), barH = 10;
  let curX = 0;
  for (const seg of segs) {
    const sw = Math.max(2, (seg.pct / 100) * w);
    svg.append("rect")
      .attr("x", curX).attr("y", barY).attr("width", Math.max(0, sw - 2)).attr("height", barH).attr("rx", 2)
      .attr("fill", palette[seg.state])
      .on("mousemove", (evt) => showTip(evt, `<div class="tip-title">${seg.full}</div>${seg.pct.toFixed(1)}% (${fmtInt(seg.count)} frames)`))
      .on("mouseleave", hideTip);
    curX += sw;
  }

  const visibleSegs = segs.filter((s) => s.pct >= 0.5);
  $("fpga-inline-meta").innerHTML = visibleSegs
    .map((s) => `<span class="state-key"><i style="background:${palette[s.state]}"></i>${s.name} ${s.pct.toFixed(0)}%</span>`)
    .join("");
}

function drawCharts() {
  const xr = xRange();
  drawPriceRibbon(xr);
  drawPnlHorizon(xr);
  drawRoundTripWaterfall();
  drawStateResidence(xr);
}

// ---------------------------------------------------------------- Telemetry Strip & Header

function drawStatus() {
  $("hdr-ticker").textContent = S.ticker;
  const txt = $("status-text");
  const hasFault = S.telem && (S.telem.flags & 8);

  if (!S.connected) {
    txt.hidden = false;
    txt.textContent = "OFFLINE";
    return;
  }
  if (hasFault) {
    txt.hidden = false;
    txt.textContent = "FAULT " + (FAULT_NAMES[S.telem.fault] || S.telem.fault);
    return;
  }
  txt.hidden = true;
}

function drawTiles() {
  const s = S.stats || {};
  const pos = s.pos || 0, t = S.telem;
  const mid = t && (t.flags & 6) === 6 ? (t.bid + t.ask) / 2 : 0;
  const pnl = s.cash_px4 != null ? (pos === 0 ? s.cash_px4 / 1e4 : (mid ? (s.cash_px4 + pos * mid) / 1e4 : null)) : null;

  const pnlEl = $("kpi-pnl");
  pnlEl.textContent = pnl == null ? "—" : fmtUsd(pnl);
  pnlEl.className = "hero-val " + (pnl == null ? "" : pnl >= 0 ? "pos" : "neg");

  $("kpi-lat").textContent = s.lat_n ? (s.lat_avg / 1000).toFixed(2) + " µs" : "—";
  $("kpi-pos").textContent = `${fmtInt(pos)} sh`;
  $("kpi-fills").textContent = fmtInt(s.fills || 0);
  $("kpi-orders").textContent = `${fmtInt(s.enters || 0)} / ${fmtInt(s.cancels || 0)}`;
  $("kpi-clock").textContent = fmtTs(s.ts);

  const frac = s.records ? s.rec / s.records : 0;
  $("replay-progress").firstElementChild.style.width = (frac * 100).toFixed(1) + "%";
}

function drawFpga() {
  const t = S.telem;
  const rows = !t ? [["Telemetry", "Waiting for SFP2 frames…"]] : [
    ["Trading Gate", t.flags & 16 ? "ENABLED" : "OFF"],
    ["Decision State", STATE_NAMES[t.state] || t.state],
    ["Hardware Position", fmtInt(t.pos) + " sh"],
    ["Best Bid / Ask", `${t.flags & 2 ? "$" + fmtPx(t.bid, 2) : "–"} / ${t.flags & 4 ? "$" + fmtPx(t.ask, 2) : "–"}`],
    ["Live Spread", t.spread ? ((t.spread / 100).toFixed(1) + "¢") : "–"],
    ["Queue Ahead / Behind", `${fmtInt(t.before)} / ${fmtInt(t.after)} sh`],
    ["Interval Volume", fmtInt(t.vol) + " sh"],
    ["Fault Register", t.flags & 8 ? `${FAULT_NAMES[t.fault] || t.fault}` : "OK (0)"],
    ["ITCH Timestamp", fmtTs(t.ts, true)],
  ];
  $("fpga-kv").innerHTML = rows.map(([k, v]) => `<div class="kv-item"><dt>${k}</dt><dd>${v}</dd></div>`).join("");
}

function fillControls() {
  const s = S.stats;
  if (!s || S.controlsFilled) return;
  S.controlsFilled = true;
  const sp = $("speed");
  if ([...sp.options].some((o) => Number(o.value) === s.speed)) sp.value = String(s.speed);
  $("maxpps").value = s.max_pps || 0;
  if (s.open_ts) $("openat").value = fmtTs(s.open_ts);
}

function prependRows(tbody, html, max) {
  if (!html) return;
  tbody.insertAdjacentHTML("afterbegin", html);
  while (tbody.rows.length > max) tbody.deleteRow(-1);
}

function itchRows(list) {
  return list.slice().reverse().map((e) =>
    `<tr class="${e.inj ? "inj" : ""}"><td>${e.inj ? "inj" : fmtInt(e.i)}</td><td>${fmtTs(e.ts, true)}</td>` +
    `<td>${e.type}${e.event ? " " + e.event : ""}</td><td>${e.ref ?? ""}</td><td>${e.side ?? ""}</td>` +
    `<td class="num">${e.shares != null ? fmtInt(e.shares) : ""}</td><td class="num">${e.price ? "$" + fmtPx(e.price, 2) : ""}</td></tr>`
  ).join("");
}

function ouchRows(list) {
  return list.slice().reverse().map((o) => {
    const cls = o.type === "E" ? (o.side === "B" ? "fill-buy" : "fill-sell") : "";
    return `<tr class="${cls}"><td class="dir-${o.dir}"></td><td>${fmtTs(o.ts, true)}</td><td>${o.type} ${OUCH_NAMES[o.type] || ""}</td>` +
      `<td class="num">${o.token}</td><td>${o.side === "-" ? "" : o.side}</td><td class="num">${fmtInt(o.qty)}</td>` +
      `<td class="num">${o.price ? "$" + fmtPx(o.price, 2) : ""}</td><td class="num">${fmtInt(o.pos)}</td></tr>`;
  }).join("");
}

function log(text, err) {
  const t = new Date().toLocaleTimeString();
  prependRows($("t-log").tBodies[0], `<tr class="${err ? "err" : ""}"><td>${t}</td><td>${text}</td></tr>`, LOG_ROWS);
}

function onOther(e) {
  const bar = $("load-progress");
  switch (e.ev) {
    case "reply": if (!e.ok) log(`${e.cmd}: ${e.error}`, true); else if (e.cmd !== "status") log(`${e.cmd}: ok`); break;
    case "state": log(`replay ${e.state}`); break;
    case "conn": S.connected = e.up; log(e.up ? "connected" : "disconnected", !e.up); break;
    case "loaded":
      bar.hidden = true;
      S.ticker = e.ticker || "—";
      $("loaded-info").textContent = `${e.path} · ${fmtInt(e.records)} msgs`;
      log(`loaded ${fmtInt(e.records)} records of ${e.ticker}`); break;
    case "load": case "import":
      if (e.state === "error") { bar.hidden = true; log("import: " + e.error, true); return; }
      if (e.state === "done") { log(`import done: ${fmtInt(e.records)}`); loadFiles(); return; }
      bar.hidden = false;
      bar.firstElementChild.style.width = ((e.progress || 0) * 100).toFixed(1) + "%";
      bar.lastElementChild.textContent = `${((e.progress || 0) * 100).toFixed(0)}%`; break;
    case "clear": S.series = []; S.ouch = []; $("t-ouch").tBodies[0].innerHTML = ""; break;
    default: break;
  }
}

function takeTelem(t) {
  if (!t) return;
  if (t.seq !== S.telemSeq) { S.telemSeq = t.seq; S.telemSeenAt = Date.now(); }
  S.telem = t;
}

function onSnapshot(d) {
  S.series = d.series; S.ouch = d.ouch; S.connected = d.connected; S.demo = d.demo;
  S.bounds = d.bounds || null;
  S.stats = d.last.stats || null;
  takeTelem(d.last.telem);
  document.querySelectorAll("#card-source button, #card-fpga button, #wholemkt, #startat").forEach((b) => { b.disabled = S.demo; });
  $("t-itch").tBodies[0].innerHTML = itchRows(d.itch.slice(-ITCH_ROWS));
  $("t-ouch").tBodies[0].innerHTML = ouchRows(d.ouch.slice(-OUCH_ROWS));
  if (d.last.loaded) onOther(d.last.loaded);
  fillControls();
  redraw();
}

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
function redraw() {
  if (drawPending || PRE.data) return;
  drawPending = true;
  requestAnimationFrame(() => {
    drawPending = false;
    drawStatus(); drawTiles(); drawFpga(); drawCharts();
  });
}

function connect() {
  const es = new EventSource("/events");
  es.addEventListener("snapshot", (m) => onSnapshot(JSON.parse(m.data)));
  es.addEventListener("batch", (m) => onBatch(JSON.parse(m.data)));
  es.onerror = () => { S.connected = false; drawStatus(); };
}

async function post(url, body) {
  try {
    const r = await fetch(url, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
    const j = await r.json();
    if (j.error) log(`${body.cmd || "import"}: ${j.error}`, true);
  } catch (e) { log("server unreachable: " + e, true); }
}

const cmd = (c, extra) => post("/api/cmd", Object.assign({ cmd: c }, extra || {}));

async function loadFiles() {
  const r = await fetch("/api/files").then((x) => x.json()).catch(() => ({ files: [] }));
  const opts = (fs) => fs.map((f) => `<option value="${f.path}">${f.name} (${(f.size / 1e6).toFixed(1)} MB)</option>`).join("");
  $("file").innerHTML = opts(r.files) || "<option value=''>no files</option>";
  $("imp-file").innerHTML = opts(r.files.filter((f) => f.name.endsWith(".gz"))) || "<option value=''>no .gz files</option>";
}

function timeToSec(v) {
  if (!v) return 0;
  const [h, m, s] = v.split(":").map(Number);
  return h * 3600 + m * 60 + (s || 0);
}

// Connect each dashboard control to playback or to a host command.
function bindControls() {
  $("btn-toggle-controls").onclick = () => { $("controls-drawer").hidden = !$("controls-drawer").hidden; redraw(); };
  $("btn-load").onclick = () => cmd("load", {
    path: $("file").value,
    ticker: $("ticker").value.trim().toUpperCase(),
    whole_market: $("wholemkt").checked ? 1 : 0,
    start_at: timeToSec($("startat").value),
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
  document.querySelectorAll("#range button").forEach((b) => {
    b.onclick = () => {
      document.querySelectorAll("#range button").forEach((x) => x.classList.toggle("on", x === b));
      S.range = Number(b.dataset.r);
      redraw();
    };
  });
  document.querySelectorAll("#tape-tabs .tab").forEach((b) => {
    b.onclick = () => {
      document.querySelectorAll("#tape-tabs .tab").forEach((x) => x.classList.toggle("on", x === b));
      const target = b.dataset.tab;
      ["ouch", "itch", "regs", "log"].forEach((name) => { $("pane-" + name).hidden = name !== target; });
    };
  });
  $("theme").onclick = () => {
    const cur = document.documentElement.dataset.theme || "light";
    document.documentElement.dataset.theme = cur === "light" ? "dark" : "light";
    if (PRE.data) { PRE.buildAll(); } else { redraw(); }
  };
  window.addEventListener("resize", () => {
    if (PRE.data) { PRE.buildAll(); } else { redraw(); }
  });
  setInterval(() => { if (!PRE.data) drawStatus(); }, 2000);
}

// ---------------------------------------------------------------- Precomputed Zero-Jank 60/120fps Playback Engine

const RECORDED_DAY_MS = 7_500;
const RECORDED_HOLD_MS = 500;

const PRE = {
  data: null,
  startTime: 0,
  lastFrameT: 0,
  rafId: null,
  // Cached SVG handles (built ONCE per layout/theme; zero DOM rebuild per frame!)
  p: null,
  e: null,
  rt: null,
  st: null,
  curAskY: null, curBidY: null, curEqY: null,
  curPFeather: 0, curEFeather: 0,
  lastText: {},
  lastShownTrips: -1,
  lastShownFills: -1,
  runningPeak: 0,

  setText(id, val) {
    if (this.lastText[id] === val) return;
    this.lastText[id] = val;
    const el = $(id);
    if (el) el.textContent = val;
  },

  buildAll() {
    const D = this.data;
    if (!D || !D.pts.length) return;
    const B = D.bounds;
    const xr = [B.x0, B.x1];
    const bidCol = cssVar("--bid"), askCol = cssVar("--ask");
    const gainCol = cssVar("--gain"), lossCol = cssVar("--loss"), cumCol = cssVar("--cum");
    const gainSoft = cssVar("--gain-soft"), lossSoft = cssVar("--loss-soft");
    const canvasCol = cssVar("--canvas");

    $("hdr-ticker").textContent = D.ticker || "—";
    $("status-text").hidden = true;
    document.querySelectorAll("#card-source button, #card-fpga button, #wholemkt, #startat").forEach((b) => { b.disabled = true; });
    $("loaded-info").textContent = `${D.path} · ${fmtInt(D.records)} msgs`;

    // Populate below-the-fold tape tables ONCE (zero table churn during animation!)
    if (!this.tablesPopulated) {
      this.tablesPopulated = true;
      $("t-ouch").tBodies[0].innerHTML = ouchRows(D.ouch || []);
      $("t-itch").tBodies[0].innerHTML = itchRows(D.itch || []);
      $("fpga-kv").innerHTML = [
        ["Ticker", D.ticker], ["Records", fmtInt(D.records)], ["Trades", fmtInt(D.trips.length)],
        ["Fills", fmtInt(D.fills.length)], ["Avg Latency", (D.lat_avg / 1000).toFixed(2) + " µs"],
        ["Mode", "Precomputed 60fps"],
      ].map(([k, v]) => `<div class="kv-item"><dt>${k}</dt><dd>${v}</dd></div>`).join("");
    }

    // ---- 1. Build EXECUTION TAPE SVG ONCE ----
    {
      const { svg, w, h } = initSvg("ch-price", 310);
      const M = { l: 68, r: 66, t: 12, b: 22 };
      const iw = w - M.l - M.r, ih = h - M.t - M.b;

      $("leg-price").innerHTML =
        `<span><svg width="14" height="10"><rect x="0" y="2" width="14" height="6" rx="1" fill="${askCol}" opacity="0.22"/><line x1="0" y1="2" x2="14" y2="2" stroke="${askCol}" stroke-width="1.5"/><line x1="0" y1="8" x2="14" y2="8" stroke="${bidCol}" stroke-width="1.5"/></svg>Bid–Ask</span>` +
        `<span><svg width="10" height="10"><polygon points="5,1 9.5,9 0.5,9" fill="${gainCol}"/></svg>Buy Fill</span>` +
        `<span><svg width="10" height="10"><polygon points="5,9 9.5,1 0.5,1" fill="${lossCol}"/></svg>Sell Fill</span>`;

      const span = Math.max(B.px_max - B.px_min, 0.5);
      const x = d3.scaleLinear().domain(xr).range([M.l, w - M.r]);
      const y = d3.scaleLinear().domain([B.px_min - span * 0.22, B.px_max + span * 0.12]).range([h - M.b, M.t]).clamp(true);

      const yTicks = y.ticks(5);
      svg.selectAll(".gy").data(yTicks).join("line")
        .attr("class", "grid-line").attr("x1", M.l).attr("x2", w - M.r).attr("y1", (d) => y(d)).attr("y2", (d) => y(d));
      svg.selectAll(".yt").data(yTicks).join("text")
        .attr("class", "axis-text").attr("x", M.l - 10).attr("y", (d) => y(d) + 3.5).attr("text-anchor", "end").text((d) => "$" + d.toFixed(2));
      svg.selectAll(".xt").data(x.ticks(6)).join("text")
        .attr("class", "axis-text").attr("x", (d) => x(d)).attr("y", h - 4).attr("text-anchor", "middle").text((d) => fmtHm(d));

      const defs = svg.append("defs");
      const fadeG = defs.append("linearGradient").attr("id", "prePriceFade").attr("x1", "0%").attr("y1", "0%").attr("x2", "100%").attr("y2", "0%");
      fadeG.append("stop").attr("offset", "0%").attr("stop-color", "#ffffff").attr("stop-opacity", 1);
      fadeG.append("stop").attr("offset", "65%").attr("stop-color", "#ffffff").attr("stop-opacity", 0.72);
      fadeG.append("stop").attr("offset", "100%").attr("stop-color", "#ffffff").attr("stop-opacity", 0.30);

      const mask = defs.append("mask").attr("id", "prePriceMask").attr("maskUnits", "userSpaceOnUse")
        .attr("x", 0).attr("y", 0).attr("width", w).attr("height", h);
      const maskSolid = mask.append("rect").attr("x", M.l).attr("y", M.t - 12).attr("width", 0).attr("height", ih + 24).attr("fill", "#ffffff");
      const maskFade = mask.append("rect").attr("x", M.l).attr("y", M.t - 12).attr("width", 0).attr("height", ih + 24).attr("fill", "url(#prePriceFade)");

      const grad = defs.append("linearGradient").attr("id", "preRibbonGrad").attr("x1", 0).attr("y1", 0).attr("x2", 0).attr("y2", 1);
      grad.append("stop").attr("offset", "0%").attr("stop-color", askCol).attr("stop-opacity", 0.22);
      grad.append("stop").attr("offset", "100%").attr("stop-color", bidCol).attr("stop-opacity", 0.06);

      const gPlot = svg.append("g").attr("mask", "url(#prePriceMask)");
      const ribbon = d3.area().curve(d3.curveStepAfter).x((d) => x(d[0])).y0((d) => y(d[1])).y1((d) => y(d[2]));
      const bidLine = d3.line().curve(d3.curveStepAfter).x((d) => x(d[0])).y((d) => y(d[1]));
      const askLine = d3.line().curve(d3.curveStepAfter).x((d) => x(d[0])).y((d) => y(d[2]));
      gPlot.append("path").datum(D.pts).attr("d", ribbon).attr("fill", "url(#preRibbonGrad)");
      gPlot.append("path").datum(D.pts).attr("d", bidLine).attr("fill", "none").attr("stroke", bidCol).attr("stroke-width", 1.5);
      gPlot.append("path").datum(D.pts).attr("d", askLine).attr("fill", "none").attr("stroke", askCol).attr("stroke-width", 1.5);

      const fillEls = D.fills.map((f) => {
        const cx = x(f.ts), cy = y(f.price);
        const col = f.side === "B" ? gainCol : lossCol;
        const tri = f.side === "B"
          ? `M${cx},${cy - 7.5}L${cx - 6.5},${cy + 5}L${cx + 6.5},${cy + 5}Z`
          : `M${cx},${cy + 7.5}L${cx - 6.5},${cy - 5}L${cx + 6.5},${cy - 5}Z`;
        return svg.append("path").attr("class", "pre-fill").attr("d", tri).attr("fill", col)
          .attr("stroke", canvasCol).attr("stroke-width", 1.6).node();
      });

      const leadAsk = svg.append("line").attr("stroke", askCol).attr("stroke-width", 1).attr("stroke-dasharray", "2 3").attr("opacity", 0.45);
      const leadBid = svg.append("line").attr("stroke", bidCol).attr("stroke-width", 1).attr("stroke-dasharray", "2 3").attr("opacity", 0.32);
      const dotAsk = svg.append("circle").attr("r", 3).attr("fill", askCol).attr("stroke", canvasCol).attr("stroke-width", 1.2);
      const dotBid = svg.append("circle").attr("r", 3).attr("fill", bidCol).attr("stroke", canvasCol).attr("stroke-width", 1.2);
      const lblAsk = svg.append("text").attr("x", w - M.r + 8).attr("class", "val-label").attr("fill", askCol);
      const lblBid = svg.append("text").attr("x", w - M.r + 8).attr("class", "val-label").attr("fill", bidCol);

      // Hover crosshair
      const bisect = d3.bisector((d) => d[0]).left;
      const vline = svg.append("line").attr("y1", M.t).attr("y2", h - M.b).attr("stroke", cssVar("--rule-strong")).attr("stroke-dasharray", "3 3").style("display", "none");
      svg.append("rect").attr("x", M.l).attr("y", M.t).attr("width", iw).attr("height", ih).attr("fill", "transparent")
        .on("mousemove", (evt) => {
          const [mx] = d3.pointer(evt);
          const i = Math.min(D.pts.length - 1, Math.max(0, bisect(D.pts, x.invert(mx))));
          const d = D.pts[i];
          vline.style("display", null).attr("x1", x(d[0])).attr("x2", x(d[0]));
          showTip(evt, `<div class="tip-title">${fmtTs(d[0], true)}</div>Bid <b>$${d[1].toFixed(2)}</b> · Ask <b>$${d[2].toFixed(2)}</b> · ${((d[2] - d[1]) * 100).toFixed(0)}¢`);
        })
        .on("mouseleave", () => { vline.style("display", "none"); hideTip(); });

      this.p = { w, h, M, x, y, maskSolid, maskFade, fillEls, leadAsk, leadBid, dotAsk, dotBid, lblAsk, lblBid };
    }

    // ---- 2. Build EQUITY HORIZON SVG ONCE ----
    {
      const { svg, w, h } = initSvg("ch-pnl", 210);
      const M = { l: 52, r: 58, t: 14, b: 24 };
      const iw = w - M.l - M.r, ih = h - M.t - M.b;

      const yMin = Math.min(0, B.pnl_min), yMax = Math.max(0, B.pnl_max);
      const pad = Math.max((yMax - yMin) * 0.14, 15);
      const x = d3.scaleLinear().domain(xr).range([M.l, w - M.r]);
      const y = d3.scaleLinear().domain([yMin - pad, yMax + pad]).nice().range([h - M.b, M.t]);
      const y0 = y(0);

      const defs = svg.append("defs");
      const fadeG = defs.append("linearGradient").attr("id", "preEqFade").attr("x1", "0%").attr("y1", "0%").attr("x2", "100%").attr("y2", "0%");
      fadeG.append("stop").attr("offset", "0%").attr("stop-color", "#ffffff").attr("stop-opacity", 1);
      fadeG.append("stop").attr("offset", "65%").attr("stop-color", "#ffffff").attr("stop-opacity", 0.72);
      fadeG.append("stop").attr("offset", "100%").attr("stop-color", "#ffffff").attr("stop-opacity", 0.30);

      const mask = defs.append("mask").attr("id", "preEqMask").attr("maskUnits", "userSpaceOnUse")
        .attr("x", 0).attr("y", 0).attr("width", w).attr("height", h);
      const maskSolid = mask.append("rect").attr("x", M.l).attr("y", M.t - 8).attr("width", 0).attr("height", ih + 16).attr("fill", "#ffffff");
      const maskFade = mask.append("rect").attr("x", M.l).attr("y", M.t - 8).attr("width", 0).attr("height", ih + 16).attr("fill", "url(#preEqFade)");

      defs.append("clipPath").attr("id", "preEqPos").append("rect").attr("x", M.l).attr("y", M.t).attr("width", iw).attr("height", Math.max(0, y0 - M.t));
      defs.append("clipPath").attr("id", "preEqNeg").append("rect").attr("x", M.l).attr("y", y0).attr("width", iw).attr("height", Math.max(0, h - M.b - y0));

      const gP = defs.append("linearGradient").attr("id", "preEqGradP").attr("x1", 0).attr("y1", 0).attr("x2", 0).attr("y2", 1);
      gP.append("stop").attr("offset", "0%").attr("stop-color", gainCol).attr("stop-opacity", 0.25);
      gP.append("stop").attr("offset", "100%").attr("stop-color", gainCol).attr("stop-opacity", 0.02);
      const gN = defs.append("linearGradient").attr("id", "preEqGradN").attr("x1", 0).attr("y1", 0).attr("x2", 0).attr("y2", 1);
      gN.append("stop").attr("offset", "0%").attr("stop-color", lossCol).attr("stop-opacity", 0.02);
      gN.append("stop").attr("offset", "100%").attr("stop-color", lossCol).attr("stop-opacity", 0.24);

      const yTicks = y.ticks(5);
      svg.selectAll(".gy").data(yTicks).join("line")
        .attr("class", "grid-line").attr("x1", M.l).attr("x2", w - M.r).attr("y1", (d) => y(d)).attr("y2", (d) => y(d));
      svg.selectAll(".yt").data(yTicks).join("text")
        .attr("class", "axis-text").attr("x", M.l - 8).attr("y", (d) => y(d) + 3.5).attr("text-anchor", "end").text((d) => (d < 0 ? "-$" : "$") + Math.abs(d).toFixed(0));
      svg.append("line").attr("class", "zero-line").attr("x1", M.l).attr("x2", w - M.r).attr("y1", y0).attr("y2", y0);
      svg.selectAll(".xt").data(x.ticks(5)).join("text")
        .attr("class", "axis-text").attr("x", (d) => x(d)).attr("y", h - 5).attr("text-anchor", "middle").text((d) => fmtHm(d));

      const area = d3.area().x((d) => x(d[0])).y0(y0).y1((d) => y(d[3]));
      const line = d3.line().x((d) => x(d[0])).y((d) => y(d[3]));
      const gRev = svg.append("g").attr("mask", "url(#preEqMask)");
      gRev.append("path").datum(D.pts).attr("d", area).attr("fill", "url(#preEqGradP)").attr("clip-path", "url(#preEqPos)");
      gRev.append("path").datum(D.pts).attr("d", area).attr("fill", "url(#preEqGradN)").attr("clip-path", "url(#preEqNeg)");
      gRev.append("path").datum(D.pts).attr("d", line).attr("fill", "none").attr("stroke", gainCol).attr("stroke-width", 2).attr("clip-path", "url(#preEqPos)");
      gRev.append("path").datum(D.pts).attr("d", line).attr("fill", "none").attr("stroke", lossCol).attr("stroke-width", 2).attr("clip-path", "url(#preEqNeg)");

      const dot = svg.append("circle").attr("r", 3.8).attr("stroke", canvasCol).attr("stroke-width", 1.5);
      const lbl = svg.append("text").attr("class", "val-label");

      // Hover crosshair
      const bisectEq = d3.bisector((d) => d[0]).left;
      const vlineEq = svg.append("line").attr("y1", M.t).attr("y2", h - M.b).attr("stroke", cssVar("--rule-strong")).attr("stroke-dasharray", "3 3").style("display", "none");
      svg.append("rect").attr("x", M.l).attr("y", M.t).attr("width", iw).attr("height", ih).attr("fill", "transparent")
        .on("mousemove", (evt) => {
          const [mx] = d3.pointer(evt);
          const i = Math.min(D.pts.length - 1, Math.max(0, bisectEq(D.pts, x.invert(mx))));
          const d = D.pts[i];
          vlineEq.style("display", null).attr("x1", x(d[0])).attr("x2", x(d[0]));
          showTip(evt, `<div class="tip-title">${fmtTs(d[0], true)}</div>Net P&amp;L <b>${fmtUsd(d[3])}</b>`);
        })
        .on("mouseleave", () => { vlineEq.style("display", "none"); hideTip(); });

      this.e = { w, h, M, x, y, maskSolid, maskFade, dot, lbl, gainCol, lossCol };
    }

    // ---- 3. Build ROUND-TRIP EDGE WATERFALL SVG ONCE ----
    {
      const { svg, w, h } = initSvg("ch-fills", 210);
      const M = { l: 50, r: 54, t: 24, b: 28 };

      $("leg-rt").innerHTML =
        `<span><svg width="10" height="10"><rect x="1" y="1" width="8" height="8" rx="1.5" fill="${gainSoft}" stroke="${gainCol}" stroke-width="1.4"/></svg>Win</span>` +
        `<span><svg width="10" height="10"><rect x="1" y="1" width="8" height="8" rx="1.5" fill="${lossSoft}" stroke="${lossCol}" stroke-width="1.4"/></svg>Loss</span>` +
        `<span><svg width="14" height="10"><line x1="0" y1="5" x2="14" y2="5" stroke="${cumCol}" stroke-width="1.6"/><circle cx="7" cy="5" r="2.6" fill="${canvasCol}" stroke="${cumCol}" stroke-width="1.5"/></svg>Cumulative</span>`;

      const totalSlots = Math.max(9, B.rt_count || D.trips.length);
      const xDomain = d3.range(1, totalSlots + 1);
      const x = d3.scaleBand().domain(xDomain).range([M.l, w - M.r]).padding(0.38);
      const yMin = Math.min(0, B.rt_min), yMax = Math.max(0, B.rt_max);
      const pad = Math.max((yMax - yMin) * 0.22, 45);
      const y = d3.scaleLinear().domain([yMin - pad, yMax + pad]).nice().range([h - M.b, M.t]);
      const y0 = y(0);

      const yTicks = y.ticks(5);
      svg.selectAll(".gy").data(yTicks).join("line")
        .attr("class", "grid-line").attr("x1", M.l).attr("x2", w - M.r).attr("y1", (d) => y(d)).attr("y2", (d) => y(d));
      svg.selectAll(".yt").data(yTicks).join("text")
        .attr("class", "axis-text").attr("x", M.l - 8).attr("y", (d) => y(d) + 3.5).attr("text-anchor", "end").text((d) => (d < 0 ? "-$" : "$") + Math.abs(d).toFixed(0));
      svg.append("line").attr("class", "zero-line").attr("x1", M.l).attr("x2", w - M.r).attr("y1", y0).attr("y2", y0);
      svg.selectAll(".xt").data(xDomain).join("text")
        .attr("class", "axis-text").attr("x", (d) => x(d) + x.bandwidth() / 2).attr("y", h - 6).attr("text-anchor", "middle").text((d) => "#" + d);

      const tripGroups = D.trips.map((d, idx) => {
        const g = svg.append("g").attr("class", "pre-trip");
        if (idx > 0) {
          const prev = D.trips[idx - 1];
          g.append("line").attr("x1", x(prev.idx) + x.bandwidth()).attr("x2", x(d.idx))
            .attr("y1", y(prev.cum)).attr("y2", y(prev.cum))
            .attr("stroke", cssVar("--rule-strong")).attr("stroke-dasharray", "2 2").attr("stroke-width", 1);
          g.append("line").attr("x1", x(prev.idx) + x.bandwidth() / 2).attr("x2", x(d.idx) + x.bandwidth() / 2)
            .attr("y1", y(prev.cum)).attr("y2", y(d.cum))
            .attr("stroke", cumCol).attr("stroke-width", 1.5).attr("opacity", 0.55);
        }
        g.append("rect").attr("x", x(d.idx)).attr("width", x.bandwidth())
          .attr("y", Math.min(y(d.prevCum), y(d.cum)))
          .attr("height", Math.max(3, Math.abs(y(d.cum) - y(d.prevCum))))
          .attr("rx", 3)
          .attr("fill", d.pnl >= 0 ? gainSoft : lossSoft)
          .attr("stroke", d.pnl >= 0 ? gainCol : lossCol).attr("stroke-width", 1.25)
          .style("cursor", "pointer")
          .on("mousemove", (evt) => showTip(evt, `<div class="tip-title">Round Trip #${d.idx} · ${fmtTs(d.ts)}</div>Buy $${d.buyPx.toFixed(2)} → Sell $${d.sellPx.toFixed(2)}<br>Trade: <b>${fmtUsd(d.pnl)}</b> · Cumulative: <b>${fmtUsd(d.cum)}</b>`))
          .on("mouseleave", hideTip);
        g.append("circle").attr("cx", x(d.idx) + x.bandwidth() / 2).attr("cy", y(d.cum))
          .attr("r", 3.6).attr("fill", canvasCol).attr("stroke", cumCol).attr("stroke-width", 1.8);
        g.append("text").attr("x", x(d.idx) + x.bandwidth() / 2)
          .attr("y", d.pnl >= 0 ? y(d.cum) - 10 : y(d.cum) + 17)
          .attr("text-anchor", "middle").attr("class", "val-label")
          .attr("fill", d.pnl >= 0 ? gainCol : lossCol)
          .text((d.pnl >= 0 ? "+" : "-") + "$" + Math.abs(Math.round(d.pnl)));
        return g.node();
      });

      const cumLbl = svg.append("text").attr("class", "val-label").attr("fill", cumCol).style("display", "none");
      this.rt = { x, y, tripGroups, cumLbl };
    }

    // ---- 4. Build Persistent FPGA STATE BAR ONCE ----
    {
      const { svg, w, h } = initSvg("ch-states", 28);
      const palette = ["#cbd5e1", "#0d9488", "#d97706", "#059669", "#e11d48", "#dc2626"];
      const barY = Math.floor((h - 10) / 2);
      const rects = palette.map((col) =>
        svg.append("rect").attr("y", barY).attr("height", 10).attr("rx", 2).attr("fill", col).attr("width", 0)
      );
      this.st = { w, rects, palette };
    }

    this.lastShownTrips = -1;
    this.lastShownFills = -1;
    this.curAskY = null;
    this.curBidY = null;
    this.curEqY = null;
  },

  // Animate one market day and briefly hold the result before repeating.
  start(data, dayDurationMs = 78_000, holdMs = 4_500) {
    this.data = data;
    this.buildAll();
    this.startTime = performance.now();
    this.lastFrameT = this.startTime;
    const bisect = d3.bisector((d) => d[0]).right;

    const frame = (now) => {
      const D = this.data;
      if (!D || !this.p || !this.e) return;
      const dt = Math.min(0.05, Math.max(0.001, (now - this.lastFrameT) / 1000));
      this.lastFrameT = now;

      const cycleMs = dayDurationMs + holdMs;
      const elapsed = (now - this.startTime) % cycleMs;
      const isHolding = elapsed >= dayDurationMs;
      const frac = Math.min(1, elapsed / dayDurationMs);

      const B = D.bounds;
      const curTs = B.x0 + frac * (B.x1 - B.x0);
      const idx = Math.min(D.pts.length - 1, Math.max(0, bisect(D.pts, curTs) - 1));
      const pt = D.pts[idx];
      const ptNext = D.pts[Math.min(D.pts.length - 1, idx + 1)];
      const segSpan = Math.max(1, ptNext[0] - pt[0]);
      const segT = ptNext === pt ? 0 : Math.min(1, Math.max(0, (curTs - pt[0]) / segSpan));

      // 1. Update EXECUTION TAPE feathered mask + exact curve-locked playhead (ZERO SVG rebuild!)
      const P = this.p;
      const headX = P.x(curTs);
      const tAskY = P.y(pt[2]), tBidY = P.y(pt[1]);
      // Exact lock to step-after SVG path (zero vertical detachment from step corners!)
      this.curAskY = tAskY;
      this.curBidY = tBidY;
      const tipX = headX;
      const targetPF = isHolding ? 0 : Math.min(38, Math.max(6, tipX - P.M.l));
      this.curPFeather += (targetPF - this.curPFeather) * (1 - Math.exp(-8 * dt));
      const solidPW = Math.max(0, tipX - this.curPFeather - P.M.l);
      P.maskSolid.attr("width", solidPW);
      P.maskFade.attr("x", P.M.l + solidPW).attr("width", Math.max(0, tipX - (P.M.l + solidPW)));

      const sepY = Math.abs(this.curBidY - this.curAskY) < 14 ? 7 : 0;
      const rxP = P.w - P.M.r;
      P.leadAsk.attr("x1", headX).attr("x2", rxP + 4).attr("y1", this.curAskY).attr("y2", this.curAskY);
      P.leadBid.attr("x1", headX).attr("x2", rxP + 4).attr("y1", this.curBidY).attr("y2", this.curBidY);
      P.dotAsk.attr("cx", headX).attr("cy", this.curAskY);
      P.dotBid.attr("cx", headX).attr("cy", this.curBidY);
      P.lblAsk.attr("y", this.curAskY - sepY + 3.5).text("$" + pt[2].toFixed(2));
      P.lblBid.attr("y", this.curBidY + sepY + 3.5).text("$" + pt[1].toFixed(2));

      // Toggle fill triangles cleanly & derive exact synchronized fills/position from D.fills
      let shownFills = 0, exactPos = 0;
      for (let i = 0; i < D.fills.length; i++) {
        if (D.fills[i].ts <= curTs) {
          shownFills++;
          exactPos += D.fills[i].side === "B" ? (D.fills[i].qty || 100) : -(D.fills[i].qty || 100);
        }
      }
      if (shownFills !== this.lastShownFills) {
        this.lastShownFills = shownFills;
        for (let i = 0; i < P.fillEls.length; i++) {
          P.fillEls[i].classList.toggle("shown", i < shownFills);
        }
      }

      // 2. Update EQUITY HORIZON feathered mask + exact curve-locked playhead (ZERO SVG rebuild!)
      const E = this.e;
      const eHeadX = E.x(curTs);
      const curEq = pt[3] + (ptNext[3] - pt[3]) * segT;
      const tEqY = E.y(curEq);
      if (this.curEqY == null || frac < 0.005) {
        this.curEqY = tEqY; this.runningPeak = Math.max(0, curEq);
      } else {
        this.curEqY = tEqY;
        if (curEq > this.runningPeak) this.runningPeak = curEq;
      }
      const eTipX = eHeadX;
      const targetEF = isHolding ? 0 : Math.min(34, Math.max(6, eTipX - E.M.l));
      this.curEFeather += (targetEF - this.curEFeather) * (1 - Math.exp(-8 * dt));
      const solidEW = Math.max(0, eTipX - this.curEFeather - E.M.l);
      E.maskSolid.attr("width", solidEW);
      E.maskFade.attr("x", E.M.l + solidEW).attr("width", Math.max(0, eTipX - (E.M.l + solidEW)));

      const eqCol = curEq >= 0 ? E.gainCol : E.lossCol;
      E.dot.attr("cx", eHeadX).attr("cy", this.curEqY).attr("fill", eqCol);
      E.lbl.attr("x", Math.min(eHeadX + 10, E.w - E.M.r + 6)).attr("y", this.curEqY + 3.5).attr("fill", eqCol).text(fmtUsd(curEq, 0));

      // 3. Toggle ROUND-TRIP EDGE waterfall bars only when crossing a completed trip!
      let shownTrips = 0;
      for (let i = 0; i < D.trips.length; i++) if (D.trips[i].ts <= curTs) shownTrips++;
      if (shownTrips !== this.lastShownTrips) {
        this.lastShownTrips = shownTrips;
        for (let i = 0; i < this.rt.tripGroups.length; i++) {
          this.rt.tripGroups[i].classList.toggle("shown", i < shownTrips);
        }
        this.setText("rt-summary-tag", shownTrips ? `${shownTrips} trades` : "");
        if (shownTrips >= 2) {
          const lt = D.trips[shownTrips - 1];
          const lx = this.rt.x(lt.idx) + this.rt.x.bandwidth() / 2;
          this.rt.cumLbl.style("display", null).attr("x", lx + 12).attr("y", this.rt.y(lt.cum) + 3.5).text(fmtUsd(lt.cum, 0));
        } else {
          this.rt.cumLbl.style("display", "none");
        }
      }

      // 4. Update FPGA State Bar & Header/KPI values (only mutating changed strings)
      const sc = pt[9];
      const scTot = sc[0] + sc[1] + sc[2] + sc[3] + sc[4] + sc[5] || 1;
      let sx = 0;
      const keyParts = [];
      for (let s = 0; s < 6; s++) {
        const pct = (sc[s] / scTot) * 100;
        const sw = sc[s] > 0 ? Math.max(2, (pct / 100) * this.st.w) : 0;
        this.st.rects[s].attr("x", sx).attr("width", Math.max(0, sw - (sw > 2 ? 2 : 0)));
        sx += sw;
        if (pct >= 0.5) keyParts.push(`<span class="state-key"><i style="background:${this.st.palette[s]}"></i>${STATE_SHORT[s]} ${pct.toFixed(0)}%</span>`);
      }
      const keyHtml = keyParts.join("");
      if (this.lastText.stateKey !== keyHtml) {
        this.lastText.stateKey = keyHtml;
        $("fpga-inline-meta").innerHTML = keyHtml;
      }

      const pnlEl = $("kpi-pnl");
      const pnlStr = fmtUsd(curEq);
      if (this.lastText.pnl !== pnlStr) {
        this.lastText.pnl = pnlStr;
        pnlEl.textContent = pnlStr;
        pnlEl.className = "hero-val " + (curEq >= 0 ? "pos" : "neg");
      }
      this.setText("kpi-lat", (D.lat_avg / 1000).toFixed(2) + " µs");
      this.setText("kpi-pos", `${fmtInt(exactPos)} sh`);
      this.setText("kpi-fills", fmtInt(shownFills));
      this.setText("kpi-orders", `${fmtInt(pt[6])} / ${fmtInt(pt[7])}`);
      this.setText("kpi-clock", fmtTs(curTs));
      this.setText("live-quote", `$${pt[1].toFixed(2)} / $${pt[2].toFixed(2)}`);
      this.setText("pnl-peak-tag", `Peak ${fmtUsd(this.runningPeak, 0)}`);
      this.setText("state-now-tag", STATE_NAMES[pt[4]] || "IDLE");
      $("replay-progress").firstElementChild.style.width = (frac * 100).toFixed(2) + "%";

      this.rafId = requestAnimationFrame(frame);
    };
    this.rafId = requestAnimationFrame(frame);
  },
};

// Load the bundled GOOG result and replay it on an eight-second loop.
async function startRecordedReplay(data) {
  try {
    if (!data) {
      const response = await fetch("./goog-replay.json");
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      data = await response.json();
    }
    document.documentElement.classList.add("recorded-replay");
    PRE.start(data, RECORDED_DAY_MS, RECORDED_HOLD_MS);
  } catch (error) {
    const status = $("status-text");
    status.textContent = "The recorded GOOG replay could not load.";
    status.hidden = false;
    console.error("Could not load the recorded GOOG replay", error);
  }
}

// Start the selected recording or connect to the dashboard server.
async function boot() {
  bindControls();
  if (new URLSearchParams(window.location.search).get("replay") === "goog") {
    await startRecordedReplay();
    return;
  }
  loadFiles();
  try {
    const r = await fetch("/api/precomputed").then((x) => x.json());
    if (r?.cached_replay) {
      await startRecordedReplay(r.data);
      return;
    }
    if (r && r.data && r.data.pts && r.data.pts.length) {
      PRE.start(r.data);
      return;
    }
  } catch {}
  connect();
}

boot();
