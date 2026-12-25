import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { flushSync } from "react-dom";
import { createRoot } from "react-dom/client";
import { ChatFindBar } from "../src/agent-session/acpmux/conversation/ChatFindBar";
import { findMatches, useChatFind, type ChatFind } from "../src/agent-session/acpmux/conversation/chatFind";
import { assistant, user } from "../src/gallery/fixtures/acpmux";
import { settleReact } from "./support/domTeardown";

describe("Chat Find concurrent useDeferredValue behavior", () => {
  const scope = globalThis as Record<string, unknown>;
  const domKeys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "Node",
    "Event",
    "KeyboardEvent",
    "MouseEvent",
    "ResizeObserver",
    "MutationObserver",
    "IS_REACT_ACT_ENVIRONMENT",
  ] as const;
  const saved = domKeys.map((key) => [key, Object.getOwnPropertyDescriptor(scope, key)] as const);
  let dom: JSDOM;

  beforeAll(() => {
    dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true });
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      HTMLElement: dom.window.HTMLElement,
      Node: dom.window.Node,
      Event: dom.window.Event,
      KeyboardEvent: dom.window.KeyboardEvent,
      MouseEvent: dom.window.MouseEvent,
      ResizeObserver: class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
      MutationObserver: dom.window.MutationObserver,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
  });

  afterAll(async () => {
    await settleReact();
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(scope, key, descriptor);
      else delete scope[key];
    }
  });

  test("echoes keystrokes urgently while deferring match scanning and suppresses premature no-results flash", async () => {
    const rows = [
      user("first prompt with alpha", 1),
      assistant("second reply with target_needle once", 2),
      user("third prompt with target_needle twice", 3),
    ];
    let latest: ChatFind | undefined;

    function Harness() {
      const find = useChatFind(rows);
      latest = find;
      return find.open ? <ChatFindBar find={find} /> : null;
    }

    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    await act(async () => root.render(<Harness />));
    await act(async () => latest?.show());

    // Urgent commit via flushSync echoes the typed query immediately while keeping the scan deferred.
    const previousAct = scope.IS_REACT_ACT_ENVIRONMENT;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    try {
      flushSync(() => {
        latest?.setQuery("target_needle");
      });
      const input = host.querySelector<HTMLInputElement>(".acpmux-find input")!;
      expect(input.value).toBe("target_needle");
      expect(latest?.query).toBe("target_needle");
      expect(latest?.settledQuery).toBe("");
      expect(latest?.pending).toBe(true);
      // Do not flash no-results before the deferred scan finishes.
      expect(host.querySelector("[data-no-matches]")).toBeNull();
    } finally {
      scope.IS_REACT_ACT_ENVIRONMENT = previousAct;
    }

    // Once React settles the deferred render, matches and status match findMatches exactly,
    // anchored to the most recent match instead of jumping to the top of the chat.
    await act(async () => {});
    expect(latest?.pending).toBe(false);
    expect(latest?.settledQuery).toBe("target_needle");
    expect(latest?.matches).toEqual(findMatches(rows, "target_needle"));
    expect(latest?.matches.length).toBe(2);
    expect(latest?.active).toBe(1);

    await act(async () => latest?.next());
    expect(latest?.active).toBe(0);
    await act(async () => latest?.previous());
    expect(latest?.active).toBe(1);

    // Non-matching query settles to 0 matches and clears pending.
    await act(async () => latest?.setQuery("nonexistent_token_xyz"));
    expect(latest?.pending).toBe(false);
    expect(latest?.matches).toEqual([]);

    // Clearing the query resets cleanly.
    await act(async () => latest?.setQuery(""));
    expect(latest?.pending).toBe(false);
    expect(latest?.matches).toEqual([]);

    act(() => root.unmount());
  });
});
