// l10n-allow-file: test fixtures.
// Fast mode per harness: every composer's model picker owns one compact toggle row. The row is
// checked for every tier past off, and turning it back on restores the previously selected tier.
// The composer never draws a separate bolt button; while Fast mode is on the model button draws a
// bolt right beside the model's name (Leo 2026-10-23: "even on, I think Claude mode, you just want
// the lightning bolt to be right beside the model"), and the menu keeps the toggle for Claude, Codex
// and other harnesses alike.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { ComponentType } from "react";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "HTMLInputElement",
  "Element",
  "Node",
  "Text",
  "Range",
  "Selection",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "InputEvent",
  "customElements",
  "MutationObserver",
  "CSSStyleSheet",
  "DocumentFragment",
  "SVGElement",
  "HTMLTemplateElement",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "PointerEvent",
  "FocusEvent",
  "ResizeObserver",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const w = dom.window as unknown as Record<string, unknown>;
  Object.assign(scope, Object.fromEntries(keys.map((key) => [key, w[key]])), {
    IS_REACT_ACT_ENVIRONMENT: true,
    PointerEvent: w.PointerEvent ?? w.MouseEvent,
    ResizeObserver:
      w.ResizeObserver ??
      class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  for (const popup of dom.window.document.querySelectorAll(".acpmux-cols, .acpmux-quick-menu")) popup.remove();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

type Option = { value: string; name?: string };
type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;

function snapshot(
  speed: { options: Option[]; current: string } | undefined,
  run: { harness: string; model: string; catalog?: Snapshot["catalog"] } = { harness: "codex", model: "gpt-6-astra" },
): Snapshot {
  const catalog = run.catalog ?? [
    {
      id: run.harness,
      name: run.harness === "codex" ? "Codex" : "Claude Code",
      models: [
        {
          id: run.model,
          name: run.harness === "codex" ? "GPT-6 Astra" : "Claude Opus 5.5",
          fast: true,
          ...(run.harness === "codex" ? { inlineFast: true } : {}),
        },
      ],
    },
  ];
  return {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
    summary: {
      sessionId: "s1",
      harness: run.harness,
      model: run.model,
      turnCount: 1,
      configOptions: [
        {
          id: "reasoning_effort",
          name: "Reasoning",
          category: "thought_level",
          currentValue: "medium",
          options: ["low", "medium", "high"].map((value) => ({ value })),
        },
        ...(speed
          ? [
              {
                id: "fast-mode",
                name: "Fast mode",
                category: "model_config",
                currentValue: speed.current,
                options: speed.options,
              },
            ]
          : []),
      ],
    },
  } as unknown as Snapshot;
}

const sent: string[] = [];
let client: import("@tanstack/react-query").QueryClient;
let Chips: ComponentType<{ snapshot: Snapshot }> | undefined;
let renderOptions: { catalog?: boolean } = {};

/// The composer with the real chips. `catalog`: the chips read the joined model catalog, as the app's
/// do, so a model's catalog row decides whether it offers fast mode.
async function render(shot: Snapshot, options: { catalog?: boolean } = {}) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { Composer } = await import("../src/agent-session/acpmux/Composer");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  client ??= new QueryClient();
  renderOptions = options;
  Chips ??= ({ snapshot: chipSnapshot }: { snapshot: Snapshot }) => {
    const picker = usePickerCatalog(chipSnapshot.catalog, chipSnapshot.summary, []);
    return (
      <ComposerPickers
        snapshot={chipSnapshot}
        {...(renderOptions.catalog ? { pickerCatalog: picker.catalog } : {})}
        onModel={(model) => sent.push(`model=${model}`)}
        onMode={() => undefined}
        onEffort={(configId, value) => sent.push(`${configId}=${value}`)}
        onHarness={() => undefined}
        showPlan={false}
      />
    );
  };
  root ??= createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={client}>
        <Composer
          snapshot={shot}
          chips={Chips!}
          onSend={() => undefined}
          onStop={() => undefined}
          accessory={<button type="button" className="acpmux-mic" aria-label="Dictation" />}
        />
      </QueryClientProvider>,
    );
  });
}

