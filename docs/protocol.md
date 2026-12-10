# Host ↔ FPGA wire protocol

Everything the DPDK host (`projects/itch-replay`) and the FPGA (`fpga/`) send each other.
Both sides, and the dashboard (`projects/dashboard`), follow this file. If you change a
format, change all three and this file in the same commit.

All multi-byte fields are **big-endian**. Prices are unsigned integers with **4 implied
decimals** (`2120100` = $212.0100), the same as ITCH 5.0 and OUCH 5.0.

## Links

```
 Host NIC port 0  ──── SFP 1 ────►  FPGA   ITCH 5.0 in MoldUDP64 (one direction)
 Host NIC port 1  ◄─── SFP 2 ────►  FPGA   OUCH 5.0, telemetry, control
```

| Link | Direction | Content | UDP src → dst |
|---|---|---|---|
| SFP 1 | host → FPGA | MoldUDP64 packets carrying ITCH 5.0 messages | 12340 → **12345** |
| SFP 2 | FPGA → host | OUCH 5.0 `O` Enter Order, `X` Cancel Order | 4000 → **4001** |
| SFP 2 | host → FPGA | OUCH 5.0 `A` Accepted, `E` Executed, `C` Canceled | 4001 → **4000** |
| SFP 2 | FPGA → host | Telemetry (48 bytes) | 4002 → **4002** |
| SFP 2 | host → FPGA | Control: HELLO, RESET, TRADE | any → **4003** |

Every frame is Ethernet II + IPv4 (20-byte header, no options, DF set) + UDP. The FPGA sends
UDP checksum 0 (allowed for IPv4) and fills the IPv4 header checksum. The FPGA accepts any
UDP checksum. Frames shorter than 60 bytes are zero-padded.

### Addresses

| | MAC | IP |
|---|---|---|
| FPGA (both SFPs) | `02:00:00:4B:55:33` (locally administered) | `192.168.10.2` |
| Host | the NIC's own MAC | `192.168.10.1` (host's choice) |

The FPGA has **no ARP**. It learns the host's MAC and IP from the source fields of the
first valid control frame on SFP 2 (send HELLO first). Until then it transmits nothing on
SFP 2 and drops any order it makes (counted). The host must address frames to the FPGA's
MAC and IP above. FPGA defaults are parameters of `fpga/rtl/main.sv` (`FPGA_MAC`, `FPGA_IP`).

## SFP 1: ITCH (host → FPGA)

Standard MoldUDP64 (`master-prompt/moldudp64.pdf`): 20-byte header (Session 10, Sequence
Number 8, Message Count 2), then for each message a 2-byte length and the ITCH 5.0 message.
The FPGA checks that sequence numbers are contiguous. Like the real feed, `itch-replay` packs
into each packet the messages already due when it leaves: one when the stock is quiet, many in
a burst, up to `--max-msgs` (default 64) and about 1,400 bytes. `--max-msgs 1` sends one
message per packet.

The FPGA tracks one stock, set at build time (`SYMBOL`, `OPEN_PRICE` in `main.sv`). By
default the host filters the day's file to that stock and also sends every `S` (system event)
message. With `--no-filter` it sends the whole market, as the real feed would; the FPGA's
pre-filter (`udp_mold_parser`) then drops the other stocks' messages before they reach its
byte queue. It learns the stock's locate from the stock's `R` (stock directory) message, so
that `R` must be sent before the stock's other messages. The host refuses a file without it.

### Starting mid-day

`--start-at HH:MM[:SS]` skips every record before that time except `S` and `R`, then replays
from there (paced from the start time). The FPGA needs no change: it starts from an empty
book and simply never sees the orders placed earlier.

- A cancel, execution or replace of an unseen order misses in the hashmap and is ignored;
  the replacement order of a missed `U` is lost too.
- The level book counts only the orders seen since the start, so sizes are low and a
  price level can look empty. The book fills as old orders are cancelled and new ones
  arrive; after a few minutes most of the live book has turned over.
- Trading opens only at an opening cross. A start after 09:30 therefore injects one 5
  minutes after the start time (as with `--open-at`, which overrides it), so the book has
  time to fill first. Opening earlier risks `FC_EMPTY_SIDE` on a side that looks empty.

## SFP 2: OUCH 5.0

One OUCH 5.0 message per UDP datagram, no SoupBinTCP framing, no sequence numbers. Layouts
follow `master-prompt/OUCH5.0.pdf`; only these fields are used.

**FPGA → host**

| Message | Bytes | Fields the FPGA sets |
|---|---|---|
| `O` Enter Order | 47 | UserRefNum = order token (counts up from 1), Side `B`/`S`, Quantity, Symbol = `SYMBOL`, Price, Time In Force `0` (day), Display `Y`, Capacity `P`, ISE `N`, Cross Type `N`, ClOrdID 14 spaces, Appendage Length 0 |
| `X` Cancel Order | 11 | UserRefNum = token of the order, Quantity 0 (cancel all), Appendage Length 0 |

