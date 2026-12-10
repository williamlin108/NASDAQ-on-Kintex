import React from 'react';
import { motion } from 'framer-motion';
import { SlideHeader } from '../components/SlideHeader';

interface SlideProps {
  step: number;
}

interface LogicBlock {
  id: string;
  label: string;
  type: 'IO' | 'CLB' | 'DSP' | 'BRAM';
  unplaced: { x: number; y: number };
  placed: { x: number; y: number };
  stroke: string;
  tint: string;
}

const blocks: LogicBlock[] = [
  { id: 'rx', label: 'RX_IO', type: 'IO', unplaced: { x: 80, y: 40 }, placed: { x: 80, y: 205 }, stroke: '#2563eb', tint: '#eff6ff' },
  { id: 'parse', label: 'PARSE', type: 'CLB', unplaced: { x: 300, y: 40 }, placed: { x: 350, y: 85 }, stroke: '#0f172a', tint: '#ffffff' },
  { id: 'fifo', label: 'BRAM', type: 'BRAM', unplaced: { x: 520, y: 40 }, placed: { x: 640, y: 85 }, stroke: '#d97706', tint: '#fffbeb' },
  { id: 'dsp', label: 'DSP48', type: 'DSP', unplaced: { x: 740, y: 40 }, placed: { x: 640, y: 325 }, stroke: '#7c3aed', tint: '#f5f3ff' },
  { id: 'ctrl', label: 'FSM', type: 'CLB', unplaced: { x: 960, y: 40 }, placed: { x: 930, y: 205 }, stroke: '#0f172a', tint: '#ffffff' },
  { id: 'tx', label: 'TX_IO', type: 'IO', unplaced: { x: 1180, y: 40 }, placed: { x: 1220, y: 205 }, stroke: '#059669', tint: '#ecfdf5' },
];

const routes = [
  { id: 'r1', d: 'M 244 255 H 300 V 135 H 350', color: '#2563eb' },
  { id: 'r2', d: 'M 514 135 H 640', color: '#0f172a' },
  { id: 'r3', d: 'M 722 185 V 325', color: '#d97706' },
  { id: 'r4', d: 'M 804 375 H 870 V 255 H 930', color: '#7c3aed' },
  { id: 'r5', d: 'M 1094 255 H 1220', color: '#059669' },
];

export const Slide06PlaceRoute: React.FC<SlideProps> = ({ step }) => {
  const placed = step >= 1;
  const routed = step >= 2;
  const flowing = step >= 3;

  return (
    <div className="h-full w-full flex flex-col justify-between px-[110px] py-[82px] bg-white">
      <SlideHeader
        title="Place & Route on Silicon"
        subtitle="Abstract netlist blocks are assigned to physical FPGA tiles and wired via Manhattan routing channels."
        slideNumber="06 / 08"
      />

      {/* Phase Progress Pills */}
      <div className="flex items-center gap-4 mt-2">
        {[
          { label: '0. Unplaced Netlist', active: step === 0, done: step > 0 },
          { label: '1. Physical Placement', active: step === 1, done: step > 1 },
          { label: '2. Manhattan Routing', active: step === 2, done: step > 2 },
          { label: '3. Active Signal Flow', active: step >= 3, done: false },
        ].map((p) => (
          <div
            key={p.label}
            className={`px-5 py-2 rounded-full text-[16px] font-semibold border transition-colors ${
              p.active
                ? 'bg-[var(--accent)] border-[var(--accent)] text-white'
                : p.done
                  ? 'bg-[var(--accent-soft)] border-blue-200 text-[var(--accent)]'
                  : 'bg-[var(--surface-soft)] border-[var(--border)] text-[var(--ink-muted)]'
            }`}
          >
            {p.label}
          </div>
        ))}
      </div>

      {/* Die Floorplan SVG */}
      <div className="rounded-2xl bg-[var(--surface-soft)] border border-[var(--border)] p-7 my-auto">
        <svg viewBox="0 0 1460 500" className="w-full h-[450px] block">
          {/* Die Tile Grid */}
          {Array.from({ length: 5 }).map((_, col) =>
            Array.from({ length: 3 }).map((__, row) => (
              <rect
                key={`tile-${col}-${row}`}
                x={70 + col * 285}
                y={75 + row * 120}
                width="184"
                height="118"
                rx="14"
                fill="#ffffff"
                stroke="#cbd5e1"
                strokeWidth="1.5"
                strokeDasharray="6 6"
              />
            ))
          )}

          {[
            { x: 162, label: 'IO BANK (WEST)' },
            { x: 447, label: 'CLB COLUMN' },
            { x: 732, label: 'BRAM / DSP' },
            { x: 1017, label: 'CLB COLUMN' },
            { x: 1302, label: 'IO BANK (EAST)' },
          ].map((c) => (
            <text
              key={c.x}
              x={c.x}
              y="475"
              textAnchor="middle"
              fill="#64748b"
              fontSize="16"
              fontFamily="IBM Plex Mono"
            >
              {c.label}
            </text>
          ))}

          {/* Manhattan Routes */}
          {routed &&
            routes.map((r, i) => (
              <g key={r.id}>
                <motion.path
                  d={r.d}
                  fill="none"
                  stroke={r.color}
                  strokeWidth="4"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                  initial={{ pathLength: 0, opacity: 0 }}
                  animate={{ pathLength: 1, opacity: 0.9 }}
                  transition={{ duration: 0.45, delay: i * 0.1, ease: [0.23, 1, 0.32, 1] }}
                />
                {flowing && (
                  <motion.path
                    d={r.d}
                    fill="none"
                    stroke="#ffffff"
                    strokeWidth="4"
                    strokeLinecap="round"
                    initial={{ pathLength: 0.2, pathOffset: 0, opacity: 0 }}
                    animate={{ pathOffset: [0, 1], opacity: [0, 0.95, 0] }}
                    transition={{
                      duration: 1.6,
                      repeat: Infinity,
                      ease: 'linear',
                      delay: i * 0.2,
                    }}
                  />
                )}
              </g>
            ))}

          {/* Logic Blocks */}
          {blocks.map((blk) => {
            const target = placed ? blk.placed : blk.unplaced;
            return (
              <motion.g
                key={blk.id}
                animate={{ x: target.x, y: target.y }}
                transition={{ type: 'spring', bounce: 0, duration: 0.5 }}
              >
                <rect
                  x="0"
                  y="0"
                  width="164"
                  height="100"
                  rx="12"
                  fill={blk.tint}
                  stroke={blk.stroke}
                  strokeWidth="2.5"
                />
                <text
                  x="82"
                  y="46"
                  textAnchor="middle"
                  fill="#0f172a"
                  fontSize="22"
                  fontWeight="700"
                  fontFamily="IBM Plex Mono"
                >
                  {blk.label}
                </text>
                <text
                  x="82"
                  y="74"
                  textAnchor="middle"
                  fill={blk.stroke}
                  fontSize="15"
                  fontWeight="600"
                  fontFamily="IBM Plex Mono"
                >
                  {blk.type}
                </text>
              </motion.g>
            );
          })}
        </svg>
      </div>

      <div className="flex items-center justify-between text-[18px] text-[var(--ink-muted)] pt-4 border-t border-[var(--border)]">
        <span>Closer physical placement directly reduces interconnect wire delay.</span>
        <span className="font-mono text-[16px]">
          {step === 0 ? 'Unplaced' : step === 1 ? 'Placed (Est. 4.2 mm)' : 'Routed (3.8 mm)'}
        </span>
      </div>
    </div>
  );
};
