#!/usr/bin/env python3
"""Web dashboard for the NASDAQ-on-Kintex system (Python standard library only).

Talks to itch-replay's control socket (JSON lines, docs/protocol.md "Control API"), keeps
the recent history, and serves a page that shows the ITCH stream going to the FPGA, the OUCH
orders and telemetry coming back, and charts of prices, the FPGA's position, P&L and queue
position. It also imports raw NASDAQ ITCH files (through itch-filter) and lists data files.

usage:
  python3 -I projects/dashboard/server.py [--ctl /tmp/itch-replay.sock] [--port 8080]
        [--bind 127.0.0.1] [--data DIR ...] [--record events.jsonl] [--demo events.jsonl[.gz]]
Then open http://localhost:8080. --demo replays a recorded event log without itch-replay.
"""
import argparse
import collections
import gzip
import json
import os
import queue
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
STATIC = os.path.join(HERE, "static")
GOOG_RECORDING = os.path.join(HERE, "demo", "goog-20191030.jsonl.gz")
BUNDLED_DATA = os.path.join(REPO, "fpga", "tb", "data")
DEFAULT_FILTER = os.path.join(REPO, "projects", "itch-replay", "build", "itch-filter")
MAX_SERIES = 20000          # telemetry points kept for the charts
MAX_OUCH = 50000            # OUCH messages kept
MAX_ITCH = 400              # ITCH stream lines kept
BATCH_S = 0.05               # browser update period (20 Hz smooth streaming)
TELEM_PER_BATCH = 200        # telemetry points sent per browser update
CONTENT_TYPES = {".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8",
                 ".css": "text/css; charset=utf-8", ".json": "application/json", ".svg": "image/svg+xml",
                 ".jpg": "image/jpeg", ".png": "image/png"}


