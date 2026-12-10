// Present the Vivado schematic and implementation reports as full-size images.

import type { ReactNode } from 'react';
import amdLogo from '../assets/amd-logo.png';
import schematic from '../assets/vivado-schematic.png';
import timing from '../assets/vivado-timing.png';
import powerSummary from '../assets/vivado-power.png';
import utilizationAndPower from '../assets/vivado-utilization-and-power.png';

// Give each report one takeaway and a link to the original screenshot.
function report(slug: string, title: string, line: ReactNode, image: string, alt: string, logo?: ReactNode) {
  // Render the report within the fixed presentation stage.
  function ReportSlide() {
    return (
      <article className="slide active vivado-slide">
        <header>
          <h1>{title}</h1>
          <p>{line}</p>
          {logo}
        </header>
        <a
          href={image}
          target="_blank"
          rel="noreferrer"
          aria-label={`Open ${title} screenshot at full size`}
          onClick={(event) => event.stopPropagation()}
        >
          <img src={image} alt={alt} />
        </a>
      </article>
    );
  }

  return { kind: 'static' as const, slug, title, component: ReportSlide };
}

export const vivadoSlides = [
  report('vivado-schematic', 'The Vivado schematic',
    'This netlist view shows the logic cells and the signals connecting them.',
    schematic, 'Vivado schematic with green connections and a toolbar showing 504 cells, 32 I/O ports, and 5,169 nets in this view.',
    <img className="vivado-logo" src={amdLogo} alt="AMD" width={480} height={115} />),
  report('vivado-timing', 'Meeting the timing target',
    'Vivado reports zero failing endpoints, with 0.065 ns of setup slack and 0.010 ns of hold slack.',
    timing, 'Vivado timing summary showing positive setup, hold, and pulse-width slack.'),
  report('vivado-power', 'Estimated on-chip power',
    <>Vivado’s low-confidence estimate is 1.701 W on-chip.{' '}
      <a href={powerSummary} target="_blank" rel="noreferrer" onClick={(event) => event.stopPropagation()}>
        View power summary
      </a>
    </>,
    utilizationAndPower, 'Vivado post-implementation report showing 75% UltraRAM utilization and a power breakdown of 40% GTYP, 27% other dynamic power, and 33% static power.'),
];
