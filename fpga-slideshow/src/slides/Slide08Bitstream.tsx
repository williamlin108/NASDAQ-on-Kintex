import React from 'react';
import { motion } from 'framer-motion';
import { Cpu, CheckCircle2 } from 'lucide-react';
import { SlideHeader } from '../components/SlideHeader';

interface SlideProps {
  step: number;
}

export const Slide08Bitstream: React.FC<SlideProps> = ({ step }) => {
  const flashed = step >= 1;
  const showChecklist = step >= 2;
  const showClosing = step >= 3;

  return (
    <div className="h-full w-full flex flex-col justify-between px-[110px] py-[82px] bg-white">
      <SlideHeader
        title="Bitstream & Hardware Bring-Up"
        subtitle="The compiled .bit file configures every LUT and routing switch on the live FPGA."
        slideNumber="08 / 08"
      />

      <div className="grid grid-cols-12 gap-10 items-stretch my-auto">
        {/* Left: Bitstream Flash Status */}
        <div className="col-span-7 rounded-3xl bg-[var(--surface-soft)] border border-[var(--border)] p-10 flex flex-col justify-between">
          <div className="flex items-center justify-between">
            <div className="flex items-center gap-4">
              <div
                className={`w-14 h-14 rounded-2xl border flex items-center justify-center transition-colors ${
                  flashed
                    ? 'bg-[var(--emerald-soft)] border-[var(--emerald)] text-[var(--emerald)]'
                    : 'bg-white border-[var(--border)] text-[var(--ink-muted)]'
                }`}
              >
                <Cpu className="w-7 h-7" />
              </div>
              <div>
                <div className="text-[22px] font-bold text-[var(--ink)]">
                  JTAG / PCIe Bitstream Load (Mock)
                </div>
                <div className="font-mono text-[16px] text-[var(--ink-muted)]">
                  design_demo.bit · 14.2 MB
                </div>
              </div>
            </div>

            <span
              className={`px-4 py-1.5 rounded-full font-mono text-[15px] font-semibold border transition-colors ${
                flashed
                  ? 'bg-[var(--emerald-soft)] border-emerald-300 text-[var(--emerald)]'
                  : 'bg-white border-[var(--border)] text-[var(--ink-muted)]'
              }`}
            >
              {flashed ? 'DONE PIN HIGH' : 'READY TO FLASH'}
            </span>
          </div>

          {/* Animated Progress Bar */}
          <div className="my-10 space-y-3">
            <div className="h-5 rounded-full bg-slate-200 overflow-hidden">
              <motion.div
                className="h-full rounded-full bg-[var(--emerald)]"
                initial={false}
                animate={{ width: flashed ? '100%' : '0%' }}
                transition={{ duration: 0.9, ease: [0.23, 1, 0.32, 1] }}
              />
            </div>
            <div className="font-mono text-[15px] text-[var(--ink-muted)] truncate">
              {flashed
                ? '0xAA995566 · CRC VERIFIED · GLOBAL RESET RELEASED · USER LOGIC RUNNING'
                : 'Click anywhere to stream configuration frames onto the FPGA'}
            </div>
          </div>

          {/* Board Status LEDs */}
          <div className="grid grid-cols-4 gap-4">
            {[
              { label: 'PWR', on: true, color: 'bg-[var(--emerald)]' },
              { label: 'PROG', on: flashed, color: 'bg-[var(--accent)]' },
              { label: 'PLL LOCK', on: flashed, color: 'bg-[var(--amber)]' },
              { label: 'DONE', on: flashed, color: 'bg-[var(--emerald)]' },
            ].map((led, i) => (
              <div
                key={led.label}
                className="rounded-xl bg-white border border-[var(--border)] p-4 flex flex-col items-center gap-2.5"
              >
                <motion.span
                  initial={false}
                  animate={{ scale: led.on ? [1, 1.25, 1] : 1 }}
                  transition={{ delay: flashed ? i * 0.15 : 0, duration: 0.35 }}
                  className={`w-4 h-4 rounded-full transition-colors ${
                    led.on ? led.color : 'bg-slate-200'
                  }`}
                />
                <span className="font-mono text-[14px] font-medium text-[var(--ink-secondary)]">
                  {led.label}
                </span>
              </div>
            ))}
          </div>
        </div>

        {/* Right: Bring-Up Checklist */}
        <div className="col-span-5 rounded-3xl bg-[var(--surface-soft)] border border-[var(--border)] p-10 flex flex-col justify-between">
          <div>
            <h3 className="text-[28px] font-bold text-[var(--ink)]">
              On-Board Verification
            </h3>
            <ul className="mt-6 space-y-5 text-[21px] text-[var(--ink-secondary)]">
              {[
                'Verify clock PLL lock & clean reset release',
                'Capture internal signals with on-chip ILA probes',
                'Stream mock test packets & measure latency',
                'Iterate RTL & re-close timing as needed',
              ].map((item, idx) => (
                <motion.li
                  key={item}
                  initial={false}
                  animate={{
                    opacity: showChecklist ? 1 : 0.25,
                    x: showChecklist ? 0 : 10,
                  }}
                  transition={{ duration: 0.3, delay: showChecklist ? idx * 0.08 : 0 }}
                  className="flex items-start gap-3.5"
                >
                  <CheckCircle2
                    className={`w-6 h-6 shrink-0 mt-0.5 ${
                      showChecklist ? 'text-[var(--emerald)]' : 'text-slate-300'
                    }`}
                  />
                  <span className={showChecklist ? 'text-[var(--ink)] font-medium' : ''}>
                    {item}
                  </span>
                </motion.li>
              ))}
            </ul>
          </div>

          <motion.div
            initial={false}
            animate={{ opacity: showClosing ? 1 : 0, y: showClosing ? 0 : 8 }}
            transition={{ duration: 0.35 }}
            className="pt-6 border-t border-[var(--border)] flex items-center justify-between"
          >
            <span className="text-[24px] font-bold text-[var(--accent)]">
              Thank you — Questions?
            </span>
            <span className="font-mono text-[15px] text-[var(--ink-muted)]">
              End of Deck
            </span>
          </motion.div>
        </div>
      </div>

      <div className="flex items-center justify-between text-[17px] text-[var(--ink-muted)] pt-4 border-t border-[var(--border)]">
        <span>Press ← to step back · Press Home to restart from Slide 1</span>
        <span className="font-mono">08 / 08</span>
      </div>
    </div>
  );
};