class Hub:
    """Holds the system state and history and fans updates out to browser clients."""

    def __init__(self, record_path):
        """Start with an empty history; record_path (or None) gets every event line."""
        self.lock = threading.Lock()
        self.clients = []
        self.series = []            # [ts, bid, ask, before, after, pos, flags, fault, state]
        self.series_step = 0        # ITCH ns between kept points (doubles when full)
        self.ouch = collections.deque(maxlen=MAX_OUCH)
        self.itch = collections.deque(maxlen=MAX_ITCH)
        self.last = {}              # latest event of each kind: stats, telem, state, loaded, ...
        self.pending = {"telem": [], "ouch": [], "itch": [], "other": []}
        self.connected = False
        self.bounds = None          # precomputed full-day axis bounds for demo playback
        self.precomputed = None     # precomputed full-day dataset for 60fps smooth demo playback
        self.record = open(record_path, "a", encoding="utf-8") if record_path else None
        self.sender = None          # function(line) that writes a command to itch-replay

    def ingest(self, ev, line=None):
        """Take one event from itch-replay (or the importer) into the history."""
        kind = ev.get("ev", "")
        with self.lock:
            if self.record is not None and line is not None:
                self.record.write(line + "\n")
            if kind == "telem":
                self._add_point(ev)
                self.last["telem"] = ev
            elif kind == "ouch":
                self.ouch.append(ev)
                self.pending["ouch"].append(ev)
            elif kind == "itch":
                self.itch.append(ev)
                self.pending["itch"].append(ev)
            else:
                self._other(kind, ev)

    def _other(self, kind, ev):
        """Keep the latest stats/state/load events and queue them for the browsers."""
        if kind == "state" and ev.get("state") == "running" and \
                self.last.get("stats", {}).get("state") in ("ready", "done", "empty"):
            self._clear_history()
        self.last[kind] = ev
        if kind != "stats":
            self.pending["other"].append(ev)

    def _clear_history(self):
        """Forget the charts and tables when a new replay starts."""
        self.series.clear()
        self.series_step = 0
        self.ouch.clear()
        self.itch.clear()
        self.last.pop("telem", None)
        self.pending["other"].append({"ev": "clear"})

    def _add_point(self, ev):
        """Append a telemetry point, thinning the series when it is full."""
        p = [ev["ts"], ev["bid"], ev["ask"], ev["before"], ev["after"], ev["pos"],
             ev["flags"], ev["fault"], ev["state"]]
        if self.series and self.series_step and p[0] - self.series[-1][0] < self.series_step \
                and p[7] == self.series[-1][7] and p[5] == self.series[-1][5]:
            return
        self.series.append(p)
        self.pending["telem"].append(p)
        if len(self.series) > MAX_SERIES:
            # keep every other point and require twice the spacing from now on
            self.series[:] = self.series[::2]
            span = self.series[-1][0] - self.series[0][0]
            self.series_step = max(1, span // (MAX_SERIES // 2))

    def snapshot(self):
        """Return everything a new browser needs to draw the current picture."""
        with self.lock:
            return {"series": list(self.series), "ouch": list(self.ouch),
                    "itch": list(self.itch), "last": dict(self.last),
                    "connected": self.connected, "bounds": self.bounds}

    def set_connected(self, up):
        """Record whether itch-replay's socket is connected."""
        with self.lock:
            self.connected = up
            self.pending["other"].append({"ev": "conn", "up": up})

    def subscribe(self):
        """Register a browser and return its queue."""
        q = queue.Queue(maxsize=200)
        with self.lock:
            self.clients.append(q)
        return q

    def unsubscribe(self, q):
        """Forget a browser."""
        with self.lock:
            if q in self.clients:
                self.clients.remove(q)

    def flush(self):
        """Send the updates since the last flush to every browser as one batch."""
        with self.lock:
            p = self.pending
            batch = {"telem": p["telem"][-TELEM_PER_BATCH:], "ouch": p["ouch"],
                     "itch": p["itch"][-60:], "other": p["other"],
                     "stats": self.last.get("stats"), "telem_last": self.last.get("telem")}
            self.pending = {"telem": [], "ouch": [], "itch": [], "other": []}
            clients = list(self.clients)
        data = json.dumps(batch, separators=(",", ":"))
        for q in clients:
            try:
                q.put_nowait(data)
            except queue.Full:
                pass  # a stalled browser misses updates; it reloads a snapshot on reconnect

    def send(self, cmd):
        """Forward a command object to itch-replay; returns an error string or None."""
        if self.sender is None:
            return "not connected to itch-replay"
        return self.sender(json.dumps(cmd, separators=(",", ":")))


def flusher(hub):
    """Push batched updates to the browsers every BATCH_S seconds, forever."""
    while True:
        time.sleep(BATCH_S)
        hub.flush()


def read_lines(sock, hub):
    """Read JSON event lines from a connected socket until it closes."""
    buf = b""
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            return
        buf += chunk
        while b"\n" in buf:
            raw, buf = buf.split(b"\n", 1)
            line = raw.decode("utf-8", "replace")
            try:
                hub.ingest(json.loads(line), line)
            except ValueError:
                pass  # a malformed line is skipped, never fatal


def replay_link(hub, path):
    """Keep a connection to itch-replay's control socket, reconnecting every second."""
    while True:
        try:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.connect(path)
        except OSError:
            time.sleep(1.0)
            continue
        lock = threading.Lock()

        def sender(line, sock=sock, lock=lock):
            """Write one command line to the socket."""
            try:
                with lock:
                    sock.sendall(line.encode() + b"\n")
                return None
            except OSError as e:
                return str(e)

        hub.sender = sender
        hub.set_connected(True)
        hub.send({"cmd": "status"})
        try:
            read_lines(sock, hub)
        except OSError:
            pass
        hub.sender = None
        hub.set_connected(False)
        sock.close()
        time.sleep(1.0)


def compute_demo_bounds(path):
    """Pre-scan a demo log to lock full-day X/Y axis bounds so charts never rescale during playback."""
    opener = gzip.open if path.endswith(".gz") else open
    x0 = x1 = None
    bids, asks = [], []
    pos = cash = 0
    pnl_min = pnl_max = 0.0
    rt_min = rt_max = 0.0
    rt_count = 0
    open_buy = None
    running = 0.0
    with opener(path, "rt", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            kind = ev.get("ev")
            if kind == "ouch" and ev.get("dir") == "tx" and ev.get("type") == "E":
                pos = ev.get("pos", pos)
                cash = ev.get("cash_px4", cash)
                if ev.get("side") == "B":
                    open_buy = ev
                elif ev.get("side") == "S" and open_buy is not None:
                    pnl = ((ev["price"] - open_buy["price"]) * ev["qty"]) / 1e4
                    running += pnl
                    rt_count += 1
                    rt_min = min(rt_min, pnl, running)
                    rt_max = max(rt_max, pnl, running)
                    open_buy = None
            elif kind == "telem":
                ts = ev["ts"]
                if x0 is None:
                    x0 = ts
                x1 = ts
                if (ev.get("flags", 0) & 6) == 6 and ev["bid"] > 0 and ev["ask"] > ev["bid"]:
                    bids.append(ev["bid"] / 1e4)
                    asks.append(ev["ask"] / 1e4)
                    mid = (ev["bid"] + ev["ask"]) / 2.0
                    cur_pnl = (cash + pos * mid) / 1e4
                    pnl_min = min(pnl_min, cur_pnl)
                    pnl_max = max(pnl_max, cur_pnl)
    if x0 is None or not bids:
        return None
    bids.sort()
    asks.sort()
    px_min = bids[0]
    px_max = asks[-1]
    return {
        "x0": x0, "x1": max(x1, x0 + 1_000_000_000),
        "px_min": px_min, "px_max": px_max,
        "pnl_min": pnl_min, "pnl_max": pnl_max,
        "rt_min": rt_min, "rt_max": rt_max, "rt_count": rt_count,
    }


def precompute_demo(path):
    """Precompute the full day's bucketed series, fills, trips and bounds for zero-jank 60fps playback."""
    opener = gzip.open if path.endswith(".gz") else open
    ticker = "—"
    records = 0
    raw_telem = []
    fills = []
    trips = []
    ouch_tail = collections.deque(maxlen=300)
    itch_tail = collections.deque(maxlen=150)
    pos = cash = enters = cancels = n_fills = lat_avg = 0
    open_buy = None
    running = 0.0
    rt_min = rt_max = 0.0

    with opener(path, "rt", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                ev = json.loads(line)
            except ValueError:
                continue
            kind = ev.get("ev")
            if kind == "loaded":
                ticker = ev.get("ticker", ticker)
                records = ev.get("records", records)
            elif kind == "stats":
                lat_avg = ev.get("lat_avg", lat_avg)
            elif kind == "itch":
                itch_tail.append(ev)
            elif kind == "ouch":
                ouch_tail.append(ev)
                if ev.get("dir") == "rx" and ev.get("type") == "O":
                    enters += 1
                elif ev.get("dir") == "tx" and ev.get("type") == "C":
                    cancels += 1
                elif ev.get("dir") == "tx" and ev.get("type") == "E":
                    n_fills += 1
                    pos = ev.get("pos", pos)
                    cash = ev.get("cash_px4", cash)
                    fills.append({
                        "ts": ev["ts"], "price": ev["price"] / 1e4, "side": ev["side"],
                        "qty": ev["qty"], "token": ev["token"], "pos": pos, "cash_px4": cash,
                    })
                    if ev.get("side") == "B":
                        open_buy = ev
                    elif ev.get("side") == "S" and open_buy is not None:
                        prev_cum = running
                        pnl = ((ev["price"] - open_buy["price"]) * ev["qty"]) / 1e4
                        running += pnl
                        trips.append({
                            "idx": len(trips) + 1, "buyPx": open_buy["price"] / 1e4,
                            "sellPx": ev["price"] / 1e4, "qty": ev["qty"],
                            "pnl": round(pnl, 2), "prevCum": round(prev_cum, 2),
                            "cum": round(running, 2), "ts": ev["ts"],
                        })
                        rt_min = min(rt_min, prev_cum, running)
                        rt_max = max(rt_max, prev_cum, running)
                        open_buy = None
            elif kind == "telem":
                if (ev.get("flags", 0) & 6) == 6 and ev["bid"] > 0 and ev["ask"] > ev["bid"]:
                    mid = (ev["bid"] + ev["ask"]) / 2.0
                    cur_pnl = (cash + pos * mid) / 1e4
                    raw_telem.append((
                        ev["ts"], ev["bid"] / 1e4, ev["ask"] / 1e4, round(cur_pnl, 2),
                        ev.get("state", 0), pos, enters, cancels, n_fills,
                    ))

    if not raw_telem:
        return None

    x0 = raw_telem[0][0]
    x1 = max(raw_telem[-1][0], x0 + 1_000_000_000)
    span = x1 - x0
    n_buckets = 750
    bw = span / n_buckets

    # Bucket deterministically + track exact min/max across all raw points
    px_min = min(r[1] for r in raw_telem)
    px_max = max(r[2] for r in raw_telem)
    pnl_min = min(0.0, min(r[3] for r in raw_telem))
    pnl_max = max(0.0, max(r[3] for r in raw_telem))

    pts = []
    cur_b = -1
    state_counts = [0, 0, 0, 0, 0, 0]
    for r in raw_telem:
        st = r[4] if 0 <= r[4] < 6 else 0
        state_counts[st] += 1
        b = int((r[0] - x0) / bw)
        entry = [r[0], r[1], r[2], r[3], st, r[5], r[6], r[7], r[8], list(state_counts)]
        if b == cur_b and pts:
            pts[-1] = entry
        else:
            cur_b = b
            pts.append(entry)

    return {
        "ticker": ticker,
        "path": os.path.basename(path),
        "records": records,
        "lat_avg": lat_avg or 610,
        "bounds": {
            "x0": x0, "x1": x1,
            "px_min": px_min, "px_max": px_max,
            "pnl_min": pnl_min, "pnl_max": pnl_max,
            "rt_min": rt_min, "rt_max": rt_max, "rt_count": len(trips),
        },
        "pts": pts,
        "fills": fills,
        "trips": trips,
        "ouch": list(ouch_tail),
        "itch": list(itch_tail),
    }


def demo_player(hub, path):
    """Precompute the demo log for 60fps browser playback and keep SSE alive for compatibility."""
    hub.precomputed = precompute_demo(path)
    if hub.precomputed:
        hub.bounds = hub.precomputed["bounds"]
    hub.set_connected(True)
    while True:
        time.sleep(60.0)


def list_files(dirs):
    """List ITCH-looking files in the data folders (name, path, size)."""
    out = []
    for d in dirs:
        if not os.path.isdir(d):
            continue
        for root, _sub, names in os.walk(d):
            for n in sorted(names):
                if n.endswith((".itch", ".gz", ".ITCH50", ".bin")):
                    p = os.path.join(root, n)
                    out.append({"name": os.path.relpath(p, d), "dir": d, "path": p,
                                "size": os.path.getsize(p)})
    return out


def allowed(path, dirs):
    """True when path lies inside one of the data folders."""
    real = os.path.realpath(path)
    return any(real.startswith(os.path.realpath(d) + os.sep) for d in dirs)


def run_import(hub, filter_bin, src, ticker, out_dir):
    """Filter a raw ITCH file to one ticker with itch-filter, then ask itch-replay to load it."""
    os.makedirs(out_dir, exist_ok=True)
    base = os.path.basename(src).split(".")[0]
    out = os.path.join(out_dir, "%s_%s.itch" % (ticker, base))
    hub.ingest({"ev": "import", "state": "running", "src": src, "out": out, "progress": 0})
    try:
        proc = subprocess.Popen([filter_bin, src, "--ticker", ticker, "--out", out],
                                stdout=subprocess.PIPE, text=True)
    except OSError as e:
        hub.ingest({"ev": "import", "state": "error", "error": "cannot run %s: %s" % (filter_bin, e)})
        return
    last = {}
    for line in proc.stdout:
        try:
            last = json.loads(line)
        except ValueError:
            continue
        if "progress" in last:
            hub.ingest({"ev": "import", "state": "running", "out": out,
                        "progress": last["progress"], "in_msgs": last["in_msgs"],
                        "out_msgs": last["out_msgs"]})
    proc.wait()
    if proc.returncode != 0 or "error" in last:
        hub.ingest({"ev": "import", "state": "error", "error": last.get("error", "itch-filter failed")})
        return
    hub.ingest({"ev": "import", "state": "done", "out": out, "records": last.get("records")})
    hub.send({"cmd": "load", "path": out, "ticker": ticker})


class Handler(BaseHTTPRequestHandler):
    """Serves the page, the event stream and the small JSON API."""

    hub = None
    cfg = None

    def log_message(self, fmt, *args):
        """Keep the terminal quiet (requests are not interesting)."""

    def _json(self, code, obj):
        """Send a JSON response."""
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _static(self, rel):
        """Send a file from static/ (index.html for /)."""
        rel = "index.html" if rel in ("", "/") else rel.lstrip("/")
        path = os.path.realpath(os.path.join(STATIC, rel))
        if not path.startswith(os.path.realpath(STATIC) + os.sep) or not os.path.isfile(path):
            self.send_error(404)
            return
        with open(path, "rb") as f:
            body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", CONTENT_TYPES.get(os.path.splitext(path)[1], "text/plain"))
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _events(self):
        """Stream a snapshot, then batched updates, as server-sent events."""
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        q = self.hub.subscribe()
        try:
            snap = dict(self.hub.snapshot(), demo=self.cfg.demo is not None)
            self.wfile.write(b"event: snapshot\ndata: " + json.dumps(snap).encode() + b"\n\n")
            while True:
                try:
                    data = q.get(timeout=15)
                    self.wfile.write(b"event: batch\ndata: " + data.encode() + b"\n\n")
                except queue.Empty:
                    self.wfile.write(b": keep-alive\n\n")
                self.wfile.flush()
        except OSError:
            pass  # the browser went away
        finally:
            self.hub.unsubscribe(q)

    def do_GET(self):
        """Route GET requests."""
        path = urlparse(self.path).path
        if path == "/events":
            self._events()
        elif path == "/api/precomputed":
            self._json(200, {"data": self.hub.precomputed, "cached_replay": self.cfg.cached_replay})
        elif path == "/api/files":
            self._json(200, {"files": list_files(self.cfg.data), "dirs": self.cfg.data})
        else:
            self._static(path)

    def _body(self):
        """Read and parse a JSON request body (or {})."""
        n = int(self.headers.get("Content-Length") or 0)
        try:
            return json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return {}

    def do_POST(self):
        """Route POST requests: /api/cmd forwards a command, /api/import filters a file."""
        path = urlparse(self.path).path
        body = self._body()
        if path == "/api/cmd":
            self._post_cmd(body)
        elif path == "/api/import":
            self._post_import(body)
        else:
            self.send_error(404)

    def _post_cmd(self, body):
        """Forward one command to itch-replay (load paths must be inside the data folders)."""
        if self.cfg.demo is not None:
            self._json(409, {"error": "demo mode: commands are disabled"})
            return
        if body.get("cmd") == "load" and not allowed(body.get("path", ""), self.cfg.data):
            self._json(403, {"error": "file is not in a data folder"})
            return
        err = self.hub.send(body)
        self._json(200 if err is None else 503, {"error": err} if err else {"ok": True})

    def _post_import(self, body):
        """Start filtering a raw file to one ticker in the background."""
        src, ticker = body.get("path", ""), str(body.get("ticker", "")).upper()
        if not allowed(src, self.cfg.data) or not ticker.isalnum() or len(ticker) > 8:
            self._json(400, {"error": "need a file in a data folder and a ticker"})
            return
        out_dir = os.path.join(self.cfg.data[0], "filtered")
        threading.Thread(target=run_import, daemon=True,
                         args=(self.hub, self.cfg.filter, src, ticker, out_dir)).start()
        self._json(200, {"ok": True})


def parse_args():
    """Parse the command line."""
    ap = argparse.ArgumentParser(description="NASDAQ-on-Kintex web dashboard")
    ap.add_argument("--ctl", default="/tmp/itch-replay.sock", help="itch-replay control socket")
    ap.add_argument("--bind", default="127.0.0.1", help="address to serve on (0.0.0.0 for LAN)")
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--data", action="append", default=None,
                    help="folder with ITCH files (repeatable; default ~/itch and the bundled data)")
    ap.add_argument("--filter", default=DEFAULT_FILTER, help="path of the itch-filter binary")
    ap.add_argument("--record", help="append every event line to this file")
    ap.add_argument("--demo", help="replay a recorded event log instead of connecting")
    cfg = ap.parse_args()
    cfg.cached_replay = bool(cfg.demo and os.path.realpath(cfg.demo) == GOOG_RECORDING)
    if cfg.data is None:
        cfg.data = [os.path.expanduser("~/itch"), BUNDLED_DATA]
    cfg.data = [os.path.abspath(os.path.expanduser(d)) for d in cfg.data]
    return cfg


def main():
    """Start the itch-replay link (or the demo player), the flusher and the web server."""
    cfg = parse_args()
    hub = Hub(cfg.record)
    if cfg.cached_replay:
        with open(os.path.join(STATIC, "goog-replay.json"), encoding="utf-8") as cache:
            hub.precomputed = json.load(cache)
        hub.bounds = hub.precomputed["bounds"]
        hub.set_connected(True)
    elif cfg.demo:
        threading.Thread(target=demo_player, args=(hub, cfg.demo), daemon=True).start()
    else:
        threading.Thread(target=replay_link, args=(hub, cfg.ctl), daemon=True).start()
    threading.Thread(target=flusher, args=(hub,), daemon=True).start()
    Handler.hub, Handler.cfg = hub, cfg
    srv = ThreadingHTTPServer((cfg.bind, cfg.port), Handler)
    srv.daemon_threads = True
    print("dashboard: http://%s:%d  (%s)" % (cfg.bind if cfg.bind != "0.0.0.0" else "localhost",
          cfg.port, "demo " + cfg.demo if cfg.demo else "itch-replay at " + cfg.ctl), flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
