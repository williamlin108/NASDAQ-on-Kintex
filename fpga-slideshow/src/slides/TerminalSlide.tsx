// Embed the live Goonberg Terminal as the presentation's closing demo.

const terminalUrl = import.meta.env.VITE_GOONBERG_URL?.trim() || 'http://localhost:8081/';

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
          <p>Follow the simulator’s orders, fills, and P&amp;L. Use Controls to run the session.</p>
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
