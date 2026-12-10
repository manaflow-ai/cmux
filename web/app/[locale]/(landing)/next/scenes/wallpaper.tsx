"use client";

import { useEffect, useSyncExternalStore } from "react";

/** Paintings the /next hero and every demo stage sit on; one is picked page-wide. */
export const NEXT_WALLPAPERS = [
  { id: "bierstadt", title: "A Storm in the Rocky Mountains, Bierstadt", src: "/next/live/bierstadt-storm-rockies.avif", pos: "center 54%" },
  { id: "dahl", title: "Cloud Study, Dahl", src: "/next/live/dahl-cloud-study.avif", pos: "center 45%" },
  { id: "monet-cliff", title: "The Cliff at Pourville, Monet", src: "/next/live/monet-cliff-pourville.avif", pos: "center 40%" },
  { id: "monet-sunrise", title: "Impression, Sunrise, Monet", src: "/next/live/monet-impression-sunrise.avif", pos: "center 50%" },
  { id: "starry-night", title: "The Starry Night, van Gogh", src: "/next/live/starry-night.webp", pos: "center 50%" },
] as const;

type WallpaperId = (typeof NEXT_WALLPAPERS)[number]["id"];

const KEY = "cmux-next-wallpaper";
const DEFAULT: WallpaperId = "bierstadt";
const listeners = new Set<() => void>();
let current: WallpaperId | null = null;

function read(): WallpaperId {
  if (current) return current;
  try {
    const saved = localStorage.getItem(KEY);
    if (NEXT_WALLPAPERS.some((w) => w.id === saved)) current = saved as WallpaperId;
  } catch {}
  return current ?? DEFAULT;
}

// The hero art and every stage read these variables (next-landing.css, scenes.css).
function apply(id: WallpaperId) {
  const wall = NEXT_WALLPAPERS.find((w) => w.id === id) ?? NEXT_WALLPAPERS[0];
  const root = document.documentElement;
  root.style.setProperty("--next-wall", `url("${wall.src}")`);
  root.style.setProperty("--next-wall-pos", wall.pos);
}

function select(id: WallpaperId) {
  current = id;
  try {
    localStorage.setItem(KEY, id);
  } catch {}
  apply(id);
  listeners.forEach((listener) => listener());
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/**
 * Small swatches that switch the painting behind the hero and every demo at
 * once, so the whole page keeps one wallpaper.
 */
export function WallpaperPicker({ className }: { className?: string }) {
  const active = useSyncExternalStore(subscribe, read, () => DEFAULT);
  useEffect(() => apply(read()), []);
  return (
    <div className={`next-wall-picker${className ? ` ${className}` : ""}`} role="radiogroup" aria-label="Wallpaper">
      {NEXT_WALLPAPERS.map((wall) => (
        <button
          key={wall.id}
          type="button"
          role="radio"
          aria-checked={active === wall.id}
          aria-label={wall.title}
          title={wall.title}
          className={active === wall.id ? "is-active" : undefined}
          style={{ backgroundImage: `url("${wall.src}")`, backgroundPosition: wall.pos }}
          onClick={() => select(wall.id)}
        />
      ))}
    </div>
  );
}
