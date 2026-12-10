"""Write docs/img/fpga-block-diagram.svg, the FPGA block diagram shown in the README.

Style follows the block overview in the master-prompt handoff. Usage:
    python3 -I docs/img/make_block_diagram.py docs/img/fpga-block-diagram.svg
"""
import sys

INK, SUB, LINE = "#1f1e1d", "#6b6a65", "#c9c6bd"
RAM_FILL, RAM_LINE = "#e8f1fc", "#4a8fd6"
ARROW = "#a8a59c"
SANS = "Segoe UI, Helvetica, Arial, sans-serif"
MONO = "Consolas, Menlo, monospace"
out = []


def esc(t):
    """Escape text for SVG."""
    return t.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def text(x, y, t, size=12, color=SUB, weight=400, anchor="start", font=SANS):
    """Place one line of text with explicit attributes (no CSS, so every viewer agrees)."""
    out.append(f'<text x="{x}" y="{y}" font-family="{font}" font-size="{size}" font-weight="{weight}" '
               f'fill="{color}" text-anchor="{anchor}">{esc(t)}</text>')


def box(x, y, w, h, title, lines=(), tag="", ram=False, center=False):
    """Draw a rounded box: bold title, optional module name (mono, right) and description lines."""
    fill, stroke = (RAM_FILL, RAM_LINE) if ram else ("#ffffff", LINE)
    out.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="6" fill="{fill}" stroke="{stroke}" stroke-width="1.5"/>')
    tx, anchor = (x + w / 2, "middle") if center else (x + 12, "start")
    text(tx, y + 21, title, 14, INK, 600, anchor)
    if tag:
        text(x + w - 10, y + 21, tag, 11.5, SUB, 400, "end", MONO)
    for i, l in enumerate(lines):
        text(tx, y + 39 + i * 16, l, 12, SUB, 400, anchor)


def arrow(points, label="", lx=0, ly=0, anchor="start"):
    """Draw a polyline ending in an arrowhead, with an optional label."""
    pts = " ".join(f"{x},{y}" for x, y in points)
    out.append(f'<polyline points="{pts}" fill="none" stroke="{ARROW}" stroke-width="1.5" marker-end="url(#ah)"/>')
    if label:
        text(lx, ly, label, 11.5, SUB, 400, anchor)



