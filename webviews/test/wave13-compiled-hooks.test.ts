import { transformSync } from "@babel/core";
import { plugin } from "bun";
import { afterAll, afterEach, expect, test } from "bun:test";
import babelPluginReactCompiler from "babel-plugin-react-compiler";
import { readFileSync } from "node:fs";
import path from "node:path";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import type { Root } from "react-dom/client";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { teardownDom } from "./support/domTeardown";

const compiledFiles = new Set<string>();
plugin({
  name: "react-compiler-wave13-hooks",
  setup(build) {
    build.onLoad({ filter: /(?:sameValue|useStableCallback|stableHandlers|stableProps)\.ts(?:\?.*)?$/ }, (args) => {
      const cleanPath = args.path.split("?")[0]!;
      const source = readFileSync(cleanPath, "utf8");
      const transformed = transformSync(source, {
        filename: cleanPath,
        babelrc: false,
        configFile: false,
        parserOpts: { plugins: ["typescript"] },
        plugins: [[babelPluginReactCompiler, { target: REACT_COMPILER_TARGET }]],
      });
      if (!transformed?.code) {
        throw new Error(`React Compiler produced no code for ${path.basename(cleanPath)}`);
      }
      if (!transformed.code.includes("react/compiler-runtime")) {
        throw new Error(`Expected React Compiler memoization in ${path.basename(cleanPath)}`);
      }
      compiledFiles.add(path.basename(cleanPath));
      return { contents: transformed.code, loader: "ts" };
    });
  },
});

const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
  url: "http://localhost/",
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Node: dom.window.Node,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const host = dom.window.document.getElementById("root")!;
let root: Root | undefined;

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
    root = undefined;
  }
  host.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("compiled useSameValue retains identity for equal structures and updates on real changes", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useSameValue } = await (import(
    "../src/agent-session/acpmux/session-info/sameValue.ts?wave13" as string
  ) as Promise<typeof import("../src/agent-session/acpmux/session-info/sameValue")>);
  expect(compiledFiles.has("sameValue.ts")).toBe(true);

  const seen: Array<{ list: number[] }> = [];
  function Probe({ value }: { value: { list: number[] } }) {
    seen.push(useSameValue(value));
    return null;
  }

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Probe, { value: { list: [1, 2] } }));
  });
  await act(async () => {
    root!.render(createElement(Probe, { value: { list: [1, 2] } }));
  });
  expect(seen[1]).toBe(seen[0]);

  await act(async () => {
    root!.render(createElement(Probe, { value: { list: [1, 3] } }));
  });
  expect(seen[2]).not.toBe(seen[0]);
  expect(seen[2]).toEqual({ list: [1, 3] });
});

test("compiled useStableCallback and useStableHandlers preserve function identity while calling latest", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useStableCallback } = await (import(
    "../src/agent-session/acpmux/session-info/useStableCallback.ts?wave13" as string
  ) as Promise<typeof import("../src/agent-session/acpmux/session-info/useStableCallback")>);
  const { useStableHandlers } = await (import(
    "../src/agent-session/acpmux/stableHandlers.ts?wave13" as string
  ) as Promise<typeof import("../src/agent-session/acpmux/stableHandlers")>);
  expect(compiledFiles.has("useStableCallback.ts")).toBe(true);
  expect(compiledFiles.has("stableHandlers.ts")).toBe(true);

  const stableCbs: Array<((v: string) => string) | undefined> = [];
  const wrappedProps: Array<{ onRun: () => string; check: () => string }> = [];

  function Probe({ cb, tag }: { cb: ((v: string) => string) | undefined; tag: string }) {
    stableCbs.push(useStableCallback(cb));
    wrappedProps.push(useStableHandlers({ onRun: () => `run:${tag}`, check: () => `check:${tag}` }, ["check"]));
    return null;
  }

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Probe, { cb: (v) => `a:${v}`, tag: "one" }));
  });
  expect(stableCbs[0]!("x")).toBe("a:x");
  expect(wrappedProps[0]!.onRun()).toBe("run:one");
  expect(wrappedProps[0]!.check()).toBe("check:one");

  await act(async () => {
    root!.render(createElement(Probe, { cb: (v) => `b:${v}`, tag: "two" }));
  });
  expect(stableCbs[1]).toBe(stableCbs[0]);
  expect(stableCbs[1]!("x")).toBe("b:x");
  expect(wrappedProps[1]!.onRun).toBe(wrappedProps[0]!.onRun);
  expect(wrappedProps[1]!.check).toBe(wrappedProps[0]!.check);
  expect(wrappedProps[1]!.onRun()).toBe("run:two");
  expect(wrappedProps[1]!.check()).toBe("check:two");

  await act(async () => {
    root!.render(createElement(Probe, { cb: undefined, tag: "three" }));
  });
  expect(stableCbs[2]).toBeUndefined();
});

test("compiled useStableProps stabilizes nested callbacks per owner and isolates across owner switches", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useStableProps } = await (import("../src/agent-session/acpmux/stableProps.ts?wave13" as string) as Promise<
    typeof import("../src/agent-session/acpmux/stableProps")
  >);
  expect(compiledFiles.has("stableProps.ts")).toBe(true);

  const outputs: Array<{ items: Array<{ id: string; run: () => string }>; read: (k: string) => string }> = [];
  function Probe({ owner, label }: { owner: string; label: string }) {
    const stabilized = useStableProps(
      {
        items: [{ id: "row-1", run: () => `${owner}:${label}` }],
        read: (k: string) => `${owner}:${k}:${label}`,
      },
      { read: [["k1"]] },
      owner,
    );
    outputs.push(stabilized);
    return null;
  }

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Probe, { owner: "chat-a", label: "v1" }));
  });
  await act(async () => {
    root!.render(createElement(Probe, { owner: "chat-a", label: "v2" }));
  });
  expect(outputs[1]!.items[0]!.run).toBe(outputs[0]!.items[0]!.run);
  expect(outputs[1]!.items[0]!.run()).toBe("chat-a:v2");
  expect(outputs[1]!.read("k1")).toBe("chat-a:k1:v2");

  // Switching owner creates a fresh stabilizer: old owner callbacks keep targeting chat-a.
  await act(async () => {
    root!.render(createElement(Probe, { owner: "chat-b", label: "v1" }));
  });
  expect(outputs[2]!.items[0]!.run).not.toBe(outputs[0]!.items[0]!.run);
  expect(outputs[0]!.items[0]!.run()).toBe("chat-a:v2");
  expect(outputs[2]!.items[0]!.run()).toBe("chat-b:v1");
});
