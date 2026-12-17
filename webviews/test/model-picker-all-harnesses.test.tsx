import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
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
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    ShadowRoot: dom.window.ShadowRoot,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    CSSStyleSheet: dom.window.CSSStyleSheet,
    DocumentFragment: dom.window.DocumentFragment,
    SVGElement: dom.window.SVGElement,
    HTMLTemplateElement: dom.window.HTMLTemplateElement,
    localStorage: dom.window.localStorage,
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
  for (const popup of dom.window.document.querySelectorAll(".acpmux-quick-menu")) popup.remove();
});

afterAll(async () => {
  // A checkbox indicator's last update lands a task after the final test: let it run on this window.
  await settle();
  await teardownDom(saved, { window: dom.window, scope });
});

const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));

// Leo 2026-10-26: "show all harnesses, all models (pi, opencode, prime intellect, etc…)". The picker
// dropped every catalog harness this machine does not have, so Pi, OpenCode, Gemini and the rest
// never showed. Each now has its rail tab after the installed ones, its catalog models listed but
// not pickable, and an Install… row.
const claude = { id: "claude", name: "Claude Code", models: [{ id: "opus", name: "Opus 5.5" }], pickable: true };
const gemini = {
  id: "gemini",
  name: "Antigravity",
  models: [{ id: "gemini-3.1-pro-preview", name: "Gemini 3.1 Pro" }],
  pickable: false,
  notInstalled: true as const,
};
const pi = { id: "pi", name: "Pi", models: [], pickable: false, notInstalled: true as const };

