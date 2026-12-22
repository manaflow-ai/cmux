// l10n-allow-file: test fixture prompts, not shipped UI.
import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import type { AcpmuxRow } from "../model";
import { Window } from "happy-dom";

function setupDom() {
  const prevAct = Object.getOwnPropertyDescriptor(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
  const win = new Window({ url: "http://localhost/" });
  const prev = new Map<string, PropertyDescriptor | undefined>();
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "HTMLDivElement",
    "Element",
    "Node",
    "Event",
    "CustomEvent",
    "WheelEvent",
    "MouseEvent",
    "PointerEvent",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "localStorage",
  ];
  for (const key of keys) {
    prev.set(key, Object.getOwnPropertyDescriptor(globalThis, key));
    const value =
      key === "requestAnimationFrame"
        ? (cb: FrameRequestCallback) => setTimeout(() => cb(performance.now()), 0)
        : key === "cancelAnimationFrame"
          ? (id: number) => clearTimeout(id)
          : (win as unknown as Record<string, unknown>)[key];
    Object.defineProperty(globalThis, key, { configurable: true, writable: true, value });
  }
  return () => {
    if (prevAct) Object.defineProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT", prevAct);
    else delete (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT;
    for (const [key, desc] of prev) {
      if (desc) Object.defineProperty(globalThis, key, desc);
      else delete (globalThis as Record<string, unknown>)[key];
    }
    win.close();
  };
}

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()?.();
});

describe("useSentPrompts", () => {
  test("preserves sent-prompt identity across local-<promptId> to canonical user-<seq> swap and session adoption", async () => {
    cleanups.push(setupDom());
    const { useSentPrompts } = await import("./useSentPrompts");

    let latest: ReadonlySet<string> = new Set();
    function Harness(props: { rows: readonly AcpmuxRow[]; sends: number; switched: boolean }) {
      latest = useSentPrompts(props.rows, props.sends, props.switched);
      return null;
    }

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);

    const local1: AcpmuxRow = {
      id: "local-p1",
      promptId: "p1",
      version: 1,
      at: 1000,
      kind: "user",
      text: "Hello",
      pending: true,
    };

    try {
      await act(async () => {
        root.render(<Harness rows={[local1]} sends={1} switched={false} />);
      });
      expect(latest.has("local-p1")).toBe(true);
      expect(latest.has("p1")).toBe(true);

      // Session adoption (`switched && !tookSession` is false): must NOT wipe sentPromptIds
      await act(async () => {
        root.render(<Harness rows={[local1]} sends={1} switched={false} />);
      });
      expect(latest.has("local-p1")).toBe(true);

      // Canonical `user-42` replaces `local-p1` with `sends` unchanged (pendingCount === 0)
      const canonical1: AcpmuxRow = {
        id: "user-42",
        promptId: "p1",
        version: 2,
        at: 1000,
        kind: "user",
        text: "Hello",
      };
      await act(async () => {
        root.render(<Harness rows={[canonical1]} sends={1} switched={false} />);
      });
      expect(latest.has("user-42")).toBe(true);
      expect(latest.has("p1")).toBe(true);

      // Second send arrives with `delivery.promptId`
      const local2: AcpmuxRow = {
        id: "local-p2",
        version: 1,
        at: 2000,
        kind: "user",
        text: "Second",
        pending: true,
        delivery: { state: "sending", promptId: "p2" },
      };
      await act(async () => {
        root.render(<Harness rows={[canonical1, local2]} sends={2} switched={false} />);
      });
      expect(latest.has("local-p2")).toBe(true);
      expect(latest.has("p2")).toBe(true);

      // Canonical swap for second send + third send arriving in same render: alias must not steal pending count
      const canonical2: AcpmuxRow = {
        id: "user-43",
        version: 2,
        at: 2000,
        kind: "user",
        text: "Second",
        delivery: { state: "accepted", promptId: "p2" },
      };
      const local3: AcpmuxRow = {
        id: "local-p3",
        promptId: "p3",
        version: 1,
        at: 3000,
        kind: "user",
        text: "Third",
        pending: true,
      };
      await act(async () => {
        root.render(<Harness rows={[canonical1, canonical2, local3]} sends={3} switched={false} />);
      });
      expect(latest.has("user-43")).toBe(true);
      expect(latest.has("local-p3")).toBe(true);

      // Genuine chat switch (`switched = true`) clears sentPromptIds
      await act(async () => {
        root.render(<Harness rows={[canonical1]} sends={3} switched={true} />);
      });
      expect(latest.size).toBe(0);
    } finally {
      await act(async () => {
        root.unmount();
      });
      host.remove();
    }
  });
});
