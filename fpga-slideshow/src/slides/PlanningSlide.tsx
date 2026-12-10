// Show how the initial whiteboard sketch maps to the FPGA design.

import blockDiagram from '../assets/fpga-block-diagram.svg';
import whiteboard from '../assets/planning-whiteboard.jpg';

export const planningSlide = {
  kind: 'static',
  slug: 'early-planning',
  title: 'From whiteboard to block diagram',
  component: PlanningSlide,
} as const;

// Present the original planning photo alongside the repository’s FPGA block diagram.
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
              FPGA block diagram <span aria-hidden="true">↗</span>
            </a>
          </figcaption>
          <img src={blockDiagram} alt="FPGA block diagram showing the SFP receive path, tracker core, and OUCH order and telemetry links" />
        </figure>
      </div>
    </article>
  );
}
