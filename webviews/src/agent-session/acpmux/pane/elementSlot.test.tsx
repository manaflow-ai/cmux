// The dock and the toasts' top host arrive with the chat's first draw. Held in the pane's state, that
// arrival ran the whole pane again before the first paint (relaunch bench: one of 23 renders, about
// 30 ms). In a slot (elementSlot.ts) only the part that reads the box draws again.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "IS_REACT_ACT_ENVIRONMENT", "Node", "Element"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { url: "https://cmux.test/" });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    Node: window.Node,
    Element: window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
});

afterAll(async () => {
  await teardownDom(saved, { scope });
});

test("a box that arrives with a draw draws its reader again, not its owner", async () => {
  const { act, createElement, useLayoutEffect, useState } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { SlotElement, useElementSlot } = await import("./elementSlot");
  const renders = { owner: 0, reader: 0 };
  const seen: (string | null)[] = [];
  const watched: string[] = [];
  let show: (on: boolean) => void = () => undefined;
  function Owner() {
    renders.owner += 1;
    const [on, setOn] = useState(false);
    show = setOn;
    const slot = useElementSlot<HTMLDivElement>();
    useLayoutEffect(
      () =>
        slot.watch((box) => {
          watched.push(box ? box.className : "none");
          return () => watched.push("undone");
        }),
      [slot],
    );
    return createElement(
      "div",
      null,
      on ? createElement("div", { ref: slot.ref, className: "dock" }) : null,
      createElement(SlotElement<HTMLDivElement>, {
        slot,
        children: (box) => {
          renders.reader += 1;
          seen.push(box ? box.className : null);
          return null;
        },
      }),
    );
  }
  const root = createRoot(document.getElementById("root")!);
  await act(async () => root.render(createElement(Owner)));
  expect(renders).toEqual({ owner: 1, reader: 1 });
  await act(async () => show(true));
  // The owner drew once for its own change; the box's arrival drew the reader alone.
  expect(renders).toEqual({ owner: 2, reader: 3 });
  expect(seen).toEqual([null, null, "dock"]);
  await act(async () => show(false));
  expect(seen.at(-1)).toBe(null);
  expect(watched).toEqual(["none", "undone", "dock", "undone", "none"]);
  await act(async () => root.unmount());
  expect(watched.at(-1)).toBe("undone");
});
