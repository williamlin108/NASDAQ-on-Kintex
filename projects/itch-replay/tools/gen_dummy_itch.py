#!/usr/bin/env python3
"""Generate a deterministic binary NASDAQ TotalView-ITCH 5.0 benchmark dataset.

Writes length-prefixed [u16 BE len][ITCH 5.0 msg] records exercising R Stock
Directory, S Market Open, book-building A/F/U/C, a +1 tick winning 0+ trade
scenario, a weak-queue cancel scenario, and an adverse-move 0-tick scratch.

usage: python3 -I projects/itch-replay/tools/gen_dummy_itch.py <output.itch>
"""
import os
import struct
import sys

LOCATE_AAPL = 1
STOCK_AAPL = b"AAPL    "
PX_175_49 = 1_754_900
PX_175_50 = 1_755_000
PX_175_51 = 1_755_100
PX_175_52 = 1_755_200
OPEN_TS_NS = 34_200_000_000_000


def pad_stock(sym):
    """Return an 8-byte right-space-padded ASCII ticker symbol."""
    raw = sym.encode("ascii") if isinstance(sym, str) else sym
    return raw[:8].ljust(8, b" ")


def itch_hdr(msg_type, locate, tracking, ts_ns):
    """Pack the 11-byte common ITCH 5.0 message header."""
    return msg_type + struct.pack(">HH", locate, tracking) + ts_ns.to_bytes(6, "big")


def wrap_record(msg):
    """Prefix a raw ITCH 5.0 message with its 2-byte big-endian length."""
    return struct.pack(">H", len(msg)) + msg


def msg_system_event(tracking, ts_ns, code):
    """Build a 12-byte ITCH 'S' System Event message."""
    return wrap_record(itch_hdr(b"S", 0, tracking, ts_ns) + code)


def msg_stock_directory(locate, tracking, ts_ns, stock):
    """Build a 39-byte ITCH 'R' Stock Directory message."""
    body = (
        pad_stock(stock)
        + b"QN"
        + struct.pack(">I", 100)
        + b"NCZ PN 1N"
        + struct.pack(">I", 0)
        + b"N"
    )
    return wrap_record(itch_hdr(b"R", locate, tracking, ts_ns) + body)


def msg_trading_action(locate, tracking, ts_ns, stock, state):
    """Build a 25-byte ITCH 'H' Stock Trading Action message."""
    body = pad_stock(stock) + state + b"     "
    return wrap_record(itch_hdr(b"H", locate, tracking, ts_ns) + body)


def msg_add_order(locate, tracking, ts_ns, ref, side, shares, stock, price, mpid=None):
    """Build a 36-byte ITCH 'A' or 40-byte ITCH 'F' Add Order message."""
    mtype = b"F" if mpid else b"A"
    body = struct.pack(">QcI", ref, side, shares) + pad_stock(stock) + struct.pack(">I", price)
    if mpid:
        body += mpid[:4].ljust(4, b" ")
    return wrap_record(itch_hdr(mtype, locate, tracking, ts_ns) + body)


def msg_order_executed(locate, tracking, ts_ns, ref, shares, match_num):
    """Build a 31-byte ITCH 'E' Order Executed message."""
    body = struct.pack(">QIQ", ref, shares, match_num)
    return wrap_record(itch_hdr(b"E", locate, tracking, ts_ns) + body)


def msg_order_exec_price(locate, tracking, ts_ns, ref, shares, match_num, printable, price):
    """Build a 36-byte ITCH 'C' Order Executed With Price message."""
    body = struct.pack(">QIQcI", ref, shares, match_num, printable, price)
    return wrap_record(itch_hdr(b"C", locate, tracking, ts_ns) + body)


def msg_order_cancel(locate, tracking, ts_ns, ref, canceled_shares):
    """Build a 23-byte ITCH 'X' Order Cancel message."""
    body = struct.pack(">QI", ref, canceled_shares)
    return wrap_record(itch_hdr(b"X", locate, tracking, ts_ns) + body)


def msg_order_delete(locate, tracking, ts_ns, ref):
    """Build a 19-byte ITCH 'D' Order Delete message."""
    return wrap_record(itch_hdr(b"D", locate, tracking, ts_ns) + struct.pack(">Q", ref))


def msg_order_replace(locate, tracking, ts_ns, orig_ref, new_ref, shares, price):
    """Build a 35-byte ITCH 'U' Order Replace message."""
    body = struct.pack(">QQII", orig_ref, new_ref, shares, price)
    return wrap_record(itch_hdr(b"U", locate, tracking, ts_ns) + body)


def msg_trade_non_cross(locate, tracking, ts_ns, ref, side, shares, stock, price, match_num):
    """Build a 44-byte ITCH 'P' Non-Cross Trade message."""
    body = (
        struct.pack(">QcI", ref, side, shares)
        + pad_stock(stock)
        + struct.pack(">IQ", price, match_num)
    )
    return wrap_record(itch_hdr(b"P", locate, tracking, ts_ns) + body)


def build_open_and_book(ts):
    """Create market-open metadata and outer support book levels."""
    recs = [
        msg_system_event(1, ts, b"O"),
        msg_stock_directory(LOCATE_AAPL, 2, ts + 1_000, STOCK_AAPL),
        msg_trading_action(LOCATE_AAPL, 3, ts + 2_000, STOCK_AAPL, b"T"),
        msg_system_event(4, ts + 3_000, b"Q"),
        msg_add_order(LOCATE_AAPL, 5, ts + 4_000, 10, b"B", 500, STOCK_AAPL, PX_175_49),
        msg_add_order(LOCATE_AAPL, 6, ts + 5_000, 11, b"S", 500, STOCK_AAPL, PX_175_52, b"ARCA"),
        msg_order_replace(LOCATE_AAPL, 7, ts + 6_000, 10, 12, 600, PX_175_49),
        msg_order_exec_price(LOCATE_AAPL, 8, ts + 7_000, 11, 50, 9001, b"Y", PX_175_52),
    ]
    return recs, ts + 100_000


