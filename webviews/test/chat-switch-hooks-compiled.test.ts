// l10n-allow-file: React Compiler runtime tests for chat-switch hooks.
// Verifies that useOpenedState and useSessionScopedState preserve live state transitions and
// single-render chat switches when compiled through babel-plugin-react-compiler.
import { afterAll, describe, expect, test } from "bun:test";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import { transformAsync } from "@babel/core";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { teardownDom } from "./support/domTeardown";

const compiledFiles = new Set<string>();

plugin({
  name: "react-compiler-chat-switch-hooks",
  setup(build) {
    build.onLoad(
      { filter: /acpmux\/(transcript\/openFade|useSessionScopedState)\.ts(\?react-compiler)?$/ },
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

const dom = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const replacements = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const React = await import("react");
const { act } = React;
const { createRoot } = await import("react-dom/client");
const openFadeCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/transcript/openFade.ts")
)) as typeof import("../src/agent-session/acpmux/transcript/openFade");
const scopedCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/useSessionScopedState.ts")
)) as typeof import("../src/agent-session/acpmux/useSessionScopedState");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("React Compiler runtime: chat-switch hooks", () => {
  test("compiled both openFade.ts and useSessionScopedState.ts with react/compiler-runtime", () => {
    expect(compiledFiles.size).toBe(2);
  });

  test("compiled useOpenedState tracks live holder updates across A -> B -> A and coldOpenShown", async () => {
    let renders = 0;
    const snapshots: { session: string; open: number; cold: boolean }[] = [];
    let clearCold: ((open: number) => void) | undefined;
    function View({ session }: { session: string }) {
      renders += 1;
      const { opened, coldOpenShown } = openFadeCompiled.useOpenedState({
        shownSessionId: session,
        drewKeptTail: false,
        chatRead: false,
        freshView: false,
        rows: [],
        forkSwitching: false,
      });
      clearCold = coldOpenShown;
      snapshots.push({ session, open: opened.open, cold: opened.cold });
      return null;
    }
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () => root.render(React.createElement(View, { session: "c-a" })));
      expect(snapshots.at(-1)).toEqual({ session: "c-a", open: 0, cold: false });
      const before = renders;
      snapshots.length = 0;
      await act(async () => root.render(React.createElement(View, { session: "c-b" })));
      expect(renders - before).toBe(1);
      expect(snapshots).toEqual([{ session: "c-b", open: 1, cold: true }]);
      await act(async () => clearCold?.(1));
      expect(snapshots.at(-1)).toEqual({ session: "c-b", open: 1, cold: false });
      const beforeBack = renders;
      snapshots.length = 0;
      await act(async () => root.render(React.createElement(View, { session: "c-a" })));
      expect(renders - beforeBack).toBe(1);
      expect(snapshots).toEqual([{ session: "c-a", open: 2, cold: true }]);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("compiled useSessionScopedState resets synchronously on scope change with stable setter", async () => {
    let renders = 0;
    const seen: { session: string; open: boolean }[] = [];
    const setters = new Set<unknown>();
    let setOpen: ((next: boolean | ((prev: boolean) => boolean)) => void) | undefined;
    function View({ session }: { session: string }) {
      renders += 1;
      const [open, set] = scopedCompiled.useSessionScopedState(session, false);
      setters.add(set);
      setOpen = set;
      seen.push({ session, open });
      return null;
    }
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () => root.render(React.createElement(View, { session: "s-a" })));
      const beforeIdle = renders;
      await act(async () => root.render(React.createElement(View, { session: "s-b" })));
      expect(renders - beforeIdle).toBe(1);
      await act(async () => setOpen?.(true));
      expect(seen.at(-1)).toEqual({ session: "s-b", open: true });
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { session: "s-c" })));
      expect(seen[0]).toEqual({ session: "s-c", open: false });
      const beforeReturn = renders;
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { session: "s-b" })));
      expect(renders - beforeReturn).toBe(1);
      expect(seen).toEqual([{ session: "s-b", open: false }]);
      expect(setters.size).toBe(1);
    } finally {
      await act(async () => root.unmount());
    }
  });
});