describe("harnesses this machine does not have", () => {
  test("the picker's face stays on an installed harness", async () => {
    const { pickerFaceHarness } = await import("../src/agent-session/acpmux/modelPickerModel");
    expect(pickerFaceHarness([gemini, pi, claude])).toBe("claude");
    expect(pickerFaceHarness([gemini, pi])).toBeUndefined();
  });

  test("the composer keeps the harness login and flags a catalog harness that is not installed", async () => {
    const { composerPickerEntries } = await import("../src/agent-session/acpmux/composerPickerEntries");
    const harness = (id: string, installed: boolean) => ({
      id,
      name: id,
      brand: id,
      acpmuxHarness: installed ? id : null,
      installed,
      pickable: true,
      models: [],
    });
    const installed = {
      id: "claude",
      name: "Claude Code",
      kind: "claude-stdio",
      models: [],
      auth: { login: "claude login" },
    };
    const entries = composerPickerEntries({ catalog: [installed], summary: undefined } as never, {
      harnesses: [harness("claude", true), harness("pi", false)],
      provisional: false,
    });
    expect(entries[0]?.kind).toBe("claude-stdio");
    expect(entries.map((entry) => [entry.id, entry.pickable, entry.notInstalled])).toEqual([
      ["claude", true, undefined],
      ["pi", false, true],
    ]);
    expect(entries[0]?.auth?.login).toBe("claude login");
  });

  test("switchTargets keeps probe-failed launch profiles so Agent Chat matches New Tab", async () => {
    const { switchTargets } = await import("../src/agent-session/acpmux/cmuxCommands");
    const targets = switchTargets(
      [
        { id: "claude-sr2", name: "Claude Code (sr2 internal)" },
        { id: "claude-sr", name: "Claude Code (sr)", unavailable: "probe timed out", probeFailed: true },
        { id: "claude", name: "Claude Code" },
        { id: "broken", name: "Broken", unavailable: "missing binary" },
      ],
      "claude-sr2",
    );
    expect(targets.map((target) => target.id)).toEqual(["claude-sr", "claude"]);
  });

  test("a composer combo lands on the mounted picker without first opening its menu", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
    const { runModelCommand } = await import("../src/agent-session/acpmux/pickerOpeners");
    const picked: unknown[] = [];
    const model = { id: "gpt-6.2-astra", name: "Astra", efforts: ["high"], fast: true };
    root = createRoot(host);
    await act(async () =>
      root!.render(
        <ModelPicker
          catalog={[{ id: "codex", name: "Codex", models: [model], pickable: true }]}
          harness="codex"
          model="terra"
          label="Terra"
          efforts={[]}
          recents={[]}
          onLand={(id) => picked.push(id)}
          onCombo={(combo) => picked.push(combo)}
          onEffort={() => {}}
        />,
      ),
    );
    expect(runModelCommand("astra-6.2 fast high")).toBe(true);
    expect(picked).toEqual([{ harness: "codex", model: model.id, fast: true, effort: "high" }]);
    expect(typeof runModelCommand("astra-6.2 fast low")).toBe("string");
    expect(typeof runModelCommand("astra-6.2 high fas")).toBe("string");
    expect(picked).toHaveLength(1);
  });

  test("the full picker lists no model of a harness this Mac does not have, only its note and Install…", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
    const picked: string[] = [];
    let added = 0;
    root = createRoot(host);
    await act(async () =>
      root!.render(
        <ModelPicker
          catalog={[gemini, claude, pi]}
          harness="claude"
          model="opus"
          label="Opus 5.5"
          efforts={[]}
          recents={[]}
          onLand={(id) => picked.push(id)}
          onCombo={(combo) => picked.push(combo.model)}
          onHarness={(id) => picked.push(id)}
          onEffort={() => {}}
          onAddAgent={() => added++}
        />,
      ),
    );
    await act(async () => host.querySelector<HTMLButtonElement>(".acpmux-picker-button")!.click());
    await settle();
    const doc = dom.window.document;
    const geminiTab = [...doc.querySelectorAll<HTMLButtonElement>(".acpmux-mp-harness")].find(
      (tab) => tab.textContent?.trim() === "Antigravity",
    )!;
    expect(geminiTab).not.toBeUndefined();
    await act(async () => geminiTab.click());
    await settle();
    // Lucas 2026-11-25: "never show models unless the user has it installed"; the note names it.
    const models = doc.querySelector(".acpmux-mp-models")!;
    expect(models.querySelectorAll('[role="option"]').length).toBe(0);
    expect(models.textContent).toContain("Antigravity not installed");
    expect(picked).toEqual([]);
    const install = [...doc.querySelectorAll<HTMLButtonElement>(".acpmux-mp-models button")].find(
      (item) => item.textContent?.trim() === "Install…",
    )!;
    expect(install).not.toBeUndefined();
    await act(async () => install.click());
    expect(added).toBe(1);
  });

  test("the full picker installs the selected empty harness without an Add Agent callback", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
    const requests: unknown[] = [];
    root = createRoot(host);
    await act(async () =>
      root!.render(
        <ModelPicker
          catalog={[claude, pi]}
          harness="claude"
          model="opus"
          label="Opus 5.5"
          efforts={[]}
          recents={[]}
          onLand={() => {}}
          onCombo={() => {}}
          onHarness={() => {}}
          onEffort={() => {}}
          onSetUpPick={(request) => requests.push(request)}
        />,
      ),
    );
    await act(async () => host.querySelector<HTMLButtonElement>(".acpmux-picker-button")!.click());
    await settle();
    const doc = dom.window.document;
    const tab = [...doc.querySelectorAll<HTMLButtonElement>(".acpmux-mp-harness")].find(
      (item) => item.textContent?.trim() === "Pi",
    )!;
    await act(async () => tab.click());
    await settle();
    const install = doc.querySelector<HTMLButtonElement>(".acpmux-mp-models .acpmux-mp-login")!;
    expect(install.textContent).toContain("Install");
    await act(async () => install.click());
    expect(requests).toEqual([{ harness: "pi", name: "Pi", model: "", notInstalled: true }]);
  });

  test("the compact menu lists no model of theirs, only the named note and an Install… row", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
    const picked: string[] = [];
    let added = 0;
    root = createRoot(host);
    await act(async () =>
      root!.render(
        <ModelPicker
          catalog={[gemini, claude, pi]}
          harness="claude"
          model="opus"
          label="Opus 5.5"
          efforts={[]}
          recents={[]}
          onLand={(id) => picked.push(id)}
          onCombo={(combo) => picked.push(combo.model)}
          onHarness={(id) => picked.push(id)}
          onEffort={() => {}}
          onAddAgent={() => added++}
          quick={{}}
        />,
      ),
    );
    await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
    await settle();
    const doc = dom.window.document;
    const tabs = [...doc.querySelectorAll<HTMLElement>(".acpmux-cols-tab")].map((tab) => tab.title);
    // Starred always first, installed next, then the rest in catalog order.
    expect(tabs).toEqual([
      "Starred",
      "Claude Code",
      "Antigravity · Not installed",
      "Pi · Not installed",
      "Add harness…",
    ]);
    const geminiTab = doc.querySelector<HTMLElement>('.acpmux-cols-tab[role="tab"][aria-label="Antigravity"]')!;
    await act(async () => geminiTab.click());
    await settle();
    expect(geminiTab.getAttribute("aria-selected")).toBe("true");
    const menu = doc.querySelector('.acpmux-cols [role="listbox"]')!;
    // No model of a harness this Mac does not have: only its named note and Install….
    expect(menu.querySelectorAll('[role="option"]').length).toBe(0);
    expect(menu.querySelector(".acpmux-cols-note")?.textContent).toBe("Antigravity not installed");
    expect(picked).toEqual([]);
    const install = [...menu.querySelectorAll<HTMLElement>('[role="button"]')].find(
      (item) => item.textContent === "Install…",
    )!;
    await act(async () => install.click());
    expect(added).toBe(1);
  });
});