const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const chip = () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!;
const chipBolt = () => chip().querySelector(".acpmux-model-name ~ .acpmux-model-bolt");
// Every chat's model button opens the one shared columns picker (cmux#55750); Fast is the switch at
// the foot of its Reasoning column.
const menu = () => dom.window.document.querySelector<HTMLElement>(".acpmux-cols");
const fastRow = () => menu()?.querySelector<HTMLElement>('.acpmux-cols-tune-foot [role="switch"]') ?? null;
/// The Reasoning column's rows in order: its levels, then Fast.
const rows = () =>
  [
    ...(menu()?.querySelectorAll<HTMLElement>('.acpmux-cols-tune [role="radio"], .acpmux-cols-tune [role="switch"]') ??
      []),
  ].map((item) => item.querySelector(".acpmux-cols-name")?.textContent?.trim());
async function open() {
  if (!menu()) await act(async () => chip().click());
  await settle();
}
async function toggleFast() {
  await act(async () => fastRow()!.click());
  await settle();
}

const twoState: Option[] = [
  { value: "off", name: "Off" },
  { value: "on", name: "On" },
];
const threeTier: Option[] = [{ value: "standard" }, { value: "fast" }, { value: "ultrafast" }];

const claude = { harness: "claude", model: "claude-opus-5-5" };
const codex = { harness: "codex", model: "gpt-6-astra" };
for (const family of ["astra", "sol"])
  for (const current of ["off", "on"])
    test(`Codex 6.2 ${family}: old CLI list keeps the model when Fast starts ${current}`, async () => {
      sent.length = 0;
      const run = {
        harness: "codex",
        model: `gpt-6.2-${family}`,
        catalog: [{ id: "codex", name: "Codex", models: [{ id: "gpt-6-sol", name: "GPT-6 Sol" }] }],
      };
      await render(snapshot({ options: twoState, current }, run), { catalog: true });
      expect(chip().textContent).toContain("6.2");
      expect(Boolean(chipBolt())).toBe(current === "on");
      await open();
      expect(fastRow()!.getAttribute("aria-checked")).toBe(String(current === "on"));
      await toggleFast();
      expect(sent).toEqual([`fast-mode=${current === "on" ? "off" : "on"}`]);
      expect(chip().textContent).toContain("6.2");
    });

test("Claude: no bolt button; a bolt beside the model while Fast is on; the menu toggles it", async () => {
  sent.length = 0;
  await render(snapshot({ options: twoState, current: "off" }, claude));
  expect(host.querySelector(".acpmux-fast")).toBeNull();
  expect(chipBolt()).toBeNull();
  expect(host.querySelector(".acpmux-composer-inner .acpmux-composer-actions .acpmux-mic")).not.toBeNull();
  await open();
  // Fast closes the Reasoning column, under the levels.
  expect(rows().at(-1)).toBe("Fast");
  expect(fastRow()!.getAttribute("aria-checked")).toBe("false");
  await toggleFast();
  expect(sent).toEqual(["fast-mode=on"]);

  await render(snapshot({ options: twoState, current: "on" }, claude));
  expect(chipBolt()).not.toBeNull();
  expect(host.querySelector(".acpmux-fast")).toBeNull();
  await open();
  expect(fastRow()!.getAttribute("aria-checked")).toBe("true");
  await toggleFast();
  expect(sent).toEqual(["fast-mode=on", "fast-mode=off"]);
});

test("Codex: the same picker row, and the same bolt beside the model while Fast is on", async () => {
  sent.length = 0;
  await render(snapshot({ options: twoState, current: "off" }, codex));
  expect(host.querySelector(".acpmux-fast")).toBeNull();
  expect(chipBolt()).toBeNull();
  await open();
  expect(fastRow()!.getAttribute("aria-checked")).toBe("false");
  await toggleFast();
  expect(sent).toEqual(["fast-mode=on"]);

  await render(snapshot({ options: twoState, current: "on" }, codex));
  expect(chipBolt()).not.toBeNull();
  expect(host.querySelector(".acpmux-fast")).toBeNull();
  await open();
  expect(fastRow()!.getAttribute("aria-checked")).toBe("true");
  await toggleFast();
  expect(sent).toEqual(["fast-mode=on", "fast-mode=off"]);
});

