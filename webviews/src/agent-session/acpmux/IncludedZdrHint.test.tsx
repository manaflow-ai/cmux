// The zero data retention hint over a Cloud chat's composer (IncludedZdrHint.tsx, includedZdrHintModel.ts). Austin,
// 2026-12-05: a message that tells people they are in zero data retention and can opt out of it for more usage.
// It shows only to a person in zero data retention on the plan's included model who is offered shared-data mode;
// the multiplier is the backend's; See how opens the consent sheet; the X closes it for the install.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { providerMarkId } from "../shared/harnessIcons";
import { IncludedZdrHint } from "./IncludedZdrHint";
import { includedZdrHint, includedZdrHintTimes, useIncludedZdrHintClosed } from "./includedZdrHintModel";
import type { InferenceTiers } from "./inferenceConsent";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = ["window", "document", "navigator", "Node", "HTMLElement", "Element", "localStorage"];

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [...KEYS, "IS_REACT_ACT_ENVIRONMENT"]) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  // Motion off: the X answers at once, with no fold to wait for.
  dom.window.document.documentElement.dataset.cmuxMotion = "off";
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  includedZdrHint.reset();
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

type Retention = NonNullable<InferenceTiers["retention"]>;
const tiers = (over: Partial<InferenceTiers> = {}, retention: Partial<Retention> = {}): InferenceTiers =>
  ({
    state: "included",
    tier: "zdr",
    offer: [
      {
        id: "included:one",
        agent: "claude",
        model: "included-1",
        name: "Included 1",
        provider: "P",
        tier: "zdr",
        rank: 0,
      },
      {
        id: "included:two",
        agent: "claude",
        model: "included-2",
        name: "Included 2",
        provider: "P",
        tier: "zdr",
        rank: 1,
      },
    ],
    retention: {
      available: true,
      active: false,
      providers: ["P"],
      models: [{ id: "included-1", name: "Included 1" }],
      retained_multiplier: 3,
      team_required: false,
      team_enabled: false,
      can_manage_team: false,
      ...retention,
    },
    ...over,
  }) as InferenceTiers;
const shown = { cloud: true, tiers: tiers(), model: "claude/included-1", dismissed: false };

test("the hint shows on a Cloud chat on the included model in zero data retention, with the backend's multiplier", () => {
  expect(includedZdrHintTimes(shown)).toBe(3);
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({}, { retained_multiplier: 5 }) })).toBe(5);
  // Any model the plan includes, not only the first one listed.
  expect(includedZdrHintTimes({ ...shown, model: "claude/included-2" })).toBe(3);
});

test("the hint never shows on a local chat, another model, shared-data mode, or once closed", () => {
  expect(includedZdrHintTimes({ ...shown, cloud: false })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, dismissed: true })).toBeUndefined();
  // The answer is not known yet, or the plan includes nothing.
  expect(includedZdrHintTimes({ ...shown, tiers: undefined })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({ state: "unavailable" }) })).toBeUndefined();
  // Already in shared-data mode: the tier says so, and so does the agreement.
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({ tier: "retained" }) })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({}, { active: true }) })).toBeUndefined();
  // Shared-data mode is not offered, or only an admin may turn it on.
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({}, { available: false }) })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({}, { team_required: true }) })).toBeUndefined();
  // No multiplier from the backend: the page writes no number of its own.
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({}, { retained_multiplier: null }) })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, tiers: tiers({}, { retained_multiplier: 1 }) })).toBeUndefined();
  // A model of the person's own login, another agent's, or none known.
  expect(includedZdrHintTimes({ ...shown, model: "claude/claude-opus-5-5" })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, model: "codex/included-1" })).toBeUndefined();
  expect(includedZdrHintTimes({ ...shown, model: undefined })).toBeUndefined();
});

test("the row says the multiplier, See how asks, and the X closes it", async () => {
  const container = installDom();
  let asked = 0;
  let closed = 0;
  root = createRoot(container);
  await act(async () => root!.render(<IncludedZdrHint times={3} onSeeHow={() => asked++} onClose={() => closed++} />));
  expect(container.querySelector('[data-testid="included-zdr-hint-body"]')!.textContent).toBe(
    "Zero data retention is on. Turn it off for 3× more included usage.",
  );
  const seeHow = container.querySelector<HTMLButtonElement>('[data-testid="included-zdr-hint-see-how"]')!;
  expect(seeHow.textContent).toBe("See how");
  await act(async () => seeHow.click());
  expect(asked).toBe(1);
  // See how leaves the row: only agreeing or the X takes it away.
  expect(closed).toBe(0);
  const close = container.querySelector<HTMLButtonElement>('[data-testid="included-zdr-hint-close"]')!;
  expect(close.getAttribute("aria-label")).toBe("Don’t show again");
  await act(async () => close.click());
  expect(closed).toBe(1);
});