// Lucas 2026-11-25: "reconcile everything and sort of package it and organize it". A harness that
// reports only its default (Chief) is a tab that starts it, never "No models yet"; one whose probe
// failed (Gemini CLI with no API key) says Unavailable on its tab.
describe("harnesses that cannot list models", () => {
  test("an unavailable harness says so on its tab", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
    const geminiCli = {
      id: "gemini",
      name: "Antigravity",
      models: [{ id: "gemini-3.8-flash", name: "3.8 Flash" }],
      pickable: true,
      unavailable: "Gemini API key is missing or not configured.",
    };
    root = createRoot(host);
    await act(async () =>
      root!.render(
        <ModelPicker
          catalog={[claude, geminiCli]}
          harness="claude"
          model="opus"
          label="Opus 5.5"
          efforts={[]}
          recents={[]}
          onLand={() => {}}
          onCombo={() => {}}
          onHarness={() => {}}
          onEffort={() => {}}
          quick={{}}
        />,
      ),
    );
    await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
    await settle();
    const titles = [...dom.window.document.querySelectorAll<HTMLElement>('.acpmux-cols-tab[role="tab"]')].map(
      (tab) => tab.title,
    );
    expect(titles).toContain("Antigravity · Unavailable");
  });

  // Lucas 2026-11-25: "we should also remove chief as a harness".
  test("the Chief is no harness of a New Tab's picker; a chat on it keeps it", async () => {
    const { composerPickerEntries } = await import("../src/agent-session/acpmux/composerPickerEntries");
    const picker = {
      provisional: false,
      harnesses: [
        { id: "claude", name: "Claude Code", acpmuxHarness: "claude", installed: true, pickable: true, models: [] },
        {
          id: "chief",
          name: "Chief",
          family: "chief",
          acpmuxHarness: "chief",
          installed: true,
          pickable: true,
          models: [],
        },
      ],
    };
    const ids = (harness: string) =>
      composerPickerEntries(
        { catalog: [], summary: { sessionId: "", harness, turnCount: 0 } } as never,
        picker as never,
      ).map((entry) => entry.id);
    expect(ids("claude")).toEqual(["claude"]);
    expect(ids("chief")).toEqual(["claude", "chief"]);
  });
});

