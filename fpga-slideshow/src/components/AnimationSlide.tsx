// Display a standalone visual with presenter-controlled playback.

import { useEffect, useRef, useState } from 'react';
import { Play, RotateCcw } from 'lucide-react';
import type { AnimationSlideData } from '../slides/animationSlides';

const playbackMessage = 'fpga-slideshow:play';

// Reuse the original scene renderer with an optional presenter-paced duration.
function makeSlideDocument(html: string, durationMs?: number) {
  const duration = durationMs ?? html.match(/(?:dt \/ |DURATION = )(\d+)/)?.[1];
  const startup = html.indexOf("document.body.addEventListener('click'");
  const scriptEnd = html.lastIndexOf('})();');
  if (!duration || startup < 0 || scriptEnd < startup) {
    throw new Error('Animation playback is unavailable.');
  }

  // The standalone scripts share this entry point, after their render functions.
  const playback = `
    render(0);
    let frame;
    window.addEventListener('message', (event) => {
      if (event.source !== window.parent || event.data !== '${playbackMessage}') return;
      cancelAnimationFrame(frame);
      if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
        render(1);
        return;
      }

      render(0);
      const start = performance.now();
      // Leave the completed diagram on screen for the presenter.
      const playFrame = (now) => {
        const progress = Math.max(0, Math.min(1, (now - start) / ${duration}));
        render(progress);
        if (progress < 1) frame = requestAnimationFrame(playFrame);
      };
      frame = requestAnimationFrame(playFrame);
    });
  `;

  return (html.slice(0, startup) + playback + html.slice(scriptEnd))
    .replace('</head>', '<style>body > svg { max-width: none; }</style></head>');
}

interface AnimationSlideProps {
  slide: AnimationSlideData;
  playCount: number;
  onPlay: () => void;
}

// Show the opening frame, then play or replay on demand.
export function AnimationSlide({ slide, playCount, onPlay }: AnimationSlideProps) {
  const [slideDocument, setSlideDocument] = useState('');
  const [failed, setFailed] = useState(false);
  const [ready, setReady] = useState(false);
  const frame = useRef<HTMLIFrameElement>(null);

  useEffect(() => {
    let mounted = true;
    slide.load()
      .then((html) => makeSlideDocument(html, slide.durationMs))
      .then((html) => { if (mounted) setSlideDocument(html); })
      .catch(() => { if (mounted) setFailed(true); });
    return () => { mounted = false; };
  }, [slide]);

  useEffect(() => {
    // The sandbox gives the frame an opaque origin.
    if (ready && playCount > 0) frame.current?.contentWindow?.postMessage(playbackMessage, '*');
  }, [ready, playCount]);

  const label = playCount > 0 ? 'Replay animation' : 'Play animation';
  const Icon = playCount > 0 ? RotateCcw : Play;

  return (
    <article className="slide active animation-slide">
      <header>
        <h1>{slide.title}</h1>
        <p>{slide.line}</p>
      </header>
      <div className="animation-figure">
        {slideDocument && (
          <iframe
            ref={frame}
            srcDoc={slideDocument}
            onLoad={() => setReady(true)}
            title={slide.title}
            sandbox="allow-scripts"
            tabIndex={-1}
          />
        )}
        {failed ? (
          <p role="status">The animation could not load.</p>
        ) : (
          <button
            type="button"
            className="animation-trigger"
            onClick={(event) => {
              event.stopPropagation();
              onPlay();
            }}
          >
            <span><Icon aria-hidden="true" />{label}</span>
          </button>
        )}
      </div>
    </article>
  );
}
