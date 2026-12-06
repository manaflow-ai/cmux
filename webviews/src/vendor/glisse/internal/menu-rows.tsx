// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import type { JSX, ReactNode, RefObject } from "react";

import { stretches } from "./press";
import { useRefraction } from "./refraction";
import { createSpring } from "./spring";

export interface MenuItem {
  label: ReactNode;
  /** Drawn ahead of the label. Where any action has one, the labels of all line up past it. */
  icon?: ReactNode;
  onSelect?: () => void;
  destructive?: boolean;
  disabled?: boolean;
}

export type MenuEntry = MenuItem | "separator";

// A menu card's glass, there only while the menu is: it bends what's behind
// it as any glass does (see refraction.ts).
export function Surface({ at }: { at: RefObject<HTMLSpanElement | null> }): JSX.Element {
  useRefraction(at);
  return <span ref={at} className="lg-glass lg-menu-surface" aria-hidden />;
}

/** What a menu's card lists, over the plate that lights the row under the pointer. */
export function Rows({ items, plate }: { items: MenuEntry[]; plate: RefObject<HTMLSpanElement | null> }): JSX.Element {
  // As in a macOS menu, one icon gives every row the icons' column.
  const icons = items.some((item) => item !== "separator" && item.icon != null);
  return (
    <>
      <span ref={plate} className="lg-menu-plate" aria-hidden />
      {items.map((item, index) =>
        item === "separator" ? (
          <div key={index} role="separator" className="lg-menu-separator" />
        ) : (
          <button
            key={index}
            type="button"
            role="menuitem"
            className="lg-menu-item"
            data-index={index}
            data-destructive={item.destructive ? "" : undefined}
            disabled={item.disabled}
          >
            {icons && (
              <span className="lg-menu-icon" aria-hidden>
                {item.icon}
              </span>
            )}
            {item.label}
          </button>
        ),
      )}
    </>
  );
}

// What a row is called: its label, without whatever its icon is drawn with.
const named = (row: HTMLElement) =>
  [...row.childNodes]
    .filter((node) => !(node instanceof Element && node.classList.contains("lg-menu-icon")))
    .map((node) => node.textContent)
    .join("")
    .trim()
    .toLowerCase();

// How long a pause ends a name being typed.
const TYPING = 1000;

const resistance = (value: number) => Math.sign(value) * 7 * (1 - Math.exp((-Math.abs(value) * 0.12) / 7));

export type Highlight = (row: HTMLButtonElement | null) => void;

/** The plate slides between a card's rows for a drag and for a hovering mouse alike. */
export function plateOf(card: HTMLElement, plate: HTMLElement): Highlight {
  let current: HTMLButtonElement | null = null;
  return (row) => {
    if (current === row) return;
    const first = !current;
    current = row;
    if (!row) {
      delete card.dataset.scrubbing;
      plate.style.opacity = "0";
      return;
    }
    card.dataset.scrubbing = "";
    plate.style.width = `${row.offsetWidth}px`;
    plate.style.height = `${row.offsetHeight}px`;
    // The first row lights up in place and at once, taking over from the
    // row's own hover background without a gap; later rows slide to it.
    if (first) plate.style.transition = "none";
    plate.style.transform = `translate(${row.offsetLeft}px, ${row.offsetTop}px)`;
    plate.style.opacity = "1";
    if (first) {
      void plate.offsetWidth;
      plate.style.transition = "";
    }
  };
}

/**
 * An open card's rows answer the pointer and the keys: pressed, the card
 * flexes after a drag and the row let go of is chosen; the arrows, Home and
 * End move between rows, a typed name goes to its row, Escape and Tab close
 * it. Returns what undoes it.
 */
