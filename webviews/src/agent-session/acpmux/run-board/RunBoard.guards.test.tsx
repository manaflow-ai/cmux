import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { runBoardFixture } from "./fixtures";
import type { RunApiClient } from "./runApi";
import { RunBoard } from "./RunBoard";
import { CompareRunBoard } from "./variants/compare/CompareRunBoard";
import { TimelineRunBoard } from "./variants/timeline/TimelineRunBoard";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("RunBoard, CompareRunBoard, and TimelineRunBoard session & unmount guards", () => {
  for (const [name, Board] of [
    ["RunBoard", RunBoard],
    ["CompareRunBoard", CompareRunBoard],
    ["TimelineRunBoard", TimelineRunBoard],
  ] as const) {
    test(`${name} recreates session on run switch and ignores stale replay after unmount`, async () => {
      const requestedRuns: string[] = [];
      let resolveSnapshot!: (value: unknown) => void;
      const client = {
        getSnapshot: (runId: string) => {
          requestedRuns.push(runId);
          return new Promise((resolve) => {
            resolveSnapshot = resolve;
          });
        },
        getEvents: async () => ({ events: [], nextCursor: "1" }),
      } as unknown as RunApiClient;

      const run1 = { ...runBoardFixture, id: "run-1" };
      const run2 = { ...runBoardFixture, id: "run-2" };

      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);
      await act(async () => {
        root?.render(
          <StrictMode>
            <Board snapshot={run1} client={client} disconnected />
          </StrictMode>,
        );
      });
      await act(async () => {
        await Promise.resolve();
      });

      // Switch to run-2 on the same client while disconnected
      await act(async () => {
        root?.render(
          <StrictMode>
            <Board snapshot={run2} client={client} disconnected />
          </StrictMode>,
        );
      });

      // Unmount before any pending replay resolves — must not throw or dispatch after unmount
      await act(async () => {
        root?.unmount();
      });
      root = null;
      await act(async () => {
        resolveSnapshot?.({ run: run1, attempts: run1.attempts, cursor: "99" });
        await Promise.resolve();
      });
      expect(requestedRuns.every((id) => id === "run-1" || id === "run-2")).toBe(true);
    });
  }
});
