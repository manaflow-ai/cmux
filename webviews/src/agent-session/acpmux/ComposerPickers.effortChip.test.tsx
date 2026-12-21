// The composer's model and effort pickers match the iPhone's inline composer (Aziz, 2026-12-15: "we
// should make the acpmux gui in-tab composer match what we have here in terms of the model picker and
// effort picker"): the model chip is its mark and the model's name with no chevron; effort is its own
// chip right after it, the level alone with no chevron, opening the model's levels with Default on the
// model's own; a model with no levels (Haiku) draws no effort chip. The real composer pickers, in JSDOM.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxSnapshot } from "./model";
import { importWithDom } from "../../../test/support/importWithDom";
import { settleReact } from "../../../test/support/domTeardown";
const { ComposerPickers } = await importWithDom(() => import("./ComposerPickers"));
const { resetStartModesForTests } = await importWithDom(() => import("./startMode"));
const { emptySnapshot } = await importWithDom(() => import("./snapshotCache"));
const { forgetChatChipsCacheForTests } = await importWithDom(() => import("./chatChipMemory"));
const { fitForms, ROW_STEP_COUNT, COMPOSER_FIT_STEPS } = await importWithDom(() => import("./composerRowFit"));
const { translate } = await importWithDom(() => import("./i18n"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "localStorage",
  "IS_REACT_ACT_ENVIRONMENT",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "getComputedStyle",
  "MutationObserver",
  "ResizeObserver",
] as const;

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  resetStartModesForTests();
  forgetChatChipsCacheForTests();
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  resetStartModesForTests();
});

const FOLDER = "/Users/test/project";
const OPUS = "claude-opus-5-5";
const HAIKU = "claude-haiku-4-5";
/// The down-chevron's path (ComposerPickers.tsx ChevronIcon).
const CHEVRON = 'path[d="M4.6 6.3 8 9.6l3.4-3.3"]';

function snapshot(model: string, effort?: string): AcpmuxSnapshot {
  return {
    ...emptySnapshot(),
    origin: "local",
    sessionId: "chat",
    catalog: [
      {
        id: "claude",
        name: "Claude Code",
        family: "claude",
        models: [
          { id: OPUS, name: "Opus 5.5", efforts: ["low", "medium", "high", "xhigh", "max"], defaultEffort: "high" },
          { id: HAIKU, name: "Haiku 4.5", efforts: [] },
        ],
      },
    ],
    summary: {
      sessionId: "chat",
      harness: "claude",
      family: "claude",
      model,
      cwd: FOLDER,
      turnCount: 1,
      configOptions: effort
        ? [
            {
              id: "effort",
              name: "Effort",
              category: "thought_level",
              currentValue: effort,
              options: ["low", "medium", "high", "xhigh", "max"].map((value) => ({ value })),
            },
          ]
        : [],
    },
  } as unknown as AcpmuxSnapshot;
}

async function render(snap: AcpmuxSnapshot, onEffort: (id: string, value: string) => void = () => undefined) {
  const container = installDom();
  root = createRoot(container);
  await act(async () =>
    root!.render(
      <ComposerPickers
        snapshot={snap}
        harnessesListed
        onModel={() => undefined}
        onMode={() => undefined}
        onEffort={onEffort}
        showPlan
      />,
    ),
  );
  return container;
}

test("the model chip names the model alone, with no chevron and no effort", async () => {
  const container = await render(snapshot(OPUS, "medium"));
  const model = container.querySelector<HTMLElement>(".acpmux-model .acpmux-picker-button")!;
  expect(model).not.toBeNull();
  expect(model.querySelector(".acpmux-model-name")?.textContent?.trim()).toBe("Opus 5.5");
  expect(model.querySelector(".acpmux-model-detail")).toBeNull();
  expect(model.querySelector(CHEVRON)).toBeNull();
  expect(model.textContent).not.toContain("Medium");
});

test("effort is its own chip right after the model, naming the level with no chevron", async () => {
  const container = await render(snapshot(OPUS, "xhigh"));
  const model = container.querySelector<HTMLElement>(".acpmux-chips > .acpmux-model")!;
  const effort = model.nextElementSibling as HTMLElement | null;
  expect(effort?.classList.contains("acpmux-effort")).toBe(true);
  const button = effort!.querySelector<HTMLElement>(".acpmux-picker-button")!;
  expect(button.textContent?.trim()).toBe(translate("effort.level.xhigh"));
  expect(button.querySelector(CHEVRON)).toBeNull();
  expect(button.getAttribute("aria-haspopup")).toBe("menu");
  // Its narrow form is drawn, not written, and it never leaves the chip empty (composerRowFit.ts).
  const short = button.querySelector('[data-fit-part="effort"][data-fit-forms~="short"]');
  expect(short?.getAttribute("data-fit-forms")).toBe("short hidden");
});

test("the effort chip opens the model's levels and picks one", async () => {
  const picks: [string, string][] = [];
  const container = await render(snapshot(OPUS, "medium"), (id, value) => picks.push([id, value]));
  const button = container.querySelector<HTMLButtonElement>(".acpmux-effort .acpmux-picker-button")!;
  await act(async () => button.click());
  await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  const rows = [...document.querySelectorAll<HTMLElement>(".acpmux-effort-menu [role='menuitemradio']")];
  expect(rows.map((row) => row.querySelector(".acpmux-menu-label")?.textContent)).toEqual(
    [
      translate("effort.level.low"),
      translate("effort.level.medium"),
      translate("effort.level.high"),
      translate("effort.level.xhigh"),
      translate("effort.level.max"),
    ],
  );
  const checked = rows.find((row) => row.getAttribute("aria-checked") === "true");
  expect(checked?.querySelector(".acpmux-menu-label")?.textContent).toBe(translate("effort.level.medium"));
  // At most one row is marked Default: the model's own level (EffortPicker.test.tsx pins which).
  expect(rows.filter((row) => row.querySelector(".acpmux-effort-hint")).length).toBeLessThanOrEqual(1);
  await act(async () => rows[2]!.click());
  expect(picks).toEqual([["effort", "high"]]);
});

test("a model with no levels (Haiku) draws no effort chip", async () => {
  const container = await render(snapshot(HAIKU));
  expect(container.querySelector(".acpmux-model .acpmux-model-name")?.textContent?.trim()).toBe("Haiku 4.5");
  expect(container.querySelector(".acpmux-effort")).toBeNull();
  expect(container.querySelector(".acpmux-model-detail")).toBeNull();
});

test("a narrow row shortens the effort chip whole and never empties it", async () => {
  const container = await render(snapshot(OPUS, "medium"));
  const parts = [...container.querySelectorAll<HTMLElement>(".acpmux-effort [data-fit-part='effort']")];
  expect(parts.length).toBe(2);
  const shown = (form: string) =>
    parts.filter((part) => (part.getAttribute("data-fit-forms") ?? "").split(/\s+/).includes(form));
  // Wide: the level's name; at the effort step: its short name; at every narrower step and the row's
  // measured last ones, still the short name, so the chip is never a bare box.
  expect(shown(fitForms(800).effort).map((part) => part.textContent)).toEqual([translate("effort.level.medium")]);
  expect(fitForms(COMPOSER_FIT_STEPS.effortShort).effort).toBe("short");
  for (let step = 0; step <= ROW_STEP_COUNT; step++) {
    const form = fitForms(COMPOSER_FIT_STEPS.barTight, step).effort;
    expect({ step, parts: shown(form).length }).toEqual({ step, parts: 1 });
  }
  expect(shown("short")[0]!.getAttribute("data-label")).toBe(translate("effort.short.medium"));
});