// Antigravity (`agy`) is a route of the Antigravity/Gemini tab and lists every model it reports
// (including Claude and GPT-OSS models offered by `agy`), also in search; a chat on the Chief
// keeps the columns menu ("it takes you back to the other design").
describe("every tab lists its harness's models", () => {
  test("the Antigravity route lists all reported models including Claude and GPT-OSS, also in search", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
    const landed: { model: string; effort?: string }[] = [];
    const antigravity = {
      id: "antigravity",
      name: "Antigravity",
      mark: "antigravity",
      pickable: true,
      top: [
        "gemini-4-neon",
        "gemini-3.8-flash",
        "gemini-pro-orchestrator-neon",
        "claude-opus-5-5",
        "claude-sonnet-5-5",
        "gpt-oss-120b-medium",
      ],
      models: [
        { id: "gemini-4-neon", name: "Gemini 4 Neon", efforts: ["low", "medium", "high", "xhigh"] },
        { id: "gemini-3.8-flash", name: "Gemini 3.8 Flash", efforts: ["low", "medium", "high"] },
        { id: "gemini-pro-orchestrator-neon", name: "Orchestrator (Neon)" },
        { id: "claude-opus-5-5", name: "Claude Opus 5.5", efforts: ["low", "medium", "high"] },
        { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", efforts: ["low", "medium", "high"] },
        { id: "gpt-oss-120b-medium", name: "GPT-OSS 120B (Medium)" },
      ],
    };
    root = createRoot(host);
    await act(async () =>
      root!.render(
        <ModelPicker
          catalog={[claude, antigravity]}
          harness="antigravity"
          model="gemini-4-neon"
          label="Gemini 4 Neon"
          efforts={[]}
          recents={[]}
          onLand={(model, effort) => {
            landed.push({ model, effort });
          }}
          onCombo={() => {}}
          onHarness={() => {}}
          onEffort={() => {}}
          quick={{}}
        />,
      ),
    );
    await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
    await settle();
    const doc = dom.window.document;
    const options = () =>
      [...doc.querySelectorAll<HTMLElement>('.acpmux-cols [role="option"]')].map((row) => row.textContent?.trim());
    const gemini = doc.querySelector<HTMLElement>('.acpmux-cols-tab[role="tab"][aria-label="Antigravity"]')!;
    await act(async () => gemini.click());
    await settle();
    expect(options()).toEqual([
      "Gemini 4 Neon",
      "Gemini 3.8 Flash",
      "Orchestrator (Neon)",
      "Claude Opus 5.5",
      "Claude Sonnet 5.5",
      "GPT-OSS 120B (Medium)",
    ]);
    // Selecting Claude Opus 5.5 on Antigravity lands it on the antigravity harness.
    const agyOpus = [...doc.querySelectorAll<HTMLElement>('.acpmux-cols [role="option"]')].find(
      (row) => row.textContent?.trim() === "Claude Opus 5.5",
    )!;
    await act(async () => agyOpus.click());
    await settle();
    expect(landed.at(-1)).toMatchObject({ model: "claude-opus-5-5" });
    // Search finds Opus under both Claude Code and Antigravity.
    const input = doc.querySelector<HTMLInputElement>(".acpmux-cols input")!;
    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
      setter.call(input, "opus");
      input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
    });
    await settle();
    const groups = [...doc.querySelectorAll<HTMLElement>(".acpmux-cols-group")].map((row) => row.textContent?.trim());
    expect(groups).toEqual(["Claude Code", "Antigravity"]);
  });

  test("a chat on the Chief keeps the columns menu, and its tab says it picks its own model", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
    const chief = {
      id: "chief",
      name: "Chief",
      family: "chief",
      models: [{ id: "default", name: "default (agent's choice)" }],
      pickable: true,
    };
    root = createRoot(host);
    await act(async () =>
      root!.render(
        <ModelPicker
          catalog={[claude, chief]}
          harness="chief"
          model="default"
          label="Chief"
          efforts={[]}
          recents={[]}
          onLand={() => {}}
          onCombo={() => {}}
          onHarness={() => {}}
          onEffort={() => {}}
          quick={{}}
        />,
      ),
    );
    await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
    await settle();
    const doc = dom.window.document;
    expect(doc.querySelector(".acpmux-cols")).not.toBeNull();
    const tab = doc.querySelector<HTMLElement>('.acpmux-cols-tab[role="tab"][aria-label="Chief"]')!;
    expect(tab.getAttribute("aria-selected")).toBe("true");
    expect(doc.querySelector('.acpmux-cols [role="listbox"]')?.textContent).toContain(
      "Your Chief picks its own model.",
    );
  });
});

// Review (2026-11-25): a harness whose probe has not answered lists only acpmux's "default" row;
// its tab waits ("No models yet"), and a click on it starts nothing.
test("a harness whose models are still loading is no launch tab", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const picked: string[] = [];
  const loading = { id: "opencode", name: "OpenCode", models: [{ id: "default", name: "default" }], pickable: true };
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <ModelPicker
        catalog={[claude, loading]}
        harness="claude"
        model="opus"
        label="Opus 5.5"
        efforts={[]}
        recents={[]}
        onLand={() => {}}
        onCombo={() => {}}
        onHarness={(id) => picked.push(id)}
        onEffort={() => {}}
        quick={{}}
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
  await settle();
  const doc = dom.window.document;
  const tab = doc.querySelector<HTMLElement>('.acpmux-cols-tab[role="tab"][aria-label="OpenCode"]')!;
  await act(async () => tab.click());
  await settle();
  expect(picked).toEqual([]);
  expect(doc.querySelector('.acpmux-cols [role="listbox"]')?.textContent).toContain("No models yet");
});

