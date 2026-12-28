// Regression guards for the WebKit scroll compositor & mask/glass optimizations.
// Verifies paint/stacking isolation without trapping position:fixed, opaque-window WebKit
// zero-mask fast path, see-through wallpaper mask/glass preservation, and jump-button blur token.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";

const read = (rel: string) => readFileSync(new URL(rel, import.meta.url), "utf8");
const stylesCss = read("../src/agent-session/acpmux/styles.css");
const conversationCss = read("../src/agent-session/acpmux/conversation/conversation.css");
const bottomStackCss = read("../src/agent-session/acpmux/bottomStack.css");
const composerStatesCss = read("../src/agent-session/acpmux/composerStates.css");

test(".acpmux-stage isolates paint and stacking without trapping position:fixed descendants", () => {
  const stageRule = /\.acpmux-stage\{([^}]*)\}/.exec(stylesCss)?.[1] ?? "";
  expect(stageRule).toContain("overflow:clip");
  expect(stageRule).toContain("isolation:isolate");
  // contain: paint makes .acpmux-stage a containing block for position:fixed descendants (.acpmux-pane-mark).
  expect(stageRule).not.toContain("contain:paint");
  expect(stageRule).not.toContain("contain: paint");
  expect(stageRule).not.toContain("container-type");
});

test(".acpmux-thread does not force will-change: transform or translateZ(0)", () => {
  for (const css of [stylesCss, conversationCss]) {
    for (const m of css.matchAll(/\.acpmux-thread\s*\{([^}]*)\}/g)) {
      expect(m[1]).not.toMatch(/will-change\s*:\s*transform/);
      expect(m[1]).not.toMatch(/translateZ\s*\(/);
    }
  }
});

test("WebKit opaque fast path clears .acpmux-scroll mask only when Find and special dock masks are inactive", () => {
  expect(conversationCss).toContain("@supports (-webkit-backdrop-filter: none)");
  expect(conversationCss).toMatch(
    /:root:not\(\[data-cmux-see-through\]\)\s+\.acpmux-scroll:not\(\[data-has-find\], \[data-dock-holes\], \[data-mask-required\]\):is\([\s\S]*?mask-image:\s*none;/,
  );
  // Top 24px smoothstep fade stays rendered as a sticky overlay strip over opaque ground.
  expect(conversationCss).toMatch(
    /:root:not\(\[data-cmux-see-through\], \[data-reduce-transparency\]\)\s+\.acpmux-scroll\[data-fade-top\]:not\(\[data-has-find\], \[data-dock-holes\], \[data-mask-required\]\)::before/,
  );
  // Bottom dock opaque backing aligns with composer radius and leaves gutters clear.
  expect(bottomStackCss).toMatch(
    /:root:not\(\[data-cmux-see-through\]\)\s+\.acpmux-main\[data-dock="float"\]\s*>\s*\.acpmux-dock:not\(\[data-mask-required\]\)::before/,
  );
  expect(bottomStackCss).toContain("border-radius: var(--acpmux-composer-radius) var(--acpmux-composer-radius) 0 0;");
});

test("WebKit see-through/wallpaper mode preserves composer blur and trims radial mask layers while scrolling", () => {
  // Opaque-only composer backdrop skip is gated behind :root:not([data-cmux-see-through]) and WebKit @supports.
  expect(composerStatesCss).toMatch(
    /@supports \(-webkit-backdrop-filter: none\)\s*\{\s*:root:not\(\[data-cmux-see-through\]\)\s+\.acpmux-main\[data-dock="float"\]\s*>\s*\.acpmux-dock:not\(\[data-mask-required\]\)\s+\.acpmux-composer\s*>\s*:is\(\.acpmux-composer-box, \.acpmux-composer-strip\)\s*\{\s*--glass-backdrop:\s*none;/,
  );
  // Active scrolling in see-through mode drops empty Find-hole and radial corner layers while keeping view-mask.
  expect(conversationCss).toMatch(
    /:root\[data-cmux-see-through\]\s+\.acpmux-scroll\[data-minimap-side\]\[data-cmux-scrolling\]:not\(\[data-has-find\], \[data-mask-required\]\)/,
  );
});

test("WebKit jump-to-latest uses the design-scale lens blur token instead of a 32px blur kernel", () => {
  expect(conversationCss).toMatch(
    /@supports \(-webkit-backdrop-filter: none\)\s*\{[\s\S]*?\.ui-glass\.acpmux-jump-latest[\s\S]*?--glass-backdrop:\s*var\(--ds-glass-lens-blur\);/,
  );
});
