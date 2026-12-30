// Compiled-hook regression tests for useHeldWhileScrolling and useSlashNames (React Compiler enabled).
// Verifies that React Compiler keeps direct reads of commit-only cache fields live with zero
// render-time setState retries:
// 1. useHeldWhileScrolling: idle updates render once, scroll start holds latest committed value,
//    settling updates to latest value, and key switches update immediately.
// 2. useSlashNames: equivalent command lists reuse the same SlashNames reference, and changed
//    command lists update immediately in a single render.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import type { Root } from "react-dom/client";
import { transformAsync } from "@babel/core";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { settleReact } from "./support/domTeardown";
import type { SlashCommand, SlashNames } from "../src/agent-session/acpmux/slashCommands";

const compiledFiles = new Set<string>();

plugin({
  name: "react-compiler-held-scrolling-slash-names",
  setup(build) {
    build.onLoad(
      { filter: /acpmux\/(summary\/heldWhileScrolling|slashCommands)\.ts(\?react-compiler)?$/ },
      async ({ path: file }) => {
        const clean = file.replace(/\?react-compiler$/, "");
        const result = await transformAsync(readFileSync(clean, "utf8"), {
          filename: clean,
          babelrc: false,
          configFile: false,
          parserOpts: { plugins: ["typescript"] },
          plugins: [["babel-plugin-react-compiler", { target: REACT_COMPILER_TARGET }]],
        });
        const code = result!.code!;
        if (code.includes("react/compiler-runtime")) compiledFiles.add(clean);
        return { contents: code, loader: "ts" };
      },
    );
  },
});

const compiledHref = (relativePath: string) => `${new URL(relativePath, import.meta.url).pathname}?react-compiler`;

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { url: "https://cmux.test/" });
  const { window } = dom;
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
  });
  host = window.document.getElementById("root")!;
});

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  host.innerHTML = "";
});

afterAll(() => {
  dom?.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

function manualClock() {
  let queued: (() => void) | undefined;
  let id = 0;
  return {
    setTimer(fn: () => void) {
      queued = fn;
      return ++id;
    },
    clearTimer() {
      queued = undefined;
    },
    run() {
      const fn = queued;
      queued = undefined;
      fn?.();
    },
  };
}

test("compiled useHeldWhileScrolling handles idle updates, scroll start, settling, and key switches without retry renders", async () => {
  const { HOLD_SETTLE_MS, ReaderScroll, useHeldWhileScrolling } = (await import(
    compiledHref("../src/agent-session/acpmux/summary/heldWhileScrolling.ts")
  )) as typeof import("../src/agent-session/acpmux/summary/heldWhileScrolling");
  const { createRoot } = await import("react-dom/client");
  expect([...compiledFiles].some((f) => f.endsWith("summary/heldWhileScrolling.ts"))).toBe(true);

  const clock = manualClock();
  const flag = new ReaderScroll(clock, HOLD_SETTLE_MS);
  let renders = 0;

  function Harness({ rows, chat }: { rows: string[]; chat: string }) {
    renders += 1;
    const held = useHeldWhileScrolling(rows, chat, flag);
    return createElement("span", null, held.join(","));
  }

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Harness, { rows: ["r1"], chat: "a" }));
  });
  expect(renders).toBe(1);
  expect(host.textContent).toBe("r1");

  // Idle streaming updates render once per update (no render-time setState retry) and commit live values.
  await act(async () => {
    root!.render(createElement(Harness, { rows: ["r1", "r2"], chat: "a" }));
  });
  await act(async () => {
    root!.render(createElement(Harness, { rows: ["r1", "r2", "r3"], chat: "a" }));
  });
  expect(renders).toBe(3);
  expect(host.textContent).toBe("r1,r2,r3");

  // Scroll start holds the latest committed value ("r1,r2,r3"), NOT the initial value ("r1").
  await act(async () => {
    flag.scrolled();
  });
  await act(async () => {
    root!.render(createElement(Harness, { rows: ["r0", "r1", "r2", "r3"], chat: "a" }));
  });
  expect(host.textContent).toBe("r1,r2,r3");

  // Settling releases the hold and shows the latest rows.
  await act(async () => {
    clock.run();
  });
  expect(host.textContent).toBe("r0,r1,r2,r3");

  // Switching key mid-scroll takes the new key's value immediately and commits it for that key.
  await act(async () => {
    flag.scrolled();
  });
  await act(async () => {
    root!.render(createElement(Harness, { rows: ["b1"], chat: "b" }));
  });
  expect(host.textContent).toBe("b1");
  await act(async () => {
    root!.render(createElement(Harness, { rows: ["b1", "b2"], chat: "b" }));
  });
  expect(host.textContent).toBe("b1");
  await act(async () => {
    clock.run();
  });
  expect(host.textContent).toBe("b1,b2");
});

test("compiled useSlashNames reuses stable references on unchanged keys and updates immediately in one render on change", async () => {
  const { useSlashNames } = (await import(
    compiledHref("../src/agent-session/acpmux/slashCommands.ts")
  )) as typeof import("../src/agent-session/acpmux/slashCommands");
  const { createRoot } = await import("react-dom/client");
  expect([...compiledFiles].some((f) => f.endsWith("slashCommands.ts"))).toBe(true);

  let renders = 0;
  const seen: SlashNames[] = [];

  function Harness({ commands }: { commands: readonly SlashCommand[] | undefined }) {
    renders += 1;
    const names = useSlashNames(commands);
    seen.push(names);
    return createElement("span", null, [...names.leading].sort().join(","));
  }

  const listA1: SlashCommand[] = [
    { name: "compact", description: "Compact chat" },
    { name: "commit", description: "Skill: commit" },
  ];
  const listA2: SlashCommand[] = [
    { name: "compact", description: "Compact chat" },
    { name: "commit", description: "Skill: commit" },
  ];
  const listB1: SlashCommand[] = [
    { name: "review", description: "Review changes" },
    { name: "ship", description: "Skill: ship" },
  ];
  const listB2: SlashCommand[] = [
    { name: "review", description: "Review changes" },
    { name: "ship", description: "Skill: ship" },
  ];

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Harness, { commands: listA1 }));
  });
  expect(renders).toBe(1);
  expect(host.textContent).toBe("commit,compact");

  // New array identity with identical command key reuses the exact same SlashNames object in 1 render.
  await act(async () => {
    root!.render(createElement(Harness, { commands: listA2 }));
  });
  expect(renders).toBe(2);
  expect(seen[1]).toBe(seen[0]);

  // Changed command list updates immediately in 1 render (no stale cached names, no render-time retry).
  await act(async () => {
    root!.render(createElement(Harness, { commands: listB1 }));
  });
  expect(renders).toBe(3);
  expect(host.textContent).toBe("review,ship");
  expect(seen[2]).not.toBe(seen[1]);

  // Subsequent equivalent array reuses the newly committed SlashNames reference.
  await act(async () => {
    root!.render(createElement(Harness, { commands: listB2 }));
  });
  expect(renders).toBe(4);
  expect(seen[3]).toBe(seen[2]);
});