// Lucas 2026-11-25: "the icon for account on gemini/antigravity should be gemini". The account
// avatar's badge on a tab whose routes are other products draws the tab's brand.
test("the Gemini tab's Accounts panel wears the Gemini mark on its Antigravity route", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const geminiCli = {
    id: "gemini",
    name: "Antigravity",
    mark: "gemini",
    models: [{ id: "gemini-3.8-flash", name: "3.8 Flash" }],
    pickable: true,
  };
  const antigravity = {
    id: "antigravity",
    name: "Antigravity",
    mark: "antigravity",
    models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }],
    pickable: true,
  };
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <ModelPicker
        catalog={[claude, geminiCli, antigravity]}
        harness="antigravity"
        model="gemini-4-neon"
        label="Gemini 4 Neon"
        efforts={[]}
        recents={[]}
        onLand={() => {}}
        onCombo={() => {}}
        onHarness={() => {}}
        onEffort={() => {}}
        quick={{}}
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
  await settle();
  const footer = dom.window.document.querySelector<HTMLButtonElement>("button.acpmux-cols-profile-bar")!;
  await act(async () => footer.click());
  const badge = dom.window.document.querySelector(
    '[data-testid="picker-accounts-panel"] .acpmux-cols-subhead-mark [data-agent]',
  );
  expect(badge?.getAttribute("data-agent")).toBe("antigravity");
});

// Lucas 2026-11-25: "resizing seems to move the anchor ... ensure the anchor of the menu is always the
// same and only size changes". A chip in the end half of the chat column (the New Tab row's model chip)
// lines up the menu with its end, so the width grip is on the start edge and the chip's end edge stays;
// one in the start half keeps the start alignment.
for (const [where, left, grip] of [
  ["end half", 800, "start"],
  ["start half", 40, "end"],
] as const)
  test(`a chip in the column's ${where} puts the width grip on the menu's ${grip} edge`, async () => {
    const { createRoot } = await import("react-dom/client");
    const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
    const column = dom.window.document.createElement("div");
    column.className = "acpmux-main";
    column.getBoundingClientRect = () =>
      ({ left: 0, right: 1000, top: 0, bottom: 800, width: 1000, height: 800 }) as DOMRect;
    host.append(column);
    root = createRoot(column);
    await act(async () =>
      root!.render(
        <ModelPicker
          catalog={[claude, { id: "codex", name: "Codex", models: [{ id: "sol", name: "Sol" }], pickable: true }]}
          harness="claude"
          model="opus"
          label="Opus 5.5"
          efforts={[]}
          recents={[]}
          onLand={() => {}}
          onCombo={() => {}}
          onHarness={() => {}}
          onEffort={() => {}}
          quick={{}}
        />,
      ),
    );
    const chip = column.querySelector<HTMLButtonElement>("button")!;
    chip.getBoundingClientRect = () =>
      ({ left, right: left + 90, top: 700, bottom: 728, width: 90, height: 28 }) as DOMRect;
    await act(async () => chip.click());
    await settle();
    expect(dom.window.document.querySelector(".acpmux-cols-resize")?.getAttribute("data-edge")).toBe(grip);
    // Its own size rule, never the shared settled floor (ui/popupSettle.ts): that floor kept the widest
    // width, so a drag could not narrow the menu and its pin moved the menu off the chip.
    expect(dom.window.document.querySelector(".acpmux-cols")?.getAttribute("data-popup-settle")).toBe("own");
  });

for (const [id, command] of [
  ["kiro", "kiro-cli login"],
  ["grok", "grok login --device-auth"],
  ["cursor", "cursor-agent login"],
] as const) {
  test(id + " authentication failure offers login instead of selectable stale models", async () => {
    const { createRoot } = await import("react-dom/client");
    const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
    const logins: string[] = [];
    root = createRoot(host);
    const entry = {
      id,
      name: id,
      models: [{ id: "old", name: "Old model" }],
      pickable: true,
      probeFailed: true,
      unavailable: "Authentication required",
    };
    await act(async () =>
      root!.render(
        <ModelPicker
          catalog={[claude, entry]}
          harness="claude"
          model="opus"
          label="Opus"
          efforts={[]}
          recents={[]}
          onLand={() => {}}
          onCombo={() => {}}
          onHarness={() => {}}
          onEffort={() => {}}
          onLogIn={(_, cmd) => logins.push(cmd)}
          onSetUpPick={() => {}}
          quick={{}}
        />,
      ),
    );
    await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
    await settle();
    const doc = dom.window.document;
    const tab = doc.querySelectorAll<HTMLElement>('.acpmux-cols-tab[role="tab"]')[2]!;
    await act(async () => tab.click());
    await settle();
    const menu = doc.querySelector('.acpmux-cols [role="listbox"]')!;
    expect(menu.textContent).not.toContain("Old model");
    const action = [...menu.querySelectorAll<HTMLElement>('[role="button"]')].find((b) =>
      /log in/i.test(b.textContent ?? ""),
    );
    expect(action).toBeDefined();
    await act(async () => action!.click());
    expect(logins).toEqual([command]);
  });
}

