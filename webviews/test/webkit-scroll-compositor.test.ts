// Regression guards for the WebKit scroll compositor & mask/glass optimizations.
// Verifies paint/stacking isolation without trapping position:fixed, opaque-window WebKit
// zero-mask fast path, see-through wallpaper mask/glass optimizations, Find-layer omission
// when Find is closed, --acpmux-fade-bottom-reach decoupling, hidden floating-control
// CABackdropLayer teardown, and design-scale blur tokens.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";

const read = (rel: string) => readFileSync(new URL(rel, import.meta.url), "utf8");
const stylesCss = read("../src/agent-session/acpmux/styles.css");
const conversationCss = read("../src/agent-session/acpmux/conversation/conversation.css");
const unreadCss = read("../src/agent-session/acpmux/conversation/unread.css");
const bottomStackCss = read("../src/agent-session/acpmux/bottomStack.css");
const composerStatesCss = read("../src/agent-session/acpmux/composerStates.css");
const sessionInfoCss = read("../src/agent-session/acpmux/session-info/sessionInfo.css");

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

test("default .acpmux-scroll mask omits the empty Find-hole layer unless [data-has-find] is active", () => {
  const baseRule =
    /\.acpmux-scroll\[data-fade-top\],\s*\.acpmux-scroll\[data-fade-bottom\],\s*\.acpmux-scroll\[data-docked\]\s*\{([^}]*)\}/.exec(
      conversationCss,
    )?.[1] ?? "";
  expect(baseRule).toContain("var(--acpmux-view-mask)");
  expect(baseRule).not.toContain("--acpmux-find-hole");

  const minimapRule =
    /\.acpmux-scroll\[data-minimap-side\]:is\(\[data-fade-top\], \[data-fade-bottom\], \[data-docked\]\)\s*\{([^}]*)\}/.exec(
      conversationCss,
    )?.[1] ?? "";
  expect(minimapRule).toContain("var(--acpmux-view-mask)");
  expect(minimapRule).not.toContain("--acpmux-find-hole");

  expect(conversationCss).toMatch(
    /\.acpmux-scroll\[data-has-find\]:is\(\[data-fade-top\], \[data-fade-bottom\], \[data-docked\]\)\s*\{[\s\S]*?var\(--acpmux-find-hole/,
  );
  expect(conversationCss).toMatch(
    /\.acpmux-scroll\[data-minimap-side\]\[data-has-find\]:is\(\[data-fade-top\], \[data-fade-bottom\], \[data-docked\]\)\s*\{[\s\S]*?var\(--acpmux-find-hole/,
  );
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
  // Bottom dock opaque backing aligns with composer radius and narrow-pane outset while leaving gutters clear.
  expect(bottomStackCss).toMatch(
    /:root:not\(\[data-cmux-see-through\]\)\s+\.acpmux-main\[data-dock="float"\]\s*>\s*\.acpmux-dock:not\(\[data-mask-required\]\)::before/,
  );
  expect(bottomStackCss).toContain("var(--acpmux-stack-outset)");
  expect(bottomStackCss).toContain("border-radius: var(--acpmux-composer-radius) var(--acpmux-composer-radius) 0 0;");
});

test("WebKit see-through/wallpaper mode decouples mask from --acpmux-fade-bottom-reach, collapses right minimap lane, and trims radial layers while scrolling", () => {
  // Non-inherited registration prevents restyle fanout into transcript rows.
  expect(conversationCss).toMatch(/@property --acpmux-webkit-view-mask\s*\{[^}]*inherits:\s*false;/);

  // Neither the flat nor the top-fade WebKit view mask may read --acpmux-fade-bottom-reach.
  const webkitMaskBlocks = [
    ...conversationCss.matchAll(/--acpmux-webkit-view-mask:\s*linear-gradient\(([\s\S]*?)\);/g),
  ];
  expect(webkitMaskBlocks.length).toBe(2);
  for (const [, body] of webkitMaskBlocks) {
    expect(body).not.toContain("--acpmux-fade-bottom-reach");
    expect(body).toContain("var(--acpmux-view-foot)");
  }

  // Active scrolling in see-through mode drops radial corner layers and merges right minimap + scrollbar into 2 layers.
  expect(conversationCss).toMatch(
    /:root\[data-cmux-see-through\]\s+\.acpmux-scroll\[data-minimap-side\]\[data-cmux-scrolling\]:not\(\[data-has-find\], \[data-mask-required\]\)/,
  );
  expect(conversationCss).toMatch(
    /:root\[data-cmux-see-through\]\s+\.acpmux-scroll\[data-minimap-side="right"\]\[data-cmux-scrolling\]:not\(\[data-has-find\], \[data-mask-required\]\)[\s\S]*?mask-size:\s*100% 100%,\s*max\(var\(--cv-inset\),\s*var\(--acpmux-scrollbar-lane, 16px\)\) 100%;/,
  );
});

test("WebKit opaque dock clears blur across all stack cards while see-through mode steps down to 20px chrome blur", () => {
  // Opaque-only composer backdrop skip is gated behind :root:not([data-cmux-see-through]) and WebKit @supports.
  expect(composerStatesCss).toMatch(
    /@supports \(-webkit-backdrop-filter: none\)\s*\{\s*:root:not\(\[data-cmux-see-through\]\)\s+\.acpmux-main\[data-dock="float"\]\s*>\s*\.acpmux-dock:not\(\[data-mask-required\]\)\s+\.acpmux-composer\s*>\s*:is\(\.acpmux-composer-box, \.acpmux-composer-strip\)\s*\{\s*--glass-backdrop:\s*none;/,
  );
  // Running tray, stack-material cards, and queue also drop backdrop blur over opaque ground.
  expect(composerStatesCss).toMatch(
    /:root:not\(\[data-cmux-see-through\]\)\s+\.acpmux-main\[data-dock="float"\]\s*>\s*\.acpmux-dock:not\(\[data-mask-required\]\)\s+:is\([\s\S]*?\.acpmux-stack-material[\s\S]*?\.acpmux-running-tray\[data-card\][\s\S]*?--glass-backdrop:\s*none;/,
  );
  // See-through/wallpaper mode preserves frosted glass while stepping down from 32px transient blur to 20px chrome blur.
  expect(composerStatesCss).toMatch(
    /:root\[data-cmux-see-through\]:not\(\[data-glass="lens"\], \[data-glass="spectrum"\], \[data-reduce-transparency\], \[data-glass="off"\]\)\s+\.acpmux-main\[data-dock="float"\]\s*>\s*\.acpmux-dock[\s\S]*?--acpmux-stack-backdrop:\s*var\(--ds-glass-chrome-blur\);[\s\S]*?--glass-material-backdrop:\s*var\(--ds-glass-chrome-blur\);/,
  );
  // Opaque Session Info drops 24px blur over cut-out opaque ground; see-through steps down to 20px chrome blur.
  expect(sessionInfoCss).toMatch(
    /@supports \(-webkit-backdrop-filter: none\)\s*\{[\s\S]*?:root:not\(\[data-cmux-see-through\]\)\s+\.acpmux-session-info\.ui-glass\s*\{\s*--glass-backdrop:\s*none;/,
  );
  expect(sessionInfoCss).toMatch(
    /:root\[data-cmux-see-through\]:not\(\[data-glass="lens"\], \[data-glass="spectrum"\], \[data-reduce-transparency\], \[data-glass="off"\]\)\s+\.acpmux-session-info\.ui-glass\s*\{\s*--glass-backdrop:\s*var\(--ds-glass-chrome-blur\);/,
  );
});

test("WebKit floating transcript pills use lens blur when shown and tear down CABackdropLayer when hidden", () => {
  expect(conversationCss).toMatch(
    /@supports \(-webkit-backdrop-filter: none\)\s*\{[\s\S]*?\.ui-glass\.acpmux-jump-latest[\s\S]*?--glass-backdrop:\s*var\(--ds-glass-lens-blur\);/,
  );
  expect(conversationCss).toMatch(
    /\.ui-glass\.acpmux-jump-latest:is\(\.acpmux-jump-latest, \[data-look\]\):not\(\[data-shown\]\)\s*\{\s*--glass-backdrop:\s*none;/,
  );
  expect(unreadCss).toMatch(
    /@supports \(-webkit-backdrop-filter: none\)\s*\{[\s\S]*?\.ui-glass\.acpmux-since-jump\s*\{\s*--glass-backdrop:\s*var\(--ds-glass-lens-blur\);/,
  );
  expect(unreadCss).toMatch(/\.ui-glass\.acpmux-since-jump:not\(\[data-shown\]\)\s*\{\s*--glass-backdrop:\s*none;/);
});
