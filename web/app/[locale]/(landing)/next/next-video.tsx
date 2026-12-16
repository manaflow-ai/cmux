"use client";

import { useEffect, useRef, useSyncExternalStore } from "react";

const reducedMotionQuery = "(prefers-reduced-motion: reduce)";

function subscribeReducedMotion(onChange: () => void) {
  const query = window.matchMedia(reducedMotionQuery);
  query.addEventListener("change", onChange);
  return () => query.removeEventListener("change", onChange);
}

function readReducedMotion() {
  return window.matchMedia(reducedMotionQuery).matches;
}

// The server cannot see the visitor's motion preference (null), so it renders
// the still poster. After hydration, clients that allow motion get the
// looping clip and reduced-motion clients get controls to play it themselves.
function readServerReducedMotion(): boolean | null {
  return null;
}

// Phones (<= 640px wide) get the 1032px encode: sharp enough for a
// ~340px-wide player at 3x and a fraction of the bytes.
const PHONE = "(max-width: 640px)";

/**
 * One muted, looping cmux NEXT demo clip under /public/next: `<name>.mp4`,
 * `<name>-1032.mp4` for phones and `<name>-poster.webp`. H.264 only: at this
 * quality VP9 came out larger and softer, and every browser plays H.264.
 *
 * The `eager` clip starts downloading and playing at once. Every other clip
 * downloads nothing until it scrolls onto the screen, and plays only while it
 * is on screen. Under reduced motion no clip autoplays: each
 * shows its poster with controls.
 */
export function NextVideo({
  name,
  width,
  height,
  label,
  eager = false,
  className = "block h-auto w-full rounded-[10px] bg-[#1e1e1e] ring-1 ring-black/10 shadow-[0_1px_2px_rgba(0,0,0,0.06),0_12px_40px_-12px_rgba(0,0,0,0.25)] dark:ring-white/10 dark:shadow-[0_1px_2px_rgba(0,0,0,0.5),0_16px_48px_-16px_rgba(0,0,0,0.8)]",
}: {
  name: string;
  width: number;
  height: number;
  label: string;
  eager?: boolean;
  className?: string;
}) {
  const reducedMotion = useSyncExternalStore<boolean | null>(
    subscribeReducedMotion,
    readReducedMotion,
    readServerReducedMotion,
  );
  const motion = reducedMotion === false;
  const ref = useRef<HTMLVideoElement>(null);

  useEffect(() => {
    const video = ref.current;
    if (!motion || eager || !video) return;
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (entry.isIntersecting) {
          // Muted inline playback is always allowed; a rejected play() (for
          // example during a fast scroll) just leaves the poster up.
          video.play().catch(() => {});
        } else {
          video.pause();
        }
      },
      // Zero margin: a clip plays only while some of it is on screen.
      { threshold: 0 },
    );
    observer.observe(video);
    return () => observer.disconnect();
  }, [motion, eager]);

  return (
    <video
      ref={ref}
      // Remount when the preference flips so autoplay state follows it.
      key={motion ? "motion" : "still"}
      aria-label={label}
      poster={`/next/${name}-poster.webp`}
      width={width}
      height={height}
      muted
      loop={motion}
      autoPlay={motion && eager}
      controls={reducedMotion === true}
      playsInline
      disablePictureInPicture
      preload={motion && eager ? "auto" : "none"}
      className={className}
      style={{ aspectRatio: `${width} / ${height}` }}
    >
      <source src={`/next/${name}-1032.mp4`} type="video/mp4" media={PHONE} />
      <source src={`/next/${name}.mp4`} type="video/mp4" />
    </video>
  );
}
