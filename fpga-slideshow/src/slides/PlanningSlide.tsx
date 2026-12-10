// Show how the initial whiteboard sketch maps to the FPGA design.

import blockDiagram from '../assets/handoff-block-overview.png';
import whiteboard from '../assets/planning-whiteboard.jpg';

export const planningSlide = {
  kind: 'static',
  slug: 'early-planning',
  title: 'From whiteboard to block diagram',
  component: PlanningSlide,
} as const;

// Present the planning photo alongside the block overview from page 7 of the FPGA handoff.
function PlanningSlide() {
  return (
    <article className="slide active planning-slide">
      <header>
        <h1>{planningSlide.title}</h1>
        <p>We sketched how to read packets, track orders, and keep our place in the queue.</p>
      </header>
      <div className="planning-figures">
        <figure>
          <figcaption>Early whiteboard sketch</figcaption>
          <img src={whiteboard} alt="Whiteboard sketch showing packet headers, an order-book price window, and shares ahead of and behind our order" />
        </figure>
        <figure>
          <figcaption>
            <a href={blockDiagram} target="_blank" rel="noreferrer" onClick={(event) => event.stopPropagation()}>
              FPGA handoff · page 7 <span aria-hidden="true">↗</span>
            </a>
          </figcaption>
          <img src={blockDiagram} alt="Original FPGA handoff diagram showing the ITCH parser, volume and spread trackers, decision matrix, and OUCH testbench I/O" />
        </figure>
      </div>
    </article>
  );
}
