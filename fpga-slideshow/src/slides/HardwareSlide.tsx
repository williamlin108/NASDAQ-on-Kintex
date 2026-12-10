// Showcase the physical board before presenting FPGA resource usage.

import boardPhoto from '../assets/fpga-board.jpg';

export const hardwareSlide = {
  kind: 'static',
  slug: 'fpga-board',
  title: 'The FPGA board',
  component: HardwareSlide,
} as const;

// Show the board and cable in the user’s original photograph.
function HardwareSlide() {
  return (
    <article className="slide active hardware-slide">
      <header>
        <h1>{hardwareSlide.title}</h1>
        <p>We ran the design on an Alibaba Cloud AS02MC04 with an AMD Kintex UltraScale+ XCKU3P.</p>
      </header>
      <img
        src={boardPhoto}
        alt="Alibaba Cloud AS02MC04 FPGA card with an orange cable and transceivers in front of it"
        width={2000}
        height={1125}
      />
    </article>
  );
}
