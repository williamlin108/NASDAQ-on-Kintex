#!/usr/bin/env python3
"""Independent ITCH order book and settled-snapshot comparator (stdlib only)."""
import argparse
import csv
import json
from collections import Counter
from pathlib import Path

LENGTHS = dict(S=12, R=39, H=25, A=36, F=40, E=31, C=36, X=23, D=19,
               U=35, P=44, Q=40, B=19, N=20, L=26, Y=20)
PASSED = set('AFECXDUPQBH')
HEADER = 'record,base,bid_valid,bid_price,bid_shares,ask_valid,ask_price,ask_shares,probe0,probe1,accepted,fault,cycles'.split(',')


def uint(raw, start, size):
    return int.from_bytes(raw[start:start+size], 'big')


def records(path):
    with open(path, 'rb') as f:
        i = 0
        while prefix := f.read(2):
            i += 1
            if len(prefix) != 2:
                raise ValueError(f'record {i}: truncated length')
            n = int.from_bytes(prefix, 'big')
            raw = f.read(n)
            if not 11 <= n <= 64 or len(raw) != n:
                raise ValueError(f'record {i}: invalid length {n}, got {len(raw)}')
            kind = chr(raw[0])
            if kind in LENGTHS and n != LENGTHS[kind]:
                raise ValueError(f'record {i}: {kind} length {n}, expected {LENGTHS[kind]}')
            yield i, raw


class Book:
    def __init__(self, symbol='QQQ', open_price=2070000):
        if not 1 <= len(symbol) <= 8 or not symbol.isascii():
            raise ValueError('symbol must be 1–8 ASCII characters')
        if not 0 <= open_price <= 2**32-1-102300:
            raise ValueError('invalid open_price')
        self.symbol = symbol.encode().ljust(8)
        self.open_price = open_price
        self.locate = None
        self.orders = {}  # reference -> (side, resting price, shares)
        self.levels = [Counter(), Counter()]  # 0 sell, 1 buy; exact price(4)
        self.counts = Counter()
        self.max_orders = 0
        self.max_level = 0
        self.max_row = 0
        self.rows = Counter()
        self.outside_adds = 0
        self.noncent_adds = 0

    def address(self, side, price):
        diff = price - self.open_price
        if 0 <= diff < 102400:
            if diff % 100:
                raise ValueError(f'non-cent in-table price {price}; explicit mapping policy required')
            return side * 1024 + diff // 100
        return -1

    def change(self, side, price, amount, touched):
        address = self.address(side, price)
        if address >= 0:
            touched.add(address)
        new = self.levels[side][price] + amount
        if new < 0:
            raise ValueError('negative price level')
        if new:
            self.levels[side][price] = new
            self.max_level = max(self.max_level, new)
        else:
            self.levels[side].pop(price, None)

    def add(self, ref, side, price, shares, touched):
        if ref in self.orders or shares <= 0:
            raise ValueError(f'duplicate reference or zero shares: {ref}')
        self.change(side, price, shares, touched)
        self.orders[ref] = (side, price, shares)
        row = ref & 0x3fff
        self.rows[row] += 1
        self.max_row = max(self.max_row, self.rows[row])
        self.max_orders = max(self.max_orders, len(self.orders))
        self.outside_adds += self.address(side, price) < 0
        self.noncent_adds += price % 100 != 0

    def remove(self, ref, amount, touched):
        if ref not in self.orders:
            raise ValueError(f'unknown order reference {ref}')
        side, price, shares = self.orders[ref]
        if amount is None:
            amount = shares
        if not 0 < amount <= shares:
            raise ValueError(f'invalid removal {amount} from {shares} shares (ref {ref})')
        self.change(side, price, -amount, touched)
        if amount == shares:
            del self.orders[ref]
            self.rows[ref & 0x3fff] -= 1
        else:
            self.orders[ref] = (side, price, shares - amount)
        return side

    def apply(self, raw):
        kind, loc = chr(raw[0]), uint(raw, 1, 2)
        self.counts[kind] += 1
        touched = set()
        if kind == 'R' and raw[11:19] == self.symbol and self.locate is None:
            self.locate = loc
        accepted = int(kind == 'S' or (kind in PASSED and self.locate is not None and loc == self.locate))
        if accepted and kind in 'AFECXDU':
            ref = uint(raw, 11, 8)
            if kind in 'AF':
                if raw[19:20] not in (b'B', b'S') or raw[24:32] != self.symbol:
                    raise ValueError('unexpected side or symbol in add')
                self.add(ref, int(raw[19:20] == b'B'), uint(raw, 32, 4), uint(raw, 20, 4), touched)
            elif kind == 'U':
                side = self.remove(ref, None, touched)
                self.add(uint(raw, 19, 8), side, uint(raw, 31, 4), uint(raw, 27, 4), touched)
            else:
                self.remove(ref, None if kind == 'D' else uint(raw, 19, 4), touched)
        return accepted, sorted(touched)

    def probe(self, address):
        if address == -1:
            return 0
        side, idx = divmod(address, 1024)
        return self.levels[side][self.open_price + idx * 100]

    def bbo(self, base=None, table_only=False):
        if base is not None:
            low, high = self.open_price + base*100, self.open_price + (base+32)*100
        elif table_only:
            low, high = self.open_price, self.open_price + 102400
        else:
            low, high = 0, 2**32
        result = []
        for side, choose in ((1, max), (0, min)):
            p = choose((p for p in self.levels[side] if low <= p < high), default=None)
            result.extend((0, 0, 0) if p is None else (1, p, self.levels[side][p]))
        return tuple(result)


