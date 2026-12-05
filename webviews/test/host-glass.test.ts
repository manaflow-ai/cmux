// The App draws a floating surface's glass under a see-through Chromium page (ui/glass/hostGlass.ts;
// Leo, 2026-11-06: "why the f*** is this not glass? Like the way the native menus are"). A marked
// surface is reported with its box, level, radius and opacity, shows its content in the frame it
// mounts (Leo, 2026-11-09: "it loads the placeholder, THEN the content... every single time"), keeps
// the page's own glass past the deadline or when the App refuses, and its report is withdrawn in the
// task it goes in. Its box goes to the App only once its content has been on screen for the hold, so
// the App's glass never shows before the content (Leo, 2026-11-09, on the empty glass box before menus).
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { HostGlassSurface } from "../src/ui/glass/hostGlass";
import { importWithDom } from "./support/importWithDom";

const {
  HOST_GLASS_DEADLINE_MS,
  HOST_GLASS_DRAWN_ATTRIBUTE,
  HOST_GLASS_HOLD_FRAMES,
  HOST_GLASS_MAX,
  HOST_GLASS_ROOT_ATTRIBUTE,
  HOST_GLASS_ENGINES_ATTRIBUTE,
  HOST_GLASS_OWN_ATTRIBUTE,
  HOST_GLASS_ROLE_ATTRIBUTE,
  hostGlassApplies,
  hostGlassPageZoom,
  hostGlassSurface,
  reportHostGlass,
  stackedHostGlass,
} = await importWithDom(() => import("../src/ui/glass/hostGlass"));
const { INTERFACE_SCALE_EVENT } = await importWithDom(() => import("../src/ui/interfaceScale"));

let dom: JSDOM | undefined;
let stop: (() => void) | undefined;

function page({ seeThrough = true, chromium = true } = {}): Document {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { pretendToBeVisual: true });
  const window = dom.window as unknown as Window & typeof globalThis;
  // Chromium has no -webkit-backdrop-filter; WebKit does.
  Object.defineProperty(window, "CSS", { value: { supports: () => !chromium }, configurable: true });
  // JSDOM has no ResizeObserver; the in-place blur needs one to follow its surface.
  (window as unknown as { ResizeObserver: unknown }).ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  const doc = window.document;
  if (seeThrough) doc.documentElement.setAttribute("data-cmux-see-through", "");
  // JSDOM lays nothing out: a marked surface sits at 40,60, 200 x 120.
  const base = window.Element.prototype.getBoundingClientRect;
  window.Element.prototype.getBoundingClientRect = function (this: Element) {
    if (this.hasAttribute("data-host-glass")) {
      // A test's own box ("left,top,right,bottom"), else the first surface's.
      const box = (this.getAttribute("data-test-box") ?? "40,60,240,180").split(",").map(Number);
      const [left = 0, top = 0, right = 0, bottom = 0] = box;
      return { left, top, right, bottom, width: right - left, height: bottom - top, x: left, y: top } as DOMRect;
    }
    return base.call(this);
  };
  return doc;
}

/** Puts a marked surface at its own box (CSS px). */
const place = (element: Element, left: number, top: number, right: number, bottom: number) =>
  element.setAttribute("data-test-box", [left, top, right, bottom].join(","));

function surface(doc: Document, level = "popover"): HTMLElement {
  const element = doc.createElement("aside");
  element.className = "ui-glass";
  element.setAttribute("data-host-glass", level);
  element.style.borderTopLeftRadius = "12px";
  // Each further surface sits clear of the ones before it: surfaces that overlap are their own tests.
  const before = doc.querySelectorAll("[data-host-glass]").length;
  if (before > 0) place(element, 40, 60 + before * 200, 240, 180 + before * 200);
  doc.getElementById("root")!.append(element);
  return element;
}

const frames = (count = HOST_GLASS_HOLD_FRAMES + 2) =>
  new Promise<void>((resolve) => {
    const step = (left: number) => (left === 0 ? resolve() : dom!.window.requestAnimationFrame(() => step(left - 1)));
    step(count);
  });
// fixed-wait: the deadline is the behavior under test (a surface the App has not drawn in time).
const pastDeadline = () => new Promise((resolve) => setTimeout(resolve, HOST_GLASS_DEADLINE_MS + 20));
/** The App's answer arriving as a task queued now: test input, behind any timer already due. */
const answerInALaterTask = (answer: () => void) => void setTimeout(answer, 0);
/** The App's answer settles on the microtask queue. */
const settled = async () => {
  for (let i = 0; i < 3; i += 1) await Promise.resolve();
};

afterEach(() => {
  stop?.();
  stop = undefined;
  dom?.window.close();
  dom = undefined;
});

