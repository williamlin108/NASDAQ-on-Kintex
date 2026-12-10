import React from 'react';
import { motion } from 'framer-motion';
import { AlertTriangle, CheckCircle2 } from 'lucide-react';
import { SlideHeader } from '../components/SlideHeader';

interface SlideProps {
  step: number;
}

export const Slide07Timing: React.FC<SlideProps> = ({ step }) => {
  // Step 0: 200 MHz (5.0 ns) -> MET (+1.40 ns)
  // Step 1: 330 MHz (3.0 ns) -> VIOLATION (-0.60 ns)
  // Step 2: 330 MHz + Pipeline Register -> MET (+0.90 ns)
  // Step 3: Summary formula / takeaway
  const fastClock = step >= 1;
  const pipelined = step >= 2;
  const showSummary = step >= 3;

  const freqMHz = fastClock ? 330 : 200;
  const periodNs = fastClock ? 3.0 : 5.0;

  const clkToQ = 0.35;
  const logicDelay = pipelined ? 1.05 : 2.15;
  const routingDelay = pipelined ? 0.55 : 0.95;
  const setupTime = 0.15;

  const totalPathNs = clkToQ + logicDelay + routingDelay + setupTime;
  const slackNs = periodNs - totalPathNs;
  const timingMet = slackNs >= 0;

  const barScale = (ns: number) => `${Math.min(100, (ns / 5.8) * 100)}%`;

  return (
    <div className="h-full w-full flex flex-col justify-between px-[110px] py-[82px] bg-white">
      <SlideHeader
        title="Static Timing Analysis"
        subtitle="Every signal must travel from Launch FF to Capture FF before the next clock edge."
        slideNumber="07 / 08"
      />

      {/* Main Timing Card */}
      <div className="rounded-3xl bg-[var(--surface-soft)] border border-[var(--border)] p-10 my-auto space-y-10">
        {/* Top Scenario & Slack Readout */}
        <div className="grid grid-cols-12 gap-8 items-center">
          <div className="col-span-7">
            <div className="text-[16px] font-semibold text-[var(--accent)]">
              {step === 0 && 'Scenario 1 · 200 MHz Target Clock'}
              {step === 1 && 'Scenario 2 · Raising Clock to 330 MHz'}
              {step >= 2 && 'Scenario 3 · Adding a Pipeline Register'}
            </div>
            <div className="mt-1.5 text-[34px] font-bold text-[var(--ink)]">
              {freqMHz} MHz Clock · {periodNs.toFixed(1)} ns Budget
            </div>
            <p className="mt-2 text-[20px] text-[var(--ink-secondary)]">
              {step === 0 && 'At 200 MHz, the combinational path easily finishes before the 5.0 ns deadline.'}
              {step === 1 && 'At 330 MHz (3.0 ns period), the signal arrives too late—causing a setup violation.'}
              {step >= 2 && 'Splitting the LUT cloud with a pipeline register cuts path delay in half and closes timing.'}
            </p>
          </div>

          <motion.div
            key={`${timingMet}-${slackNs.toFixed(2)}`}
            initial={{ scale: 0.96, opacity: 0.7 }}
            animate={{ scale: 1, opacity: 1 }}
            transition={{ duration: 0.25 }}
            className={`col-span-5 rounded-2xl border-2 p-6 flex items-center justify-between ${
              timingMet
                ? 'bg-[var(--emerald-soft)] border-[var(--emerald)]'
                : 'bg-[var(--rose-soft)] border-[var(--rose)]'
            }`}
          >
            <div>
              <div className="text-[15px] font-medium text-[var(--ink-secondary)]">
                Timing Slack (Mock)
              </div>
              <div
                className={`mt-1 font-mono text-[46px] font-bold leading-none ${
                  timingMet ? 'text-[var(--emerald)]' : 'text-[var(--rose)]'
                }`}
              >
                {slackNs >= 0 ? '+' : ''}
                {slackNs.toFixed(2)} ns
              </div>
            </div>
            <div
              className={`inline-flex items-center gap-2 px-4 py-2 rounded-xl font-mono text-[17px] font-bold text-white ${
                timingMet ? 'bg-[var(--emerald)]' : 'bg-[var(--rose)]'
              }`}
            >
              {timingMet ? (
                <>
                  <CheckCircle2 className="w-5 h-5" /> MET
                </>
              ) : (
                <>
                  <AlertTriangle className="w-5 h-5" /> VIOLATION
                </>
              )}
            </div>
          </motion.div>
        </div>

        {/* Visual Delay Bar vs Clock Deadline */}
        <div className="pt-4 border-t border-[var(--border)] space-y-5">
          <div className="flex items-center justify-between font-mono text-[17px] text-[var(--ink-secondary)]">
            <span>Total Path Delay: {totalPathNs.toFixed(2)} ns</span>
            <span>Clock Period Deadline: {periodNs.toFixed(2)} ns</span>
          </div>

          <div className="relative h-[96px] rounded-2xl bg-white border border-[var(--border)] px-3 flex items-center mt-8">
            <div className="h-[60px] flex items-center gap-1 w-full relative z-10">
              <motion.div
                animate={{ width: barScale(clkToQ) }}
                transition={{ duration: 0.4, ease: [0.23, 1, 0.32, 1] }}
                className="h-full rounded-l-lg bg-slate-800 text-white flex items-center justify-center font-mono text-[14px] font-semibold overflow-hidden"
              >
                FF
              </motion.div>
              <motion.div
                animate={{ width: barScale(logicDelay) }}
                transition={{ duration: 0.4, ease: [0.23, 1, 0.32, 1] }}
                className="h-full bg-[var(--accent)] text-white flex items-center justify-center font-mono text-[16px] font-semibold overflow-hidden whitespace-nowrap px-3"
              >
                LUT Logic ({logicDelay.toFixed(2)} ns)
              </motion.div>
              <motion.div
                animate={{ width: barScale(routingDelay) }}
                transition={{ duration: 0.4, ease: [0.23, 1, 0.32, 1] }}
                className="h-full bg-[var(--amber)] text-white flex items-center justify-center font-mono text-[16px] font-semibold overflow-hidden whitespace-nowrap px-3"
              >
                Route ({routingDelay.toFixed(2)} ns)
              </motion.div>
              <motion.div
                animate={{ width: barScale(setupTime) }}
                transition={{ duration: 0.4, ease: [0.23, 1, 0.32, 1] }}
                className="h-full rounded-r-lg bg-[var(--emerald)]"
              />
            </div>

            {/* Clock Deadline Marker */}
            <motion.div
              animate={{ left: barScale(periodNs) }}
              transition={{ type: 'spring', bounce: 0, duration: 0.45 }}
              className="absolute top-0 bottom-0 w-[4px] bg-[var(--ink)] z-20"
            >
              <span className="absolute -top-9 -translate-x-1/2 px-3.5 py-1 rounded-lg bg-[var(--ink)] text-white font-mono text-[15px] font-semibold whitespace-nowrap">
                Clock Edge ({periodNs.toFixed(1)} ns)
              </span>
            </motion.div>
          </div>
        </div>
      </div>

      {/* Bottom Formula Takeaway */}
      <motion.div
        initial={false}
        animate={{ opacity: showSummary ? 1 : 0.45 }}
        className="flex items-center justify-between text-[18px] text-[var(--ink-secondary)] pt-4 border-t border-[var(--border)]"
      >
        <span>Pipelining trades 1 extra cycle of latency for much higher clock frequency.</span>
        <span className="font-mono text-[16px] text-[var(--ink-muted)]">
          Slack = T_clk − (T_clk2q + T_logic + T_route + T_setup)
        </span>
      </motion.div>
    </div>
  );
};
