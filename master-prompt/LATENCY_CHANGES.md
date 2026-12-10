# Suggested latency / timing changes — NASDAQ-on-Kintex

Audience: coding agents working on this repo. Read "Checked against the RTL" first: it
replaces the guesses in the original analysis below, which was written without the RTL.

## Checked against the RTL (2026-12-10)

Each suggestion was checked against `fpga/rtl/` at commit `c2c628c`. The README has since
been corrected where it misled the original analysis (receive path, Ethernet IP mode,
clocking, telemetry priority).

| # | Status | What the RTL shows |
|---|---|---|
| 1 | **Done** (branch `latency-hashmap-stored-idx`) | Holds. The S4 path also had a ×5243 multiply (`price_to_idx` = subtract, multiply, compare; `tracker_pkg.sv`), not only a subtract. The message price was already converted once at S0, so inserts and the U new half already had `{in_table, idx}`; it is now stored in the entry (146 → 157 bits, still 36 URAMs). `OPEN_PRICE` is a build parameter: the level table never re-centres. Out-of-range orders were already handled (`in_table = 0`). Directed test `test_stored_idx` added to `tb_order_hashmap`. Result: this path went from +0.035 ns (17 levels) to +1.225 ns (10 levels); same 36 URAMs. |
| 2 | **Not needed** | Wrong premise. The level window is addressed by the 10-bit table index (`d.idx - window_base`), never by a 32-bit price, and it is not on a critical path. Window moves happen while input is held. A ring buffer would complicate the best bid/ask priority encoders. |
| 3 | **Not needed** | Change 1 removes the path without adding a cycle. |
| 4 | **Not needed as written** | Wrong premise. `eth_rx_mac` has no frame buffer (it holds back one word to strip the FCS) and `udp_mold_parser` releases each message as soon as its last byte is in; a bad FCS raises the latched `FC_BAD_CRC` fault afterwards. The 16-cycle gap between the README's two latency rows is the frame's transfer time (8 header words + earlier messages), not buffering. What remains possible is starting the hashmap read as soon as the order ref has arrived, before the message ends (a few cycles); that is a new path and needs approval. |
| 5 | **Open** | Orders already go before telemetry, but only at frame boundaries. Telemetry is sent on every spread or queue change, so an order often waits behind a frame already being sent (13 words + 2 idle). Options: cut a telemetry frame short with an error word when an order arrives, or rate-limit telemetry. Either changes link behaviour: update `docs/protocol.md` and the host together. |
| 6 | **Board only** | Receive already runs on the user clock (`rx_core_clk` = `tx_mii_clk_0`); the only crossing left is SFP 2 transmit, already cut-through (`START_WORDS = 4`). Tune it on hardware. |
| 7 | **Already done** | The IP is PCS/PMA-only (64-bit XGMII, no license); both MACs are our RTL. PG210's MAC+PCS figures do not apply. What is left is PCS/PMA and GT latency, a board-time task. |
| 8 | **Optional** | Confirmed: `setgen_valid` is combinational from the mini array (`queue_position.sv`) and reaches the MoldUDP64 byte queue through `order_hashmap.s_ready` → `itch_parser` → `udp_mold_parser`. Independent of change 1. After change 1 it is at +0.235 ns, so it is not needed now. Fix only if the margin is needed: register `setgen_valid` (setgen walks only, needs a small skid) or add a skid buffer between `udp_mold_parser` and `itch_parser`. |

Build after change 1: WNS +0.027 ns, 0 failing endpoints. The worst path is now `sfp2_tx`'s running CRC, which did not change (+0.417 ns in the previous build): placement variation, not a new problem.

Build after the `udp_mold_parser` pre-filter (README "Changes made", 7): WNS +0.016 ns, 0 failing endpoints. All of the top 10 paths are the pre-filter's own push-range logic into the byte-queue write enables; neither the `sfp2_tx` CRC nor path 8 is in the top 10, so change 8 is still not needed.

Build with `msg_fifo` (README "Changes made", 8): WNS +0.065 ns, 0 failing endpoints. The FIFO's `s_tready` is a register, so the ready chain change 8 was about (`setgen_valid` → … → `udp_mold_parser`) now ends at the FIFO: change 8 is no longer relevant.

