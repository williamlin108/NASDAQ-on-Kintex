"""Write docs/img/fpga-block-diagram.svg, the FPGA block diagram shown in the README.

Style follows the block overview in the master-prompt handoff. Every storage block says how it
is organised (hash table, plain array, sorted window, append-only array, ring buffer, FIFO) and
every processing block names its key signals. Usage:
    python3 -I docs/img/make_block_diagram.py docs/img/fpga-block-diagram.svg
"""
import sys

INK, SUB, LINE = "#1f1e1d", "#5f5e59", "#c9c6bd"
RAM_FILL, RAM_LINE = "#e8f1fc", "#4a8fd6"
REG_FILL = "#f7f6f2"
ARROW = "#a8a59c"
SANS = "Segoe UI, Helvetica, Arial, sans-serif"
MONO = "Consolas, Menlo, monospace"
LH = 15                     # description line height
out = []


def esc(t):
    """Escape text for SVG."""
    return t.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def text(x, y, t, size=11.5, color=SUB, weight=400, anchor="start", font=SANS):
    """Place one line of text with explicit attributes (no CSS, so every viewer agrees)."""
    out.append(f'<text x="{x}" y="{y}" font-family="{font}" font-size="{size}" font-weight="{weight}" '
               f'fill="{color}" text-anchor="{anchor}">{esc(t)}</text>')


def box_h(lines):
    """Height of a box with a title and this many description lines."""
    return 30 + len(lines) * LH


def box(x, y, w, h, title, lines=(), tag="", kind="logic", center=False):
    """Draw a rounded box: bold title, optional module name (mono, right) and description lines.

    kind: "ram" (shaded blue, on-chip RAM), "reg" (light grey, register storage) or "logic".
    Lines starting with "`" are drawn in the mono font (signal names, formulas).
    """
    fill, stroke = {"ram": (RAM_FILL, RAM_LINE), "reg": (REG_FILL, LINE)}.get(kind, ("#ffffff", LINE))
    out.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="1" fill="{fill}" stroke="{stroke}" stroke-width="1.5"/>')
    tx, anchor = (x + w / 2, "middle") if center else (x + 11, "start")
    text(tx, y + 20, title, 13.5, INK, 600, anchor)
    if tag:
        text(x + w - 10, y + 20, tag, 11, SUB, 400, "end", MONO)
    for i, l in enumerate(lines):
        if l.startswith("`"):
            text(tx, y + 37 + i * LH, l[1:], 11, INK, 400, anchor, MONO)
        else:
            text(tx, y + 37 + i * LH, l, 11.5, SUB, 400, anchor)


def arrow(points, label="", lx=0, ly=0, anchor="start"):
    """Draw a polyline ending in an arrowhead, with an optional label."""
    pts = " ".join(f"{x},{y}" for x, y in points)
    out.append(f'<polyline points="{pts}" fill="none" stroke="{ARROW}" stroke-width="1.5" marker-end="url(#ah)"/>')
    if label.startswith("`"):
        text(lx, ly, label.strip("`"), 11, INK, 400, anchor, MONO)
    elif label:
        text(lx, ly, label, 11, SUB, 400, anchor)


def line(points):
    """Draw a polyline with no arrowhead."""
    pts = " ".join(f"{x},{y}" for x, y in points)
    out.append(f'<polyline points="{pts}" fill="none" stroke="{ARROW}" stroke-width="1.5"/>')


