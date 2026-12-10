// Close the talk with three directions for the next iteration.

export const improvementsSlide = {
  kind: 'static',
  slug: 'further-improvements',
  title: 'Further improvements',
  component: ImprovementsSlide,
} as const;

// Give the presenter a short talking point for each improvement.
function ImprovementsSlide() {
  return (
    <article className="slide active improvements-slide">
      <h1>{improvementsSlide.title}</h1>
      <ul>
        <li><strong>Low-level look-ahead.</strong> Start the order lookup as soon as the order ID arrives.</li>
        <li><strong>Lower-latency Ethernet IP.</strong> Measure how much delay the Ethernet core adds, then evaluate faster options.</li>
        <li><strong>Improve the trading algorithm.</strong> Test better order signals across more stocks and trading days.</li>
      </ul>
    </article>
  );
}