Verification for this check: `fpga/scripts/run_all_tests.sh` with Verilator 5.054, all 27
items pass. `tb_sfp2_link` needed a testbench fix: block-local `int x = expr;` in a static
`initial` is initialised once at time 0 under 5.054 (5.032 treated it as automatic).

Speed-driven departures from the handoff that are already in the design are listed, with
simple explanations, in the README's [Optimizations](../README.md#optimizations) section.

---

## Original analysis (written without the RTL)

Read "Limitations" first.

## Limitations of this analysis (read first)

- **The RTL was not read.** GitHub blocked/rate-limited fetching `fpga/` source files. Everything below is inferred from the root `README.md` (latency table, timing summary, critical-path notes) and AMD PG210 (10G/25G Ethernet Subsystem) datasheet numbers.
- Module names (`order_hashmap`, `price_to_idx`, `queue_position`, `sfp2_tx`), stage labels (S4/S5), cycle counts, and slack figures come from the README and may be out of date.
- Fast-book / full-book structure (32 ticks each side, fast book + full book in RAM) is from the user, not verified in code.
- Assumed: 156.25 MHz (6.4 ns/cycle), XCKU3P-1E, 10GBASE-R, 64-bit AMD MAC+PCS (variant not confirmed in README).
- Latency figures exclude Ethernet IP and GTs (measured at XGMII in sim). Hardware numbers will be higher.
- AMD IP latency figures are from PG210 default configs; actual numbers depend on the configured variant and GT settings.
- **Agents must verify each assumption against the actual RTL before changing anything**, and re-run `fpga/scripts/run_all_tests.sh` plus the latency measurement after each change.

---

## Changes, in priority order

### 1. Store the full-book RAM address in `order_hashmap` instead of the price
**What:** At add-order time, compute `addr = price - open_price` (the current `price_to_idx` logic, including the range check) and store `addr` plus an `in_book` valid bit in the hashmap entry, instead of (or alongside) the raw price. Cancel/execute/delete/replace lookups read `addr` directly.

**Why:**
- The critical path is `order_hashmap` S4 → S5 (pick way, read price, `price_to_idx`): 17 logic levels, 8 carry chains, WNS +0.035 ns. The subtract and range-check carry chains in `price_to_idx` are the bulk of it.
- The add path is not latency-critical in the same way, so the conversion moves to a stage with slack and runs once per order instead of on every lookup.
- The full-book base (`open_price`) is fixed for the session, so a stored address never goes stale.
- This costs **zero cycles** of latency, unlike adding a pipeline stage.

**Check:**
- Confirm `open_price` really is fixed for the session. If the full book ever re-centers, this breaks. Fall back to storing an offset, or use change 3.
- Out-of-range orders: set `in_book = 0` at add time and skip book updates on later messages.
- If OUCH/telemetry needs the real price, rebuild it as `addr + open_price` off the critical path, or store both (BRAM cost only).
- Replace (`U`) messages: the new price must go through the conversion on the add-like path.

### 2. Address the fast book (±32 ticks) as a ring buffer indexed by low address bits
**What:** Make the fast book 64 slots, indexed by `addr[5:0]`. A lookup only needs `window_lo <= addr <= window_hi` (narrow compares, about 12–16 bits). When the window moves, clear the slots that fall off one edge and fill the new edge from the RAM book.

**Why:**
- The fast-book window follows the market, so a stored fast-book index would go stale. The full-book address doesn't, and the slot comes from it with no arithmetic (a bit-select).
- This replaces a 32-bit price subtract plus a range check with two narrow compares.

**Check:**
- Confirm the window is exactly 64 slots (32 + 32, or 32 + 32 + mid?). Pick a power-of-two size of at least the window width.
- Moving the window needs edge clear/refill logic and a hazard check if a message hits a slot that is being refilled.

### 3. (Fallback only) Add one pipeline register in `order_hashmap` S4/S5
**What:** Split the 17-level path into two stages.

