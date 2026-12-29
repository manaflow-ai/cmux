import { afterAll, afterEach, beforeAll, describe, expect, jest, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { runBoardFixture } from "./fixtures";
import type { RunBoardSnapshot } from "./model";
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
  jest.useRealTimers();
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

describe("RunBoard, CompareRunBoard, and TimelineRunBoard session & run-switch guards", () => {
  for (const [name, Board] of [
    ["RunBoard", RunBoard],
    ["CompareRunBoard", CompareRunBoard],
    ["TimelineRunBoard", TimelineRunBoard],
  ] as const) {
    test(`${name} resets board on run switch, ignores stale run-1 replay, and applies fresh run-2 replay`, async () => {
      jest.useFakeTimers();
      const requestedRuns: string[] = [];
      const resolvers = new Map<string, (value: RunBoardSnapshot) => void>();
      const client = {
        getSnapshot: (runId: string) => {
          requestedRuns.push(runId);
          return new Promise<RunBoardSnapshot>((resolve) => {
            resolvers.set(runId, resolve);
          });
        },
        getEvents: async () => ({ events: [] }),
      } as unknown as RunApiClient;

      const run1: RunBoardSnapshot = { ...runBoardFixture, id: "run-1", title: "Initial Run One", cursor: "10" };
      const run2: RunBoardSnapshot = { ...runBoardFixture, id: "run-2", title: "Initial Run Two", cursor: "10" };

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
      expect(container.textContent).toContain("Initial Run One");

      // Advance fake timers so useAutoRetry actually launches run-1's replay
      await act(async () => {
        jest.advanceTimersByTime(30_000);
        await Promise.resolve();
      });
      expect(requestedRuns).toEqual(["run-1"]);
      expect(resolvers.has("run-1")).toBe(true);

      // Switch to run-2 on the same client while run-1's replay is still in-flight
      await act(async () => {
        root?.render(
          <StrictMode>
            <Board snapshot={run2} client={client} disconnected />
          </StrictMode>,
        );
      });
      expect(container.textContent).toContain("Initial Run Two");
      expect(container.textContent).not.toContain("Initial Run One");

      // Advance fake timers so run-2 launches its own replay without being blocked by run-1
      await act(async () => {
        jest.advanceTimersByTime(30_000);
        await Promise.resolve();
      });
      expect(requestedRuns).toEqual(["run-1", "run-2"]);
      expect(resolvers.has("run-2")).toBe(true);

      // Stale run-1 replay settles late — must NOT overwrite run-2
      await act(async () => {
        resolvers.get("run-1")?.({ ...run1, title: "Stale Run One", cursor: "99" });
        for (let i = 0; i < 6; i++) await Promise.resolve();
      });
      expect(container.textContent).not.toContain("Stale Run One");
      expect(container.textContent).toContain("Initial Run Two");

      // Fresh run-2 replay settles — must update board to fresh run-2 title
      await act(async () => {
        resolvers.get("run-2")?.({ ...run2, title: "Fresh Run Two", cursor: "99" });
        for (let i = 0; i < 6; i++) await Promise.resolve();
      });
      expect(container.textContent).toContain("Fresh Run Two");
    });

    test(`${name} ignores stale attach and approve callbacks settling after a run switch`, async () => {
      let rejectAttach!: (error: Error) => void;
      let resolveApprove!: () => void;
      const run1: RunBoardSnapshot = { ...runBoardFixture, id: "run-1", title: "Run One", cursor: "10" };
      const run2: RunBoardSnapshot = { ...runBoardFixture, id: "run-2", title: "Run Two", cursor: "10" };

      const onAttach = () =>
        new Promise<undefined>((_resolve, reject) => {
          rejectAttach = reject;
        });
      const onApprove = () =>
        new Promise<void>((resolve) => {
          resolveApprove = resolve;
        });

      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);
      await act(async () => {
        root?.render(
          <StrictMode>
            <Board snapshot={run1} onAttach={onAttach} onApprove={onApprove} />
          </StrictMode>,
        );
      });

      // Start attach on run-1, then switch to run-2 before it rejects
      const attachBtn = [...container.querySelectorAll<HTMLButtonElement>("button")].find((b) =>
        /attach/i.test(b.textContent ?? ""),
      )!;
      expect(attachBtn).toBeDefined();
      await act(async () => {
        attachBtn.click();
      });

      await act(async () => {
        root?.render(
          <StrictMode>
            <Board snapshot={run2} onAttach={onAttach} onApprove={onApprove} />
          </StrictMode>,
        );
      });
      await act(async () => {
        rejectAttach(new Error("old run attach failed"));
        for (let i = 0; i < 6; i++) await Promise.resolve();
      });
      const main = container.querySelector<HTMLElement>("main")!;
      expect(main.getAttribute("data-attach-state")).toBe("idle");
      expect(main.getAttribute("data-api-error")).toBe("");

      // Start approve on run-2, then switch back to run-1 before it resolves
      const reviewCheckbox = container.querySelector<HTMLInputElement>('input[type="checkbox"]')!;
      expect(reviewCheckbox).not.toBeNull();
      await act(async () => {
        reviewCheckbox.click();
      });
      const approveBtn = [...container.querySelectorAll<HTMLButtonElement>("button")].find((b) =>
        /approve/i.test(b.textContent ?? ""),
      )!;
      expect(approveBtn).toBeDefined();
      await act(async () => {
        approveBtn.click();
      });

      await act(async () => {
        root?.render(
          <StrictMode>
            <Board snapshot={run1} onAttach={onAttach} onApprove={onApprove} />
          </StrictMode>,
        );
      });
      await act(async () => {
        resolveApprove();
        for (let i = 0; i < 6; i++) await Promise.resolve();
      });
      expect(main.getAttribute("data-approved")).toBe("");
    });
  }
});
