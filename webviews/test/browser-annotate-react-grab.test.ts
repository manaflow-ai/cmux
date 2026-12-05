// Annotate Page's page-world plugin for react-grab (Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/
// ReactGrab/ReactGrab.swift), run on a real DOM against a fake react-grab: each pick becomes one
// `cmux-annotate-pick` event for design mode's runtime, a drag's elements one pick on their common
// parent, and react-grab's own copy never runs. A pick turns react-grab back on; Escape does not.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { JSDOM } from "jsdom";

const SWIFT = readFileSync(
  join(import.meta.dir, "../../Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/ReactGrab/ReactGrab.swift"),
  "utf8",
);

/** A Swift multi-line string literal's text: the lines between `name = """` and `"""`, unindented. */
function swiftScript(name: string): string {
  const match = SWIFT.match(new RegExp(`${name} = """\\n([\\s\\S]*?)\\n\\s*"""`));
  if (!match) throw new Error(`${name} not found in ReactGrab.swift`);
  return match[1]!.replace(/^ {4}/gm, "");
}

type Plugin = {
  name: string;
  theme?: { toolbar?: { enabled?: boolean } };
  options?: { freezeReactUpdates?: boolean };
  hooks: { onElementSelect(element: Element): unknown; onDeactivate(): void };
};

let dom: JSDOM;
let plugins: Map<string, Plugin>;
let active: boolean;
let picks: Array<{ target: Element; context: unknown }>;
let exits: number;

function fakeGrab(source: { filePath: string; lineNumber: number; componentName: string } | null) {
  return {
    activate: () => void (active = true),
    deactivate: () => {
      if (!active) return;
      active = false;
      for (const plugin of plugins.values()) plugin.hooks.onDeactivate();
    },
    isActive: () => active,
    setEnabled: () => undefined,
    registerPlugin: (plugin: Plugin) => void plugins.set(plugin.name, plugin),
    unregisterPlugin: (name: string) => void plugins.delete(name),
    getDisplayName: (element: Element) => `${element.localName}Component`,
    getSource: async () => source,
  };
}

function run(script: string): unknown {
  return (dom.window as unknown as { eval(source: string): unknown }).eval(script);
}

const start = (waiting: boolean) => run(swiftScript("startScriptBody").replace("WAITING", String(waiting)));
const plugin = () => plugins.get("cmux-annotate")!;
const settle = () => new Promise((resolve) => setTimeout(resolve, 20));

beforeEach(() => {
  dom = new JSDOM(`<!doctype html><body><main><h1>Title</h1><p><b>bold</b> <i>it</i></p></main></body>`, {
    runScripts: "outside-only",
  });
  plugins = new Map();
  active = false;
  picks = [];
  exits = 0;
  dom.window.addEventListener(
    "cmux-annotate-pick",
    (event) => {
      const target = event.target as Element;
      picks.push({ target, context: JSON.parse(target.getAttribute("data-cmux-annotate") || "null") });
    },
    true,
  );
  dom.window.document.addEventListener("cmux-annotate-exit", () => void (exits += 1));
});

afterEach(() => dom.window.close());

test("the probe answers false on a page without react-grab; the load path waits for its init", () => {
  expect(start(false)).toBe(false);
  expect(start(true)).toBe("waiting");
  const grab = fakeGrab(null);
  dom.window.dispatchEvent(new dom.window.CustomEvent("react-grab:init", { detail: grab }));
  expect(plugin()).toBeDefined();
  expect(active).toBe(true);
});

test("react-grab starts with the cmux plugin: no toolbar, no frozen page", () => {
  (dom.window as unknown as { __REACT_GRAB__: unknown }).__REACT_GRAB__ = fakeGrab(null);
  expect(start(false)).toBe(true);
  expect(active).toBe(true);
  expect(plugin().theme?.toolbar?.enabled).toBe(false);
  expect(plugin().options?.freezeReactUpdates).toBe(false);
});

test("a pick is intercepted and reaches the runtime with its component and source", async () => {
  (dom.window as unknown as { __REACT_GRAB__: unknown }).__REACT_GRAB__ = fakeGrab({
    filePath: "src/Title.tsx",
    lineNumber: 7,
    componentName: "Title",
  });
  start(false);
  const h1 = dom.window.document.querySelector("h1")!;
  expect(plugin().hooks.onElementSelect(h1)).toBe(true);
  await settle();
  expect(picks).toEqual([
    { target: h1, context: { components: ["Title", "h1Component"], file: "src/Title.tsx", line: 7 } },
  ]);
});

test("the components come from React's fiber on the page, nearest first, with its source hint", async () => {
  const grab = fakeGrab(null);
  grab.getDisplayName = () => null as unknown as string;
  (dom.window as unknown as { __REACT_GRAB__: unknown }).__REACT_GRAB__ = grab;
  start(false);
  const h1 = dom.window.document.querySelector("h1")! as unknown as Record<string, unknown>;
  function PlanCard() {}
  function App() {}
  h1["__reactFiber$test"] = {
    type: "h1",
    return: {
      type: PlanCard,
      _debugSource: { fileName: "src/PlanCard.tsx", lineNumber: 4 },
      return: { type: App, return: null },
    },
  };
  plugin().hooks.onElementSelect(h1 as unknown as Element);
  await settle();
  expect(picks[0]!.context).toEqual({ components: ["PlanCard", "App"], file: "src/PlanCard.tsx", line: 4 });
});

test("a drag's elements are one pick on their common parent", async () => {
  (dom.window as unknown as { __REACT_GRAB__: unknown }).__REACT_GRAB__ = fakeGrab(null);
  start(false);
  const doc = dom.window.document;
  plugin().hooks.onElementSelect(doc.querySelector("b")!);
  plugin().hooks.onElementSelect(doc.querySelector("i")!);
  await settle();
  expect(picks.map((pick) => pick.target.localName)).toEqual(["p"]);
  expect(picks[0]!.context).toEqual({ components: ["pComponent"], file: null, line: null });
});

const turnBackOn = () => new Promise((resolve) => setTimeout(resolve, 80));

test("react-grab turning itself off after a pick turns back on and asks nothing", async () => {
  const grab = fakeGrab(null);
  (dom.window as unknown as { __REACT_GRAB__: unknown }).__REACT_GRAB__ = grab;
  start(false);
  plugin().hooks.onElementSelect(dom.window.document.querySelector("h1")!);
  grab.deactivate();
  await turnBackOn();
  expect(active).toBe(true);
  expect(exits).toBe(0);
});

test("any other turn-off asks to leave, and react-grab turns on again until design mode stops it", async () => {
  const grab = fakeGrab(null);
  (dom.window as unknown as { __REACT_GRAB__: unknown }).__REACT_GRAB__ = grab;
  start(false);
  grab.deactivate();
  expect(exits).toBe(1);
  await turnBackOn();
  expect(active).toBe(true);
  // Design mode left (the runtime saw a real Escape): stop turns it off for good.
  run(swiftScript("stopScript"));
  await turnBackOn();
  expect(active).toBe(false);
});

test("stop turns react-grab off and takes the plugin away, so nothing more reaches the runtime", async () => {
  const grab = fakeGrab(null);
  (dom.window as unknown as { __REACT_GRAB__: unknown }).__REACT_GRAB__ = grab;
  start(false);
  const hooks = plugin().hooks;
  expect(run(swiftScript("stopScript"))).toBe(true);
  expect(active).toBe(false);
  expect(plugins.size).toBe(0);
  expect(exits).toBe(0);
  hooks.onElementSelect(dom.window.document.querySelector("h1")!);
  await settle();
  expect(picks).toEqual([]);
});