test("Vercel AI Gateway connects through Models without offering a fictitious CLI install", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const gateway = { ...pi, id: "vercel-ai-gateway", name: "Vercel AI Gateway" };
  let settings = 0;
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <ModelPicker
        catalog={[claude, gateway]}
        harness="claude"
        model="opus"
        label="Opus"
        efforts={[]}
        recents={[]}
        onLand={() => {}}
        onCombo={() => {}}
        onHarness={() => {}}
        onEffort={() => {}}
        onAddAgent={() => settings++}
        quick={{}}
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
  await settle();
  const doc = dom.window.document;
  await act(async () => doc.querySelectorAll<HTMLElement>('.acpmux-cols-tab[role="tab"]')[2]!.click());
  await settle();
  const menu = doc.querySelector('.acpmux-cols [role="listbox"]')!;
  expect(menu.textContent).not.toContain("Install");
  const connect = [...menu.querySelectorAll<HTMLElement>('[role="button"]')].find((b) =>
    /connect/i.test(b.textContent ?? ""),
  );
  expect(connect).toBeDefined();
  await act(async () => connect!.click());
  expect(settings).toBe(1);
});

test("Copilot with only foreign OpenCode models offers its own login", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const { buildPickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogData");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  const { composerPickerEntries } = await import("../src/agent-session/acpmux/composerPickerEntries");
  const id = "github-copilot";
  const catalog = [{ id, name: "GitHub Copilot", models: [{ id: "opencode/free" }], topModels: ["opencode/free"] }];
  const picker = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux: catalog });
  const entry = composerPickerEntries({ catalog } as never, picker).find((e) => e.id === id)!;
  expect(entry.models).toHaveLength(0);
  const logins: string[] = [];
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <ModelPicker
        catalog={[claude, entry]}
        harness="claude"
        model="opus"
        label="Opus"
        efforts={[]}
        recents={[]}
        onLand={() => {}}
        onCombo={() => {}}
        onHarness={() => {}}
        onEffort={() => {}}
        onLogIn={(_, cmd) => logins.push(cmd)}
        onSetUpPick={() => {}}
        quick={{}}
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
  await settle();
  const doc = dom.window.document;
  await act(async () => doc.querySelectorAll<HTMLElement>('.acpmux-cols-tab[role="tab"]')[2]!.click());
  await settle();
  const action = [...doc.querySelectorAll<HTMLElement>('.acpmux-cols [role="listbox"] [role="button"]')].find((b) =>
    /log in/i.test(b.textContent ?? ""),
  );
  expect(action).toBeDefined();
  await act(async () => action!.click());
  expect(logins).toEqual(["opencode auth login --provider github-copilot"]);
});

test("an empty OpenRouter probe still offers Refresh while checking", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  let refreshed = 0;
  root = createRoot(host);
  const entry = { id: "openrouter", name: "OpenRouter", checking: true as const, models: [], pickable: true };
  await act(async () =>
    root!.render(
      <ModelPicker
        catalog={[claude, entry]}
        harness="claude"
        model="opus"
        label="Opus"
        efforts={[]}
        recents={[]}
        onLand={() => {}}
        onCombo={() => {}}
        onHarness={() => {}}
        onEffort={() => {}}
        quick={{}}
        catalogRefresh={{
          refresh: () => {
            refreshed++;
          },
        }}
      />,
    ),
  );
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
  await settle();
  const doc = dom.window.document;
  await act(async () => doc.querySelectorAll<HTMLElement>('.acpmux-cols-tab[role="tab"]')[2]!.click());
  await settle();
  const list = doc.querySelector('.acpmux-cols [role="listbox"]')!;
  const action = [...list.querySelectorAll<HTMLElement>('[role="button"]')].find((b) =>
    /refresh/i.test(b.textContent ?? ""),
  );
  expect(action).toBeDefined();
  await act(async () => action!.click());
  expect(refreshed).toBe(1);
});
