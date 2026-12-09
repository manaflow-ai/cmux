"use client";

import { useEffect, useRef, useState, type ReactNode } from "react";
import "./demo-chapters.css";

/** One key of a shortcut: its symbol and the name printed under it. */
export type Keycap = { symbol: string; name?: string };

export type DemoChapter = {
  key: string;
  /** Second in the recording where this feature starts. */
  at: number;
  title: string;
  body: string;
  /** Shortcuts shown as keycaps, like the recording's own key display. */
  shortcuts?: Keycap[][];
};

function Shortcut({ keys }: { keys: Keycap[] }) {
  return (
    <span className="next-keys" aria-label={keys.map((k) => k.symbol).join("")}>
      {keys.map((k, i) => (
        <span key={i} className={`next-keycap${k.name ? " has-name" : ""}`} aria-hidden="true">
          <span className="next-keycap-symbol">{k.symbol}</span>
          {k.name && <span className="next-keycap-name">{k.name}</span>}
        </span>
      ))}
    </span>
  );
}

function Arrow({ flip }: { flip?: boolean }) {
  return (
    <svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path
        d={flip ? "M10 3 5 8l5 5" : "m6 3 5 5-5 5"}
        stroke="currentColor"
        strokeWidth="1.6"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/**
 * A demo row whose side column is a carousel that follows its recording:
 * one card for the feature on screen (its title, one line and shortcut
 * keycaps), a segmented bar for every feature, and arrows. Clicking a
 * segment or an arrow jumps the recording to that feature.
 */
export function DemoChapters({
  title,
  body,
  chapters,
  children,
}: {
  title: string;
  body: string;
  chapters: DemoChapter[];
  /** The stage holding the recording. */
  children: ReactNode;
}) {
  const rowRef = useRef<HTMLElement>(null);
  const [time, setTime] = useState(0);

  // timeupdate does not bubble, so listen in the capture phase; this also
  // survives NextVideo remounting its <video> when the motion setting flips.
  useEffect(() => {
    const row = rowRef.current;
    if (!row) return;
    const onTime = (event: Event) => {
      if (event.target instanceof HTMLVideoElement) setTime(event.target.currentTime);
    };
    row.addEventListener("timeupdate", onTime, true);
    return () => row.removeEventListener("timeupdate", onTime, true);
  }, []);

  let active = 0;
  chapters.forEach((chapter, index) => {
    if (time >= chapter.at) active = index;
  });
  const fill = (index: number) => {
    if (index < active) return 1;
    if (index > active) return 0;
    const end = chapters[index + 1]?.at;
    if (!end) return 1;
    return Math.min(1, Math.max(0, (time - chapters[index].at) / (end - chapters[index].at)));
  };

  const jump = (index: number) => {
    const at = chapters[(index + chapters.length) % chapters.length].at + 0.05;
    const video = rowRef.current?.querySelector("video");
    setTime(at);
    if (!video) return;
    video.currentTime = at;
    video.play().catch(() => {});
  };

  const prev = chapters[(active - 1 + chapters.length) % chapters.length];
  const next = chapters[(active + 1) % chapters.length];
  const count = (n: number) => String(n).padStart(2, "0");

  return (
    <section ref={rowRef} className="grid gap-5 lg:grid-cols-[20rem_minmax(0,1fr)] lg:gap-10">
      <div className="lg:sticky lg:top-24 lg:self-start lg:pt-1">
        <h3 className="text-[22px] font-semibold tracking-[-0.02em] text-foreground">{title}</h3>
        <p className="mt-2 text-[15px] text-muted text-pretty" style={{ lineHeight: 1.5 }}>
          {body}
        </p>

        <div className="next-carousel mt-7">
          <div className="next-carousel-head">
            <span className="next-carousel-count">
              {count(active + 1)}
              <span> / {count(chapters.length)}</span>
            </span>
            <span className="next-carousel-nav">
              <button type="button" aria-label={prev.title} onClick={() => jump(active - 1)}>
                <Arrow flip />
              </button>
              <button type="button" aria-label={next.title} onClick={() => jump(active + 1)}>
                <Arrow />
              </button>
            </span>
          </div>

          <div className="next-carousel-bar">
            {chapters.map((chapter, index) => (
              <button
                key={chapter.key}
                type="button"
                className="next-carousel-seg"
                aria-label={chapter.title}
                aria-current={index === active ? "step" : undefined}
                onClick={() => jump(index)}
              >
                <span style={{ width: `${fill(index) * 100}%` }} />
              </button>
            ))}
          </div>

          {/* Every slide sits in the same cell so the column keeps the
              tallest one's height and nothing below it jumps. */}
          <div className="next-carousel-slides" aria-live="polite">
            {chapters.map((chapter, index) => (
              <div
                key={chapter.key}
                className={`next-carousel-slide${index === active ? " is-active" : ""}`}
                aria-hidden={index !== active}
              >
                <span className="next-carousel-title">{chapter.title}</span>
                <span className="next-carousel-body">{chapter.body}</span>
                {chapter.shortcuts && (
                  <span className="next-carousel-keys">
                    {chapter.shortcuts.map((keys, i) => (
                      <Shortcut key={i} keys={keys} />
                    ))}
                  </span>
                )}
              </div>
            ))}
          </div>
        </div>
      </div>
      <div className="min-w-0">{children}</div>
    </section>
  );
}