def main():
    """Lay out every box and arrow and write the SVG to the path given on the command line."""
    W, H = 990, 850
    L, LW = 20, 200          # left column
    C, CW = 236, 344         # center column
    R, RW = 596, 344         # right column
    CI, CIW = C + 14, CW - 28
    RI, RIW = R + 14, RW - 52       # room on the right for the receive bus
    cx, rx = C + CW // 2, R + RW // 2

    # SFP ports and the host links
    arrow([(cx, 14), (cx, 56)], "ITCH in MoldUDP64, UDP 12345, from host port 0", cx - 10, 38, "end")
    box(C, 58, CW, 52, "SFP 1: 10GBASE-R PCS/PMA", ["xxv_ethernet_0 channel 0 (no-license IP)"], center=True)
    box(R, 58, RW, 52, "SFP 2: 10GBASE-R PCS/PMA", ["xxv_ethernet_0 channel 1, to host port 1"], center=True)
    arrow([(cx, 110), (cx, 128)])

    # front end
    box(L, 130, C + CW - L, 82, "Front end", [
        "eth_rx_mac: XGMII words → frames, CRC check",
        "udp_mold_parser: strips Eth/IPv4/UDP/MoldUDP64; a sequence gap is a fault",
        "itch_parser: keeps only QQQ's stock locate (learned from its R message)"])
    arrow([(L + 100, 212), (L + 100, 238)])
    arrow([(cx, 212), (cx, 238)], "ITCH messages", cx + 8, 230)

    # volume tracker
    box(L, 240, LW, 122, "Volume tracker", [
        "acc: shares traded this", "interval (E, C, P; B ignored)",
        "interval = ITCH time >> SHIFT", "deriv = acc − last (signed)"])
    text(L + 12, 352, "volume_tracker", 11.5, SUB, 400, "start", MONO)

    # spread tracker
    box(C, 240, CW, 420, "Spread tracker")
    rows = [
        ("Order hashmap (UltraRAM)", "order_hashmap", "16K rows × 4 ways: ref → price, shares, side, gen", True),
        ("Level table (BRAM)", "level_book", "1024 ticks × 2 sides: shares at each price", True),
        ("Level window (registers)", "level_book", "32 ticks per side; best bid and ask", False),
        ("Mini array (registers)", "queue_position", "32 adds at our price while our order is in flight", False),
        ("Position counters", "queue_position", "shares before and after our order", False),
        ("Gen counter (register)", "queue_position", "gen_cur: an entry is after us if its gen matches", False),
    ]
    ys = [270, 334, 398, 462, 526, 590]
    for y, (t, tag, d, ram) in zip(ys, rows):
        box(CI, y, CIW, 54, t, [d], tag=tag, ram=ram)

    # SFP 2 link
    box(R, 130, RW, 530, "SFP 2 link")
    arrow([(rx, 110), (rx, 158)])
    box(RI, 160, RIW, 70, "Receive", ["eth_rx_mac + sfp2_rx: OUCH replies (UDP 4000)", "and control frames (UDP 4003)"], tag="sfp2_rx")
    box(RI, 246, RIW, 86, "Control", ["HELLO: learn the host's MAC/IP (no ARP)", "RESET: all user logic",
                                        "TRADE on/off: decision (ORed with the VIO)"])
    box(RI, 462, RIW, 54, "Accepted (ack)", ["our exchange order ref → mini array (claim)"])
    box(RI, 526, RIW, 54, "Executed, Canceled", ["fills → position; cancel confirmed"])
    box(RI, 590, RIW, 54, "Telemetry", ["one record per change in spread or queue"], tag="spread_logger")
    # receive -> control / ack / exec, along the right edge
    bus = R + RW - 18
    arrow([(RI + RIW - 20, 230), (RI + RIW - 20, 244)])
    out.append(f'<polyline points="{RI + RIW},{200} {bus},{200} {bus},{543}" fill="none" stroke="{ARROW}" stroke-width="1.5"/>')
    arrow([(bus, 489), (RI + RIW + 2, 489)])
    arrow([(bus, 543), (RI + RIW + 2, 543)])
    arrow([(RI, 489), (CI + CIW + 2, 489)])
    arrow([(RI, 553), (CI + CIW + 2, 553)])

    # decision and transmit
    arrow([(L + 100, 362), (L + 100, 688)], "volume derivative", L + 108, 640)
    arrow([(cx, 660), (cx, 688)], "best bid/ask, shares before/after", cx + 8, 680)
    box(L, 690, C + CW - L, 70, "Decision", [
        "6-state FSM: IDLE → BUY_WORKING → LONG → SELL_WORKING, plus two cancel states",
        "trades only inside the session window; any fault cancels and freezes trading"], tag="decision")
    arrow([(rx, 644), (rx, 688)])
    arrow([(C + CW, 725), (R - 2, 725)])
    box(R, 690, RW, 86, "Transmit", ["sfp2_tx: prebuilt OUCH Enter/Cancel and", "telemetry frames, CRC computed while sending",
                                     "sfp2_tx_cdc: cut-through FIFO to SFP 2's clock"])
    arrow([(R + RW, 740), (W - 20, 740), (W - 20, 84), (R + RW + 2, 84)])

    text(L, 806, "Shaded boxes are on-chip RAM; every other box is registers. One clock (156.25 MHz) for all user logic except SFP 2's transmit side.")
    text(L, 824, "Not shown: tracker_core wiring, the VIO (reset, trade enable) and ILA on JTAG, the status LEDs, and the single latched fault code (first fault wins).")

    svg = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}">\n'
           f'<defs><marker id="ah" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto">'
           f'<path d="M0,0 L10,5 L0,10 z" fill="{ARROW}"/></marker></defs>\n'
           f'<rect width="{W}" height="{H}" fill="#ffffff"/>\n' + "\n".join(out) + "\n</svg>\n")
    open(sys.argv[1], "w", encoding="utf-8").write(svg)


main()
