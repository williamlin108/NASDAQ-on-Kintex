// Run the fixed-stage presentation and its slide navigator.

import { useEffect, useRef, useState } from 'react';
import { ChevronLeft, ChevronRight, LayoutGrid, Maximize2, Minimize2, X } from 'lucide-react';
import { AnimationSlide } from './components/AnimationSlide';
import { slides } from './slides/animationSlides';

const STAGE_WIDTH = 1920;
const STAGE_HEIGHT = 1080;

// Fit the whole 16:9 stage inside the browser viewport.
function getStageTransform() {
  const scale = Math.min(window.innerWidth / STAGE_WIDTH, window.innerHeight / STAGE_HEIGHT);
  const x = (window.innerWidth - STAGE_WIDTH * scale) / 2;
  const y = (window.innerHeight - STAGE_HEIGHT * scale) / 2;
  return `translate(${x}px, ${y}px) scale(${scale})`;
}

// Display the current slide and coordinate presentation input.
export default function App() {
  const [index, setIndex] = useState(0);
  const [playCount, setPlayCount] = useState(0);
  const [transform, setTransform] = useState(getStageTransform);
  const [isFullscreen, setIsFullscreen] = useState(false);
  const overview = useRef<HTMLDialogElement>(null);
  const touchStartX = useRef<number | null>(null);
  const slide = slides[index];

  // Enter a slide with its animation ready to play.
  function goTo(next: number) {
    if (next < 0 || next >= slides.length || next === index) return;
    setIndex(next);
    setPlayCount(0);
  }

  // Start the active animation again from its first frame.
  function play() {
    setPlayCount((count) => count + 1);
  }

  // Give animated slides one input to start playback before advancing.
  function advance() {
    if (slide.kind === 'animation' && playCount === 0) play();
    else goTo(index + 1);
  }

  // Toggle the browser’s fullscreen presentation mode.
  async function toggleFullscreen() {
    try {
      if (document.fullscreenElement) await document.exitFullscreen();
      else await document.documentElement.requestFullscreen();
    } catch {
      // Standalone windows and embedded decks can disallow fullscreen.
    }
  }

  useEffect(() => {
    const resize = () => setTransform(getStageTransform());
    const fullscreen = () => setIsFullscreen(Boolean(document.fullscreenElement));
    window.addEventListener('resize', resize);
    document.addEventListener('fullscreenchange', fullscreen);
    return () => {
      window.removeEventListener('resize', resize);
      document.removeEventListener('fullscreenchange', fullscreen);
    };
  }, []);

  useEffect(() => {
    // Keep navigation shortcuts available while honoring focused buttons.
    function onKeyDown(event: KeyboardEvent) {
      if (overview.current?.open || event.altKey || event.ctrlKey || event.metaKey) return;
      const key = event.key.toLowerCase();
      if (key === ' ' || key === 'enter') {
        if (event.target instanceof HTMLElement && event.target.closest('a, button')) return;
        if (!event.repeat) advance();
      } else if (key === 'arrowright' || key === 'pagedown') goTo(index + 1);
      else if (key === 'arrowleft' || key === 'pageup' || key === 'backspace') goTo(index - 1);
      else if (key === 'home') goTo(0);
      else if (key === 'end') goTo(slides.length - 1);
      else if (key === 'f') void toggleFullscreen();
      else if (key === 'g') overview.current?.showModal();
      else if (/^[1-9]$/.test(key)) goTo(Number(key) - 1);
      else return;
      event.preventDefault();
    }

    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  });

  // Navigate horizontally without firing playback on a swipe.
  function handleTouchEnd(event: React.TouchEvent) {
    const start = touchStartX.current;
    touchStartX.current = null;
    if (start === null) return;
    const distance = event.changedTouches[0].clientX - start;
    if (Math.abs(distance) <= 50) return;
    event.preventDefault();
    goTo(index + (distance < 0 ? 1 : -1));
  }

  return (
    <main className="deck-viewport">
      <div
        className="deck-stage"
        style={{ transform }}
        onClick={advance}
        onTouchStart={(event) => { touchStartX.current = event.touches[0].clientX; }}
        onTouchEnd={handleTouchEnd}
        onTouchCancel={() => { touchStartX.current = null; }}
      >
        {slide.kind === 'animation'
          ? <AnimationSlide key={slide.slug} slide={slide} onPlay={play} playCount={playCount} />
          : <slide.component />}
      </div>

      <nav className="deck-controls" aria-label="Presentation controls">
        <button type="button" onClick={() => goTo(index - 1)} disabled={index === 0} aria-label="Previous slide" title="Previous slide (←)">
          <ChevronLeft />
        </button>
        <span className="deck-count">{index + 1} / {slides.length}</span>
        <button type="button" onClick={() => goTo(index + 1)} disabled={index === slides.length - 1} aria-label="Next slide" title="Next slide (→)">
          <ChevronRight />
        </button>
        <button type="button" onClick={() => overview.current?.showModal()} aria-label="Slide overview" title="Slide overview (G)">
          <LayoutGrid />
        </button>
        <button type="button" onClick={toggleFullscreen} aria-label={isFullscreen ? 'Exit fullscreen' : 'Fullscreen'} title="Toggle fullscreen (F)">
          {isFullscreen ? <Minimize2 /> : <Maximize2 />}
        </button>
      </nav>

      <dialog className="deck-overview" ref={overview} aria-labelledby="overview-title">
        <header>
          <h2 id="overview-title">Slides</h2>
          <button type="button" onClick={() => overview.current?.close()} aria-label="Close overview"><X /></button>
        </header>
        <div className="overview-grid">
          {slides.map((item, slideIndex) => (
            <button
              type="button"
              key={item.slug}
              aria-current={slideIndex === index ? 'step' : undefined}
              onClick={() => {
                goTo(slideIndex);
                overview.current?.close();
              }}
            >
              {item.title}
            </button>
          ))}
        </div>
      </dialog>
    </main>
  );
}