**Host → FPGA**

| Message | Bytes | Fields the FPGA reads |
|---|---|---|
| `A` Accepted | 64 | UserRefNum (offset 9), Quantity (14), Price (26, low 32 bits), Order Reference Number (36) |
| `E` Executed | 36 | UserRefNum (9), Quantity (13), Price (17, low 32 bits) |
| `C` Canceled | 20 | UserRefNum (9), Quantity (13) |

The **Order Reference Number** in `A` must equal the ITCH reference number of the `A` (Add
Order) message that the host's exchange injects into the SFP 1 stream for our order: the
FPGA uses it to find its own order in the book and track its queue position.

### Exchange behaviour the FPGA expects

The host runs the simulated exchange. Its rules match `fpga/tb/tb_ouch_model.sv`, which the
FPGA was verified against:

1. **Enter**: assign a new reference number (far above any real one), answer `A`, and inject
   an ITCH `A` (Add Order) for our order at the end of the queue at our price.
2. **Fill** the whole remaining order (answer `E` after injecting an ITCH `E` for our ref) when:
   the queue ahead of us at our price is used up and another execution hits our price; an
   execution or a non-displayed trade (`P`) is priced through ours; or an order on the other
   side arrives at a price that crosses ours.
3. **Cancel** with shares left: inject an ITCH `D` for our ref, then answer `C` with the
   remaining shares. A cancel for an order already filled is ignored.
4. While answering, pause the replay so the answers land at a fixed place in the stream.

## SFP 2: telemetry (FPGA → host, UDP 4002)

48 bytes. Sent once per spread-log record (each change of spread or queue position) and as a
heartbeat about every 0.1 s (2^24 cycles) when nothing changes. If records come faster than
the link can send them, only the newest is kept and `telem_drops` counts the rest.

