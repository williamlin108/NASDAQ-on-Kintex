// Define the presentation order and speaker copy.

import { ArchitectureComparisonSlide } from './ArchitectureComparisonSlide';
import { hardwareSlide } from './HardwareSlide';
import { improvementsSlide } from './ImprovementsSlide';
import { nasdaqSlide, titleSlide } from './IntroSlides';
import { planningSlide } from './PlanningSlide';
import { terminalSlide } from './TerminalSlide';
import { vivadoSlides } from './VivadoSlides';

// Pair speaker copy with the one standalone animation used by the slide.
function animation(slug: string, title: string, line: string, load: () => Promise<string>) {
  return { kind: 'animation' as const, slug, title, line, load };
}

export type AnimationSlideData = ReturnType<typeof animation>;

export const slides = [
  titleSlide,
  nasdaqSlide,
  animation('09', 'Our FPGA setup',
    'Two 10 GbE ports connect our NVIDIA Mellanox ConnectX-4 Lx to the FPGA.',
    () => import('../../snippets/09-system-loop-architecture.html?raw').then((source) => source.default)),
  planningSlide,
  animation('02', 'From market data to an order',
    'The FPGA filters ITCH updates to one stock. A small FIFO holds incoming data while the order book catches up.',
    () => import('../../snippets/02-wire-to-wire-pipeline.html?raw').then((source) => source.default)),
  animation('03', 'Three layers of memory',
    'UltraRAM stores individual orders. Block RAM totals shares at each price, and registers keep the best prices close at hand.',
    () => import('../../snippets/03-three-tier-order-book.html?raw').then((source) => source.default)),
  { kind: 'static' as const, slug: 'design-evolution', title: 'How the design grew', component: ArchitectureComparisonSlide },
  animation('08', 'Moving with the market',
    'When the best prices approach the edge of the 32-tick window, the FPGA shifts the window and refills it from the full price table.',
    () => import('../../snippets/08-sliding-window-recenter.html?raw').then((source) => source.default)),
  animation('05', 'Finding our place in line',
    'Our order can appear on the market feed before its acknowledgment arrives. The FPGA matches the two and counts the shares ahead of us.',
    () => import('../../snippets/05-ack-race-queue-position.html?raw').then((source) => source.default)),
  animation('06', 'How the FPGA trades',
    'The strategy manages one position at a time. Its six states track working orders, fills, and cancellations.',
    () => import('../../snippets/06-decision-fsm-loop.html?raw').then((source) => source.default)),
  animation('01b', 'Market packet to order',
    'In simulation, the median time from a complete ITCH packet to the first OUCH order word was 96 ns. Light travels about 29 meters in that time.',
    () => import('../../snippets/01b-order-to-decision-100m-track.html?raw').then((source) => source.default)),
  hardwareSlide,
  animation('10', 'What fits on the FPGA',
    'The order table uses 36 of the 48 UltraRAM blocks. The Vivado build still meets the 156.25 MHz clock target.',
    () => import('../../snippets/10-xcku3p-silicon-budget.html?raw').then((source) => source.default)),
  ...vivadoSlides,
  terminalSlide,
  improvementsSlide,
];
