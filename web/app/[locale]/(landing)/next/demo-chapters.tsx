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

/**
 * A demo row whose side column follows its recording: every feature it
 * shows as a step, the one on screen opened to its line and shortcut
 * keycaps, with a rail that fills as the recording plays. Clicking a step
 * jumps the recording to it.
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

  return (
    <section ref={rowRef} className="grid gap-5 lg:grid-cols-[20rem_minmax(0,1fr)] lg:gap-10">
      <div className="lg:sticky lg:top-24 lg:self-start lg:pt-1">
        <h3 className="text-[22px] font-semibold tracking-[-0.02em] text-foreground">{title}</h3>
        <p className="mt-2 text-[15px] text-muted text-pretty" style={{ lineHeight: 1.5 }}>
          {body}
        </p>

        <ol className="next-steps mt-7">
          {chapters.map((chapter, index) => (
            <li
              key={chapter.key}
              className={`next-step${index === active ? " is-active" : ""}`}
            >
              <span className="next-step-rail" aria-hidden="true">
                <span style={{ height: `${fill(index) * 100}%` }} />
              </span>
              <button
                type="button"
                className="next-step-title"
                aria-current={index === active ? "step" : undefined}
                onClick={() => jump(index)}
              >
                {chapter.title}
              </button>
              <div className="next-step-detail" aria-hidden={index !== active}>
                <div>
                  <p className="next-step-body">{chapter.body}</p>
                  {chapter.shortcuts && (
                    <span className="next-step-keys">
                      {chapter.shortcuts.map((keys, i) => (
                        <Shortcut key={i} keys={keys} />
                      ))}
                    </span>
                  )}
                </div>
              </div>
            </li>
          ))}
        </ol>
      </div>
      <div className="min-w-0">{children}</div>
    </section>
  );
}