def replay(args, mode):
    book = Book(args.symbol, args.open_price)
    n = mismatches = window_limits = table_limits = accepted_total = timestamp_reversals = 0
    previous_ts = None
    examples = []
    with open(args.output if mode == 'generate' else args.trace, 'w' if mode == 'generate' else 'r', newline='') as f:
        reader = None if mode == 'generate' else csv.DictReader(f)
        if reader is not None and reader.fieldnames != HEADER:
            raise ValueError(f'unexpected trace columns: {reader.fieldnames}')
        for i, raw in records(args.itch):
            if args.limit and i > args.limit:
                break
            n = i
            try:
                accepted, probes = book.apply(raw)
            except ValueError as exc:
                raise ValueError(f'record {i} {chr(raw[0])} ts={uint(raw,5,6)}: {exc}') from exc
            accepted_total += accepted
            ts = uint(raw, 5, 6)
            timestamp_reversals += previous_ts is not None and ts < previous_ts
            previous_ts = ts
            global_bbo, table_bbo = book.bbo(), book.bbo(table_only=True)
            table_limits += global_bbo != table_bbo
            probes += [-1] * (2-len(probes))
            if mode == 'generate':
                # Byte zero is the least significant byte, as on the RTL stream.
                f.write(f'{i} {len(raw)} {int.from_bytes(raw,"little"):0128x} {probes[0]} {probes[1]}\n')
                continue
            if mode != 'compare':
                continue
            row = next(reader, None)
            if row is None:
                raise ValueError(f'trace ended before record {i}')
            v = {k: int(row[k]) for k in HEADER}
            if v['record'] != i or not 0 <= v['base'] <= 992:
                raise ValueError(f'record alignment or invalid window base at {i}: {v}')
            got = tuple(v[k] for k in HEADER[2:8])
            # Ignore stale price/quantity values when the valid flag is low.
            got = tuple(got[j] if j%3 == 0 or got[j-j%3] else 0 for j in range(6))
            expected = book.bbo(v['base'])
            window_limits += expected != table_bbo
            issues = []
            if got != expected:
                issues.append(f'window BBO got {got}, expected {expected}')
            for j, addr in enumerate(probes):
                if v[f'probe{j}'] != book.probe(addr):
                    issues.append(f'BRAM address {addr}: got {v[f"probe{j}"]}, expected {book.probe(addr)}')
            if v['accepted'] != accepted:
                issues.append(f'parser accepted {v["accepted"]}, expected {accepted}')
            if v['fault']:
                issues.append(f'RTL fault code {v["fault"]}')
            if issues:
                mismatches += 1
                if len(examples) < 15:
                    examples.append({'record': i, 'type': chr(raw[0]), 'ts': uint(raw,5,6), 'issues': issues})
        if reader is not None and next(reader, None) is not None:
            raise ValueError('trace contains extra records')
    if not n or book.locate is None:
        raise ValueError('no records or no matching stock directory')
    summary = dict(mode=mode, records=n, symbol=args.symbol, locate=book.locate,
                   accepted_messages=accepted_total, message_counts=dict(book.counts),
                   max_active_orders=book.max_orders, max_hash_row_occupancy=book.max_row,
                   max_shares_at_price=book.max_level, outside_table_adds=book.outside_adds,
                   noncent_adds=book.noncent_adds, final_active_orders=len(book.orders),
                   timestamp_reversals=timestamp_reversals, table_differs_from_global_records=table_limits)
    if mode == 'compare':
        summary.update(mismatched_records=mismatches, window_differs_from_table_records=window_limits,
                       first_mismatches=examples)
    print(json.dumps(summary, indent=2))
    return int(mismatches > 0)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('mode', choices=['generate', 'compare'])
    p.add_argument('--itch', required=True, type=Path)
    p.add_argument('--symbol', default='QQQ')
    p.add_argument('--open-price', type=int, default=2070000)
    p.add_argument('--limit', type=int, default=0, help='0 = all records')
    p.add_argument('--output', type=Path, default=Path('vectors.txt'))
    p.add_argument('--trace', type=Path, default=Path('rtl_trace.csv'))
    args = p.parse_args()
    if args.limit < 0:
        p.error('--limit must be nonnegative')
    try:
        return replay(args, args.mode)
    except (ValueError, OSError) as exc:
        p.exit(2, f'ERROR: {exc}\n')


if __name__ == '__main__':
    raise SystemExit(main())
