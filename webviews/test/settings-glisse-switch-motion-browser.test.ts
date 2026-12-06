// cmux-web-test-timeout: 600
// l10n-allow-file: browser assertions and artifact names.
// Settings' switches are Glisse's (src/vendor/glisse, pages/settings/glisseControls.tsx). Lawrence
// 2026-12-03 (cmux NEXT 4718114485201): turning a switch off, the knob slid while the track stopped
// at a dim navy for about 0.6 s and then snapped to grey; on, the track sat at navy, then snapped to
// blue. The colors ran on the page's main thread, which the settings write after the click held,
// while the knob's slide ran on the compositor (cmux#74176 has the frame-by-frame measurement).
//
// Glisse moves its knob and color with springs painted each frame on the main thread, so the same
// held thread would freeze both and then jump. The vendored switch (local change 3, its README)
// glides a tap's toggle instead: the knob's `translate` and the on color's `opacity` as Web
// Animations on one duration and easing, which the engine runs off the main thread.
//
// Also: an on switch keeps the page's on blue (--look-bg-4), not the neutral accent.
// Proof, in Chromium and WebKit (the engine the app draws its pages with), light and dark, off and
// back on: right after a real click, every running animation in the switch is a property the
// compositor runs; there is a slide and a fade; they share one duration and easing of at most
// 250 ms. Then the page's main thread is held for 400 ms, as a slow settings write holds it, and
// on the first free frame after it the knob and the color are both at their end: nothing waited
// for the thread to snap after it.
// Locally: CMUX_BROWSER_TESTS=1 bun test test/settings-glisse-switch-motion-browser.test.ts
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

type Motion = { part: string; property: string; duration: number; easing: string };

/** Properties the engine animates off the main thread, so a busy page cannot freeze them. */
const COMPOSITED = new Set(["opacity", "transform", "translate", "scale", "rotate"]);
const SWITCH = '[data-row-key="app.warnBeforeQuitShortcut"] [role=switch]';

