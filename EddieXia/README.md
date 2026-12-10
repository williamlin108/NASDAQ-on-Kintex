# EddieXia — NASDAQ-on-Kintex contributions

This folder contains the project presentation and independent order book verification prototype, prepared against repository snapshot `20e50b5b2cef10f126a232ac293a44f4295d1c18`. The newer remote main head at packaging time was `33c80ec7b74813a8c596cc4c007a8373d596ffe3`; compatibility with changes after the snapshot is not established. No production RTL or shared files are modified.

## Presentation

- `presentation/NASDAQ_on_Kintex_Project_Presentation.pptx`: editable 14-slide technical presentation with speaker notes.
- `presentation/NASDAQ_on_Kintex_Slide_Preview.png`: slide overview.
- `presentation/source/`: presentation generation source and historical quote series. To regenerate with Node.js, install `pptxgenjs` locally, then run `node make.js` from the source directory. The source uses relative paths rather than the original environment's absolute paths. It has not been rebuilt after the path-only adjustments.

## Independent order book verification

The `orderbook-verification/fpga/verification/` subfolder contains the reference model, comparator, RTL capture testbench, runner and documented test results. Python tests previously passed; RTL compilation and comparison remain unverified.

To run it, from the repository root copy the verification folder into the existing `fpga/` directory (check for an existing `fpga/verification` folder first):

```bash
cp -r EddieXia/orderbook-verification/fpga/verification fpga/
cd fpga
python3 -m unittest discover -s verification -v
LIMIT=5000 bash verification/run_orderbook_check.sh
```

Run on a separate branch and review changes before merging. The simulation requires Verilator 5.x and a C++ compiler. These tests do not establish physical hardware correctness.