def main():
    """Lay out every box and arrow and write the SVG to the path given on the command line."""
    W = 1010
    L, LW = 16, 190          # left column
    C, CW = 222, 404         # center column
    R, RW = 642, 352         # right column
    CI, CIW = C + 10, CW - 20
    RI, RIW = R + 10, RW - 40       # room on the right for the receive bus
    cx, rx = C + CW // 2, R + RW // 2

    # SFP ports and the host links
    arrow([(cx, 12), (cx, 46)], "ITCH in: MoldUDP64, UDP 12345, from host port 0", cx - 10, 32, "end")
    box(C, 48, CW, 48, "SFP 1: 10GBASE-R PCS/PMA", ["xxv_ethernet_0 ch 0, no-license PCS/PMA-only, 64-bit XGMII"], center=True)
    box(R, 48, RW, 48, "SFP 2: 10GBASE-R PCS/PMA", ["xxv_ethernet_0 ch 1, to host port 1"], center=True)
    arrow([(cx, 96), (cx, 114)], "`xgmii_rxd/rxc`", cx + 8, 110)

    # front end: four stages side by side inside one box (widths fit their text)
    fy = 116
    fe = [
        ("eth_rx_mac", 140, "logic", ["XGMII → frames, no", "frame buffer: holds", "1 word to strip FCS",
                                      "CRC-32 residue check", "`→ FC_BAD_CRC"]),
        ("udp_mold_parser", 178, "logic", ["8-word fixed header", "`pre-filter: S, R, ours",
                                            "(locate ← R(SYMBOL));", "other stocks dropped",
                                            "byte queue: 128 B shift-", "register, 1 msg per tlast",
                                            "`seq≠expected→FC_SEQ_GAP"]),
        ("msg_fifo", 100, "ram", ["FIFO, 4 KB", "block RAM", "bypass when", "empty: 0 cycles",
                                  "absorbs tracker", "stalls"]),
        ("itch_parser", 148, "logic", ["decodes fields into", "itch_msg_t", "`our_locate←R(SYMBOL)",
                                       "other stocks dropped", "(second check)", "`→ s_msg"]),
    ]
    fh = max(box_h(lines) for _, _, _, lines in fe)
    box(L, fy, C + CW - L, fh + 40, "Front end (SFP 1)")
    x = L + 10
    for i, (name, w, kind, lines) in enumerate(fe):
        box(x, fy + 30, w, fh, name, lines, kind=kind)
        if i:
            arrow([(x - 8, fy + 30 + fh / 2), (x - 1, fy + 30 + fh / 2)])
        x += w + 8
    fe_bot = fy + fh + 40
    arrow([(L + LW / 2, fe_bot), (L + LW / 2, fe_bot + 26)])
    arrow([(cx, fe_bot), (cx, fe_bot + 26)], "`s_msg (itch_msg_t), valid/ready", cx + 8, fe_bot + 18)

    # spread tracker
    sy = fe_bot + 28
    rows = [
        ("Order hashmap (UltraRAM)", "order_hashmap", "ram", [
            "set-associative hash table: 16K rows × 4 ways",
            "row = ref[13:0] (low bits, no hash function); tag = full ref",
            "`entry 157 b: valid ref price shares side gen in_table idx",
            "read-modify-write pipeline S0–S5; forwards the 5 ops ahead",
            "A/F fields wait in delay_align (3-deep shift register)",
            "`→ delta d {side, idx, ±shares, gen, gone}"]),
        ("Level table (BRAM)", "level_book", "ram", [
            "plain array, address {side, idx}: 2 × 1024 × 24 b",
            "`idx = ((price − OPEN_PRICE) × 5243) >> 19",
            "read-modify-write per delta; forwards the value just written"]),
        ("Level window (registers)", "level_book", "reg", [
            "copy of table[window_base … +31] per side, sorted by price",
            "`slot = idx − window_base",
            "best bid/ask: priority encoders over non-zero slots",
            "re-centre: hold, shift k slots in 1 cycle, refill k from table"]),
        ("Mini array (registers)", "queue_position", "reg", [
            "32 slots, append-only in arrival order, cleared on claim",
            "slot = {ref, shares, before}; all 32 refs compared at once"]),
        ("Position counters", "queue_position", "reg", [
            "`shares_before, shares_after, our_remaining",
            "check: level at our price = before + ours + after"]),
        ("Gen counter (register)", "queue_position", "reg", [
            "`gen_cur (16 b): entry is after us if entry.gen == gen_cur",
            "claim: gen_cur + 1, setgen → hashmap entries behind us"]),
    ]
    ys, y = [], sy + 30
    for t, tag, kind, lines in rows:
        ys.append(y)
        y += box_h(lines) + 8
    st_bot = y + 2
    box(C, sy, CW, st_bot - sy, "Spread tracker")
    for y, (t, tag, kind, lines) in zip(ys, rows):
        box(CI, y, CIW, box_h(lines), t, lines, tag=tag, kind=kind)

    # volume tracker
    vy = sy
    vlines = ["accumulates traded shares", "(E, C printable, P; B ignored)",
              "`tick: ts >> INTERVAL_SHIFT", "`      changes",
              "`deriv = acc − last (signed)",
              "registers: acc, last, deriv"]
    box(L, vy, LW, box_h(vlines) + 20, "Volume tracker", vlines)
    text(L + 11, vy + box_h(vlines) + 12, "volume_tracker", 11, SUB, 400, "start", MONO)
    v_bot = vy + box_h(vlines) + 20

    # SFP 2 link
    top2 = 116
    box(R, top2, RW, st_bot - top2, "SFP 2 link")
    arrow([(rx, 96), (rx, top2 + 28)])
    rx_lines = ["2nd eth_rx_mac + sfp2_rx, first words kept",
                "UDP 4000: OUCH Accepted/Executed/Canceled",
                "UDP 4003: control; anything else dropped"]
    ry = top2 + 30
    box(RI, ry, RIW, box_h(rx_lines), "Receive", rx_lines, tag="sfp2_rx")
    cy = ry + box_h(rx_lines) + 14
    c_lines = ["HELLO: learn host MAC/IP (no ARP)", "RESET: pulse the user reset",
               "TRADE on/off: decision (ORed with the VIO)"]
    box(RI, cy, RIW, box_h(c_lines), "Control", c_lines)
    arrow([(RI + RIW - 24, ry + box_h(rx_lines)), (RI + RIW - 24, cy - 2)])
    # ack / exec boxes line up with the mini array and position counters
    ack_y, ex_y = ys[3], ys[4]
    a_lines = ["`ouch_evt_t.order_ref → mini array:", "claim the slot whose ref matches"]
    e_lines = ["fills → our_remaining, position;", "cancel confirmed → decision"]
    box(RI, ack_y, RIW, box_h(a_lines), "Accepted (ack)", a_lines)
    box(RI, ex_y, RIW, box_h(e_lines), "Executed, Canceled", e_lines)
    t_lines = ["record when (spread, before, after)", "changes → sfp2_tx telemetry slot"]
    ty = ys[5]
    box(RI, ty, RIW, box_h(t_lines), "Telemetry", t_lines, tag="spread_logger")
    bus = R + RW - 16
    line([(RI + RIW, ry + 22), (bus, ry + 22), (bus, ex_y + 22)])
    arrow([(bus, ack_y + 22), (RI + RIW + 2, ack_y + 22)])
    arrow([(bus, ex_y + 22), (RI + RIW + 2, ex_y + 22)])
    arrow([(RI, ack_y + 22), (CI + CIW + 2, ack_y + 22)])
    arrow([(RI, ex_y + 22), (CI + CIW + 2, ex_y + 22)])

    # decision and transmit
    dy = st_bot + 30
    arrow([(L + LW / 2, v_bot), (L + LW / 2, dy - 2)], "`deriv`", L + LW / 2 + 8, dy - 40)
    arrow([(cx, st_bot), (cx, dy - 2)], "`bid/ask, bid_shares, shares_before/after`", cx + 8, st_bot + 19)
    d_lines = ["6-state FSM: IDLE → BUY_WORKING → LONG → SELL_WORKING, plus CANCEL_BUY, CANCEL_SELL",
               "`buy at best bid if bid_shares < FILL_K × last   (multiply registered, DSP)",
               "`cancel/sell if shares_before > FILL_K × last, deriv < −DERIV_DROP, or price moved",
               "trades only in the session window; any fault cancels and freezes trading",
               "`→ req {is_cancel, token, side, shares, price}, req_valid"]
    box(L, dy, C + CW - L, box_h(d_lines), "Decision", d_lines, tag="decision")
    d_bot = dy + box_h(d_lines)
    arrow([(rx, st_bot), (rx, dy - 2)])
    tx_lines = ["order queue: 4-entry ring buffer (q_rd, q_wr),",
                "bypassed when empty; orders go before telemetry",
                "telemetry: 1-slot mailbox, newest record wins",
                "prebuilt IPv4 checksums + first-word CRC;",
                "rest of the CRC runs 1 word ahead of the output",
                "sfp2_tx_cdc: XPM async FIFO into tx_mii_clk_1,",
                "cut-through: starts once 4 words are in"]
    box(R, dy, RW, box_h(tx_lines), "Transmit", tx_lines, tag="sfp2_tx")
    arrow([(C + CW, dy + 40), (R - 2, dy + 40)])
    tx_bot = dy + box_h(tx_lines)
    arrow([(R + RW, dy + 60), (W - 8, dy + 60), (W - 8, 72), (R + RW + 2, 72)])

    # legend
    ly = max(d_bot, tx_bot) + 26
    out.append(f'<rect x="{L}" y="{ly - 11}" width="14" height="12" rx="0.5" fill="{RAM_FILL}" stroke="{RAM_LINE}"/>')
    text(L + 20, ly, "on-chip RAM (UltraRAM, BRAM)")
    out.append(f'<rect x="{L + 210}" y="{ly - 11}" width="14" height="12" rx="0.5" fill="{REG_FILL}" stroke="{LINE}"/>')
    text(L + 230, ly, "register storage")
    out.append(f'<rect x="{L + 350}" y="{ly - 11}" width="14" height="12" rx="0.5" fill="#ffffff" stroke="{LINE}"/>')
    text(L + 370, ly, "logic / pipeline")
    text(L + 480, ly, "mono = signal names and formulas", 11, SUB, 400, "start", MONO)
    text(L, ly + 20, "One clock (156.25 MHz, tx_mii_clk_0) for all user logic, both receive paths included; the only crossing is SFP 2 transmit.")
    text(L, ly + 38, "Every in-table delta goes to the level table and window together; queue_position sees every delta. Faults: one latched code, first wins.")
    text(L, ly + 56, "Not shown: tracker_core wiring, the VIO (reset, trade enable) and ILA on JTAG, and the status LEDs.")
    H = ly + 70

    svg = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}">\n'
           f'<defs><marker id="ah" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto">'
           f'<path d="M0,0 L10,5 L0,10 z" fill="{ARROW}"/></marker></defs>\n'
           f'<rect width="{W}" height="{H}" fill="#ffffff"/>\n' + "\n".join(out) + "\n</svg>\n")
    open(sys.argv[1], "w", encoding="utf-8").write(svg)


main()
