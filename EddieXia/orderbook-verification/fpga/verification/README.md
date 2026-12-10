# Independent order book verification (local prototype)

Additive, verification-only files for `fpga/` at snapshot
`20e50b5b2cef10f126a232ac293a44f4295d1c18`. Migrated from the earlier GeminiImpl prototype. The order book, parser and tracker core RTL and the bundled dataset are byte-identical to the earlier snapshot. The tracker package changes only in comments. SFP2 and virtual-FPGA additions are deliberately outside this test. No production RTL, original testbench,
or GitHub files changed. This prototype is packaged in a separate contribution folder; no remote commit or push was performed.

## Goal

Check the FPGA against an independent Python model, not just whether simulation
reaches EOF without a fault. The existing spread logger cannot do this by itself:
it emits changes in spread, not every individual best price or level quantity,
and the existing replay injects simulated OUCH orders. This separate top passes
raw ITCH bytes directly into `tracker_core`, disables trading, injects no synthetic
opening cross or OUCH events, and drains the RTL after each record. It observes
one settled snapshot per input record, not pipeline throughput or cycle-by-cycle
transient behavior.

## Run

Requires Python 3.8+ (standard library only), Verilator 5.x with timing support,
Make and a C++ compiler. The repository reports using Verilator 5.054. From
`fpga/`:

```bash
python3 -m unittest discover -s verification -p 'test_*.py' -v
LIMIT=5000 bash verification/run_orderbook_check.sh   # first 5,000 messages
bash verification/run_orderbook_check.sh              # all 450,502 records
```

Set `CXX=/path/to/clang++` or `JOBS=4` as needed. `OUT` defaults to
`verification/output`; use a separate output directory for multiple runs.
The runner defaults to the included QQQ dataset and matching QQQ/$207 settings.
`ITCH` may select another QQQ input with the same settings. For another symbol
or base price, change both Python CLI settings and SV parameters consistently;
the runner is intentionally configured only for QQQ. Run the repository's
existing `scripts/run_all_tests.sh` separately; this new test is deliberately
outside `tb/` so that script's glob is not affected.

Outputs: `reference.json`, `vectors.txt` (~63 MiB for the full day),
`rtl_trace.csv`, `comparison.json`, and the Verilator build directory.
The shell exits nonzero on compilation errors, simulation errors, or comparison
errors. A simulation fault stops capture with the fault code and record number;
inspect the partial trace. No RTL pass is declared merely on capture completion.

To generate the vectors without Verilator:

```bash
python3 verification/orderbook_reference.py generate \
  --itch tb/data/20191230_QQQ.itch --output /tmp/vectors.txt
```

To compare a completed trace independently:

```bash
python3 verification/orderbook_reference.py compare \
  --itch tb/data/20191230_QQQ.itch --trace verification/output/rtl_trace.csv
```
Use the same `--limit` for generate and compare if a prefix was captured.

## Verification contract

- Decode original big-endian bytes with Python and track all live order IDs,
  side, price and remaining quantity in dictionaries. Support A/F/E/C/X/D/U;
  C reduces the *resting* price level, U preserves side and replaces the ID.
- Latch the target stock locate from the first matching R; S passes globally;
  other stock messages and unsupported message types are filtered.
- Compare raw-input record ordinal, accepted message count, both valid flags,
  best bid/ask prices, aggregate shares at those prices and touched BRAM levels.
  Compare the two touched levels of a replace atomically after settling.
- Compare against the *actual* window base supplied by the DUT (32 ticks).
  Keep whole-book and configured-table BBO separate; report whenever the
  true BBO is outside the fixed table, or the window misses the table BBO.
  These scope differences are not silently treated as arithmetic mismatches.
- Prices are integer Price(4), not floats; 100 units = $0.01. The default
  configured table spans $207.00 through $217.23 inclusive. Non-cent prices
  inside that table are explicitly rejected rather than guessing a policy.
- BRAM values are compared to exact, unbounded Python quantities. If RTL wraps
  a 24-bit quantity, a mismatch should be detected when that level is probed.
- Missing/extra records, invalid window base, RTL faults and value mismatches
  fail the check. Invalid input framing, unknown references, duplicate live
  references and excessive decrements fail reference generation.

## Evidence and limitations

`reference_results.json` is a real full-dataset Python run; it contains no RTL
results. `python_test_results.txt` is a real test execution. The comparator's
positive and negative tests use mock traces, not HDL results. Verilator and
Vivado were unavailable in the current sandbox, so the new SystemVerilog
top has NOT been compiled or run yet. Compilation/debugging is the next task.

This is a serialized functional test, not full line-rate verification. It
bypasses MAC/UDP, checks touched BRAM entries and current BBO rather than every
entry of the RAM after every event, and does not verify internal hashmap entries,
queue position, OUCH, trading decisions, hardware timing, or recentering policy
itself. Window vs table differences are counted but do not fail by default;
review these separately with the team. Some expected malformed-stream/fault
behaviors intentionally differ from the strict Python oracle and need dedicated
directed RTL tests. No claim is made that the FPGA has passed this test yet.
