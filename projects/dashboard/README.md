# Dashboard

A web page for the computer that runs `itch-replay`: load or import ITCH files, start and pace
the replay, turn FPGA trading on/off or reset it, watch the ITCH going to the FPGA and the OUCH
coming back, and chart the FPGA's quotes, orders, position, P&L and queue position.

Python 3 standard library and plain JavaScript only: no install, no internet needed.

## Run

```sh
# with itch-replay in service mode (see ../itch-replay/docs/README.md)
cd ../itch-replay && ./run -- --ctl /tmp/itch-replay.sock &
python3 -I ../dashboard/server.py                 # open http://localhost:8080

# the whole system on the virtual FPGA, one command
../../scripts/demo-virtual.sh

# no itch-replay at all: replay a recorded session (any OS)
python3 -I server.py --demo demo/qqq-virtual-20191230.jsonl.gz
```

| Option | Default | Meaning |
|---|---|---|
| `--ctl PATH` | `/tmp/itch-replay.sock` | itch-replay's control socket |
| `--bind ADDR` / `--port N` | `127.0.0.1` / `8080` | Where to serve; `0.0.0.0` opens it to the LAN (no login, so only on a trusted network) |
| `--data DIR` | `~/itch` and `fpga/tb/data` | Folders the file lists show (repeatable); imports go to `<first>/filtered/` |
| `--filter PATH` | `../itch-replay/build/itch-filter` | Used by **Import raw** |
| `--record FILE` | | Append every event to FILE (becomes a `--demo` log) |
| `--demo FILE` | | Replay a recorded log in a loop; controls are disabled |

## Files

| File | What |
|---|---|
| `server.py` | HTTP server: page, server-sent events (`/events`), commands (`/api/cmd`), file list, raw import |
| `static/index.html`, `style.css`, `app.js` | The page; charts are drawn on canvas, hover for values |
| `demo/qqq-virtual-20191230.jsonl.gz` | A full QQQ day on the virtual FPGA (every 4th telemetry frame kept) |

Messages and fields: "Control API" in [../../docs/protocol.md](../../docs/protocol.md).

## Reading the charts

- **Price**: best bid and ask from FPGA telemetry; triangles are our orders (▲ buy, ▼ sell;
  hollow = entered, filled = executed), × = canceled.
- **Position**: what the FPGA reports vs what the exchange filled. They should match; a gap means
  a lost or late OUCH message.
- **P&L**: exchange cash + position at the mid price. Flat at $0 until the first fill (on the
  bundled BX file trading only opens at 11:30, the `--open-at` time).
- **Queue**: shares ahead of and behind our resting order.
