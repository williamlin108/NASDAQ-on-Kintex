import React from 'react';
import { motion } from 'framer-motion';
import { SlideHeader } from '../components/SlideHeader';

interface SlideProps {
  step: number;
}

const truthRows = Array.from({ length: 8 }).map((_, idx) => {
  const ba = (idx >> 2) & 1;
  const bb = (idx >> 1) & 1;
  const bc = idx & 1;
  const y = (ba & bb) | bc;
  return { idx, ba, bb, bc, y };
});

export const Slide05Synthesis: React.FC<SlideProps> = ({ step }) => {
  const showLut = step >= 1;
  const showLookup = step >= 2;
  const showFlipFlop = step >= 3;

  // Example lookup: A=1, B=1, C=0 -> row 6 -> OUT=1
  const highlightRow = 6;

  return (
    <div className="h-full w-full flex flex-col justify-between px-[110px] py-[82px] bg-white">
      <SlideHeader
        title="Logic Synthesis: From Code to LUTs"
        subtitle="FPGAs implement Boolean logic using programmable Look-Up Tables (LUTs) paired with flip-flops."
        slideNumber="05 / 08"
      />

      <div className="grid grid-cols-12 gap-10 items-center my-auto">
        {/* Step 0: RTL Expression */}
        <div className="col-span-4 space-y-6">
          <div className="rounded-2xl bg-[#0f172a] text-white p-8">
            <div className="text-[15px] font-mono text-slate-400 mb-3">
              1. Behavioral RTL
            </div>
            <div className="font-mono text-[26px] font-semibold text-sky-400">
              assign y = (a &amp; b) | c;
            </div>
          </div>

          <motion.div
            initial={false}
            animate={{ opacity: showLookup ? 1 : 0.25, y: showLookup ? 0 : 10 }}
            transition={{ duration: 0.3 }}
            className="rounded-2xl bg-[var(--accent-soft)] border border-blue-200 p-7"
          >
            <div className="text-[15px] font-semibold text-[var(--accent)] mb-3">
              Example Input Vector
            </div>
            <div className="grid grid-cols-3 gap-3 font-mono text-center">
              {[
                { k: 'A', v: 1 },
                { k: 'B', v: 1 },
                { k: 'C', v: 0 },
              ].map((item) => (
                <div
                  key={item.k}
                  className="rounded-xl bg-white border border-blue-200 py-3"
                >
                  <div className="text-[14px] text-[var(--ink-muted)]">{item.k}</div>
                  <div className="text-[26px] font-bold text-[var(--ink)]">{item.v}</div>
                </div>
              ))}
            </div>
          </motion.div>
        </div>

        {/* Step 1-2: LUT3 Truth Table */}
        <motion.div
          initial={false}
          animate={{ opacity: showLut ? 1 : 0.2, x: showLut ? 0 : 18 }}
          transition={{ duration: 0.35, ease: [0.23, 1, 0.32, 1] }}
          className="col-span-5 rounded-2xl bg-[var(--surface-soft)] border border-[var(--border)] p-8"
        >
          <div className="flex items-center justify-between mb-5">
            <span className="text-[21px] font-bold text-[var(--ink)]">
              2. LUT3 Primitive (SRAM)
            </span>
            <span className="font-mono text-[15px] text-[var(--ink-muted)]">
              INIT = 8&apos;b1111_1010
            </span>
          </div>

          <div className="grid grid-cols-4 pb-3 border-b border-[var(--border)] text-center font-mono text-[16px] font-semibold text-[var(--ink-muted)]">
            <span>A</span>
            <span>B</span>
            <span>C</span>
            <span className="text-[var(--accent)]">OUT</span>
          </div>

          <div className="divide-y divide-[var(--border)] mt-1">
            {truthRows.map((row) => {
              const active = showLookup && row.idx === highlightRow;
              return (
                <motion.div
                  key={row.idx}
                  animate={{
                    backgroundColor: active ? '#dbeafe' : 'rgba(255,255,255,0)',
                  }}
                  transition={{ duration: 0.22 }}
                  className={`grid grid-cols-4 py-2.5 text-center font-mono text-[19px] rounded-lg ${
                    active ? 'text-[var(--ink)] font-bold' : 'text-[var(--ink-muted)]'
                  }`}
                >
                  <span>{row.ba}</span>
                  <span>{row.bb}</span>
                  <span>{row.bc}</span>
                  <span className={active ? 'text-[var(--emerald)] font-bold' : ''}>
                    {row.y}
                  </span>
                </motion.div>
              );
            })}
          </div>
        </motion.div>

        {/* Step 3: D Flip-Flop */}
        <motion.div
          initial={false}
          animate={{ opacity: showFlipFlop ? 1 : 0.2, x: showFlipFlop ? 0 : 18 }}
          transition={{ duration: 0.35, ease: [0.23, 1, 0.32, 1] }}
          className="col-span-3 flex flex-col gap-5"
        >
          <div
            className={`rounded-2xl border-2 p-8 text-center transition-colors ${
              showFlipFlop
                ? 'bg-[var(--emerald-soft)] border-[var(--emerald)]'
                : 'bg-[var(--surface-soft)] border-[var(--border)]'
            }`}
          >
            <div className="text-[18px] font-bold text-[var(--ink)]">
              3. D Flip-Flop
            </div>
            <div
              className={`my-6 font-mono text-[88px] font-bold leading-none ${
                showFlipFlop ? 'text-[var(--emerald)]' : 'text-slate-300'
              }`}
            >
              {showFlipFlop ? '1' : '—'}
            </div>
            <div className="pt-4 border-t border-emerald-200 font-mono text-[16px] text-[var(--ink-secondary)]">
              Q latched on ▲ CLK
            </div>
          </div>

          <div className="rounded-xl bg-[var(--surface-muted)] px-5 py-4 text-center text-[16px] text-[var(--ink-secondary)]">
            Packed into 1 hardware <span className="font-mono font-semibold text-[var(--ink)]">SLICE</span>
          </div>
        </motion.div>
      </div>

      <div className="flex items-center justify-between text-[18px] text-[var(--ink-muted)] pt-4 border-t border-[var(--border)]">
        <span>
          {step === 0 && 'Click to compile Boolean logic into a Look-Up Table'}
          {step === 1 && 'Click to trace an example input vector (A=1, B=1, C=0)'}
          {step === 2 && 'Click to latch the LUT output into a D Flip-Flop'}
          {step >= 3 && 'Synthesis complete — click for Place & Route'}
        </span>
        <span className="font-mono text-[16px]">Step {Math.min(step, 3)} / 3</span>
      </div>
    </div>
  );
};
