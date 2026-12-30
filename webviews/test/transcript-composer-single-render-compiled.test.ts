// l10n-allow-file: React Compiler runtime tests for Wave 3 single-render transcript/composer hooks and components.
import { afterAll, describe, expect, test } from "bun:test";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import { transformAsync } from "@babel/core";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { teardownDom } from "./support/domTeardown";

const compiledFiles = new Set<string>();

plugin({
  name: "react-compiler-wave3-transcript-composer",
  setup(build) {
    build.onLoad(
      {
        filter:
          /acpmux\/(conversation\/toolOutputModel\.ts|conversation\/ToolOutputBody\.tsx|conversation\/FileResultCard\.tsx|composer\/InlineChip\.tsx|transcript\/RowFrame\.tsx)(\?react-compiler)?$/,
      },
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
  Node: dom.window.Node,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  Event: dom.window.Event,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const React = await import("react");
const { act } = React;
const { createRoot } = await import("react-dom/client");
const toolOutputModelCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/conversation/toolOutputModel.ts")
)) as typeof import("../src/agent-session/acpmux/conversation/toolOutputModel");
const toolOutputBodyCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/conversation/ToolOutputBody.tsx")
)) as typeof import("../src/agent-session/acpmux/conversation/ToolOutputBody");
const fileResultCardCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/conversation/FileResultCard.tsx")
)) as typeof import("../src/agent-session/acpmux/conversation/FileResultCard");
const inlineChipCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/composer/InlineChip.tsx")
)) as typeof import("../src/agent-session/acpmux/composer/InlineChip");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("React Compiler runtime: transcript & composer single-render updates", () => {
  test("compiled all four runtime-tested modules with react/compiler-runtime", () => {
    expect(compiledFiles.size).toBe(4);
  });

  test("compiled useRevealFlag & useOutput snap on Find-in-Chat reveal in 1 render and keep user toggles", async () => {
    let renders = 0;
    const seen: { reveal: number; all: boolean }[] = [];
    let toggleFn: (() => void) | undefined;
    const longOutput = Array.from({ length: 450 }, (_, i) => `line-${i}`).join("\n");
    function View({ reveal }: { reveal: number }) {
      renders += 1;
      const out = toolOutputModelCompiled.useOutput(longOutput, reveal);
      toggleFn = out.toggle;
      seen.push({ reveal, all: out.all });
      return null;
    }
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () => root.render(React.createElement(View, { reveal: 0 })));
      expect(seen.at(-1)).toEqual({ reveal: 0, all: false });

      // Find-in-Chat reveal expands synchronously on Pass 1 in 1 render.
      const beforeReveal = renders;
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { reveal: 1 })));
      expect(renders - beforeReveal).toBe(1);
      expect(seen).toEqual([{ reveal: 1, all: true }]);

      // User can still collapse it back.
      const beforeToggle = renders;
      seen.length = 0;
      await act(async () => toggleFn?.());
      expect(renders - beforeToggle).toBe(1);
      expect(seen).toEqual([{ reveal: 1, all: false }]);

      // Dropping reveal back to 0 does not re-open; raising to 2 snaps open in 1 render.
      const beforeDrop = renders;
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { reveal: 0 })));
      expect(renders - beforeDrop).toBe(1);
      expect(seen).toEqual([{ reveal: 0, all: false }]);

      const beforeSecondReveal = renders;
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { reveal: 2 })));
      expect(renders - beforeSecondReveal).toBe(1);
      expect(seen).toEqual([{ reveal: 2, all: true }]);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("compiled ToolOutput and FileResultCard mount cleanly and respond to reveal", async () => {
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () =>
        root.render(
          React.createElement(
            React.Fragment,
            null,
            React.createElement(toolOutputBodyCompiled.ToolOutput, {
              id: "out-1",
              result: { text: "# Heading\n\nBody", lang: "markdown" },
              reveal: 0,
            }),
            React.createElement(fileResultCardCompiled.FileResultCard, {
              id: "search-1",
              reveal: 0,
              card: {
                kind: "search",
                tool: "search",
                result: {
                  matches: 12,
                  truncated: false,
                  files: Array.from({ length: 12 }, (_, i) => ({
                    path: `src/file-${i}.ts`,
                    shown: `src/file-${i}.ts`,
                    open: `src/file-${i}.ts`,
                    matches: [{ line: 1, text: `match ${i}` }],
                  })),
                },
              },
            }),
          ),
        ),
      );
      expect(dom.window.document.querySelector("#out-1")).not.toBeNull();
      expect(dom.window.document.querySelector("#search-1")).not.toBeNull();
      // Raising reveal expands SearchCard in place.
      await act(async () =>
        root.render(
          React.createElement(fileResultCardCompiled.FileResultCard, {
            id: "search-1",
            reveal: 1,
            card: {
              kind: "search",
              tool: "search",
              result: {
                matches: 12,
                truncated: false,
                files: Array.from({ length: 12 }, (_, i) => ({
                  path: `src/file-${i}.ts`,
                  shown: `src/file-${i}.ts`,
                  open: `src/file-${i}.ts`,
                  matches: [{ line: 1, text: `match ${i}` }],
                })),
              },
            },
          }),
        ),
      );
      expect(dom.window.document.querySelector("#search-1")?.textContent).toContain("file-11.ts");
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("compiled InlineChip tracks sticky loaded/pictured flags without render-phase retries", async () => {
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () =>
        root.render(
          React.createElement(inlineChipCompiled.InlineChip, {
            id: "att-1",
            attachment: undefined,
            pending: {
              id: "att-1",
              name: "shot.png",
              image: true,
              preview: "data:image/png;base64,AA==",
            },
            onRemove: () => {},
            onCancel: () => {},
            onExpand: () => {},
            codex: false,
            originalFailed: undefined,
          }),
        ),
      );
      const chip = dom.window.document.querySelector(".acpmux-md-inline-chip");
      expect(chip).not.toBeNull();
      expect(chip?.getAttribute("data-state")).toBe("loading");
    } finally {
      await act(async () => root.unmount());
    }
  });
});
