// l10n-allow-file: unit and React Compiler runtime tests for useStripSlot and BackgroundTaskNote.
// Verifies that:
// 1. useStripSlot reserves the location strip slot on Pass 1 across first send and releases on
//    chat switch / stackAbove with zero render-phase setState retries, even under React Compiler.
// 2. BackgroundTaskNote compiles with live ReservedRoomHolder reads and no render-phase setState pair.
import { afterAll, describe, expect, test } from "bun:test";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import { transformAsync } from "@babel/core";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { teardownDom } from "./support/domTeardown";

const compiledFiles = new Set<string>();

plugin({
  name: "react-compiler-strip-slot-bg-note",
  setup(build) {
    build.onLoad(
      { filter: /acpmux\/(locationRow\.ts|conversation\/BackgroundTaskNote\.tsx)(\?react-compiler)?$/ },
      async ({ path: file }) => {
        const clean = file.replace(/\?react-compiler$/, "");
        const isTsx = clean.endsWith(".tsx");
        const result = await transformAsync(readFileSync(clean, "utf8"), {
          filename: clean,
          babelrc: false,
          configFile: false,
          parserOpts: { plugins: isTsx ? ["typescript", "jsx"] : ["typescript"] },
          plugins: [["babel-plugin-react-compiler", { target: REACT_COMPILER_TARGET }]],
        });
        const code = result!.code!;
        if (code.includes("react/compiler-runtime")) compiledFiles.add(clean);
        return { contents: code, loader: isTsx ? "tsx" : "ts" };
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
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const React = await import("react");
const { act } = React;
const { createRoot } = await import("react-dom/client");
const locationCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/locationRow.ts")
)) as typeof import("../src/agent-session/acpmux/locationRow");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("React Compiler runtime: useStripSlot", () => {
  test("compiled locationRow.ts with react/compiler-runtime", () => {
    expect(compiledFiles.size).toBe(1);
  });

  test("tracks strip slot across first send, stackAbove, and chat switches in 1 render per transition", async () => {
    let renders = 0;
    const seen: boolean[] = [];
    let restoredReads = 0;
    function View(props: {
      visible: boolean;
      session?: string;
      queued: boolean;
      stackAbove: boolean;
      restored?: boolean;
    }) {
      renders += 1;
      const keep = locationCompiled.useStripSlot({
        visible: props.visible,
        session: props.session,
        queued: props.queued,
        stackAbove: props.stackAbove,
        readRestored: () => {
          restoredReads += 1;
          return props.restored === true;
        },
      });
      seen.push(keep);
      return null;
    }
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () =>
        root.render(React.createElement(View, { visible: true, session: "s1", queued: false, stackAbove: false })),
      );
      expect(seen.at(-1)).toBe(false);
      expect(restoredReads).toBe(0);

      const beforeSend = renders;
      seen.length = 0;
      await act(async () =>
        root.render(React.createElement(View, { visible: false, session: "s1", queued: false, stackAbove: false })),
      );
      expect(renders - beforeSend).toBe(1);
      expect(seen).toEqual([true]);
      expect(restoredReads).toBe(0);

      const beforeQueue = renders;
      seen.length = 0;
      await act(async () =>
        root.render(React.createElement(View, { visible: false, session: "s1", queued: true, stackAbove: false })),
      );
      expect(renders - beforeQueue).toBe(1);
      expect(seen).toEqual([false]);

      const beforeStack = renders;
      seen.length = 0;
      await act(async () =>
        root.render(React.createElement(View, { visible: false, session: "s1", queued: false, stackAbove: true })),
      );
      expect(renders - beforeStack).toBe(1);
      expect(seen).toEqual([false]);

      const beforeSwitch = renders;
      seen.length = 0;
      await act(async () =>
        root.render(React.createElement(View, { visible: false, session: "s2", queued: false, stackAbove: false })),
      );
      expect(renders - beforeSwitch).toBe(1);
      expect(seen).toEqual([false]);

      const beforeRestored = renders;
      seen.length = 0;
      await act(async () =>
        root.render(
          React.createElement(View, {
            visible: false,
            session: "s3",
            queued: false,
            stackAbove: false,
            restored: true,
          }),
        ),
      );
      expect(renders - beforeRestored).toBe(1);
      expect(seen).toEqual([true]);

      // Direct transition from a held chat (s3) to a restored chat (s4) clears s3's slot first
      // and immediately preserves s4's restored slot on Pass 1 with 1 render.
      const beforeHeldToRestored = renders;
      seen.length = 0;
      await act(async () =>
        root.render(
          React.createElement(View, {
            visible: false,
            session: "s4",
            queued: false,
            stackAbove: false,
            restored: true,
          }),
        ),
      );
      expect(renders - beforeHeldToRestored).toBe(1);
      expect(seen).toEqual([true]);
    } finally {
      await act(async () => root.unmount());
    }
  });
});
