import React from 'react';
import { motion, AnimatePresence } from 'framer-motion';
import { SlideHeader } from '../components/SlideHeader';

interface SlideProps {
  step: number;
}

const mockWords = ['0xA1', '0xB4', '0xC7', '0xD2'];

export const Slide03Rtl: React.FC<SlideProps> = ({ step }) => {
  const cycle = step;

  const stageVal = (offset: number) => {
    const idx = cycle - 1 - offset;
    if (idx < 0) return '----';
    return mockWords[idx % mockWords.length];
  };

  const stages = [
    { name: 'Stage 1: Parse', reg: 's1_data', val: stageVal(0) },
    { name: 'Stage 2: Compute', reg: 's2_data', val: stageVal(1) },
    { name: 'Stage 3: Emit', reg: 's3_out', val: stageVal(2) },
  ];

  return (
    <div className="h-full w-full flex flex-col justify-between px-[110px] py-[82px] bg-white">
      <SlideHeader
        title="RTL Design: True Hardware Parallelism"
        subtitle="Every click fires one rising clock edge—all three pipeline registers advance at the exact same instant."
        slideNumber="03 / 08"
      />

      <div className="grid grid-cols-12 gap-12 items-stretch my-auto">
        {/* Left: Clean Code Block */}
        <div className="col-span-5 rounded-2xl bg-[#0f172a] text-slate-100 overflow-hidden flex flex-col">
          <div className="px-7 py-4 bg-slate-800/80 border-b border-slate-700/60 flex items-center justify-between font-mono text-[15px]">
            <span className="text-slate-300">pipeline_demo.sv</span>
            <span className="text-sky-400">SystemVerilog</span>
          </div>
          <pre className="p-9 text-[22px] leading-[1.8] font-mono my-auto">
            <code>
              <span className="text-sky-400">always_ff</span> @(<span className="text-emerald-400">posedge</span> clk) <span className="text-sky-400">begin</span>
              {'\n'}  <span className="text-slate-400">// All 3 stages latch in parallel</span>
              {'\n'}  <span className={cycle > 0 ? 'text-white font-semibold' : 'text-slate-300'}>s1_data &lt;= in_word;</span>
              {'\n'}  <span className={cycle > 1 ? 'text-white font-semibold' : 'text-slate-300'}>s2_data &lt;= s1_data ^ 8&apos;h5A;</span>
              {'\n'}  <span className={cycle > 2 ? 'text-white font-semibold' : 'text-slate-300'}>s3_out  &lt;= s2_data + 8&apos;h01;</span>
              {'\n'}<span className="text-sky-400">end</span>
            </code>
          </pre>
        </div>

        {/* Right: Animated 3-Stage Pipeline */}
        <div className="col-span-7 rounded-2xl bg-[var(--surface-soft)] border border-[var(--border)] p-10 flex flex-col justify-between">
          <div className="flex items-center justify-between pb-6 border-b border-[var(--border)]">
            <div className="flex items-center gap-3">
              <span
                className={`w-3.5 h-3.5 rounded-full ${
                  cycle > 0 ? 'bg-[var(--accent)]' : 'bg-[var(--border-strong)]'
                }`}
              />
              <span className="font-mono text-[22px] font-semibold text-[var(--ink)]">
                Clock Cycle #{cycle}
              </span>
            </div>
            <span className="font-mono text-[17px] text-[var(--ink-secondary)]">
              {cycle === 0 ? 'Click anywhere to pulse clock' : '1 word processed per clock cycle'}
            </span>
          </div>

          <div className="grid grid-cols-3 gap-7 my-10 items-center">
            {stages.map((st, idx) => {
              const populated = st.val !== '----';
              return (
                <div key={st.name} className="relative">
                  {idx < stages.length - 1 && (
                    <div className="absolute -right-5 top-1/2 -translate-y-1/2 font-mono text-[24px] text-[var(--ink-muted)] z-10">
                      →
                    </div>
                  )}

                  <div
                    className={`rounded-2xl border-2 p-6 text-center transition-colors ${
                      populated
                        ? 'bg-white border-[var(--accent)] shadow-sm'
                        : 'bg-white/60 border-[var(--border)]'
                    }`}
                  >
                    <div className="text-[17px] font-semibold text-[var(--ink-secondary)] mb-4">
                      {st.name}
                    </div>

                    <div className="h-[74px] flex items-center justify-center overflow-hidden">
                      <AnimatePresence mode="popLayout">
                        <motion.div
                          key={`${st.name}-${cycle}`}
                          initial={{ opacity: 0, x: -28 }}
                          animate={{ opacity: 1, x: 0 }}
                          exit={{ opacity: 0, x: 28 }}
                          transition={{ type: 'spring', bounce: 0, duration: 0.36 }}
                          className={`font-mono text-[36px] font-bold ${
                            populated ? 'text-[var(--accent)]' : 'text-slate-300'
                          }`}
                        >
                          {st.val}
                        </motion.div>
                      </AnimatePresence>
                    </div>

                    <div className="mt-4 pt-3 border-t border-[var(--border)] flex items-center justify-between font-mono text-[14px] text-[var(--ink-muted)]">
                      <span>{st.reg}</span>
                      <span>▲ CLK</span>
                    </div>
                  </div>
                </div>
              );
            })}
          </div>

          <div className="pt-5 border-t border-[var(--border)] flex items-center justify-between text-[19px] text-[var(--ink-secondary)]">
            <span>Every flip-flop shares the same global clock edge.</span>
            <span className="font-mono font-semibold text-[var(--ink)]">Latency: 3 cycles</span>
          </div>
        </div>
      </div>
    </div>
  );
};