test("a marked surface is reported and shows its content before the App answers", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  let answer: (() => void) | undefined;
  stop = reportHostGlass(doc, (surfaces) => {
    reports.push(surfaces);
    return new Promise<void>((resolve) => (answer = resolve));
  });
  const element = surface(doc);
  await frames();
  expect(doc.documentElement.hasAttribute(HOST_GLASS_ROOT_ATTRIBUTE)).toBe(true);
  expect(reports.at(-1)).toEqual([
    { id: "g1", level: "popover", left: 40, top: 60, right: 240, bottom: 180, radius: 12, opacity: 1 },
  ]);
  // Not answered yet: it already draws its content on the App's glass, which the App put there on the report.
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  answer!();
  await settled();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("a surface asks for a known role's glass by name and never for an unknown one", () => {
  const doc = page();
  const element = surface(doc);
  expect(hostGlassSurface(element, "g1")?.role).toBeUndefined();
  element.setAttribute(HOST_GLASS_ROLE_ATTRIBUTE, "sheet");
  expect(hostGlassSurface(element, "g1")?.role).toBe("sheet");
  element.setAttribute(HOST_GLASS_ROLE_ATTRIBUTE, "menu-bar");
  expect(hostGlassSurface(element, "g1")).not.toHaveProperty("role");
});

test("a surface whose own edge is clear tells the App to draw none (issue 74715)", () => {
  const doc = page();
  const element = surface(doc) as HTMLElement;
  // No edge token, or a visible one: the App keeps its theme edge, and the report is unchanged.
  expect(hostGlassSurface(element, "g1")).not.toHaveProperty("edge");
  element.style.setProperty("--glass-edge", "color-mix(in srgb, white 22%, black)");
  expect(hostGlassSurface(element, "g1")).not.toHaveProperty("edge");
  // A clear edge, as the composer family's (newtab/screen.css), in each spelling a computed colour takes.
  for (const clear of ["transparent", "rgba(0, 0, 0, 0)", "color(srgb 1 1 1 / 0)", "oklab(0.5 0 0 / 0%)"]) {
    element.style.setProperty("--glass-edge", clear);
    expect(hostGlassSurface(element, "g1")?.edge).toBe(false);
  }
  // The registered, resolved colour wins over the raw token where the engine has it.
  element.style.setProperty("--glass-edge", "var(--acpmux-composer-edge)");
  element.style.setProperty("--glass-edge-resolved", "rgba(0, 0, 0, 0)");
  expect(hostGlassSurface(element, "g1")?.edge).toBe(false);
  element.style.setProperty("--glass-edge-resolved", "rgb(80, 80, 80)");
  expect(hostGlassSurface(element, "g1")).not.toHaveProperty("edge");
});

test("a surface the App has not drawn by the deadline keeps the page's own glass", async () => {
  const doc = page();
  stop = reportHostGlass(doc, () => new Promise(() => undefined));
  const element = surface(doc);
  await frames();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  await pastDeadline();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
});

test("a late answer moves a fallen-back surface to the App's glass, so neighbours never settle on two glasses (issue 74715)", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  let answer: (() => void) | undefined;
  stop = reportHostGlass(doc, (surfaces) => {
    reports.push(surfaces);
    return new Promise<void>((resolve) => (answer ??= resolve));
  });
  const element = surface(doc);
  await frames();
  await pastDeadline();
  // Past the deadline: the page's glass, and still in the report, so the App's glass can take over.
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  await frames();
  expect(reports.at(-1)).toHaveLength(1);
  answer!();
  await settled();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  await frames();
  expect(reports.at(-1)).toHaveLength(1);
});