| Offset | Bytes | Field |
|---|---|---|
| 0 | 1 | `T` |
| 1 | 1 | version = 1 |
| 2 | 4 | sequence number (0-based, +1 per telemetry frame) |
| 6 | 6 | ITCH timestamp of the latest record (ns since midnight) |
| 12 | 1 | flags: bit0 both sides present, bit1 bid valid, bit2 ask valid, bit3 fault, bit4 trading enabled, bit5 heartbeat |
| 13 | 1 | fault code (`fault_code_e` in `fpga/rtl/tracker_pkg.sv`): 0 none, 1 SEQ_GAP, 2 BAD_CRC, 3 OVERRUN, 4 HASH_FULL, 5 NEGATIVE, 6 MINI_OVERFLOW, 7 ACK_TIMEOUT, 8 CLAIM_TIMEOUT, 9 QUEUE_IDENTITY, 10 EXEC_BEHIND, 11 CROSSED, 12 EMPTY_SIDE |
| 14 | 1 | decision state: 0 IDLE, 1 BUY_WORKING, 2 CANCEL_BUY, 3 LONG, 4 SELL_WORKING, 5 CANCEL_SELL |
| 15 | 1 | 0 |
| 16 | 4 | best bid price |
| 20 | 4 | best ask price |
| 24 | 4 | spread (ask − bid, 0 if a side is missing) |
| 28 | 4 | shares ahead of our order |
| 32 | 4 | shares behind our order |
| 36 | 4 | position (shares, two's complement) |
| 40 | 4 | traded volume in the last interval |
| 44 | 2 | telemetry records dropped |
| 46 | 2 | bad frames received on SFP 2 |

## SFP 2: control (host → FPGA, UDP 4003)

| Offset | Bytes | Field |
|---|---|---|
| 0 | 1 | `C` |
| 1 | 1 | version = 1 |
| 2 | 1 | command: 1 HELLO, 2 RESET, 3 TRADE |
| 3 | 1 | argument: TRADE → bit0 = 1 on, 0 off |

- **HELLO**: the FPGA learns the host's MAC and IP. Every valid control frame also does this.
- **RESET**: resets the tracker (book, queue, decision, fault). Same as the VIO reset. The
  learned host address and the SFP 2 link are not reset.
- **TRADE**: switches trading on or off. Trading is on if the host **or** the VIO turns it on.

Anything else on SFP 2 (ARP, IPv6, other ports, wrong IP, short messages) is ignored and
counted. Nothing on SFP 2 raises an FPGA fault: a lost OUCH reply shows up as the decision
module's ack timeout (`FC_ACK_TIMEOUT`).

## Timing the host must respect

- **Answer within 640 µs.** `queue_position` raises `FC_ACK_TIMEOUT` / `FC_CLAIM_TIMEOUT`
  after 100,000 cycles without the Accepted / the injected `A`. itch-replay answers about
  `--drain-us` (default 20 µs) after the injected message.
- **Wait after RESET.** The FPGA clears its order table for 16,384 cycles (105 µs). ITCH that
  arrives meanwhile overruns (`FC_OVERRUN`). itch-replay waits 50 ms.
- **At most 12 kept messages per packet.** The FPGA's input FIFO (`msg_fifo`, 4 KB) absorbs
  the tracker's stalls, but `udp_mold_parser` re-aligns every message to an 8-byte word,
  which leaves a few bytes of backlog per short message in its 128-byte queue. 12 messages
  the FPGA keeps (S, R and our stock's) per packet never overrun, even back to back at line
  rate; other stocks' messages are dropped first and do not count. itch-replay enforces it:
  whatever `--max-msgs` says (64 by default), it starts a new packet before a 13th kept
  message (`REPLAY_FPGA_KEEP_MAX` in `replay.h`). An overrun latches `FC_OVERRUN`: trading
  stops and the book freezes until RESET.
- **The virtual FPGA is slow.** It simulates about 0.75 M cycles/s, roughly 10,000 ITCH
  messages per second. Cap the packet rate to match: `--max-pps 1000` with packing (up to 12
  of ours per packet), `--max-pps 10000` with `--max-msgs 1`. The host does not wait for
  the FPGA, so if it runs ahead its exchange answers orders against a market that has moved
  on, which can cross the book (`FC_CROSSED`). The board runs at line rate and needs no cap.
- **Opening cross.** The trading window opens only on an ITCH `Q` with cross type `O` for the
  stock. Nasdaq TotalView files have it; BX files (like the bundled QQQ file) do not, so
  itch-replay can inject one with `--open-at HH:MM`.

## Control API (dashboard ↔ itch-replay)

`itch-replay --ctl PATH` listens on a Unix stream socket (default for the dashboard:
`/tmp/itch-replay.sock`). Both directions are **JSON lines**: one object per line. Commands
are answered with a `reply` event; every event goes to every connected client (up to 4).

**Commands** (`{"cmd": ...}`):

| Command | Fields | Does |
|---|---|---|
| `load` | `path`, `ticker`, `whole_market`, `start_at` (all optional but `path`) | Load a `.gz` or plain ITCH file, filtered to the ticker unless `whole_market` is 1, from `start_at` (seconds after midnight; 0 = the whole day). Both options stay set for later loads. Emits `load` progress, then `loaded` |
| `start` | | Rewind, send HELLO + RESET, wait 50 ms, start streaming |
| `pause` / `resume` / `stop` | | Pause or resume the stream; stop rewinds |
| `speed` | `value` | 1 = real time, 0 = as fast as possible |
| `max_pps` | `value` | Packet rate cap, 0 = none |
| `max_msgs` | `value` | ITCH messages per MoldUDP64 packet (1..64) |
| `open_at` | `value` | Inject an opening cross at this many seconds after midnight (0 = off) |
| `trade` | `on` (or `value`) | Send TRADE on/off to the FPGA |
| `reset` | | Send RESET to the FPGA |
| `hello` | | Send HELLO (also sent every second automatically) |
| `exchange` | `on` | Answer the FPGA's orders (default on) |
| `status` | | Emit a `stats` event now |

**Events** (`{"ev": ...}`):

| Event | Fields |
|---|---|
| `reply` | `cmd`, `ok`, `error` (if not ok) |
| `state` | `state`: `empty`, `ready`, `running`, `paused`, `done` |
| `load` | `progress` (0..1 of the file), `in_msgs`, `out_msgs` |
| `loaded` | `path`, `ticker`, `records`, `in_msgs`, `locate`, `first_ts`, `last_ts` |
| `stats` | every 100 ms: `state`, `rec`, `records`, `ts`, `speed`, `tick_msgs` (sent in the last tick), `itch_msgs`, `itch_pkts`, `itch_bytes`, `injected`, `ouch_rx`, `ouch_tx`, `telem_rx`, `rx_other`, `tx_fail`, `skipped`, `lat_n`, `lat_min`, `lat_avg`, `lat_max` (ns), `enters`, `cancels`, `fills`, `filled`, `pos`, `cash_px4`, `exchange`, `max_pps`, `open_ts` |
| `itch` | a sample of the stream (40 per 100 ms) plus every injected message: `i`, `inj`, `type`, `ts`, and per type `ref`, `side`, `shares`, `price`, `new_ref`, `event` |
| `ouch` | every OUCH message: `dir` (`rx` from the FPGA, `tx` to it), `type`, `token`, `side`, `qty`, `price`, `ts` (ITCH time), `pos`, `cash_px4` (exchange totals after it) |
| `telem` | every telemetry frame (up to 1000 per 100 ms): the fields of the telemetry table above |
| `ctrl` | `cmd`, `arg` of each RESET / TRADE sent |

`cash_px4` is the sum of sells minus buys in price units (1/10000 $) times shares; profit
and loss is `cash_px4 / 10000 + pos * price`.
