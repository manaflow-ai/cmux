// l10n-allow-file: unit and React Compiler runtime tests for chat-switch/send single-render hooks.
// Verifies that compiled useChatCloudEnvironment, useSettledItems, useSentPrompts, useStableUrls,
// and useCheckpoints preserve live commit-only reads and render once per switch/send with zero
// render-phase setState retries or post-paint stale-drawer flashes.
import { afterAll, describe, expect, jest, test } from "bun:test";
import { plugin } from "bun";
import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";
import { transformAsync } from "@babel/core";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { teardownDom } from "./support/domTeardown";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

const compiledFiles = new Set<string>();

plugin({
  name: "react-compiler-switch-hooks-wave1",
  setup(build) {
    build.onLoad(
      {
        filter:
          /acpmux\/(chatCloudEnvironment\.ts|afterDelay\.ts|list\/useSentPrompts\.ts|session-info\/changesStatus\.ts|checkpoints\/controller\.tsx)(\?react-compiler)?$/,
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
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const React = await import("react");
const { act } = React;
const { createRoot } = await import("react-dom/client");
const cloudEnvCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/chatCloudEnvironment.ts")
)) as typeof import("../src/agent-session/acpmux/chatCloudEnvironment");
const afterDelayCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/afterDelay.ts")
)) as typeof import("../src/agent-session/acpmux/afterDelay");
const sentPromptsCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/list/useSentPrompts.ts")
)) as typeof import("../src/agent-session/acpmux/list/useSentPrompts");
const changesStatusCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/session-info/changesStatus.ts")
)) as typeof import("../src/agent-session/acpmux/session-info/changesStatus");
const checkpointsCompiled = (await import(
  compiledHref("../src/agent-session/acpmux/checkpoints/controller.tsx")
)) as typeof import("../src/agent-session/acpmux/checkpoints/controller");
const { checkpointStrings } = await import("../src/agent-session/acpmux/checkpoints/strings");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("React Compiler runtime: chat-switch & send single-render hooks", () => {
  test("compiled all five hook modules with react/compiler-runtime", () => {
    expect(compiledFiles.size).toBe(5);
  });

  test("compiled useChatCloudEnvironment switches chats in 1 render and resets picks on Frame 1", async () => {
    let renders = 0;
    const seen: { chat: string; current: string }[] = [];
    let pickFn: ((id: string) => void) | undefined;
    function View({ chat }: { chat: string }) {
      renders += 1;
      const env = cloudEnvCompiled.useChatCloudEnvironment(chat);
      pickFn = env.pick.onPick;
      seen.push({ chat, current: env.pick.current });
      return null;
    }
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () => root.render(React.createElement(View, { chat: "c-a" })));
      const beforeIdle = renders;
      await act(async () => root.render(React.createElement(View, { chat: "c-b" })));
      expect(renders - beforeIdle).toBe(1);
      expect(seen.at(-1)).toEqual({ chat: "c-b", current: "auto" });

      await act(async () => pickFn?.("env-prod"));
      expect(seen.at(-1)).toEqual({ chat: "c-b", current: "env-prod" });

      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { chat: "c-c" })));
      expect(seen[0]).toEqual({ chat: "c-c", current: "auto" });

      const beforeBack = renders;
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { chat: "c-b" })));
      expect(renders - beforeBack).toBe(1);
      expect(seen).toEqual([{ chat: "c-b", current: "auto" }]);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("compiled useSettledItems switches scopes and prunes removed items in 1 render, and reveals matured transients", async () => {
    let renders = 0;
    const seen: string[][] = [];
    const getId = (item: { id: string }) => item.id;
    function View({ items, scopeKey }: { items: readonly { id: string }[]; scopeKey: string }) {
      renders += 1;
      const shown = afterDelayCompiled.useSettledItems(items, getId, scopeKey, 20);
      seen.push(shown.map((x) => x.id));
      return null;
    }
    jest.useFakeTimers();
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () => root.render(React.createElement(View, { items: [{ id: "a1" }], scopeKey: "s-a" })));
      expect(seen.at(-1)).toEqual(["a1"]);

      // Scope switch shows new scope items immediately on Pass 1 in 1 render.
      const beforeSwitch = renders;
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { items: [{ id: "b1" }], scopeKey: "s-b" })));
      expect(renders - beforeSwitch).toBe(1);
      expect(seen).toEqual([["b1"]]);

      // Adding a new transient item holds it until delay elapses, then reveals it.
      const beforeAdd = renders;
      seen.length = 0;
      await act(async () =>
        root.render(React.createElement(View, { items: [{ id: "b1" }, { id: "b2" }], scopeKey: "s-b" })),
      );
      expect(renders - beforeAdd).toBe(1);
      expect(seen).toEqual([["b1"]]);

      await act(async () => {
        jest.advanceTimersByTime(45);
      });
      expect(seen.at(-1)).toEqual(["b1", "b2"]);

      // Removing b2 prunes it in 1 render so re-adding b2 later waits again.
      const beforeRemove = renders;
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { items: [{ id: "b1" }], scopeKey: "s-b" })));
      expect(renders - beforeRemove).toBe(1);
      expect(seen).toEqual([["b1"]]);

      const beforeReadd = renders;
      seen.length = 0;
      await act(async () =>
        root.render(React.createElement(View, { items: [{ id: "b1" }, { id: "b2" }], scopeKey: "s-b" })),
      );
      expect(renders - beforeReadd).toBe(1);
      expect(seen).toEqual([["b1"]]);
    } finally {
      jest.useRealTimers();
      await act(async () => root.unmount());
    }
  });

  test("compiled useSentPrompts reconciles sends and chat switches in 1 render", async () => {
    let renders = 0;
    const seen: string[][] = [];
    const userRow = (id: string): AcpmuxRow => ({ id, kind: "user", at: 1, text: id, version: 1 });
    function View({ rows, sends, switched }: { rows: readonly AcpmuxRow[]; sends: number; switched: boolean }) {
      renders += 1;
      const ids = sentPromptsCompiled.useSentPrompts(rows, sends, switched);
      seen.push([...ids]);
      return null;
    }
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      const r1 = [userRow("u1")];
      await act(async () => root.render(React.createElement(View, { rows: r1, sends: 0, switched: false })));
      expect(seen.at(-1)).toEqual([]);

      // Prompt sent + lands in 1 render.
      const beforeSend = renders;
      seen.length = 0;
      await act(async () =>
        root.render(React.createElement(View, { rows: [...r1, userRow("u2")], sends: 1, switched: false })),
      );
      expect(renders - beforeSend).toBe(1);
      expect(seen).toEqual([["u2"]]);

      // Chat switch clears sent prompt ids in 1 render.
      const beforeSwitch = renders;
      seen.length = 0;
      await act(async () =>
        root.render(React.createElement(View, { rows: [userRow("other")], sends: 1, switched: true })),
      );
      expect(renders - beforeSwitch).toBe(1);
      expect(seen).toEqual([[]]);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("compiled useStableUrls preserves identity and updates in 1 render", async () => {
    let renders = 0;
    const results: (readonly string[])[] = [];
    function View({ prs }: { prs?: readonly { readonly url: string }[] }) {
      renders += 1;
      results.push(changesStatusCompiled.useStableUrls(prs));
      return null;
    }
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () =>
        root.render(React.createElement(View, { prs: [{ url: "https://github.com/a/b/pull/1" }] })),
      );
      const first = results.at(-1)!;
      expect(first).toEqual(["https://github.com/a/b/pull/1"]);
      // Same URLs in a new array reuse the exact same array reference in 1 render.
      const beforeSame = renders;
      await act(async () =>
        root.render(React.createElement(View, { prs: [{ url: "https://github.com/a/b/pull/1" }] })),
      );
      expect(renders - beforeSame).toBe(1);
      expect(results.at(-1)).toBe(first);
      // Changed URLs update immediately in 1 render.
      const beforeChanged = renders;
      await act(async () =>
        root.render(
          React.createElement(View, {
            prs: [{ url: "https://github.com/a/b/pull/1" }, { url: "https://github.com/a/b/pull/2" }],
          }),
        ),
      );
      expect(renders - beforeChanged).toBe(1);
      expect(results.at(-1)).toEqual(["https://github.com/a/b/pull/1", "https://github.com/a/b/pull/2"]);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("compiled useCheckpoints closes open review drawer synchronously on Frame 1 when switching targets", async () => {
    const seen: { sessionId: string; open: boolean }[] = [];
    let showFn: (() => void) | undefined;
    const strings = checkpointStrings();
    const request = async (op: string) => {
      if (op === "git.capabilities") return { checkpoints: true };
      return { repository_id: "r1", worktree_id: "w1", checkpoints: [], next_cursor: null, candidates: [] };
    };
    function View({ sessionId }: { sessionId: string }) {
      const cp = checkpointsCompiled.useCheckpoints({
        request,
        target: { cwd: "/repo", sessionId, hostKind: "local" },
        online: true,
        strings,
      });
      showFn = cp.show;
      seen.push({ sessionId, open: cp.open });
      return null;
    }
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () => root.render(React.createElement(View, { sessionId: "chat-a" })));
      await act(async () => showFn?.());
      expect(seen.at(-1)).toEqual({ sessionId: "chat-a", open: true });

      // Switching chats closes the review drawer on Pass 1 with zero stale-drawer flash.
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { sessionId: "chat-b" })));
      expect(seen[0]).toEqual({ sessionId: "chat-b", open: false });

      // Returning to chat-a does not resurrect the previously open drawer.
      seen.length = 0;
      await act(async () => root.render(React.createElement(View, { sessionId: "chat-a" })));
      expect(seen[0]).toEqual({ sessionId: "chat-a", open: false });
    } finally {
      await act(async () => root.unmount());
    }
  });
});