test("a cover surface that fell back while it blurred the page under it takes the App's glass on a late answer", async () => {
  const doc = page();
  const transcript = doc.createElement("section");
  doc.getElementById("root")!.append(transcript);
  const window = dom!.window;
  const base = window.Element.prototype.getBoundingClientRect;
  window.Element.prototype.getBoundingClientRect = function (this: Element) {
    if (this === transcript)
      return { left: 0, top: 0, right: 600, bottom: 400, width: 600, height: 400, x: 0, y: 0 } as DOMRect;
    return base.call(this);
  };
  const reports: HostGlassSurface[][] = [];
  let answer: (() => void) | undefined;
  stop = reportHostGlass(
    doc,
    (surfaces) => (reports.push(surfaces), new Promise<void>((resolve) => (answer ??= resolve))),
    { candidates: () => [transcript] },
  );
  const suggestions = surface(doc);
  suggestions.setAttribute("data-host-glass-cover", "");
  await frames();
  expect(suggestions.hasAttribute("data-glass-over")).toBe(true);
  await pastDeadline();
  // Its in-place blur went with the fallback, yet it stays in the report.
  expect(suggestions.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  expect(suggestions.hasAttribute("data-glass-over")).toBe(false);
  await frames();
  expect(reports.at(-1)).toHaveLength(1);
  answer!();
  await settled();
  await frames();
  expect(suggestions.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  expect(suggestions.hasAttribute("data-glass-over")).toBe(true);
  expect(reports.at(-1)).toHaveLength(1);
});

test("a surface that fell back while host glass did not apply goes back to the App's glass when it does", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()));
  const element = surface(doc);
  await frames();
  await settled();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  // Reduce Transparency turns on: the page's own glass.
  doc.documentElement.setAttribute("data-reduce-transparency", "");
  element.style.borderTopLeftRadius = "13px";
  await frames();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  // And off again: the App's glass, reported and drawn.
  doc.documentElement.removeAttribute("data-reduce-transparency");
  element.style.borderTopLeftRadius = "12px";
  await frames();
  await settled();
  expect(reports.at(-1)).toHaveLength(1);
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("Liquid Glass off withdraws the App's glass at once, and on again brings it back", async () => {
  const doc = page();
  doc.documentElement.setAttribute("data-glass", "plain");
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()));
  const element = surface(doc);
  await frames();
  await settled();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  // appearance.liquidGlass off: the host sends data-glass="off"; nothing is reported, the page's own
  // (solid) surface shows.
  doc.documentElement.setAttribute("data-glass", "off");
  await frames();
  await settled();
  expect(reports.at(-1)).toEqual([]);
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  expect(doc.documentElement.hasAttribute(HOST_GLASS_ROOT_ATTRIBUTE)).toBe(false);
  doc.documentElement.setAttribute("data-glass", "plain");
  await frames();
  await settled();
  expect(reports.at(-1)).toHaveLength(1);
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("an App that refuses the report leaves every surface on the page's glass and is not asked again", async () => {
  const doc = page();
  let calls = 0;
  stop = reportHostGlass(doc, () => {
    calls += 1;
    return Promise.reject(new Error("unsupported"));
  });
  const first = surface(doc);
  await frames();
  await settled();
  expect(first.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  expect(doc.documentElement.hasAttribute(HOST_GLASS_ROOT_ATTRIBUTE)).toBe(false);
  const second = surface(doc, "menu");
  await frames();
  expect(second.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  expect(calls).toBe(1);
});

test("a surface that goes is withdrawn, and the stop withdraws the rest", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => {
    reports.push(surfaces);
    return Promise.resolve();
  });
  const one = surface(doc);
  surface(doc, "menu");
  await frames();
  expect(reports.at(-1)?.map((entry) => entry.level)).toEqual(["popover", "menu"]);
  one.remove();
  await frames();
  expect(reports.at(-1)?.map((entry) => entry.level)).toEqual(["menu"]);
  stop();
  stop = undefined;
  expect(reports.at(-1)).toEqual([]);
});

test("only a see-through Chromium page gets the App's glass", () => {
  expect(hostGlassApplies(page())).toBe(true);
  expect(hostGlassApplies(page({ seeThrough: false }))).toBe(false);
  expect(hostGlassApplies(page({ chromium: false }))).toBe(false);
  const lens = page();
  lens.documentElement.setAttribute("data-glass-lens", "");
  expect(hostGlassApplies(lens)).toBe(false);
  const reduced = page();
  reduced.documentElement.setAttribute("data-reduce-transparency", "");
  expect(hostGlassApplies(reduced)).toBe(false);
  // Liquid Glass off (appearance.liquidGlass, data-glass="off"): no glass, the App's included.
  const off = page();
  off.documentElement.setAttribute("data-glass", "off");
  expect(hostGlassApplies(off)).toBe(false);
  off.documentElement.setAttribute("data-glass", "plain");
  expect(hostGlassApplies(off)).toBe(true);
  // The live background's canvas covers what is under the page, as the lens's does.
  const live = page();
  live.documentElement.setAttribute("data-live-background", "");
  expect(hostGlassApplies(live)).toBe(false);
});

test("a page that asks for the App's glass in either engine gets it in WebKit too, never past its other gates", () => {
  const webkit = page({ chromium: false });
  webkit.documentElement.setAttribute(HOST_GLASS_ENGINES_ATTRIBUTE, "all");
  expect(hostGlassApplies(webkit)).toBe(true);
  const opaque = page({ chromium: false, seeThrough: false });
  opaque.documentElement.setAttribute(HOST_GLASS_ENGINES_ATTRIBUTE, "all");
  expect(hostGlassApplies(opaque)).toBe(false);
  const reduced = page({ chromium: false });
  reduced.documentElement.setAttribute(HOST_GLASS_ENGINES_ATTRIBUTE, "all");
  reduced.documentElement.setAttribute("data-reduce-transparency", "");
  expect(hostGlassApplies(reduced)).toBe(false);
  const lens = page({ chromium: false });
  lens.documentElement.setAttribute(HOST_GLASS_ENGINES_ATTRIBUTE, "all");
  lens.documentElement.setAttribute("data-glass-lens", "");
  expect(hostGlassApplies(lens)).toBe(false);
});

test("an opaque page reports nothing and its surfaces keep the page's glass", async () => {
  const doc = page({ seeThrough: false });
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => {
    reports.push(surfaces);
    return Promise.resolve();
  });
  const element = surface(doc);
  await frames();
  expect(reports).toEqual([]);
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
});

test("a surface that misses the deadline after measuring settled shows the page's glass at once and stays reported", async () => {
  const doc = page();
  // At 120 Hz the unchanged frames run out well before the deadline.
  const window = dom!.window as unknown as Window;
  window.requestAnimationFrame = (callback) => window.setTimeout(() => callback(performance.now()), 8);
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), new Promise(() => undefined)));
  const element = surface(doc);
  await frames(5);
  expect(reports.at(-1)).toHaveLength(1);
  await pastDeadline();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  await frames();
  expect(reports.at(-1)).toHaveLength(1);
});

