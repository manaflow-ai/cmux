import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { createComments } from "./comments";
import { QueueScreen } from "./QueueScreen";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  dom.window.HTMLElement.prototype.scrollIntoView = () => {};
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const PR_ITEM = {
  id: "pr:https://example.com/acme/app/pull/412",
  kind: "pr",
  sessionId: "s-pr",
  title: "Add retry to upload client",
  harness: "claude",
  ask: "acme/app #412 is ready for review",
  at: Date.now() - 60_000,
  impact: 3,
  impactReasons: ["costUsd:1.10"],
  score: 3.3,
  prUrl: "https://example.com/acme/app/pull/412",
};

test("CommentBox ignores IME keyCode 229 and modified Enter/Escape chords, while plain Enter sends and plain Escape cancels", async () => {
  const container = installDom();
  const comments = createComments();
  const verdicts: Array<[string, string | undefined]> = [];

  await act(async () => {
    root = createRoot(container);
    root.render(
      <QueueScreen
        load={async () => ({ items: [PR_ITEM], now: Date.now() })}
        answer={async () => "answered"}
        verdict={async (_item, verdict, comment) => {
          verdicts.push([verdict, comment]);
        }}
        open={() => undefined}
        exportAudit={async () => 0}
        openReview={() => undefined}
        comments={comments}
      />,
    );
  });
  await act(async () => {});

  // Open the inline Request changes comment box via the row's Request changes button.
  const openChangesBox = () =>
    [...container.querySelectorAll<HTMLButtonElement>(".wq-answers .wq-button")].find(
      (b) => b.dataset.tone !== "allow",
    )!;
  await act(async () => openChangesBox().click());
  const field = () => container.querySelector<HTMLTextAreaElement>(".wq-comment-field");
  expect(field()).not.toBeNull();

  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field()!), "value")!.set!.call(field()!, "Needs a test");
    field()!.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });

  // IME keyCode 229 Enter and Escape must neither send nor cancel.
  for (const key of ["Enter", "Escape"]) {
    const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
    Object.defineProperty(event, "keyCode", { value: 229 });
    await act(async () => void field()!.dispatchEvent(event));
  }
  expect(verdicts).toEqual([]);
  expect(field()).not.toBeNull();

  // Modified Enter and Escape chords must neither send nor cancel and must bubble to ancestors.
  const bubbled: string[] = [];
  container.addEventListener("keydown", (event) => {
    if (event.metaKey || event.ctrlKey || event.altKey) bubbled.push(event.key);
  });
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }]) {
    for (const key of ["Enter", "Escape"]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...mod });
      await act(async () => void field()!.dispatchEvent(event));
      expect(event.defaultPrevented).toBe(false);
    }
  }
  expect(verdicts).toEqual([]);
  expect(field()).not.toBeNull();
  expect(bubbled.length).toBe(6);

  // Plain Escape cancels the comment box.
  await act(async () => {
    field()!.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }),
    );
  });
  expect(field()).toBeNull();

  // Reopen and press plain Enter: sends the comment.
  await act(async () => openChangesBox().click());
  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field()!), "value")!.set!.call(field()!, "Please add tests");
    field()!.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    field()!.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(verdicts).toEqual([["changes", "Please add tests"]]);
});
