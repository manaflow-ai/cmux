// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

// cmux (local change 6, README.md): Glisse reads `matchMedia` and `ResizeObserver` as every browser has
// them. A test's DOM (jsdom, which cmux's Settings tests render the page in) has neither, and a control
// that threw there took its whole page down. There, a query never matches and a size never changes, so
// the controls mount and stand at rest; in a browser these are the browser's own.

/** `matchMedia(query)`, or a query that never matches where the DOM has none. */
export function mediaQuery(query: string): MediaQueryList {
  if (typeof window !== "undefined" && typeof window.matchMedia === "function") return window.matchMedia(query);
  return {
    matches: false,
    media: query,
    onchange: null,
    addEventListener() {},
    removeEventListener() {},
    addListener() {},
    removeListener() {},
    dispatchEvent: () => false,
  };
}

/** `new ResizeObserver(callback)`, or one that is never told of a size where the DOM has none. */
export function sizeObserver(callback: ResizeObserverCallback): ResizeObserver {
  if (typeof ResizeObserver === "function") return new ResizeObserver(callback);
  return { observe() {}, unobserve() {}, disconnect() {} };
}