test("a drawn cover surface blurs the page under it in place, and stops when it goes", async () => {
  const doc = page();
  const transcript = doc.createElement("section");
  doc.getElementById("root")!.append(transcript);
  const window = dom!.window;
  const base = window.Element.prototype.getBoundingClientRect;
  window.Element.prototype.getBoundingClientRect = function (this: Element) {
    if (this === transcript)
      return { left: 0, top: 0, right: 600, bottom: 400, width: 600, height: 400, x: 0, y: 0 } as DOMRect;
    return base.call(this);
  };
  stop = reportHostGlass(doc, () => Promise.resolve(), { candidates: () => [transcript] });
  const menu = surface(doc, "menu");
  menu.setAttribute("data-host-glass-cover", "");
  await frames();
  await settled();
  await frames();
  expect(menu.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  expect(transcript.hasAttribute("data-glass-under")).toBe(true);
  expect(menu.hasAttribute("data-glass-over")).toBe(true);
  menu.remove();
  await frames();
  expect(transcript.hasAttribute("data-glass-under")).toBe(false);
});

test("a surface whose deadline passes as host glass stops applying goes to the App's glass when it applies again", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  // The App has not answered yet when Reduce Transparency turns on.
  let answer = () => {};
  stop = reportHostGlass(
    doc,
    (surfaces) => (reports.push(surfaces), new Promise<void>((resolve) => (answer = resolve))),
  );
  const element = surface(doc);
  await frames();
  // The deadline comes before the next frame measures the page's new look.
  const window = dom!.window as unknown as Window;
  const paint = window.requestAnimationFrame;
  window.requestAnimationFrame = () => 0;
  doc.documentElement.setAttribute("data-reduce-transparency", "");
  await pastDeadline();
  window.requestAnimationFrame = paint;
  await frames();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  // Reduce Transparency turns off with the surface still open: it is reported and drawn.
  doc.documentElement.removeAttribute("data-reduce-transparency");
  await frames();
  answer();
  await settled();
  expect(reports.at(-1)).toHaveLength(1);
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("an answer that comes after host glass stopped applying never marks the surface drawn", async () => {
  const doc = page();
  const answers: (() => void)[] = [];
  stop = reportHostGlass(doc, () => new Promise<void>((resolve) => answers.push(resolve)));
  const element = surface(doc);
  await frames();
  // Reduce Transparency turns on and the deadline passes before any frame measures again.
  const window = dom!.window as unknown as Window;
  const paint = window.requestAnimationFrame;
  window.requestAnimationFrame = () => 0;
  doc.documentElement.setAttribute("data-reduce-transparency", "");
  await pastDeadline();
  window.requestAnimationFrame = paint;
  await frames();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  // The App answers the report sent while host glass applied: the page's glass stays.
  answers[0]!();
  await settled();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
});

test("a surface whose report changes every frame is drawn on an answer to an earlier report", async () => {
  const doc = page();
  const answers: (() => void)[] = [];
  stop = reportHostGlass(doc, () => new Promise<void>((resolve) => answers.push(resolve)));
  const element = surface(doc);
  await frames(HOST_GLASS_HOLD_FRAMES + 1);
  // The surface moves (a scroll, a fade) and a new report goes out before the first is answered.
  const window = dom!.window as unknown as Window & typeof globalThis;
  window.Element.prototype.getBoundingClientRect = function (this: Element) {
    return { left: 40, top: 70, right: 240, bottom: 190, width: 200, height: 120, x: 40, y: 70 } as DOMRect;
  };
  await frames(1);
  expect(answers.length).toBeGreaterThan(1);
  answers[0]!();
  await settled();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("a new surface is marked in the task it mounts in, before any frame paints it", async () => {
  const doc = page();
  stop = reportHostGlass(doc, () => new Promise(() => undefined));
  const element = surface(doc);
  // The observer's microtask, not a frame: the first frame that paints the surface paints its content.
  await Promise.resolve();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("a surface that goes is withdrawn in the task it goes in, so its glass leaves with its content", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()));
  const one = surface(doc);
  surface(doc, "menu");
  await frames();
  expect(reports.at(-1)?.map((entry) => entry.level)).toEqual(["popover", "menu"]);
  one.remove();
  await Promise.resolve();
  expect(reports.at(-1)?.map((entry) => entry.level)).toEqual(["menu"]);
});

test("a deadline that ran late behind the page's own work leaves the queued answer time to land", async () => {
  const doc = page();
  let answer: (() => void) | undefined;
  stop = reportHostGlass(doc, () => new Promise<void>((resolve) => (answer ??= resolve)));
  const element = surface(doc);
  await frames();
  // The page is busy past the deadline (a big render after the popup mounts): the App's answer and
  // the deadline both wait behind it, and the deadline's timer runs first.
  const busyUntil = performance.now() + HOST_GLASS_DEADLINE_MS * 3;
  while (performance.now() < busyUntil) {
    // busy: the page's own work
  }
  answerInALaterTask(() => answer!());
  await pastDeadline();
  await pastDeadline();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("a new surface's box goes to the App only after its content has been on screen for the hold", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), new Promise(() => undefined)));
  const element = surface(doc);
  // The frames that paint its content, on the page's in-place blur: the App has drawn nothing yet.
  await frames(HOST_GLASS_HOLD_FRAMES);
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  expect(reports.flat()).toEqual([]);
  // The next frame: its content is on screen, and the App's glass goes under it.
  await frames(1);
  expect(reports.at(-1)?.map((entry) => entry.id)).toEqual(["g1"]);
});

test("the deadline starts at a surface's first report, not while it is held", async () => {
  const doc = page();
  const window = dom!.window as unknown as Window;
  // A slow display: the hold alone outlasts the deadline.
  window.requestAnimationFrame = (callback) => window.setTimeout(() => callback(performance.now()), 40);
  let answer: (() => void) | undefined;
  stop = reportHostGlass(doc, () => new Promise<void>((resolve) => (answer ??= resolve)));
  const element = surface(doc);
  // The mount's observer schedules the reporter's frames before the test counts its own.
  await Promise.resolve();
  await frames(HOST_GLASS_HOLD_FRAMES + 2);
  expect(answer).toBeDefined();
  answer!();
  await settled();
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

// Leo, 2026-11-09, of the This Mac/Cloud/Remote and Bypass permissions menus: "What the heck is this?"
// An empty glass box stayed where the menu was after it closed. The detector: drive a surface through
// open, close fade and unmount, with an App that draws the last report it received one frame later, and
// at every step no glass (the App's, or the in-place blur) shows where the content is fading or gone.
test("no step of an open and close shows the App's glass or the blur without the surface's content", async () => {
  const doc = page();
  const transcript = doc.createElement("section");
  doc.getElementById("root")!.append(transcript);
  const window = dom!.window;
  const base = window.Element.prototype.getBoundingClientRect;
  window.Element.prototype.getBoundingClientRect = function (this: Element) {
    if (this === transcript)
      return { left: 0, top: 0, right: 600, bottom: 400, width: 600, height: 400, x: 0, y: 0 } as DOMRect;
    return base.call(this);
  };
  // The App draws a report a frame after it is sent (its own run loop), as it does on a busy pick.
  let received: HostGlassSurface[] = [];
  let drawn: HostGlassSurface[] = [];
  const posts: HostGlassSurface[][] = [];
  stop = reportHostGlass(
    doc,
    (surfaces) => {
      posts.push(surfaces);
      received = surfaces;
      return Promise.resolve();
    },
    { candidates: () => [transcript] },
  );
  const appFrame = () => {
    drawn = received;
  };
  const violations: string[] = [];
  // `painted`: a frame has painted since the step (the App drew what it had received by then).
  const check = (step: string, menu: HTMLElement, painted: boolean) => {
    // The content shows at full strength only while open: a closing surface is fading.
    const content = menu.isConnected && !menu.hasAttribute("data-ending-style");
    const blur = transcript.hasAttribute("data-glass-under");
    // What the App shows on screen, once a frame painted; before that, what is on its way to it.
    const shown = (painted ? drawn : received).some((entry) => entry.opacity > 0);
    if (!content && (shown || blur)) violations.push(`${step}: App glass ${shown} blur ${blur}`);
  };
  const menu = surface(doc, "menu");
  menu.setAttribute("data-host-glass-cover", "");
  for (let i = 0; i < 4; i += 1) {
    await frames(1);
    await settled();
    appFrame();
    check(`open ${i}`, menu, true);
  }
  expect(drawn).toHaveLength(1);
  expect(transcript.hasAttribute("data-glass-under")).toBe(true);
  // The close starts: Base UI marks the fade. The App's glass is withdrawn in this task, before any
  // frame paints the fade, and the blur leaves with it.
  const before = posts.length;
  menu.setAttribute("data-ending-style", "");
  menu.style.opacity = "0.6";
  await Promise.resolve();
  expect(posts.length).toBe(before + 1);
  expect(posts.at(-1)).toEqual([]);
  expect(transcript.hasAttribute("data-glass-under")).toBe(false);
  // It fades on the page's own glass, drawn with its content.
  expect(menu.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  check("close start", menu, false);
  for (const opacity of ["0.3", "0"]) {
    menu.style.opacity = opacity;
    await frames(1);
    await settled();
    appFrame();
    check(`fade ${opacity}`, menu, true);
  }
  expect(drawn).toEqual([]);
  menu.remove();
  await frames(1);
  appFrame();
  check("gone", menu, true);
  expect(violations).toEqual([]);
});

test("a surface that closes and opens again during its hold gets its deadline at its first report", async () => {
  const doc = page();
  const window = dom!.window as unknown as Window;
  // A slow display: the hold alone outlasts the deadline.
  window.requestAnimationFrame = (callback) => window.setTimeout(() => callback(performance.now()), 40);
  let answer: (() => void) | undefined;
  stop = reportHostGlass(doc, (surfaces) =>
    surfaces.length > 0 ? new Promise<void>((resolve) => (answer ??= resolve)) : Promise.resolve(),
  );
  // Each step in its own task, so the reporter sees the mount, the close and the reopen in turn.
  // fixed-wait: a zero-delay task, not a sleep; it only orders the steps after the observer.
  const task = () => new Promise((resolve) => setTimeout(resolve, 0));
  const menu = surface(doc, "menu");
  await task();
  menu.setAttribute("data-ending-style", "");
  await task();
  menu.removeAttribute("data-ending-style");
  await frames(HOST_GLASS_HOLD_FRAMES + 2);
  expect(answer).toBeDefined();
  answer!();
  await settled();
  expect(menu.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("a surface that opens again during its close fade goes back on the App's glass", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()));
  const menu = surface(doc, "menu");
  await frames();
  await settled();
  menu.setAttribute("data-ending-style", "");
  await Promise.resolve();
  expect(reports.at(-1)).toEqual([]);
  menu.removeAttribute("data-ending-style");
  await frames();
  await settled();
  expect(reports.at(-1)).toHaveLength(1);
  expect(menu.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("a surface that opens again during its fade before the App answered still falls back past the deadline", async () => {
  const doc = page();
  stop = reportHostGlass(doc, () => new Promise(() => undefined));
  const menu = surface(doc, "menu");
  await frames();
  menu.setAttribute("data-ending-style", "");
  await Promise.resolve();
  // The first deadline passes while it closes, then it opens again.
  await pastDeadline();
  menu.removeAttribute("data-ending-style");
  // Reported again at once (its content was on screen): two frames are inside its new deadline.
  await frames(2);
  expect(menu.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  await pastDeadline();
  expect(menu.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
});

test("a surface the App had answered for, opened again during its fade, still falls back if the App stalls", async () => {
  const doc = page();
  let calls = 0;
  stop = reportHostGlass(doc, () => (++calls === 1 ? Promise.resolve() : new Promise(() => undefined)));
  const menu = surface(doc, "menu");
  await frames();
  await settled();
  expect(menu.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  menu.setAttribute("data-ending-style", "");
  await Promise.resolve();
  menu.removeAttribute("data-ending-style");
  // Reported again at once (its content was on screen): two frames are inside its new deadline.
  await frames(2);
  expect(menu.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  await pastDeadline();
  expect(menu.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
});

test("a surface past what one report carries keeps the page's own glass", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()));
  const all = Array.from({ length: HOST_GLASS_MAX + 1 }, () => surface(doc));
  await frames();
  await settled();
  expect(reports.at(-1)).toHaveLength(HOST_GLASS_MAX);
  const drawn = all.map((element) => element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE));
  expect(drawn.slice(0, HOST_GLASS_MAX)).toEqual(Array(HOST_GLASS_MAX).fill("1"));
  // The one past the cap is never reported, so it shows the page's glass at once, not content on no glass.
  expect(drawn.at(-1)).toBe("0");
});

/** A trackpad pinch in Chromium: the visual viewport zooms and pans, the layout does not. */
function pinch(doc: Document, scale: number, offsetLeft: number, offsetTop: number) {
  const window = doc.defaultView!;
  const visual = Object.assign(new window.EventTarget(), { scale, offsetLeft, offsetTop });
  Object.defineProperty(window, "visualViewport", { value: visual, configurable: true });
  return (next: { scale: number; offsetLeft: number; offsetTop: number }) => {
    Object.assign(visual, next);
    visual.dispatchEvent(new window.Event("resize"));
  };
}

test("under a trackpad pinch a surface is reported where it shows, so the App's glass zooms with it", async () => {
  // Leo, 2026-11-12: "when you e.g. zoom in to the ui with the trackpad it gives this super strange
  // kinda ghost glass in the back?"
  const doc = page();
  pinch(doc, 2, 10, 20);
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, async (surfaces) => void reports.push(surfaces));
  surface(doc);
  await frames();
  expect(reports.at(-1)).toEqual([
    { id: "g1", level: "popover", left: 60, top: 80, right: 460, bottom: 320, radius: 24, opacity: 1 },
  ]);
});

test("a pinch after the surface settled moves its report with no layout change", async () => {
  const doc = page();
  const zoom = pinch(doc, 1, 0, 0);
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, async (surfaces) => void reports.push(surfaces));
  surface(doc);
  await frames(HOST_GLASS_HOLD_FRAMES + 6);
  expect(reports.at(-1)?.[0]).toMatchObject({ left: 40, top: 60, right: 240, bottom: 180, radius: 12 });
  zoom({ scale: 1.5, offsetLeft: 0, offsetTop: 0 });
  await frames();
  expect(reports.at(-1)?.[0]).toMatchObject({ left: 60, top: 90, right: 360, bottom: 270, radius: 18 });
});

// Page zoom (cmux#42413 switched host glass off for this; Leo, 2026-11-20: "we have glass project / i
// add background / it refract / boom done"). A box is in CSS px and the App needs view points: each
// report carries the zoom its boxes were measured at, so the App never places them with a zoom of its
// own, and a zoom that leaves a surface's CSS box as it was still reports again.
function setPageZoom(doc: Document, zoom: number) {
  doc.documentElement.style.setProperty("--cmux-ui-scale", String(zoom));
  doc.defaultView!.dispatchEvent(new doc.defaultView!.Event(INTERFACE_SCALE_EVENT));
}

for (const zoom of [0.9, 1, 1.25, 1.5])
  test(`at page zoom ${zoom} the report carries the zoom its boxes were measured at`, async () => {
    const doc = page();
    setPageZoom(doc, zoom);
    expect(hostGlassPageZoom(doc)).toBe(zoom);
    const reports: { surfaces: HostGlassSurface[]; zoom: unknown }[] = [];
    stop = reportHostGlass(doc, async (surfaces, measured) => void reports.push({ surfaces, zoom: measured }));
    surface(doc);
    await frames();
    expect(reports.at(-1)).toEqual({
      surfaces: [{ id: "g1", level: "popover", left: 40, top: 60, right: 240, bottom: 180, radius: 12, opacity: 1 }],
      zoom,
    });
  });

test("a zoom that leaves the CSS box as it was reports again, at the new zoom", async () => {
  const doc = page();
  setPageZoom(doc, 1);
  const reports: { surfaces: HostGlassSurface[]; zoom: unknown }[] = [];
  stop = reportHostGlass(doc, async (surfaces, measured) => void reports.push({ surfaces, zoom: measured }));
  surface(doc);
  await frames(HOST_GLASS_HOLD_FRAMES + 6);
  const before = reports.length;
  expect(reports.at(-1)?.zoom).toBe(1);
  for (const zoom of [1.25, 1.5, 0.9, 1]) {
    setPageZoom(doc, zoom);
    await frames();
    expect(reports.at(-1)?.zoom).toBe(zoom);
    expect(reports.at(-1)?.surfaces[0]).toMatchObject({ left: 40, top: 60, right: 240, bottom: 180 });
  }
  expect(reports.length).toBe(before + 4);
});

// A NIGHTLY's video showed the App's glass leading the page by 2 to 3 frames on 3 of 6 zoom changes
// with the model picker open: the App moved its glass at once, the page's frame at the new zoom
// reached the screen later, and a stray rim showed at the new box inside the old picker.
/** A report at a new zoom waits as long as a new surface's box does (hostGlass.ts). */
const ZOOM_HOLD_FRAMES = HOST_GLASS_HOLD_FRAMES;

test("a report at a new zoom goes to the App only after the hold, so its glass never leads the page", async () => {
  const doc = page();
  setPageZoom(doc, 1);
  const reports: { surfaces: HostGlassSurface[]; zoom: unknown }[] = [];
  stop = reportHostGlass(doc, async (surfaces, measured) => void reports.push({ surfaces, zoom: measured }));
  surface(doc);
  await frames(HOST_GLASS_HOLD_FRAMES + 6);
  for (const zoom of [1.25, 0.9]) {
    const before = reports.length;
    setPageZoom(doc, zoom);
    // The frames that put the page's content at the new zoom on screen: the App's glass stays put.
    await frames(ZOOM_HOLD_FRAMES);
    expect(reports.length).toBe(before);
    // The next frame: one report, at the new zoom.
    await frames(1);
    expect(reports.length).toBe(before + 1);
    expect(reports.at(-1)?.zoom).toBe(zoom);
    await frames(4);
    expect(reports.length).toBe(before + 1);
  }
});

test("a box that moves while a new zoom is held goes to the App as last measured", async () => {
  const doc = page();
  const reports: { surfaces: HostGlassSurface[]; zoom: unknown }[] = [];
  stop = reportHostGlass(doc, async (surfaces, measured) => void reports.push({ surfaces, zoom: measured }));
  const element = surface(doc);
  await frames(HOST_GLASS_HOLD_FRAMES + 6);
  setPageZoom(doc, 1.25);
  await frames(1);
  element.getBoundingClientRect = () =>
    ({ left: 50, top: 75, right: 300, bottom: 225, width: 250, height: 150, x: 50, y: 75 }) as DOMRect;
  element.style.width = "250px";
  await frames(ZOOM_HOLD_FRAMES + 1);
  expect(reports.at(-1)).toMatchObject({ zoom: 1.25, surfaces: [{ left: 50, top: 75, right: 300, bottom: 225 }] });
});

test("a surface that goes during a zoom hold is withdrawn at once", async () => {
  const doc = page();
  const reports: { surfaces: HostGlassSurface[]; zoom: unknown }[] = [];
  stop = reportHostGlass(doc, async (surfaces, measured) => void reports.push({ surfaces, zoom: measured }));
  const element = surface(doc);
  await frames(HOST_GLASS_HOLD_FRAMES + 6);
  setPageZoom(doc, 1.25);
  await frames(1);
  element.remove();
  await settled();
  expect(reports.at(-1)?.surfaces).toEqual([]);
});

test("a resizing surface is reported in every frame it changes, never a stale box", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, async (surfaces) => void reports.push(surfaces));
  const element = surface(doc);
  await frames(HOST_GLASS_HOLD_FRAMES + 6);
  for (let step = 1; step <= 6; step += 1) {
    const width = 200 + step * 15;
    const height = 120 + step * 10;
    element.getBoundingClientRect = () =>
      ({ left: 40, top: 60, right: 40 + width, bottom: 60 + height, width, height, x: 40, y: 60 }) as DOMRect;
    // Base UI sizes a popup through its inline style; the reporter watches it.
    element.style.width = `${width}px`;
    await frames(1);
    expect(reports.at(-1)?.[0]).toMatchObject({ right: 40 + width, bottom: 60 + height });
  }
});

// Leo, 2026-11-21: "did we/did lucad figure out how to get rid of the double glassed thing on certain
// menus and whatnot". A drawn surface that keeps the page's own glass (over the composer, or a cover
// surface with nothing to blur in place) had the App's glass drawn under it too: two glasses. The
// detector: such a surface is never in a report, is withdrawn in the task it starts to keep the page's
// glass, and keeps that glass until the App answers for it again.
test("a surface over the composer keeps only the page's glass: the App draws none under it", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()));
  const element = surface(doc);
  element.setAttribute("data-glass-keeps-underlay", "");
  await frames();
  await settled();
  await frames();
  expect(reports.every((report) => report.length === 0)).toBe(true);
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  expect(element.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(true);
  // No frame loop while it stays: it waits for no report.
  const window = dom!.window as unknown as Window;
  let asked = 0;
  const paint = window.requestAnimationFrame;
  window.requestAnimationFrame = (callback) => ((asked += 1), paint(callback));
  // fixed-wait: proves an absence (no frame is asked for), so no event marks the end; 100 ms spans several frames.
  await new Promise((resolve) => setTimeout(resolve, 100));
  expect(asked).toBe(0);
  window.requestAnimationFrame = paint;
});

test("a drawn surface that reaches the composer leaves the App's glass in that task, and gets it back after", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  const answers: (() => void)[] = [];
  stop = reportHostGlass(
    doc,
    (surfaces) => (reports.push(surfaces), new Promise<void>((resolve) => answers.push(resolve))),
  );
  const element = surface(doc);
  await frames();
  answers.shift()!();
  await settled();
  expect(reports.at(-1)).toHaveLength(1);
  expect(element.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(false);
  // It reaches the composer: withdrawn before any frame paints the two glasses together.
  const window = dom!.window as unknown as Window;
  const paint = window.requestAnimationFrame;
  window.requestAnimationFrame = () => 0;
  element.setAttribute("data-glass-keeps-underlay", "");
  await settled();
  expect(reports.at(-1)).toEqual([]);
  expect(element.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(true);
  window.requestAnimationFrame = paint;
  // It leaves the composer: reported again, on the page's glass until the App answers.
  element.removeAttribute("data-glass-keeps-underlay");
  await frames();
  expect(reports.at(-1)).toHaveLength(1);
  expect(element.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(true);
  while (answers.length > 0) answers.shift()!();
  await settled();
  expect(element.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(false);
  expect(element.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
});

test("a cover surface with nothing under it to blur is never reported: one glass, the page's", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()), {
    candidates: () => [],
  });
  const menu = surface(doc, "menu");
  menu.setAttribute("data-host-glass-cover", "");
  await frames();
  await settled();
  await frames();
  expect(menu.hasAttribute("data-glass-over")).toBe(false);
  expect(reports.every((report) => report.length === 0)).toBe(true);
  expect(menu.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(true);
});

// TOOLTIP REFRESH (experiments.hoverLook; Leo, ask-1ca2396492: "the double glassed thing on certain menus"):
// a restyled tooltip paints its own glass, so the App never draws under it, not at mount and not on any
// later frame, and turning the look on while a tooltip is open takes the App's glass away from it.
test("a restyled tooltip is never reported, and turning the look on withdraws an open one", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => {
    reports.push(surfaces);
    return Promise.resolve();
  });
  const tip = surface(doc);
  tip.classList.add("ui-tooltip");
  await frames();
  expect(reports.at(-1)?.map((s) => s.id)).toEqual(["g1"]);
  doc.documentElement.setAttribute("data-hover-look", "crisp");
  await frames();
  expect(reports.at(-1)).toEqual([]);
  expect(tip.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
  const late = surface(doc);
  late.classList.add("ui-tooltip");
  await frames();
  expect(reports.at(-1)).toEqual([]);
  expect(late.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("0");
});

// Leo, 2026-11-22 (ask-a7634d63c7): "our shitty multi layer glass + web view. we need to properly do
// that once and for all." The App draws one native glass per reported box, all under the page, so two
// reported boxes that overlap were two native glasses on top of each other: a hover card, a menu or a
// tooltip over Session Info, a tooltip over a menu. The detector, for every surface at once: no two
// boxes of one report overlap; the lower surface keeps the App's glass and the one over it keeps the
// page's own, from its first frame.
const overlapping = (report: HostGlassSurface[]) =>
  report.flatMap((a, i) =>
    report
      .slice(i + 1)
      .filter(
        (b) =>
          Math.min(a.right, b.right) - Math.max(a.left, b.left) > 1 &&
          Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top) > 1,
      )
      .map((b) => [a.id, b.id]),
  );

test("no report ever has two overlapping boxes: a surface over another's App glass keeps the page's", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()));
  const info = surface(doc);
  place(info, 300, 20, 600, 400);
  await frames();
  await settled();
  expect(reports.at(-1)?.map((entry) => entry.id)).toEqual(["g1"]);
  // A hover card opens over Session Info: on the page's own glass in its first frames, never reported.
  const card = surface(doc);
  place(card, 250, 100, 450, 220);
  await frames(2);
  expect(card.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(true);
  expect(reports.at(-1)?.map((entry) => entry.id)).toEqual(["g1"]);
  // And a tooltip over that card: the card has no App glass, Session Info under it does.
  const tip = surface(doc, "chip");
  place(tip, 320, 150, 400, 170);
  await frames();
  await settled();
  await frames();
  expect(reports.flatMap(overlapping)).toEqual([]);
  expect(reports.at(-1)?.map((entry) => entry.id)).toEqual(["g1"]);
  expect(info.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(false);
  expect(card.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(true);
  expect(tip.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(true);
  expect(card.getAttribute(HOST_GLASS_DRAWN_ATTRIBUTE)).toBe("1");
  // Session Info goes: the card takes the App's glass, holding the page's until the App answers.
  info.remove();
  await frames();
  await settled();
  expect(reports.flatMap(overlapping)).toEqual([]);
  expect(reports.at(-1)?.map((entry) => entry.id)).toEqual(["g2"]);
  expect(card.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(false);
  expect(tip.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(true);
});

test("surfaces that only meet along an edge each keep the App's glass (a submenu beside its menu)", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()));
  const menu = surface(doc, "menu");
  place(menu, 40, 60, 240, 180);
  const submenu = surface(doc, "menu");
  place(submenu, 239.5, 80, 420, 200);
  await frames();
  await settled();
  expect(reports.at(-1)?.map((entry) => entry.id)).toEqual(["g1", "g2"]);
  expect(submenu.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(false);
});

test("a drawn surface that moves over another leaves the App's glass, and the lower one never changes", async () => {
  const doc = page();
  const reports: HostGlassSurface[][] = [];
  stop = reportHostGlass(doc, (surfaces) => (reports.push(surfaces), Promise.resolve()));
  const lower = surface(doc);
  const moving = surface(doc);
  await frames();
  await settled();
  expect(reports.at(-1)).toHaveLength(2);
  place(moving, 100, 100, 300, 220);
  dom!.window.dispatchEvent(new dom!.window.Event("resize"));
  await frames();
  await settled();
  expect(reports.at(-1)?.map((entry) => entry.id)).toEqual(["g1"]);
  expect(moving.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(true);
  expect(lower.hasAttribute(HOST_GLASS_OWN_ATTRIBUTE)).toBe(false);
  expect(reports.flatMap(overlapping)).toEqual([]);
});

test("paint order: a holder is under what it holds, the hit test names the upper one, else the later one", () => {
  const doc = page();
  const box = { left: 0, top: 0, right: 100, bottom: 100 };
  const holder = surface(doc);
  const inner = doc.createElement("div");
  inner.setAttribute("data-host-glass", "menu");
  holder.append(inner);
  expect([
    ...stackedHostGlass([
      { element: inner, box },
      { element: holder, box },
    ]),
  ]).toEqual([inner]);
  const early = surface(doc);
  const late = surface(doc);
  expect([
    ...stackedHostGlass([
      { element: late, box },
      { element: early, box },
    ]),
  ]).toEqual([late]);
  // The earlier one is drawn over the later one (a z-index): the page's hit test says so.
  (doc as unknown as { elementsFromPoint: unknown }).elementsFromPoint = () => [early, late];
  expect([
    ...stackedHostGlass([
      { element: late, box },
      { element: early, box },
    ]),
  ]).toEqual([early]);
  // A surface over one that itself keeps the page's glass takes the App's.
  (doc as unknown as { elementsFromPoint: unknown }).elementsFromPoint = undefined;
  const top = surface(doc);
  const stacked = stackedHostGlass(
    [early, late, top].map((element, i) => ({
      element,
      box: { left: 0, top: i * 60, right: 100, bottom: i * 60 + 100 },
    })),
  );
  expect([...stacked]).toEqual([late]);
});