test("See how and the X keep the hint's own look on ui/Button: its classes alone, native buttons", async () => {
  const container = installDom();
  let asked = 0;
  let closed = 0;
  root = createRoot(container);
  await act(async () => root!.render(<IncludedZdrHint times={3} onSeeHow={() => asked++} onClose={() => closed++} />));
  const seeHow = container.querySelector<HTMLButtonElement>('[data-testid="included-zdr-hint-see-how"]')!;
  const close = container.querySelector<HTMLButtonElement>('[data-testid="included-zdr-hint-close"]')!;
  // The hint's classes alone (cloudChatHint.css), never ui/Button's classes or data attributes.
  for (const [button, className] of [
    [seeHow, "acpmux-cloud-hint-use"],
    [close, "acpmux-cloud-hint-close"],
  ] as const) {
    expect(button.tagName).toBe("BUTTON");
    expect(button.type).toBe("button");
    expect(button.className).toBe(className);
    for (const look of ["data-variant", "data-size", "data-icon", "data-danger"])
      expect(button.hasAttribute(look), `${className} ${look}`).toBe(false);
    expect(button.disabled).toBe(false);
  }
  // The X is named and hinted as before; its glyph is the same drawing.
  expect(close.getAttribute("aria-label")).toBe("Don’t show again");
  expect(close.getAttribute("data-tooltip")).toBe("Don’t show again");
  expect(close.querySelector("svg path")?.getAttribute("d")).toBe("M4 4l8 8M12 4l-8 8");
  await act(async () => seeHow.click());
  await act(async () => close.click());
  expect([asked, closed]).toEqual([1, 1]);
});

test("the X closes the hint for the install: a later page reads it closed", async () => {
  const container = installDom();
  function Row() {
    const dismissed = useIncludedZdrHintClosed();
    const times = includedZdrHintTimes({ ...shown, dismissed });
    return times === undefined ? null : (
      <IncludedZdrHint times={times} onSeeHow={() => undefined} onClose={includedZdrHint.close} />
    );
  }
  root = createRoot(container);
  await act(async () => root!.render(<Row />));
  expect(container.textContent).toContain("3× more included usage");
  await act(async () => container.querySelector<HTMLButtonElement>('[data-testid="included-zdr-hint-close"]')!.click());
  expect(container.textContent).toBe("");
  expect(dom!.window.localStorage.getItem("cmux.cloudIncluded.zdrHint.closed")).toBe("1");
  // A new mount (a later page of the same install) starts closed.
  await act(async () => root!.unmount());
  root = createRoot(container);
  await act(async () => root!.render(<Row />));
  expect(container.textContent).toBe("");
});

test("the row leads with the included provider's mark, and with the cloud glyph when it knows none", async () => {
  const container = installDom();
  root = createRoot(container);
  const icon = () => container.querySelector(".acpmux-cloud-hint-icon")!;
  await act(async () =>
    root!.render(<IncludedZdrHint times={3} mark={providerMarkId("cmux")} onSeeHow={() => {}} onClose={() => {}} />),
  );
  const marked = icon().innerHTML;
  expect(icon().querySelector("svg")).not.toBeNull();
  await act(async () => root!.render(<IncludedZdrHint times={3} onSeeHow={() => {}} onClose={() => {}} />));
  const cloud = icon().innerHTML;
  expect(icon().querySelector("svg")).not.toBeNull();
  expect(cloud).not.toBe(marked);
  // A provider no brand draws: the cloud glyph, never a blank box or a monogram.
  await act(async () =>
    root!.render(
      <IncludedZdrHint times={3} mark={providerMarkId("nobody-knows")} onSeeHow={() => {}} onClose={() => {}} />,
    ),
  );
  expect(icon().innerHTML).toBe(cloud);
});

test("a narrow pane's short form is in the row, and the whole sentence is its tooltip", async () => {
  const container = installDom();
  root = createRoot(container);
  await act(async () => root!.render(<IncludedZdrHint times={3} onSeeHow={() => {}} onClose={() => {}} />));
  expect(container.querySelector('[data-testid="included-zdr-hint-short"]')!.textContent).toBe(
    "ZDR on · 3× more usage without it",
  );
  expect(container.querySelector(".acpmux-cloud-hint-text")!.getAttribute("title")).toBe(
    "Zero data retention is on. Turn it off for 3× more included usage.",
  );
  // One line at every width (cloudChatHint.css): the strip asks for the one-line fit, and in a chat pane it
  // takes the composer's column, never a width of its own.
  expect(container.querySelector(".acpmux-cloud-hint")!.getAttribute("data-fit")).toBe("line");
  const css = readFileSync(new URL("./cloudChatHint.css", import.meta.url), "utf8");
  expect(css).toContain('.acpmux-cloud-hint.cv-fit[data-fit="line"] .acpmux-cloud-hint-row {\n  flex-wrap: nowrap;');
  expect(css).toMatch(/\.acpmux-dock \.acpmux-cloud-hint-fold \{\s+margin: 0\s+calc\(var\(--cv-inset-end/);
  expect(css).toContain(".acpmux-dock .acpmux-cloud-hint {\n  max-width: none;");
  // The one-line rules come after the Cloud hint's narrow rule (the actions on their own line), which they undo.
  expect(css.indexOf('.cv-fit[data-fit="line"]')).toBeGreaterThan(css.indexOf("@container (max-width: 359.98px)"));
});
