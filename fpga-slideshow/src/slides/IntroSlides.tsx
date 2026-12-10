// Introduce the team and Nasdaq before the technical slides.

import nasdaqLogo from '../assets/nasdaq-logo.png';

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
      <div>
        <p>William Lin · Tobin Palmer · Eddie Xia</p>
        <p className="presenter-major">First-Year Engineering (FYE) majors</p>
      </div>
    </article>
  );
}

// Introduce Nasdaq with its wordmark and a one-sentence definition.
function NasdaqSlide() {
  return (
    <article className="slide active intro-slide">
      <h1><img className="nasdaq-logo" src={nasdaqLogo} alt={nasdaqSlide.title} width={1040} height={296} /></h1>
      <p>Nasdaq is an electronic stock exchange.</p>
    </article>
  );
}
