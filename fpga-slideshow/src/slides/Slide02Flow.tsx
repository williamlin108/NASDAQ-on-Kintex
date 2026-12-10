import React from 'react';
import { motion } from 'framer-motion';
import {
  FileCode2,
  Activity,
  Cpu,
  Grid3X3,
  Clock,
  Download,
} from 'lucide-react';
import { SlideHeader } from '../components/SlideHeader';

interface SlideProps {
  step: number;
}

const stages = [
  {
    name: 'RTL Design',
    artifact: 'module.sv',
    icon: FileCode2,
    summary: 'Describe parallel pipelines, state machines, and registers in SystemVerilog.',
    metric: '~1,200 mock LOC',
  },
  {
    name: 'Simulation',
    artifact: 'waves.vcd',
    icon: Activity,
    summary: 'Verify cycle-accurate logic against testbench vectors before synthesis.',
    metric: '100% mock pass',
  },
  {
    name: 'Synthesis',
    artifact: 'netlist.edif',
    icon: Cpu,
    summary: 'Compile RTL expressions into Look-Up Tables (LUTs), Flip-Flops, BRAM, and DSPs.',
    metric: '4,820 mock LUTs',
  },
  {
    name: 'Place & Route',
    artifact: 'routed.dcp',
    icon: Grid3X3,
    summary: 'Assign logic blocks to physical tiles on the die and wire interconnects.',
    metric: '18% mock fabric',
  },
  {
    name: 'Timing Closure',
    artifact: 'timing.rpt',
    icon: Clock,
    summary: 'Prove every signal arrives before the next clock edge with positive slack.',
    metric: '+0.42 ns slack',
  },
  {
    name: 'Bitstream',
    artifact: 'design.bit',
    icon: Download,
    summary: 'Generate the binary configuration image and flash the FPGA over JTAG or PCIe.',
    metric: '250 MHz clock',
  },
];

export const Slide02Flow: React.FC<SlideProps> = ({ step }) => {
  const revealedCount = Math.min(step, stages.length);
  const current = revealedCount > 0 ? stages[revealedCount - 1] : null;

  return (
    <div className="h-full w-full flex flex-col justify-between px-[110px] py-[82px] bg-white">
      <SlideHeader
        title="The Six Stages of FPGA Design"
        subtitle="Each stage transforms the design closer to physical silicon."
        slideNumber="02 / 08"
      />

      {/* Horizontal Flow Diagram */}
      <div className="relative my-auto">
        <div className="absolute top-[52px] left-[88px] right-[88px] h-[4px] bg-[var(--surface-muted)] rounded-full overflow-hidden">
          <motion.div
            className="h-full bg-[var(--accent)]"
            animate={{
              width:
                revealedCount <= 1
                  ? '0%'
                  : `${((revealedCount - 1) / (stages.length - 1)) * 100}%`,
            }}
            transition={{ duration: 0.38, ease: [0.23, 1, 0.32, 1] }}
          />
        </div>

        <div className="grid grid-cols-6 gap-5 relative z-10">
          {stages.map((stage, idx) => {
            const Icon = stage.icon;
            const visible = idx < revealedCount;
            const isCurrent = idx === revealedCount - 1;
            return (
              <motion.div
                key={stage.name}
                initial={false}
                animate={{
                  opacity: visible ? 1 : 0.2,
                  y: visible ? 0 : 14,
                  scale: isCurrent ? 1.02 : 1,
                }}
                transition={{ duration: 0.32, ease: [0.23, 1, 0.32, 1] }}
                className={`p-6 rounded-2xl border transition-colors ${
                  isCurrent
                    ? 'bg-[var(--accent-soft)] border-[var(--accent)] shadow-md'
                    : visible
                      ? 'bg-white border-[var(--border-strong)]'
                      : 'bg-[var(--surface-soft)] border-[var(--border)]'
                }`}
              >
                <div className="flex items-center justify-between mb-5">
                  <div
                    className={`w-12 h-12 rounded-xl flex items-center justify-center ${
                      isCurrent
                        ? 'bg-[var(--accent)] text-white'
                        : visible
                          ? 'bg-[var(--surface-muted)] text-[var(--ink)]'
                          : 'bg-white text-[var(--ink-muted)]'
                    }`}
                  >
                    <Icon className="w-5 h-5" />
                  </div>
                  <span className="font-mono text-[15px] text-[var(--ink-muted)]">
                    0{idx + 1}
                  </span>
                </div>

                <div className="text-[22px] font-bold text-[var(--ink)]">
                  {stage.name}
                </div>
                <div className="mt-2 font-mono text-[15px] text-[var(--ink-muted)]">
                  {stage.artifact}
                </div>
              </motion.div>
            );
          })}
        </div>
      </div>

      {/* Active Stage Description Callout */}
      <div className="min-h-[190px] flex items-center">
        {current ? (
          <motion.div
            key={current.name}
            initial={{ opacity: 0, y: 12 }}
            animate={{ opacity: 1, y: 0 }}
            transition={{ duration: 0.28, ease: [0.23, 1, 0.32, 1] }}
            className="w-full rounded-2xl bg-[var(--surface-soft)] border border-[var(--border)] px-10 py-8 flex items-center justify-between gap-10"
          >
            <div>
              <div className="text-[16px] font-semibold text-[var(--accent)]">
                Stage {revealedCount} of 6
              </div>
              <div className="mt-1 text-[30px] font-bold text-[var(--ink)]">
                {current.name}
              </div>
              <p className="mt-2 text-[22px] text-[var(--ink-secondary)]">
                {current.summary}
              </p>
            </div>
            <div className="shrink-0 text-right border-l border-[var(--border)] pl-10">
              <div className="text-[15px] text-[var(--ink-muted)]">Mock Artifact</div>
              <div className="mt-1 font-mono text-[22px] font-semibold text-[var(--ink)]">
                {current.artifact}
              </div>
              <div className="mt-1 font-mono text-[17px] text-[var(--emerald)]">
                {current.metric}
              </div>
            </div>
          </motion.div>
        ) : (
          <div className="w-full rounded-2xl border border-dashed border-[var(--border-strong)] px-10 py-8 text-[21px] text-[var(--ink-muted)]">
            Click anywhere to step through Stage 1 → Stage 6.
          </div>
        )}
      </div>
    </div>
  );
};