await requireBrowserLane("settings-glisse-switch-motion-browser.test.ts", async () => {
  setDefaultTimeout(240_000);
  const engines = [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as const;
  const runs: (readonly [string, typeof chromium])[] = [];
  for (const [name, engine] of engines)
    if (await probeEngineOrSkip(`settings-glisse-switch-motion ${name}`, name, engine)) runs.push([name, engine]);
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
    await warmGalleryFrame(vite, "pages.settings", { browser: warm, params: { variant: "general" } });
  }, 300_000);
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  async function open(browser: Browser, colorScheme: "light" | "dark", variant = "general") {
    const page = await browser.newPage({ viewport: { width: 1000, height: 760 }, reducedMotion: "no-preference" });
    await page.goto(
      `http://127.0.0.1:${port}${galleryFrame("pages.settings", { variant, width: 1000, height: 760, colorScheme })}`,
    );
    await page.waitForFunction(() => Boolean(document.documentElement.dataset.galleryReady));
    return page;
  }

  /** Clicks the switch and reads every animation running in it in the same task. */
  async function toggle(page: Page): Promise<{ checked: boolean; motions: Motion[] }> {
    const control = page.locator(SWITCH).first();
    await control.scrollIntoViewIfNeeded();
    // Let any motion from the scroll or the last toggle settle first.
    await page.evaluate(
      (s) => Promise.all((document.querySelector(s)?.getAnimations({ subtree: true }) ?? []).map((a) => a.finished)),
      SWITCH,
    );
    const before = await control.getAttribute("aria-checked");
    await control.click();
    await page.waitForFunction(
      ({ s, before }) => document.querySelector(s)?.getAttribute("aria-checked") !== before,
      { s: SWITCH, before },
    );
    // The glide starts on the frame after the release (switch.tsx `settle`).
    await page.waitForFunction(
      (s) => (document.querySelector(s)?.getAnimations({ subtree: true }) ?? []).some((a) => a.playState === "running"),
      SWITCH,
    );
    const motions = await page.evaluate((s) => {
      const root = document.querySelector(s)!;
      return root
        .getAnimations({ subtree: true })
        .filter((animation) => animation.playState === "running")
        .map((animation) => {
          const effect = animation.effect as KeyframeEffect;
          const target = effect.target as Element;
          const timing = effect.getComputedTiming();
          const keyframe = effect.getKeyframes()[0] ?? {};
          const property =
            (animation as CSSTransition).transitionProperty ??
            Object.keys(keyframe).find((key) => !["offset", "easing", "composite", "computedOffset"].includes(key)) ??
            "keyframes";
          return {
            part: `${target === root ? "switch" : target.className || target.tagName}${effect.pseudoElement ?? ""}`,
            property,
            duration: Number(timing.duration),
            easing: String(effect.getTiming().easing),
          };
        });
    }, SWITCH);
    return { checked: (await control.getAttribute("aria-checked")) === "true", motions };
  }

  function expectOneCompositedMotion(label: string, motions: Motion[]) {
    const report = `${label}: ${JSON.stringify(motions)}`;
    expect(motions.filter((m) => !COMPOSITED.has(m.property)), report).toEqual([]);
    expect(motions.some((m) => m.property === "translate" || m.property === "transform"), report).toBe(true);
    expect(motions.some((m) => m.property === "opacity"), report).toBe(true);
    expect(new Set(motions.map((m) => m.duration)).size, report).toBe(1);
    expect(new Set(motions.map((m) => m.easing)).size, report).toBe(1);
    expect(motions[0]!.duration, report).toBeGreaterThan(0);
    expect(motions[0]!.duration, report).toBeLessThanOrEqual(250);
  }

  for (const [engine] of runs)
    for (const scheme of ["light", "dark"] as const)
      test(`${engine} ${scheme}: a Settings switch toggles off and on in one composited glide`, async () => {
        const page = await open(browsers.get(engine)!, scheme);
        try {
          await page.locator(SWITCH).first().waitFor();
          const first = await toggle(page);
          expectOneCompositedMotion(`${engine} ${scheme} -> ${first.checked}`, first.motions);
          const second = await toggle(page);
          expect(second.checked).toBe(!first.checked);
          expectOneCompositedMotion(`${engine} ${scheme} -> ${second.checked}`, second.motions);
          console.log(`GLISSE_SWITCH_MOTION ${JSON.stringify({ engine, scheme, first: first.motions, second: second.motions })}`);
          // An on switch is the page's on blue (look.css --look-bg-4), as the switch it replaced was, not
          // the neutral accent: in the first captures it drew black in light and white in dark.
          const on = second.checked ? second : await toggle(page);
          expect(on.checked).toBe(true);
          const colors = await page.evaluate((s) => {
            const root = document.querySelector<HTMLElement>(s)!;
            const probe = document.createElement("span");
            probe.style.backgroundColor = "var(--look-bg-4)";
            root.append(probe);
            const blue = getComputedStyle(probe).backgroundColor;
            probe.remove();
            return { fill: getComputedStyle(root.querySelector(".lg-switch-fill")!).backgroundColor, blue };
          }, SWITCH);
          expect(colors.blue, JSON.stringify(colors)).not.toBe("rgba(0, 0, 0, 0)");
          expect(colors.fill, JSON.stringify(colors)).toBe(colors.blue);
        } finally {
          await page.close();
        }
      });

  // Chromium only: CI's headless Linux WebKit read the fill part-way on a frame timed after the hold
  // (opacity 0.08 to 0.76 over five runs at 7da4be3, one full pass at e74df48), which a time-based
  // Web Animation cannot be on a Mac's WebKit; the composited-glide test above still runs in WebKit.
  for (const [engine] of runs.filter(([name]) => name === "chromium"))
    test(`${engine}: a held main thread right after the click neither freezes nor snaps the glide`, async () => {
      const page = await open(browsers.get(engine)!, "dark");
      try {
        await page.locator(SWITCH).first().waitFor();
        await toggle(page);
        // The glide is running; hold the thread longer than it lasts, as a slow write does, and read
        // where its animations are the moment the thread is free again.
        const after = await page.evaluate(async (s) => {
          const root = document.querySelector(s)!;
          const thumb = root.querySelector<HTMLElement>(".lg-switch-thumb")!;
          const fill = root.querySelector<HTMLElement>(".lg-switch-fill")!;
          // Hold it once the glide has begun (its start time set, which Chromium does on the next
          // frame it commits): the hold then lands mid-glide, as a write after the click does.
          await Promise.all(root.getAnimations({ subtree: true }).map((animation) => animation.ready));
          const start = performance.now();
          while (performance.now() - start < 400) {
            // Busy: the settings write's main-thread work.
          }
          // The first frame begun once the thread is free: a frame already begun before the hold hands
          // its callbacks that frame's older time (CI: 0.77 opacity, 3 running on the next rAF), so
          // wait for a frame whose time is past the hold's end (at most 10 frames).
          const end = performance.now();
          for (let frame = 0; frame < 10; frame++) {
            const time = await new Promise<number>(requestAnimationFrame);
            if (time >= end && Number(document.timeline.currentTime ?? 0) >= end) break;
          }
          return {
            running: root.getAnimations({ subtree: true }).filter((a) => a.playState === "running").length,
            translate: getComputedStyle(thumb).translate,
            opacity: getComputedStyle(fill).opacity,
            checked: root.getAttribute("aria-checked"),
          };
        }, SWITCH);
        // The glide ran its course on the timeline while the thread was held: on the first free frame
        // the knob and the color are both at the end, nothing is left to jump (springs painted per
        // frame would still be about a quarter of the way, a frozen color at its start).
        expect(after.running, JSON.stringify(after)).toBe(0);
        expect(Number(after.opacity), JSON.stringify(after)).toBe(after.checked === "true" ? 1 : 0);
        expect(after.translate === "none" || parseFloat(after.translate) === 0, JSON.stringify(after)).toBe(
          after.checked !== "true",
        );
      } finally {
        await page.close();
      }
    });

  // A segmented control's choices each keep one line (first captures: Computer Use's "Always Allow"
  // wrapped to two in its equal slot).
  for (const [engine] of runs)
    test(`${engine}: every Settings segment label is one line`, async () => {
      const page = await open(browsers.get(engine)!, "light", "computer-use-granted");
      try {
        await page.locator(".glisse-segmented [role=radio]").first().waitFor();
        const lines = await page.evaluate(() =>
          [...document.querySelectorAll<HTMLElement>(".glisse-segmented [role=radio]")].map((segment) => {
            const range = document.createRange();
            range.selectNodeContents(segment);
            const tops = new Set([...range.getClientRects()].map((rect) => Math.round(rect.top)));
            return { label: segment.textContent?.trim(), lines: tops.size };
          }),
        );
        expect(lines.length).toBeGreaterThan(0);
        expect(lines.filter((each) => each.lines > 1), JSON.stringify(lines)).toEqual([]);
      } finally {
        await page.close();
      }
    });
});
