"use client";

import { Children, useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import "./demo-slides.css";

/**
 * The "See it" captures as one row that runs to the right: the first slide lines up with the hero's left edge,
 * the next one peeks in from the right, and the row scrolls and snaps one slide at a time (trackpad, touch,
 * the arrow keys when the row has focus, or the two buttons). The slide in place is full strength; the others
 * rest at half, so the eye lands on one capture and its caption at a time.
 */
export function DemoSlides({
  children,
  title,
  previousLabel,
  nextLabel,
}: {
  /** One `<figure>` per slide. */
  children: ReactNode;
  title: ReactNode;
  previousLabel: string;
  nextLabel: string;
}) {
  const track = useRef<HTMLDivElement>(null);
  const slides = Children.toArray(children);
  const count = slides.length;
  const [index, setIndex] = useState(0);

  // The slide in place: the one whose left edge is nearest the row's snap line; the last once the row is at its end.
  const measure = useCallback(() => {
    const el = track.current;
    if (!el) return;
    const items = Array.from(el.children) as HTMLElement[];
    if (!items.length) return;
    if (el.scrollLeft + el.clientWidth >= el.scrollWidth - 2) {
      setIndex(items.length - 1);
      return;
    }
    const start = items[0].offsetLeft;
    let best = 0;
    let bestDistance = Infinity;
    items.forEach((item, i) => {
      const distance = Math.abs(item.offsetLeft - start - el.scrollLeft);
      if (distance < bestDistance) {
        bestDistance = distance;
        best = i;
      }
    });
    setIndex(best);
  }, []);

  useEffect(() => {
    const el = track.current;
    if (!el) return;
    let frame = 0;
    const onScroll = () => {
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(measure);
    };
    el.addEventListener("scroll", onScroll, { passive: true });
    window.addEventListener("resize", onScroll);
    measure();
    return () => {
      cancelAnimationFrame(frame);
      el.removeEventListener("scroll", onScroll);
      window.removeEventListener("resize", onScroll);
    };
  }, [measure]);

  const go = (to: number) => {
    const el = track.current;
    if (!el) return;
    const items = Array.from(el.children) as HTMLElement[];
    const target = items[Math.max(0, Math.min(items.length - 1, to))];
    if (!target) return;
    const reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    el.scrollTo({ left: target.offsetLeft - items[0].offsetLeft, behavior: reduce ? "auto" : "smooth" });
  };

  return (
    <div className="demo-show">
      <div className="demo-head flex items-center justify-between mb-3">
        {title}
        <div className="flex items-center gap-3 -mt-3">
          <span className="text-xs text-muted tabular-nums tracking-tight" aria-live="polite">
            {String(index + 1).padStart(2, "0")}
            <span className="opacity-50"> / {String(count).padStart(2, "0")}</span>
          </span>
          <div className="flex gap-1.5">
            <SlideButton label={previousLabel} disabled={index === 0} onClick={() => go(index - 1)} flip />
            <SlideButton label={nextLabel} disabled={index === count - 1} onClick={() => go(index + 1)} next />
          </div>
        </div>
      </div>
      <div
        ref={track}
        tabIndex={0}
        role="region"
        aria-roledescription="carousel"
        className="demo-slides"
      >
        {slides.map((slide, i) => (
          <div
            key={i}
            className="demo-slide"
            data-active={i === index ? "" : undefined}
            aria-roledescription="slide"
            aria-label={`${i + 1} / ${count}`}
            onClick={i === index ? undefined : () => go(i)}
          >
            {slide}
          </div>
        ))}
      </div>
    </div>
  );
}

function SlideButton({
  label,
  disabled,
  onClick,
  flip = false,
  next = false,
}: {
  label: string;
  disabled: boolean;
  onClick: () => void;
  flip?: boolean;
  next?: boolean;
}) {
  return (
    <button
      type="button"
      data-slide={next ? "next" : "previous"}
      aria-label={label}
      disabled={disabled}
      onClick={onClick}
      className="grid size-7 place-items-center rounded-full text-foreground ring-1 ring-black/10 transition-[background-color,opacity] duration-150 hover:bg-black/[0.04] disabled:opacity-30 disabled:hover:bg-transparent dark:ring-white/12 dark:hover:bg-white/[0.06]"
    >
      <svg width="12" height="12" viewBox="0 0 12 12" aria-hidden="true" style={flip ? { transform: "scaleX(-1)" } : undefined}>
        <path d="M4.5 2.5 8 6l-3.5 3.5" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" />
      </svg>
    </button>
  );
}
