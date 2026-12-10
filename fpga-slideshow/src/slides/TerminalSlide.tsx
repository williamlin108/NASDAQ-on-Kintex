// Embed the recorded Goonberg Terminal as the presentation's closing demo.

const terminalUrl = `${import.meta.env.BASE_URL}terminal/index.html?replay=goog`;

export const terminalSlide = {
  kind: 'static',
  slug: 'goonberg-terminal',
  title: 'Goonberg Terminal',
  component: TerminalSlide,
} as const;

// Keep the dashboard interactive inside the presentation.
function TerminalSlide() {
  return (
    <article className="slide active terminal-slide">
      <header>
        <div>
          <h1>{terminalSlide.title}</h1>
          <p>Watch the recorded GOOG session in eight seconds.</p>
        </div>
        <a
          href={terminalUrl}
          target="_blank"
          rel="noreferrer"
          onClick={(event) => event.stopPropagation()}
        >
          Open in browser <span aria-hidden="true">↗</span>
        </a>
      </header>
      <iframe src={terminalUrl} title="Interactive Goonberg Terminal dashboard" />
    </article>
  );
}
