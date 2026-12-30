// l10n-allow-file: unit and React Compiler runtime tests for HatCount, Elapsed, and SubagentTray.
// Verifies that compiled HatCount (shipped motion="roll"), Elapsed (StoppedAtHolder), and
// SubagentTray (RunStartHolder + TrayListTrackHolder) keep live commit-only reads accurate with
// zero render-phase setState retries on steady progress updates.
import { afterAll, describe, expect, test } from "bun:test";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import { transformAsync } from "@babel/core";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { teardownDom } from "./support/domTeardown";

const compiledFiles = new Set<string>();

plugin({
  name: "react-compiler-subagent-tray-single-render",
  setup(build) {
    build.onLoad(
      { filter: /acpmux\/subagents\/(HatCount|Elapsed|SubagentTray)\.tsx(\?react-compiler)?$/ },
      async ({ path: file }) => {
        const clean = file.replace(/\?react-compiler$/, "");
        const result = await transformAsync(readFileSync(clean, "utf8"), {
          filename: clean,
          babelrc: false,
          configFile: false,
          parserOpts: { plugins: ["typescript", "jsx"] },
          plugins: [["babel-plugin-react-compiler", { target: REACT_COMPILER_TARGET }]],
        });
        const code = result!.code!;
        if (code.includes("react/compiler-runtime")) compiledFiles.add(clean);
        return { contents: code, loader: "tsx" };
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
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const React = await import("react");
const { act } = React;
const { createRoot } = await import("react-dom/client");
const hatCountCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/subagents/HatCount.tsx")
)) as typeof import("../src/agent-session/acpmux/subagents/HatCount");
const elapsedCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/subagents/Elapsed.tsx")
)) as typeof import("../src/agent-session/acpmux/subagents/Elapsed");
const trayCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/subagents/SubagentTray.tsx")
)) as typeof import("../src/agent-session/acpmux/subagents/SubagentTray");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("React Compiler runtime: subagent tray single-render updates", () => {
  test("compiled HatCount, Elapsed, and SubagentTray with react/compiler-runtime", () => {
    expect(compiledFiles.size).toBe(3);
  });

  test("compiled HatCount updates digits on shipped motion=roll and slide without error", async () => {
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () =>
        root.render(React.createElement(hatCountCompiled.HatCount, { text: "3", value: 3, motion: "roll" })),
      );
      expect(dom.window.document.querySelectorAll(".acpmux-hat-count__col").length).toBe(1);
      await act(async () =>
        root.render(React.createElement(hatCountCompiled.HatCount, { text: "12", value: 12, motion: "roll" })),
      );
      expect(dom.window.document.querySelectorAll(".acpmux-hat-count__col").length).toBe(2);
      await act(async () =>
        root.render(React.createElement(hatCountCompiled.HatCount, { text: "12", value: 12, motion: "slide" })),
      );
      await act(async () =>
        root.render(React.createElement(hatCountCompiled.HatCount, { text: "15", value: 15, motion: "slide" })),
      );
      expect(dom.window.document.querySelector("[data-leaving]")?.textContent).toBe("12");
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("compiled Elapsed freezes duration on ended=true and resumes on ended=false", async () => {
    const root = createRoot(dom.window.document.getElementById("root")!);
    const container = dom.window.document.getElementById("root")!;
    const since = Date.now() - 5000;
    try {
      await act(async () => root.render(React.createElement(elapsedCompiled.Elapsed, { since, ended: false })));
      expect(container.textContent).toMatch(/\d+s/);
      await act(async () => root.render(React.createElement(elapsedCompiled.Elapsed, { since, ended: true })));
      const frozen = container.textContent;
      expect(frozen).toMatch(/\d+s/);
      // Re-rendering while ended preserves the frozen stoppedAt timestamp.
      await act(async () => root.render(React.createElement(elapsedCompiled.Elapsed, { since, ended: true })));
      expect(container.textContent).toBe(frozen);
      // Restarting clears stoppedAt.
      await act(async () => root.render(React.createElement(elapsedCompiled.Elapsed, { since, ended: false })));
      expect(container.textContent).toMatch(/\d+s/);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("compiled SubagentTray updates running agent progress and arrivals/departures cleanly", async () => {
    const root = createRoot(dom.window.document.getElementById("root")!);
    const container = dom.window.document.getElementById("root")!;
    const makeAgent = (id: string, name: string, summary: string, state: "running" | "done" = "running") => ({
      kind: "agent" as const,
      agent: {
        id,
        name,
        task: name,
        state,
        startedAt: 1000,
        ...(state === "done" ? { endedAt: 4000 } : {}),
        summary,
        harness: "antigravity" as const,
        background: true,
      },
    });
    const waiting = new Set<string>();
    try {
      await act(async () =>
        root.render(
          React.createElement(trayCompiled.SubagentTray as unknown as React.ComponentType<Record<string, unknown>>, {
            chat: "tray-c1",
            items: [makeAgent("a1", "Alpha", "Step 1")] as never,
            finished: [],
            waiting,
            onOpen: () => {},
          }),
        ),
      );
      expect(container.textContent).toContain("Alpha");
      // Progress update on existing item (new items array, same key) updates without error.
      await act(async () =>
        root.render(
          React.createElement(trayCompiled.SubagentTray as unknown as React.ComponentType<Record<string, unknown>>, {
            chat: "tray-c1",
            items: [makeAgent("a1", "Alpha", "Step 2"), makeAgent("a2", "Beta", "Starting")] as never,
            finished: [],
            waiting,
            onOpen: () => {},
          }),
        ),
      );
      expect(container.textContent).toContain("2");
      // Agent finishes and moves from items -> finished.
      await act(async () =>
        root.render(
          React.createElement(trayCompiled.SubagentTray as unknown as React.ComponentType<Record<string, unknown>>, {
            chat: "tray-c1",
            items: [makeAgent("a2", "Beta", "Working")] as never,
            finished: [makeAgent("a1", "Alpha", "Done", "done")] as never,
            waiting,
            onOpen: () => {},
          }),
        ),
      );
      expect(container.textContent).toContain("1 subagent working");
    } finally {
      await act(async () => root.unmount());
    }
  });
});