def build_winning_scenario(ts):
    """Build Scenario 1: tight 1-tick entry, strong backing, and +1 tick exit fill."""
    recs = [
        msg_add_order(LOCATE_AAPL, 10, ts, 101, b"B", 150, STOCK_AAPL, PX_175_50),
        msg_add_order(LOCATE_AAPL, 11, ts + 1_000, 102, b"S", 200, STOCK_AAPL, PX_175_51, b"GSCO"),
        msg_trade_non_cross(LOCATE_AAPL, 12, ts + 2_000, 0, b"B", 150, STOCK_AAPL, PX_175_51, 9010),
        msg_add_order(LOCATE_AAPL, 13, ts + 5_000, 103, b"B", 400, STOCK_AAPL, PX_175_50),
        msg_order_executed(LOCATE_AAPL, 14, ts + 10_000, 101, 150, 9011),
        msg_order_executed(LOCATE_AAPL, 15, ts + 12_000, 103, 100, 9012),
        msg_add_order(LOCATE_AAPL, 16, ts + 15_000, 104, b"B", 200, STOCK_AAPL, PX_175_50),
        msg_order_executed(LOCATE_AAPL, 17, ts + 20_000, 102, 200, 9013),
        msg_trade_non_cross(LOCATE_AAPL, 18, ts + 22_000, 0, b"B", 150, STOCK_AAPL, PX_175_51, 9014),
        msg_order_delete(LOCATE_AAPL, 19, ts + 30_000, 103),
        msg_order_delete(LOCATE_AAPL, 20, ts + 31_000, 104),
    ]
    return recs, ts + 5_000_000


def build_weak_queue_cancel_scenario(ts):
    """Build Scenario 2: entry join followed by weak backing past the build timeout."""
    recs = [
        msg_add_order(LOCATE_AAPL, 30, ts, 201, b"B", 150, STOCK_AAPL, PX_175_50),
        msg_add_order(LOCATE_AAPL, 31, ts + 1_000, 202, b"S", 200, STOCK_AAPL, PX_175_51),
        msg_trade_non_cross(LOCATE_AAPL, 32, ts + 2_000, 0, b"B", 150, STOCK_AAPL, PX_175_51, 9020),
        msg_add_order(LOCATE_AAPL, 33, ts + 10_000, 203, b"B", 50, STOCK_AAPL, PX_175_50),
        msg_add_order(LOCATE_AAPL, 34, ts + 150_000, 204, b"B", 100, STOCK_AAPL, PX_175_49),
        msg_order_delete(LOCATE_AAPL, 35, ts + 170_000, 201),
        msg_order_delete(LOCATE_AAPL, 36, ts + 171_000, 202),
        msg_order_delete(LOCATE_AAPL, 37, ts + 172_000, 203),
        msg_order_delete(LOCATE_AAPL, 38, ts + 173_000, 204),
    ]
    return recs, ts + 5_000_000


def build_adverse_scratch_scenario(ts):
    """Build Scenario 3: entry fill followed by bid-cushion erosion triggering 0-tick scratch."""
    recs = [
        msg_add_order(LOCATE_AAPL, 50, ts, 301, b"B", 100, STOCK_AAPL, PX_175_50),
        msg_add_order(LOCATE_AAPL, 51, ts + 1_000, 302, b"S", 300, STOCK_AAPL, PX_175_51, b"NSDQ"),
        msg_trade_non_cross(LOCATE_AAPL, 52, ts + 2_000, 0, b"B", 150, STOCK_AAPL, PX_175_51, 9030),
        msg_add_order(LOCATE_AAPL, 53, ts + 5_000, 303, b"B", 450, STOCK_AAPL, PX_175_50),
        msg_order_executed(LOCATE_AAPL, 54, ts + 10_000, 301, 100, 9031),
        msg_order_executed(LOCATE_AAPL, 55, ts + 12_000, 303, 100, 9032),
        msg_order_cancel(LOCATE_AAPL, 56, ts + 20_000, 303, 200),
        msg_order_delete(LOCATE_AAPL, 57, ts + 35_000, 303),
        msg_order_delete(LOCATE_AAPL, 58, ts + 36_000, 302),
        msg_system_event(59, ts + 50_000, b"M"),
    ]
    return recs


def generate_dataset(out_path):
    """Assemble all ITCH 5.0 scenarios and write the binary dataset to out_path."""
    parent = os.path.dirname(os.path.abspath(out_path))
    if parent:
        os.makedirs(parent, exist_ok=True)

    r0, ts = build_open_and_book(OPEN_TS_NS)
    r1, ts = build_winning_scenario(ts)
    r2, ts = build_weak_queue_cancel_scenario(ts)
    r3 = build_adverse_scratch_scenario(ts)
    all_records = r0 + r1 + r2 + r3
    payload = b"".join(all_records)

    with open(out_path, "wb") as fp:
        fp.write(payload)
    print(f"wrote {len(all_records)} ITCH 5.0 records ({len(payload)} bytes) to {out_path}")


def main():
    """Parse CLI arguments and generate the binary ITCH 5.0 benchmark file."""
    if len(sys.argv) != 2 or sys.argv[1] in ("-h", "--help"):
        sys.exit(f"usage: python3 -I {sys.argv[0]} <output.itch>")
    generate_dataset(sys.argv[1])


if __name__ == "__main__":
    main()
