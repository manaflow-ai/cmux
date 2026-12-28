import { transformSync } from "@babel/core";
import { plugin } from "bun";
import { afterAll, afterEach, expect, test } from "bun:test";
import babelPluginReactCompiler from "babel-plugin-react-compiler";
import { readFileSync } from "node:fs";
import path from "node:path";
import { JSDOM } from "jsdom";
import { act, createElement, useRef } from "react";
import type { Root } from "react-dom/client";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { FolderTrust, TrustLevel, TrustSource } from "../src/agent-session/acpmux/folderTrust";
import { teardownDom } from "./support/domTeardown";

const compiledFiles = new Set<string>();
plugin({
  name: "react-compiler-wave14-hooks",
  setup(build) {
    build.onLoad({ filter: /(?:useListFolds|useFolderTrustAsk)\.ts(?:\?.*)?$/ }, (args) => {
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

test("compiled useListFolds mounts watch and runs beforeCommit on row updates", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useListFolds } = (await import(
    "../src/agent-session/acpmux/list/useListFolds.ts?wave14" as string
  )) as typeof import("../src/agent-session/acpmux/list/useListFolds");
  expect(compiledFiles.has("useListFolds.ts")).toBe(true);

  const toggled: string[] = [];
  let api: ReturnType<typeof useListFolds> | undefined;
  const expanded = new Set<string>();
  const engine = {
    holdRow: () => {},
    row: () => undefined,
    node: () => undefined,
    placed: () => undefined,
    following: false,
    holding: false,
  };

  function Probe({ rows, sessionId }: { rows: AcpmuxRow[]; sessionId: string }) {
    const scroller = useRef<HTMLElement | null>(null);
    const thread = useRef<HTMLElement | null>(null);
    const placed = useRef<(() => void) | undefined>(undefined);
    api = useListFolds(
      engine as never,
      { scroller, thread, placed },
      {
        rows,
        sessionId,
        rowsAreCopy: false,
        expanded,
        heldWorkedClosing: { current: false },
        onToggleActivity: (id) => toggled.push(id),
      },
    );
    return createElement("div", { ref: scroller }, createElement("div", { ref: thread }), api.watch);
  }

  const row1 = { id: "r-1", kind: "message", role: "user", text: "hi" } as unknown as AcpmuxRow;
  const row2 = { id: "r-2", kind: "message", role: "assistant", text: "hello" } as unknown as AcpmuxRow;

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Probe, { rows: [row1], sessionId: "chat-1" }));
  });
  expect(api?.foldOpening()).toBe(false);

  await act(async () => {
    root!.render(createElement(Probe, { rows: [row1, row2], sessionId: "chat-1" }));
  });
  expect(api?.foldOpening()).toBe(false);

  await act(async () => {
    api!.toggleRow("worked-1");
  });
  expect(toggled).toEqual(["worked-1"]);
});

test("compiled useFolderTrustAsk updates refusal flags, saves trust, and resets on authority change", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useFolderTrustAsk } = (await import(
    "../src/agent-session/acpmux/useFolderTrustAsk.ts?wave14" as string
  )) as typeof import("../src/agent-session/acpmux/useFolderTrustAsk");
  expect(compiledFiles.has("useFolderTrustAsk.ts")).toBe(true);

  const savedLevels: Array<{ cwd: string; level: TrustLevel }> = [];
  let level: TrustLevel = "unknown";
  const source: TrustSource = {
    async get(cwd: string): Promise<FolderTrust> {
      return { cwd, level, decided: level !== "unknown" };
    },
    async set(cwd: string, next: TrustLevel): Promise<void> {
      savedLevels.push({ cwd, level: next });
      level = next;
    },
  };

  let api: ReturnType<typeof useFolderTrustAsk> | undefined;
  function Probe({ authority, runs }: { authority: string; runs: boolean }) {
    api = useFolderTrustAsk(
      source,
      { sessionId: "chat-trust-1", cwd: "/tmp/wave14-repo", prompts: 0, authority, runs },
      true,
      true,
      false,
    );
    return null;
  }

  root = createRoot(host);
  await act(async () => {
    root!.render(createElement(Probe, { authority: "auth-1", runs: true }));
    await Promise.resolve();
  });
  // Running chat suppresses proactive ask until acpmux refuses.
  expect(api?.ask).toBeUndefined();
  expect(api?.askedOnSend).toBe(false);

  // Refusal arrives: compiled hook must recompute readRefusalFlags so askedOnSend & ask appear.
  let accepted = false;
  await act(async () => {
    accepted = api!.refused({ reason: "trust.pending", cwd: "/tmp/wave14-repo" });
    await Promise.resolve();
  });
  expect(accepted).toBe(true);
  expect(api?.askedOnSend).toBe(true);
  expect(api?.ask?.state).toBe("ask");

  // Trusting saves and clears refusal state.
  await act(async () => {
    api!.trust();
    await Promise.resolve();
  });
  expect(savedLevels).toEqual([{ cwd: "/tmp/wave14-repo", level: "trusted" }]);
  expect(api?.trusted).toBe(true);
  expect(api?.askedOnSend).toBe(false);
  expect(api?.ask?.state).toBe("decided");

  // Switching authority resets remembered trust/refusal state for the new authority.
  level = "unknown";
  await act(async () => {
    root!.render(createElement(Probe, { authority: "auth-2", runs: false }));
    await Promise.resolve();
  });
  expect(api?.trusted).toBe(false);
  expect(api?.ask?.state).toBe("ask");
});
