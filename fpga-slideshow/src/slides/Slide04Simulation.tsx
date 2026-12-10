import React from 'react';
import { motion } from 'framer-motion';
import { CheckCircle2 } from 'lucide-react';
import { SlideHeader } from '../components/SlideHeader';

interface SlideProps {
  step: number;
}

const TOTAL_CYCLES = 8;
const inputWords = ['--', 'A1', 'B4', 'C7', 'D2', '--', '--', '--'];
const outputWords = ['--', '--', '--', 'FB', 'EE', '9D', '88', '--'];

export const Slide04Simulation: React.FC<SlideProps> = ({ step }) => {
  const showInputs = step >= 1;
  const showLatency = step >= 2;
  const showOutputs = step >= 3;
  const showPass = step >= 4;

  const clkPath = Array.from({ length: TOTAL_CYCLES })
    .map((_, i) => {
      const x = i * 160;
      return `${i === 0 ? 'M' : 'L'} ${x} 44 L ${x} 8 L ${x + 80} 8 L ${x + 80} 44 L ${x + 160} 44`;
    })
    .join(' ');

  const validInPath = 'M 0 44 L 160 44 L 160 8 L 800 8 L 800 44 L 1280 44';
  const validOutPath = 'M 0 44 L 480 44 L 480 8 L 1120 8 L 1120 44 L 1280 44';

  return (
    <div className="h-full w-full flex flex-col justify-between px-[110px] py-[82px] bg-white">
      <SlideHeader
        title="Functional Simulation"
        subtitle="Verify exact cycle-by-cycle waveforms against a testbench before building hardware."
        slideNumber="04 / 08"
      />

      {/* Waveform Viewer */}
      <div className="rounded-2xl bg-[var(--surface-soft)] border border-[var(--border)] overflow-hidden my-auto">
        <div className="px-8 py-4 bg-[var(--surface-muted)] border-b border-[var(--border)] flex items-center justify-between font-mono text-[16px]">
          <span className="text-[var(--ink-secondary)]">mock_testbench.vcd</span>
          <span className="text-[var(--accent)] font-semibold">
            {step === 0
              ? 'Click anywhere to drive input stimulus'
              : step === 1
                ? 'Step 1: Input burst driven'
                : step === 2
                  ? 'Step 2: 2-cycle pipeline delay'
                  : step === 3
                    ? 'Step 3: Output burst captured'
                    : 'Step 4: Scoreboard verified'}
          </span>
        </div>

        <div className="p-8 bg-white">
          {/* Cycle Header */}
          <div className="grid grid-cols-[200px_1fr] items-center pb-3">
            <span className="text-[15px] font-semibold text-[var(--ink-muted)]">Signal</span>
            <div className="grid grid-cols-8 font-mono text-[16px] text-[var(--ink-muted)]">
              {Array.from({ length: TOTAL_CYCLES }).map((_, i) => (
                <div key={i} className="pl-2.5 border-l border-[var(--border)]">
                  C{i}
                </div>
              ))}
            </div>
          </div>

          {/* clk */}
          <div className="grid grid-cols-[200px_1fr] items-center py-3.5 border-t border-[var(--border)]">
            <span className="font-mono text-[18px] font-medium text-[var(--ink)]">clk</span>
            <svg viewBox="0 0 1280 52" className="w-full h-[50px]" preserveAspectRatio="none">
              <path d={clkPath} fill="none" stroke="#0f172a" strokeWidth="2.5" />
            </svg>
          </div>

          {/* valid_in */}
          <div className="grid grid-cols-[200px_1fr] items-center py-3.5 border-t border-[var(--border)]">
            <span className="font-mono text-[18px] font-medium text-[var(--accent)]">valid_in</span>
            <svg viewBox="0 0 1280 52" className="w-full h-[50px]" preserveAspectRatio="none">
              <motion.path
                d={validInPath}
                fill="none"
                stroke="#2563eb"
                strokeWidth="3"
                initial={false}
                animate={{ pathLength: showInputs ? 1 : 0, opacity: showInputs ? 1 : 0 }}
                transition={{ duration: 0.65, ease: [0.23, 1, 0.32, 1] }}
              />
            </svg>
          </div>

          {/* data_in */}
          <div className="grid grid-cols-[200px_1fr] items-center py-3.5 border-t border-[var(--border)]">
            <span className="font-mono text-[18px] font-medium text-[var(--ink-secondary)]">data_in[7:0]</span>
            <div className="grid grid-cols-8 gap-2">
              {inputWords.map((word, i) => (
                <motion.div
                  key={i}
                  initial={false}
                  animate={{ opacity: showInputs ? 1 : 0.15, scale: showInputs ? 1 : 0.96 }}
                  transition={{ duration: 0.25, delay: showInputs ? i * 0.04 : 0 }}
                  className={`h-[46px] rounded-lg flex items-center justify-center font-mono text-[18px] font-semibold border ${
                    word !== '--' && showInputs
                      ? 'bg-[var(--accent-soft)] border-blue-300 text-[var(--accent)]'
                      : 'bg-[var(--surface-soft)] border-transparent text-slate-300'
                  }`}
                >
                  {word !== '--' ? `0x${word}` : '--'}
                </motion.div>
              ))}
            </div>
          </div>

          {/* Latency Callout Row */}
          <motion.div
            initial={false}
            animate={{ opacity: showLatency ? 1 : 0, height: showLatency ? 46 : 0 }}
            transition={{ duration: 0.3 }}
            className="grid grid-cols-[200px_1fr] items-center overflow-hidden"
          >
            <span />
            <div className="grid grid-cols-8">
              <div className="col-start-2 col-span-2 flex items-center justify-center">
                <div className="w-full px-3 py-1 rounded-full bg-[var(--amber-soft)] border border-amber-300 text-center font-mono text-[14px] font-semibold text-[var(--amber)]">
                  ← 2-Cycle Pipeline Latency →
                </div>
              </div>
            </div>
          </motion.div>

          {/* valid_out */}
          <div className="grid grid-cols-[200px_1fr] items-center py-3.5 border-t border-[var(--border)]">
            <span className="font-mono text-[18px] font-medium text-[var(--emerald)]">valid_out</span>
            <svg viewBox="0 0 1280 52" className="w-full h-[50px]" preserveAspectRatio="none">
              <motion.path
                d={validOutPath}
                fill="none"
                stroke="#059669"
                strokeWidth="3"
                initial={false}
                animate={{ pathLength: showOutputs ? 1 : 0, opacity: showOutputs ? 1 : 0 }}
                transition={{ duration: 0.65, ease: [0.23, 1, 0.32, 1] }}
              />
            </svg>
          </div>

          {/* data_out */}
          <div className="grid grid-cols-[200px_1fr] items-center py-3.5 border-t border-[var(--border)]">
            <span className="font-mono text-[18px] font-medium text-[var(--emerald)]">data_out[7:0]</span>
            <div className="grid grid-cols-8 gap-2">
              {outputWords.map((word, i) => (
                <motion.div
                  key={i}
                  initial={false}
                  animate={{ opacity: showOutputs ? 1 : 0.15, scale: showOutputs ? 1 : 0.96 }}
                  transition={{ duration: 0.25, delay: showOutputs ? i * 0.04 : 0 }}
                  className={`h-[46px] rounded-lg flex items-center justify-center font-mono text-[18px] font-semibold border ${
                    word !== '--' && showOutputs
                      ? 'bg-[var(--emerald-soft)] border-emerald-300 text-[var(--emerald)]'
                      : 'bg-[var(--surface-soft)] border-transparent text-slate-300'
                  }`}
                >
                  {word !== '--' ? `0x${word}` : '--'}
                </motion.div>
              ))}
            </div>
          </div>
        </div>
      </div>

      {/* Bottom Scoreboard Banner */}
      <motion.div
        initial={false}
        animate={{ opacity: showPass ? 1 : 0.35, y: showPass ? 0 : 6 }}
        transition={{ duration: 0.3 }}
        className={`flex items-center justify-between rounded-2xl border px-8 py-5 text-[20px] ${
          showPass
            ? 'bg-[var(--emerald-soft)] border-emerald-300 text-[var(--emerald)]'
            : 'bg-[var(--surface-soft)] border-[var(--border)] text-[var(--ink-muted)]'
        }`}
      >
        <div className="flex items-center gap-3 font-semibold">
          <CheckCircle2 className="w-6 h-6" />
          <span>
            {showPass
              ? 'All 4 mock test vectors match the golden reference model'
              : 'Scoreboard waiting for output burst'}
          </span>
        </div>
        <span className="font-mono text-[17px]">
          {showPass ? 'PASS (4/4)' : 'PENDING'}
        </span>
      </motion.div>
    </div>
  );
};
