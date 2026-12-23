// A place in the page where the app drew something: a menu that a press there opens goes under it, wherever React has the
// same button, or if it has none.

/** Left, top, width and height, in page px. */
export type AppRect = readonly [x: number, y: number, w: number, h: number];

export function appRect(value: unknown): AppRect | undefined {
  const known = Array.isArray(value) && value.length === 4 && value.every((one) => Number.isFinite(one));
  return known ? (value as unknown as AppRect) : undefined;
}

const boxOf = ([x, y, width, height]: AppRect) => {
  const box = { x, y, width, height, left: x, top: y, right: x + width, bottom: y + height };
  return { ...box, toJSON: () => box };
};

/** An element for a menu to open under that is nowhere in the page. */
export function standIn(from: AppRect): HTMLElement {
  const anchor = document.createElement("span");
  anchor.getBoundingClientRect = () => boxOf(from);
  return anchor;
}

const OPEN = "[aria-expanded='true'], [data-popup-open]";

/** Clicks `button` as if it were at `from`: what it opens stands there until it is shut. */
export function clickAt(button: HTMLElement, from: AppRect): void {
  button.getBoundingClientRect = () => boxOf(from);
  const changes = new MutationObserver(() => release());
  const release = () => {
    if (button.matches(OPEN)) return;
    changes.disconnect();
    Reflect.deleteProperty(button, "getBoundingClientRect");
  };
  changes.observe(button, { attributes: true, attributeFilter: ["aria-expanded", "data-popup-open"] });
  button.click();
  requestAnimationFrame(release);
}
