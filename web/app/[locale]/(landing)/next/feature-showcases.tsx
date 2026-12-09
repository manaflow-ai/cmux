"use client";

import { useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { NextVideo } from "./next-video";
import "./feature-showcases.css";

const STAGE_W = 920;
const STAGE_H = 540;

/** Crisp macOS menu bar + museum wallpaper + scaled 920x540 cmux NEXT window + frosted Dock. */
export function DesktopStage({
  wallpaper,
  wallpaperPos = "center",
  label,
  monetGlass = false,
  winClassName,
  desktopOverlay,
  children,
}: {
  wallpaper: string;
  wallpaperPos?: string;
  label: string;
  monetGlass?: boolean;
  winClassName?: string;
  desktopOverlay?: ReactNode;
  children: ReactNode;
}) {
  const frameRef = useRef<HTMLDivElement>(null);
  const [scale, setScale] = useState(0.62);

  useLayoutEffect(() => {
    const el = frameRef.current;
    if (!el) return;
    const fit = () => {
      const innerW = el.clientWidth - 48;
      const innerH = el.clientHeight - 62;
      if (innerW > 0 && innerH > 0) {
        setScale(Math.min(innerW / STAGE_W, innerH / STAGE_H));
      }
    };
    fit();
    const ro = new ResizeObserver(fit);
    ro.observe(el);
    return () => ro.disconnect();
  }, []);

  return (
    <div ref={frameRef} className="sc-desktop" role="region" aria-label={label}>
      <div
        className="sc-wallpaper"
        style={{ backgroundImage: `url(${wallpaper})`, backgroundPosition: wallpaperPos }}
        aria-hidden="true"
      />

      <div className="sc-menubar" aria-hidden="true">
        <div className="sc-menubar-l">
          <svg width="7.5" height="9" viewBox="0 0 814 1000" fill="currentColor">
            <path d="M788.1 340.9c-5.8 4.5-108.2 62.2-108.2 190.5 0 148.4 130.3 200.9 134.2 202.2-.6 3.2-20.7 71.9-68.7 141.9-42.8 61.6-87.5 123.1-155.5 123.1s-85.5-39.5-164-39.5c-76.5 0-103.7 40.8-165.9 40.8s-105.6-57.8-155.5-127.4c-58.3-81.6-105.6-208.4-105.6-328.6 0-193 125.6-295.5 249.2-295.5 65.7 0 120.5 43.1 161.7 43.1 39.2 0 100.4-45.8 175.1-45.8 28.3 0 130.3 2.6 197.2 99.2zM554.1 159.4c31.1-36.9 53.1-88.1 53.1-139.3 0-7.1-.6-14.3-1.9-20.1-50.6 1.9-110.8 33.7-147.1 75.8-28.9 32.4-57.2 83.6-57.2 135.4 0 7.8 1.3 15.6 1.9 18.1 3.2.6 8.4 1.3 13.6 1.3 45.4 0 102.5-30.4 137.6-71.2z" />
          </svg>
          <b>cmux</b>
          <span>File</span>
          <span>Edit</span>
          <span>View</span>
          <span>Window</span>
          <span>Help</span>
        </div>
        <div className="sc-menubar-r">
          <svg width="9.5" height="7.5" viewBox="0 0 18 14" fill="currentColor" aria-hidden="true">
            <path d="M9 10.6a1.55 1.55 0 1 0 0 3.1 1.55 1.55 0 0 0 0-3.1Zm-3.6-2.4a5.2 5.2 0 0 1 7.2 0l1.15-1.2a6.9 6.9 0 0 0-9.5 0l1.15 1.2Zm-2.7-2.8a9 9 0 0 1 12.6 0l1.15-1.2a10.7 10.7 0 0 0-14.9 0l1.15 1.2Z" />
          </svg>
          <svg width="13.5" height="7.5" viewBox="0 0 24 13" fill="none" aria-hidden="true">
            <rect x="1" y="1.4" width="19.2" height="10.2" rx="2.7" stroke="currentColor" strokeOpacity="0.62" strokeWidth="1.25" />
            <rect x="2.9" y="3.3" width="13.6" height="6.4" rx="1.2" fill="currentColor" />
            <path d="M21.8 4.6v3.8a1.4 1.4 0 0 0 1.2-1.4V6a1.4 1.4 0 0 0-1.2-1.4Z" fill="currentColor" fillOpacity="0.62" />
          </svg>
          <svg width="8" height="8" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" aria-hidden="true">
            <circle cx="6.8" cy="6.8" r="4.6" />
            <path d="m10.5 10.5 3.6 3.6" />
          </svg>
          <svg width="9.5" height="8.5" viewBox="0 0 18 16" fill="none" aria-hidden="true">
            <rect x="1.2" y="1.4" width="15.6" height="5.4" rx="2.7" stroke="currentColor" strokeWidth="1.35" />
            <circle cx="4.3" cy="4.1" r="1.45" fill="currentColor" />
            <rect x="1.2" y="9.2" width="15.6" height="5.4" rx="2.7" fill="currentColor" />
            <circle cx="13.7" cy="11.9" r="1.6" fill="#1b1e24" />
          </svg>
          <span>Tue Dec 8 &nbsp;5:16 PM</span>
        </div>
      </div>

      <div className="sc-win-slot" inert>
        <div
          className="sc-win-scaler"
          style={{
            width: STAGE_W,
            height: STAGE_H,
            transform: `translate(-50%, -50%) scale(${scale})`,
          }}
        >
          <div
            className={`sc-win${monetGlass ? " is-monet" : ""}${winClassName ? ` ${winClassName}` : ""}`}
          >
            {children}
          </div>
          {desktopOverlay}
        </div>
      </div>

      <div className="sc-dock" aria-hidden="true">
        <div className="sc-dock-item">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-finder.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
        <div className="sc-dock-item is-active">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-cmux.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
        <div className="sc-dock-item">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-safari.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
        <div className="sc-dock-item">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-messages.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
        <div className="sc-dock-sep" />
        <div className="sc-dock-item">
          <div className="sc-dock-ic">
            <img src="/next/live/dock-trash.png" alt="" width={24} height={24} loading="lazy" decoding="async" />
          </div>
        </div>
      </div>
    </div>
  );
}

type VideoShowcase = {
  title: ReactNode;
  body: ReactNode;
  /** Clip stem under /public/next (see NextVideo). */
  video: string;
  wallpaper: string;
  wallpaperPos: string;
  label: string;
};

// Real cmux NEXT recordings (1720x1080 or 2200x1382 of a 3440x2160, 60 fps
// capture) shown as the window on each painted desktop.
const VIDEO_SHOWCASES: VideoShowcase[] = [
  {
    title: "Split anything.",
    body: "Put an agent chat next to a terminal, a diff, or a live browser tab. Drag tabs across splits or open scrolling columns so panes keep their width.",
    video: "demo",
    wallpaper: "/next/live/bierstadt-storm-rockies.avif",
    wallpaperPos: "center 52%",
    label: "cmux NEXT: opening an agent chat from a New Tab, then a terminal and a browser in splits",
  },
  {
    title: "Delegate to Chief.",
    body: "Message Chief like a teammate to spin up workspaces, run agents on any model, and report back when checks go green or a run needs you.",
    video: "chief",
    wallpaper: "/next/live/monet-cliff-pourville.avif",
    wallpaperPos: "center 40%",
    label: "cmux NEXT Chief assistant sending agents off and reporting on workspaces",
  },
  {
    title: "Browse the web",
    body: "Sign in to GitHub, localhost, or any web app with your Chrome extensions and DevTools open next to the code that drives them.",
    video: "browser-use",
    wallpaper: "/next/live/dahl-cloud-study.avif",
    wallpaperPos: "center 45%",
    label: "cmux NEXT: an agent opening cmux.com in the built-in browser and finding the docs",
  },
  {
    title: "Computer Use, built in.",
    body: (
      <>
        Mention <code>@Computer Use</code> in any chat to let an agent inspect, click, and type in
        native Mac apps in the background while you keep working.
      </>
    ),
    video: "computer-use",
    wallpaper: "/next/live/monet-impression-sunrise.avif",
    wallpaperPos: "center 50%",
    label: "cmux NEXT Computer Use driving macOS Calculator in the background",
  },
  {
    title: "Chats that talk to each other.",
    body: "Agent chats can read each other's sessions and send each other messages, so work moves between agents without copy and paste.",
    video: "sessions",
    wallpaper: "/next/live/bierstadt-storm-rockies.avif",
    wallpaperPos: "center 30%",
    label: "cmux NEXT: two agent chats side by side, one reading and answering the other",
  },
];

function VideoShowcaseBand({ title, body, video, wallpaper, wallpaperPos, label }: VideoShowcase) {
  return (
    <section className="next-band next-sc-row">
      <div className="next-sc-copy">
        <h3 className="next-sc-h">{title}</h3>
        <p className="next-sc-p">{body}</p>
      </div>

      <DesktopStage
        wallpaper={wallpaper}
        wallpaperPos={wallpaperPos}
        label={label}
        winClassName="sc-win-video"
      >
        <NextVideo
          name={video}
          width={video === "demo" ? 2200 : 1720}
          height={video === "demo" ? 1382 : 1080}
          label={label}
          className="block h-full w-full object-cover"
        />
      </DesktopStage>
    </section>
  );
}

/**
 * Framed macOS Desktop Showcase rows for /next: a centered banner, then one
 * painted desktop per feature with a real recording of it as the window.
 */
export function FeatureShowcases() {
  return (
    <>
      <div className="next-band next-sc-banner">
        <h2 className="next-sc-banner-h">Everything in one place.</h2>
      </div>
      {VIDEO_SHOWCASES.map((showcase) => (
        <VideoShowcaseBand key={showcase.video} {...showcase} />
      ))}
    </>
  );
}
