// Compare the original handoff with the final implementation diagram from the README.

import firstIteration from '../../../master-prompt/first-iteration.svg?no-inline';
import finalIteration from '../assets/fpga-block-diagram.svg';

// Place the two iterations side by side at a consistent display height.
export function ArchitectureComparisonSlide() {
  return (
    <article className="slide active comparison-slide">
      <header>
        <h1>How the design grew</h1>
        <p>The original plan fed two trackers into a decision block. The final design adds the hardware to keep that path moving.</p>
      </header>
      <div className="comparison-figures">
        <figure>
          <figcaption>
            <a href={firstIteration} target="_blank" rel="noreferrer" onClick={(event) => event.stopPropagation()}>
              First iteration · design handoff <span aria-hidden="true">↗</span>
            </a>
          </figcaption>
          <img src={firstIteration} alt="The original ITCH parser feeds a volume tracker and a spread tracker, which feed a decision block and an OUCH testbench model." />
        </figure>
        <figure>
          <figcaption>
            <a href={finalIteration} target="_blank" rel="noreferrer" onClick={(event) => event.stopPropagation()}>
              Final iteration · README block diagram <span aria-hidden="true">↗</span>
            </a>
          </figcaption>
          <img src={finalIteration} alt="The final FPGA design splits the front end, tracker, and OUCH path into detailed blocks, including a stock pre-filter, an input FIFO, and a cut-through transmitter." />
        </figure>
      </div>
      <p className="comparison-takeaway">The build added a stock pre-filter, an input FIFO for bursts, and cut-through OUCH transmit.</p>
    </article>
  );
}
