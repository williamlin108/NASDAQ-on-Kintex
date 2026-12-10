import React from 'react';
import { motion } from 'framer-motion';

interface SlideProps {
  step: number;
}

const traces = [
  'M 64 125 H 260 V 245 H 460 V 185 H 690',
  'M 110 470 H 320 V 350 H 530 V 440 H 730',
  'M 720 110 H 530 V 230 H 340 V 310 H 160',
  'M 80 310 H 230 V 420 H 440 V 515 H 640',
];

export const Slide01Title: React.FC<SlideProps> = ({ step }) => {
  const energized = step >= 1;

  return (
    <div className="h-full w-full flex flex-col justify-between px-[110px] py-[90px] bg-white">
      {/* Subtle top slide bar */}
      <div className="flex items-center justify-between text-[18px] text-[var(--ink-muted)]">
        <span className="font-semibold text-[var(--accent)]">Hardware Engineering Overview</span>
        <span className="font-mono text-[16px]">Illustrative Demo · Mock Data</span>
      </div>

      {/* Main Title & Animated Die Illustration */}
      <div className="grid grid-cols-12 gap-16 items-center my-auto">
        <div className="col-span-6">
          <h1 className="text-[82px] font-extrabold tracking-[-0.035em] leading-[1.05] text-[var(--ink)]">
            The FPGA Design Process
          </h1>
          <p className="mt-7 text-[28px] leading-[1.48] text-[var(--ink-secondary)]">
            How behavioral hardware code becomes a verified, timed, and running
            circuit on programmable silicon.
          </p>

          <motion.div
            initial={false}
            animate={{ opacity: energized ? 1 : 0.45, y: energized ? 0 : 6 }}
            transition={{ duration: 0.35, ease: [0.23, 1, 0.32, 1] }}
            className="mt-12 flex items-center gap-4 text-[19px] text-[var(--ink-muted)]"
          >
            <span
              className={`w-3 h-3 rounded-full transition-colors ${
                energized ? 'bg-[var(--emerald)]' : 'bg-[var(--border-strong)]'
              }`}
            />
            <span>
              {energized
                ? 'Silicon fabric active — click anywhere for Slide 2'
                : 'Click anywhere or press Space to begin'}
            </span>
          </motion.div>
        </div>

        {/* Clean Vector Chip Diagram */}
        <div className="col-span-6">
          <div className="rounded-3xl bg-[var(--surface-soft)] border border-[var(--border)] p-8">
            <svg viewBox="0 0 800 560" className="w-full h-auto block">
              <rect
                x="18"
                y="18"
                width="764"
                height="524"
                rx="20"
                fill="#ffffff"
                stroke="#e2e8f0"
                strokeWidth="2"
              />

              {Array.from({ length: 6 }).map((_, col) =>
                Array.from({ length: 4 }).map((__, row) => {
                  const x = 56 + col * 116;
                  const y = 56 + row * 118;
                  const active = energized && (col + row) % 3 === 0;
                  return (
                    <g key={`${col}-${row}`}>
                      <rect
                        x={x}
                        y={y}
                        width="86"
                        height="80"
                        rx="10"
                        fill={active ? '#eff6ff' : '#f8fafc'}
                        stroke={active ? '#2563eb' : '#e2e8f0'}
                        strokeWidth={active ? '2' : '1.5'}
                      />
                      <text
                        x={x + 43}
                        y={y + 45}
                        textAnchor="middle"
                        fill={active ? '#2563eb' : '#94a3b8'}
                        fontSize="14"
                        fontFamily="IBM Plex Mono"
                      >
                        CLB_{col}{row}
                      </text>
                    </g>
                  );
                })
              )}

              {traces.map((d, i) => (
                <path
                  key={`base-${i}`}
                  d={d}
                  fill="none"
                  stroke="#e2e8f0"
                  strokeWidth="3"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                />
              ))}

              {energized &&
                traces.map((d, i) => (
                  <motion.path
                    key={`pulse-${i}`}
                    d={d}
                    fill="none"
                    stroke={i % 2 === 0 ? '#2563eb' : '#059669'}
                    strokeWidth="4"
                    strokeLinecap="round"
                    strokeLinejoin="round"
                    initial={{ pathLength: 0.22, pathOffset: 0, opacity: 0 }}
                    animate={{
                      pathOffset: [0, 1],
                      opacity: [0, 1, 1, 0],
                    }}
                    transition={{
                      duration: 2.2 + i * 0.3,
                      repeat: Infinity,
                      ease: 'linear',
                      delay: i * 0.25,
                    }}
                  />
                ))}
            </svg>
          </div>
        </div>
      </div>

      {/* Bottom Slide Footer */}
      <div className="flex items-center justify-between text-[17px] text-[var(--ink-muted)] pt-5 border-t border-[var(--border)]">
        <span>Click anywhere or use arrow keys to advance</span>
        <span className="font-mono">01 / 08</span>
      </div>
    </div>
  );
};