test("a tiered Fast option restores its tier when toggled off and on in one chat", async () => {
  sent.length = 0;
  await render(snapshot({ options: threeTier, current: "ultrafast" }, codex));
  await open();
  expect(fastRow()!.getAttribute("aria-checked")).toBe("true");
  await toggleFast();
  expect(sent).toEqual(["fast-mode=standard"]);
  await render(snapshot({ options: threeTier, current: "standard" }, codex));
  await open();
  expect(fastRow()!.getAttribute("aria-checked")).toBe("false");
  await toggleFast();
  expect(sent).toEqual(["fast-mode=standard", "fast-mode=ultrafast"]);
});

test("a mounted composer does not carry a remembered Fast tier into another chat", async () => {
  sent.length = 0;
  const a = snapshot({ options: threeTier, current: "ultrafast" }, codex);
  a.summary!.sessionId = "chat-a";
  await render(a);
  await open();
  expect(fastRow()!.getAttribute("aria-checked")).toBe("true");
  const mountedChip = chip();

  const b = snapshot({ options: threeTier, current: "standard" }, codex);
  b.summary!.sessionId = "chat-b";
  await render(b);
  expect(chip()).toBe(mountedChip);
  await open();
  expect(fastRow()!.getAttribute("aria-checked")).toBe("false");
  await toggleFast();
  expect(sent).toEqual(["fast-mode=fast"]);
});

// #20946 brought a separate effort chip back beside the model button; #22800 took it out again.
for (const [name, run] of [
  ["Claude", claude],
  ["Codex", codex],
] as const)
  test(`${name}: the effort chip after the model names the level; no other control does`, async () => {
    await render(snapshot({ options: twoState, current: "off" }, run));
    // Effort is its own chip after the model (Aziz, 2026-12-15: match the iPhone composer's model and
    // effort pickers); the model chip names no level and no Fast word.
    const effort = host.querySelector<HTMLElement>(".acpmux-effort .acpmux-picker-button");
    expect(effort).not.toBeNull();
    const named = [...host.querySelectorAll<HTMLElement>("button, [role=button]")].filter((button) =>
      /medium|reasoning/i.test(`${button.textContent} ${button.getAttribute("aria-label") ?? ""}`),
    );
    // Identity, not a deep compare: a JSDOM element's graph is circular.
    expect(named.length).toBe(1);
    expect(named[0] === effort).toBe(true);
    expect(effort!.textContent).toContain("Medium");
    expect(chip().textContent).not.toContain("Medium");
  });

test("a model with no speed option shows no Fast mode row and no bolt", async () => {
  await render(snapshot(undefined, claude));
  expect(host.querySelector(".acpmux-fast")).toBeNull();
  expect(host.querySelector(".acpmux-composer-actions .acpmux-mic")).not.toBeNull();
  await open();
  expect(menu()).not.toBeNull();
  expect(fastRow()).toBeNull();
});

test("a model whose catalog row has no fast mode shows the row only while fast mode is still on", async () => {
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  const claude = BUNDLED_MODEL_CATALOG.harnesses.find((harness) => harness.id === "claude")!;
  const slow = claude.models.find((model) => !model.fast && (model.efforts?.length ?? 0) > 0)!;
  const run = {
    harness: "claude",
    model: slow.id,
    catalog: [
      { id: "claude", name: claude.name, models: claude.models.map((model) => ({ id: model.id, name: model.name })) },
    ] as Snapshot["catalog"],
  };
  sent.length = 0;
  await render(snapshot({ options: twoState, current: "off" }, run), { catalog: true });
  await open();
  expect(menu()).not.toBeNull();
  expect(fastRow()).toBeNull();
  await render(snapshot({ options: twoState, current: "on" }, run), { catalog: true });
  await open();
  expect(fastRow()!.getAttribute("aria-checked")).toBe("true");
  await toggleFast();
  expect(sent).toEqual(["fast-mode=off"]);
});