**Why / cost:**
- Gains roughly 2 ns or more of slack on that path and makes builds stable.
- Costs **+1 cycle (6.4 ns), about +7% on the 15-cycle median**, because the hashmap is on the ITCH → book → decision path.
- Needs an extra forwarding/bypass compare for back-to-back messages on the same order reference (for example add then immediate execute). That logic can eat part of the gain.
- Only do this if changes 1 and 2 don't close timing.

### 4. Remove receive-side store-and-forward (parse ITCH as it arrives)
**What:** Start parsing and acting on ITCH messages as their bytes arrive at XGMII, without waiting for the end of the frame or the FCS check. If the FCS later fails, abort or suppress the order (or abort the TX frame with an error).

**Why:** From the first ITCH word to the order is a median of 31 cycles; from the full packet to the order is 15. About 16 cycles (~100 ns) go to waiting for the packet to finish. This is the largest cost inside your own RTL.

**Check:** Find where the receive path buffers the full frame (MoldUDP64/UDP front end). MoldUDP64 packets carry several messages, so act on each message as soon as its last byte arrives. Decide how to handle a bad FCS after an order has already started.

### 5. Keep telemetry from blocking orders on SFP 2
**What:** Give OUCH frames priority over telemetry at frame boundaries, move telemetry to a separate port, or allow preemption.

**Why:** The README says orders can queue behind a telemetry frame on SFP 2's shared transmitter. That likely drives the worst case (38 cycles vs a 15-cycle median).

### 6. Remove or shorten the SFP 2 TX clock crossing
**What:** Run decision + `sfp2_tx` on the SFP 2 TX clock, or use related clocks / minimal sync stages / first-word-fall-through settings on the XPM FIFO.

**Why:** 6 of the 15 median cycles are on the transmit side. On hardware, the XPM FIFO also reports its fill level a few cycles late, which the simulation does not model.

**Check:** The ITCH RX recovered clock and the TX clock are probably different domains. Decide where the one remaining crossing belongs, preferably before the decision logic, not in the frame path.

### 7. Reduce Ethernet IP latency (biggest hardware gain)
**What, in order of effort:**
1. Switch to AMD's **Low Latency 32-bit 10G MAC+PCS** variant (PG210 lists 54.4 ns combined RX+TX vs 188.82 ns for the 64-bit 10G MAC+PCS, both excluding the GT). It runs at 312.5 MHz with a 32-bit interface, so it affects the user clock domain or needs a gearbox.
2. Use **PCS-only** (free, XGMII) with a custom minimal MAC.
3. Use the GT directly with a custom 64b/66b PCS (lowest latency, most work).

**Why:** On hardware, the default IP (~190 ns plus GT) costs about twice your entire 96 ns RTL path.

**Check:** Confirm which variant the project uses now (the README doesn't say) and the license situation (the MAC+PCS variants need a paid license; PCS-only is included with Vivado).

### 8. Next timing path after the hashmap
`queue_position` mini array → MoldUDP64 input register enables, +0.079 ns. Once the hashmap path is fixed, this becomes the limit. Raising the clock needs both fixed.

---

## Expected impact (rough, unverified)

| Change | Latency effect | Timing effect |
|---|---|---|
| 1 + 2 | 0 cycles | Removes carry chains from the critical path |
| 3 (fallback) | +1 cycle | ~2 ns or more slack on the hashmap path |
| 4 | Up to ~16 cycles (~100 ns), measured from the first ITCH word | — |
| 5 | Mostly improves the worst case | — |
| 6 | A few cycles on hardware | — |
| 7 | ~135 ns (low-latency variant), more with a custom PCS/MAC | Clock-domain changes |

## Verification for every change
- Run `fpga/scripts/run_all_tests.sh` (including `tb_sfp2_link`).
- Re-measure the README latency table on the full QQQ day replay and compare median, p90 and worst case.
- Rebuild in Vivado, and record WNS/WHS and the top 5 failing paths over several seeds or builds (the hashmap path varies about +0.03 to +0.14 ns between builds).
- For change 1, add a test for add → immediate cancel/execute on the same order reference, and for out-of-range prices.
