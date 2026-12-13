// cmux-web-test-timeout: 600
// l10n-allow-file: browser assertions and artifact names.
// A switch's toggle is one motion the compositor runs: the thumb slides (translate) and the track
// and thumb change colour by cross-fading a layer (opacity), all on one duration and easing, as the
// system switch does. Lawrence 2026-12-03 (Settings, cmux NIGHTLY 4718114485201): turning a switch
// off, the knob slid while the track stopped at a dim navy for about 0.6 s and then snapped to grey;
// turning it on, the track sat at the same dim navy about 0.5 s, then snapped to blue. The track and
// knob colours were `background-color` transitions, which the engine runs on the page's main thread:
// the settings write that follows every click held that thread (and the app's), so the colours froze
// at the frame they had reached while the compositor-run slide finished on time.
//
// The proof here is the engine's own list of the toggle's running animations
// (`getAnimations({subtree: true})`, pseudo-elements included) right after a real click, off and back
// on, in Chromium and WebKit (the engine the app draws its pages with): every animated property is one
// the compositor runs (opacity, transform, translate, scale, rotate), there is a slide and a fade, and
// they share one duration and easing. Covered: Settings' rows (the refined look, light and dark), its
// opt-in glass knobs, and the shared ui/Switch in the plain design scale.
// Locally: CMUX_BROWSER_TESTS=1 bun test test/switch-motion-browser.test.ts
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("switch-motion-browser.test.ts", async () => {
  type Motion = { part: string; property: string; duration: number; easing: string };

  /** Properties the engine animates off the main thread, so a busy page cannot freeze them. */
  const COMPOSITED = new Set(["opacity", "transform", "translate", "scale", "rotate"]);

  setDefaultTimeout(240_000);
  const engines = [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as const;
  const runs: (readonly [string, typeof chromium])[] = [];
  for (const [name, engine] of engines)
    if (await probeEngineOrSkip(`switch-motion-browser ${name}`, name, engine)) runs.push([name, engine]);
  const cases = [
    {
      name: "Settings row (refined look)",
      entry: "pages.settings",
      variant: "general",
      selector: '[data-row-key="app.warnBeforeQuitShortcut"] [role=switch]',
    },
    {
      name: "Settings glass knobs",
      entry: "pages.settings.glass-controls",
      variant: "switches-on",
      selector: '.settings[data-glass-controls] [data-row-key="experiments.terminalHistoryFind"] [role=switch]',
    },
    { name: "ui/Switch", entry: "ui.switch", variant: "md", selector: '[role=switch][aria-label="Fast mode"]' },
  ] as const;
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>>;
  const browsers = new Map<string, Browser>();
  let port = 0;

  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    port = (vite.httpServer!.address() as { port: number }).port;
    for (const [name, engine] of runs) browsers.set(name, await engine.launch({ headless: true }));
    const warm = browsers.get("chromium") ?? browsers.values().next().value;
    for (const item of cases)
      await warmGalleryFrame(vite, item.entry, { browser: warm, params: { variant: item.variant } });
  }, 300_000);
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  async function open(browser: Browser, entry: string, variant: string, colorScheme: "light" | "dark") {
    const page = await browser.newPage({ viewport: { width: 1000, height: 760 }, reducedMotion: "no-preference" });
    await page.goto(
      `http://127.0.0.1:${port}${galleryFrame(entry, { variant, width: 1000, height: 760, colorScheme })}`,
    );
    await page.waitForFunction(() => Boolean(document.documentElement.dataset.galleryReady));
    return page;
  }

  /** Clicks the switch at `selector` and reads every animation running in it in the same task. */
  async function toggle(page: Page, selector: string): Promise<{ checked: boolean; motions: Motion[] }> {
    const control = page.locator(selector).first();
    await control.scrollIntoViewIfNeeded();
    // Let any motion from the scroll or the last toggle settle first.
    await page.evaluate(
      (s) => Promise.all((document.querySelector(s)?.getAnimations({ subtree: true }) ?? []).map((a) => a.finished)),
      selector,
    );
    const before = await control.getAttribute("aria-checked");
    await control.click();
    await page.waitForFunction(({ s, before }) => document.querySelector(s)?.getAttribute("aria-checked") !== before, {
      s: selector,
      before,
    });
    const motions = await page.evaluate((s) => {
      const root = document.querySelector(s)!;
      return root
        .getAnimations({ subtree: true })
        .filter((animation) => animation.playState === "running")
        .map((animation) => {
          const effect = animation.effect as KeyframeEffect;
          const target = effect.target as Element;
          const timing = effect.getComputedTiming();
          return {
            part: `${target === root ? "track" : target.className || target.tagName}${effect.pseudoElement ?? ""}`,
            property: (animation as CSSTransition).transitionProperty ?? "keyframes",
            duration: Number(timing.duration),
            // An engine puts a transition's timing function on the effect or on its first keyframe.
            easing: `${effect.getTiming().easing} ${effect.getKeyframes()[0]?.easing ?? ""}`,
          };
        });
    }, selector);
    return { checked: (await control.getAttribute("aria-checked")) === "true", motions };
  }

  function expectOneCompositedMotion(label: string, motions: Motion[]) {
    const report = `${label}: ${JSON.stringify(motions)}`;
    // Every animated property runs on the compositor: no colour, shadow, width or position transition
    // that a busy main thread can stop mid-way.
    expect(
      motions.filter((m) => !COMPOSITED.has(m.property)),
      report,
    ).toEqual([]);
    // The thumb slides and a colour layer fades: the toggle is animated, both ways.
    expect(
      motions.some((m) => m.property === "translate" || m.property === "transform"),
      report,
    ).toBe(true);
    expect(
      motions.some((m) => m.property === "opacity"),
      report,
    ).toBe(true);
    // Slide and fade move together: one duration and one easing, at most the 250 ms a control gets.
    expect(new Set(motions.map((m) => m.duration)).size, report).toBe(1);
    expect(new Set(motions.map((m) => m.easing)).size, report).toBe(1);
    expect(motions[0]!.duration, report).toBeGreaterThan(0);
    expect(motions[0]!.duration, report).toBeLessThanOrEqual(250);
  }

  /** The pressed Tahoe thumb's box against its track, once the press motion settled. */
  async function pressedThumb(page: Page, selector: string) {
    const control = page.locator(selector).first();
    await control.scrollIntoViewIfNeeded();
    const box = (await control.boundingBox())!;
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    await page.mouse.down();
    try {
      await page.evaluate(
        (s) => Promise.all((document.querySelector(s)?.getAnimations({ subtree: true }) ?? []).map((a) => a.finished)),
        selector,
      );
      return await page.evaluate((s) => {
        const track = document.querySelector(s)!.getBoundingClientRect();
        const thumb = document.querySelector(`${s} .ui-switch-thumb`)!.getBoundingClientRect();
        return { left: thumb.left - track.left, right: track.right - thumb.right, width: thumb.width };
      }, selector);
    } finally {
      await page.mouse.up();
    }
  }

  // The Tahoe press elongates the thumb 26 to 28 px strictly inward, its outer edge pinned 2 px from
  // the track's (Lucas, #74274), drawn as a scale so it stays on the compositor.
  for (const [engine] of runs)
    test(`${engine}: a pressed Tahoe thumb grows inward from its pinned outer edge`, async () => {
      const item = cases[0];
      const page = await open(browsers.get(engine)!, item.entry, item.variant, "light");
      try {
        await page.locator(item.selector).first().waitFor();
        for (let i = 0; i < 2; i++) {
          const checked = (await page.locator(item.selector).first().getAttribute("aria-checked")) === "true";
          const pressed = await pressedThumb(page, item.selector);
          const report = `${engine} pressed ${checked ? "on" : "off"}: ${JSON.stringify(pressed)}`;
          expect(Math.abs(pressed.width - 28), report).toBeLessThanOrEqual(0.5);
          expect(Math.abs((checked ? pressed.right : pressed.left) - 2), report).toBeLessThanOrEqual(0.5);
          // The press toggled it; the next round presses the other state.
          await page.waitForFunction(
            ({ s, was }) => (document.querySelector(s)?.getAttribute("aria-checked") === "true") !== was,
            { s: item.selector, was: checked },
          );
        }
      } finally {
        await page.close();
      }
    });

  for (const [engine] of runs)
    for (const scheme of ["light", "dark"] as const)
      for (const item of cases)
        test(`${engine} ${scheme}: ${item.name} toggles off and on in one composited motion`, async () => {
          const page = await open(browsers.get(engine)!, item.entry, item.variant, scheme);
          try {
            await page.locator(item.selector).first().waitFor();
            const first = await toggle(page, item.selector);
            expectOneCompositedMotion(`${engine} ${scheme} ${item.name} -> ${first.checked}`, first.motions);
            const second = await toggle(page, item.selector);
            expect(second.checked).toBe(!first.checked);
            expectOneCompositedMotion(`${engine} ${scheme} ${item.name} -> ${second.checked}`, second.motions);
            console.log(
              `SWITCH_MOTION ${JSON.stringify({ engine, scheme, case: item.name, first: first.motions, second: second.motions })}`,
            );
          } finally {
            await page.close();
          }
        });
});