export function listen(
  card: HTMLElement,
  highlight: Highlight,
  on: { choose(index: number): void; close(restoreFocus: boolean): void },
): () => void {
  const rows = () => [...card.querySelectorAll<HTMLButtonElement>(".lg-menu-item:not(:disabled)")];
  const offset = { scale: 1, x: 0, y: 0 };
  const paint = () => {
    card.style.scale = String(offset.scale);
    card.style.translate = `${offset.x}px ${offset.y}px`;
  };
  const scale = createSpring(1, 650, 36, (value) => {
    offset.scale = value;
    paint();
  });
  const x = createSpring(0, 600, 30, (value) => {
    offset.x = value;
    paint();
  });
  const y = createSpring(0, 600, 30, (value) => {
    offset.y = value;
    paint();
  });

  let gesture: { id: number; x: number; y: number; stretches: boolean } | null = null;
  let suppressClickUntil = 0;
  let typed = "";
  let typedAt = -Infinity;

  const rowAt = (clientX: number, clientY: number) => {
    const row = document.elementFromPoint(clientX, clientY)?.closest<HTMLButtonElement>(".lg-menu-item");
    return row && !row.disabled && card.contains(row) ? row : null;
  };

  const down = (event: PointerEvent) => {
    if (!event.isPrimary || event.button !== 0) return;
    gesture = { id: event.pointerId, x: event.clientX, y: event.clientY, stretches: stretches(card) };
    card.setPointerCapture(event.pointerId);
    card.dataset.pressed = "";
    scale.set(1 + 5 / Math.max(card.offsetWidth, card.offsetHeight, 200));
    highlight(rowAt(event.clientX, event.clientY));
  };

  const move = (event: PointerEvent) => {
    if (!gesture) {
      // Crossing a separator keeps the plate on the last row, so it slides
      // across the gap to the next one instead of fading out and reappearing.
      const row = event.pointerType === "mouse" ? rowAt(event.clientX, event.clientY) : null;
      if (row) highlight(row);
      return;
    }
    if (event.pointerId !== gesture.id) return;
    highlight(rowAt(event.clientX, event.clientY));
    // Pulled after the pointer as any pressed glass is, unless it's been told to keep still (see press.ts).
    if (!gesture.stretches) return;
    x.set(resistance(event.clientX - gesture.x), true);
    y.set(resistance(event.clientY - gesture.y), true);
  };

  const end = (event: PointerEvent) => {
    if (event.pointerId !== gesture?.id) return;
    const chosen = event.type === "pointerup" ? rowAt(event.clientX, event.clientY) : null;
    highlight(null);
    gesture = null;
    delete card.dataset.pressed;
    scale.set(1);
    x.set(0);
    y.set(0);
    suppressClickUntil = performance.now() + 500;
    chosen?.click();
  };

  const leave = (event: PointerEvent) => {
    if (!gesture && event.pointerType === "mouse") highlight(null);
  };

  const click = (event: MouseEvent) => {
    const row = (event.target as Element).closest<HTMLButtonElement>(".lg-menu-item");
    if (!row || (event.detail !== 0 && performance.now() < suppressClickUntil)) return;
    on.choose(Number(row.dataset.index));
  };

  const key = (event: KeyboardEvent) => {
    if (event.key === "Escape") {
      event.preventDefault();
      on.close(true);
    } else if (event.key === "Tab") {
      on.close(false);
    } else if (["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key)) {
      event.preventDefault();
      if (!gesture) highlight(null);
      const list = rows();
      const index = list.indexOf(document.activeElement as HTMLButtonElement);
      const next =
        event.key === "Home" || (index < 0 && event.key === "ArrowDown")
          ? 0
          : event.key === "End" || index < 0
            ? list.length - 1
            : (index + (event.key === "ArrowDown" ? 1 : -1) + list.length) % list.length;
      list[next]?.focus();
    } else if (event.key.length === 1 && !event.ctrlKey && !event.metaKey && !event.altKey) {
      // Typed, a row's name finds it, as in a menu on a Mac: what's typed
      // without a pause is the start of one, and a letter typed again goes
      // on to the next row that starts with it.
      const now = performance.now();
      if (now - typedAt > TYPING) typed = "";
      // A space is part of a name once one is under way; before, it presses the row.
      if (event.key === " " && !typed) return;
      event.preventDefault();
      typed += event.key.toLowerCase();
      typedAt = now;
      const again = [...typed].every((letter) => letter === typed[0]);
      const sought = again ? typed[0]! : typed;
      const list = rows();
      // From the row after this one for a letter; from this one as its name is spelt out.
      const from = list.indexOf(document.activeElement as HTMLButtonElement) + (again ? 1 : 0);
      const found = list
        .map((_, index) => list[(from + index + list.length) % list.length]!)
        .find((row) => named(row).startsWith(sought));
      if (!found) return;
      if (!gesture) highlight(null);
      found.focus();
    }
  };

  card.addEventListener("pointerdown", down);
  card.addEventListener("pointermove", move);
  card.addEventListener("pointerleave", leave);
  card.addEventListener("pointerup", end);
  card.addEventListener("pointercancel", end);
  card.addEventListener("lostpointercapture", end);
  card.addEventListener("click", click);
  card.addEventListener("keydown", key);
  return () => {
    [scale, x, y].forEach((spring) => spring.stop());
    card.removeEventListener("pointerdown", down);
    card.removeEventListener("pointermove", move);
    card.removeEventListener("pointerleave", leave);
    card.removeEventListener("pointerup", end);
    card.removeEventListener("pointercancel", end);
    card.removeEventListener("lostpointercapture", end);
    card.removeEventListener("click", click);
    card.removeEventListener("keydown", key);
  };
}
