// Introduce the team and Nasdaq before the technical slides.

export const titleSlide = {
  kind: 'static',
  slug: 'title',
  title: 'NASDAQ on Kintex',
  component: TitleSlide,
} as const;

export const nasdaqSlide = {
  kind: 'static',
  slug: 'nasdaq-intro',
  title: 'Nasdaq',
  component: NasdaqSlide,
} as const;

// Show the project title and presenters.
function TitleSlide() {
  return (
    <article className="slide active intro-slide">
      <h1>{titleSlide.title}</h1>
      <p>William Lin · Tobin Palmer · Eddie Xia</p>
    </article>
  );
}

// Define Nasdaq in one sentence.
function NasdaqSlide() {
  return (
    <article className="slide active intro-slide">
      <h1>{nasdaqSlide.title}</h1>
      <p>Nasdaq is an electronic stock exchange.</p>
    </article>
  );
}
