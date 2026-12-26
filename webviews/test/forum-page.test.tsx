// ForumPage resets the reply draft when switching threads (so a draft for Thread A never leaks into
// Thread B) and does not re-fetch openThread when collapsing an already-expanded thread in stream layout.
import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { ForumPage } from "../src/pages/forum/ForumPage";
import { sampleSnapshot } from "../src/pages/forum/fixtures";
import generated from "../src/pages/forum/generated/strings.json";
import { createStrings } from "../src/pages/shared/i18n";
import { teardownDom } from "./support/domTeardown";

const strings = createStrings(generated);
const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "Event",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    Node: window.Node,
    Element: window.Element,
    HTMLElement: window.HTMLElement,
    Event: window.Event,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  host = window.document.getElementById("root")!;
});

beforeEach(() => {
  act(() => root?.unmount());
  root = undefined;
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

test("switching threads in columns layout clears the unsaved reply draft instead of leaking it to the next thread", async () => {
  const { createRoot } = await import("react-dom/client");
  const snapshot = sampleSnapshot();
  const openThreads = snapshot.threads.filter((t) => t.state !== "closed");
  expect(openThreads.length).toBeGreaterThanOrEqual(2);
  const [first, second] = openThreads;

  root = createRoot(host);
  act(() =>
    root!.render(
      <ForumPage
        snapshot={snapshot}
        strings={strings}
        layout="columns"
        now={Date.UTC(2026, 11, 1)}
        initialThread={first!.number}
      />,
    ),
  );

  const textarea = host.querySelector<HTMLTextAreaElement>(".forum-composer textarea")!;
  expect(textarea).not.toBeNull();
  act(() => {
    const setter = Object.getOwnPropertyDescriptor(window.HTMLTextAreaElement.prototype, "value")!.set!;
    setter.call(textarea, "Reply meant only for thread 1");
    textarea.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
  expect(host.querySelector<HTMLTextAreaElement>(".forum-composer textarea")?.value).toBe(
    "Reply meant only for thread 1",
  );

  // Click the second thread row in the list.
  const rows = [...host.querySelectorAll<HTMLButtonElement>(".forum-thread-row")];
  const secondRow = rows.find((row) => row.textContent?.includes(second!.title));
  expect(secondRow).toBeDefined();
  act(() => secondRow!.click());

  expect(host.querySelector<HTMLTextAreaElement>(".forum-composer textarea")?.value).toBe("");
});

test("collapsing an expanded thread in stream layout does not fire a redundant openThread fetch", async () => {
  const { createRoot } = await import("react-dom/client");
  const snapshot = sampleSnapshot();
  const opened: number[] = [];

  root = createRoot(host);
  act(() =>
    root!.render(
      <ForumPage
        snapshot={snapshot}
        strings={strings}
        layout="stream"
        now={Date.UTC(2026, 11, 1)}
        intents={{ openThread: (num) => opened.push(num) }}
      />,
    ),
  );

  const firstRow = host.querySelector<HTMLButtonElement>(".forum-thread-row")!;
  act(() => firstRow.click());
  expect(opened).toHaveLength(1);
  expect(host.querySelector(".forum-thread-inline")).not.toBeNull();

  // Clicking the already-open row collapses it without re-fetching.
  act(() => firstRow.click());
  expect(opened).toHaveLength(1);
  expect(host.querySelector(".forum-thread-inline")).toBeNull();
});
