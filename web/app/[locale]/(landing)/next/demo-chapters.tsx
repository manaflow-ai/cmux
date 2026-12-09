"use client";

import { useEffect, useRef, useState, type ReactNode } from "react";

export type DemoChapter = {
  key: string;
  /** Second in the recording where this feature starts. */
  at: number;
  title: string;
  body: string;
};

/**
 * A demo row whose side list follows its recording: the feature on screen
 * is the one lit up (with its one line and a progress bar), the rest show
 * only their titles. Clicking a feature jumps the recording to it.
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
  const start = chapters[active].at;
  const end = chapters[active + 1]?.at;
  const progress = end ? Math.min(1, Math.max(0, (time - start) / (end - start))) : 1;

  const jump = (at: number) => {
    const video = rowRef.current?.querySelector("video");
    if (!video) return;
    video.currentTime = at + 0.05;
    setTime(at + 0.05);
    video.play().catch(() => {});
  };

  return (
    <section ref={rowRef} className="grid gap-5 lg:grid-cols-[18rem_minmax(0,1fr)] lg:gap-10">
      <div className="lg:sticky lg:top-24 lg:self-start lg:pt-1">
        <h3 className="text-[22px] font-semibold tracking-[-0.02em] text-foreground">{title}</h3>
        <p className="mt-2 text-[15px] text-muted text-pretty" style={{ lineHeight: 1.5 }}>
          {body}
        </p>
        <ol className="mt-5 space-y-1">
          {chapters.map((chapter, index) => {
            const on = index === active;
            return (
              <li key={chapter.key}>
                <button
                  type="button"
                  onClick={() => jump(chapter.at)}
                  aria-current={on ? "step" : undefined}
                  className={`group w-full rounded-lg px-3 py-2 text-left transition-colors ${
                    on ? "bg-foreground/[0.05]" : "hover:bg-foreground/[0.03]"
                  }`}
                >
                  <span
                    className={`block text-[15px] font-medium transition-colors ${
                      on ? "text-foreground" : "text-muted group-hover:text-foreground"
                    }`}
                  >
                    {chapter.title}
                  </span>
                  {on && (
                    <>
                      <span className="mt-1 block text-[14px] text-muted text-pretty" style={{ lineHeight: 1.45 }}>
                        {chapter.body}
                      </span>
                      <span className="mt-2.5 block h-[2px] overflow-hidden rounded-full bg-foreground/10">
                        <span
                          className="block h-full rounded-full bg-foreground/60 transition-[width] duration-300 ease-linear"
                          style={{ width: `${progress * 100}%` }}
                        />
                      </span>
                    </>
                  )}
                </button>
              </li>
            );
          })}
        </ol>
      </div>
      <div className="min-w-0">{children}</div>
    </section>
  );
}
