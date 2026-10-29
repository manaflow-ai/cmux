import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { BranchBasePicker, type BranchPickerPayload } from "../src/BranchBasePicker";
import type { DiffResult } from "../src/diff/generated/protocol";
import type { DiffTransport } from "../src/diff/transport";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM;
let root: Root;
let host: HTMLElement;
const picker: BranchPickerPayload = {
  repoRoot: "/sample/atlas",
  capabilityToken: "sample",
  headRef: "feature",
  currentRef: "main",
  currentReason: "default",
  confidence: "high",
  aheadBehind: null,
  refsURL: "/refs",
  regenerateURLTemplate: "/diff/{ref}",
};
const loaded: DiffResult = {
  type: "branches",
  value: {
    groups: [
      {
        id: "branches",
        label: "Branches",
        rows: [
          { ref: "main", label: "main" },
          { ref: "release", label: "release" },
        ],
      },
    ],
  },
};

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
  for (const [key, value] of Object.entries({
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    IS_REACT_ACT_ENVIRONMENT: true,
  })) {
    saved.set(key, scope[key]);
    scope[key] = value;
  }
  host = dom.window.document.getElementById("root")!;
});
afterEach(() => act(() => root?.unmount()));
afterAll(() => {
  dom.window.close();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
});
async function open() {
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
}
async function mount() {
  const pending = Promise.withResolvers<DiffResult>();
  let requests = 0;
  const selected: string[] = [];
  const transport: DiffTransport = {
    request: () => {
      requests++;
      return pending.promise;
    },
    subscribe: () => () => {},
    openResource: async () => new Response(),
    close: () => {},
  };
  root = createRoot(host);
  await act(async () =>
    root.render(
      <BranchBasePicker
        picker={picker}
        transport={transport}
        label={(key) => key}
        onNavigate={() => {}}
        onSelectBranchBase={(ref) => selected.push(ref)}
      />,
    ),
  );
  await open();
  return { pending, selected, requests: () => requests };
}
const list = () => dom.window.document.querySelector('[role="listbox"]')!;

test("pending refs show noninteractive rows, then loaded options replace them", async () => {
  const { pending, selected } = await mount();
  expect(list().getAttribute("aria-busy")).toBe("true");
  expect(list().querySelectorAll(".base-picker-row").length).toBeGreaterThan(0);
  expect(list().querySelector('[role="option"],button,input,[tabindex]')).toBeNull();
  expect(dom.window.document.activeElement?.className).toBe("base-picker-input");
  await act(async () => pending.resolve(loaded));
  expect(list().getAttribute("aria-busy")).not.toBe("true");
  expect(list().querySelector(".base-picker-loading")).toBeNull();
  expect(list().querySelectorAll('[role="option"]').length).toBe(2);
  await act(async () =>
    list()
      .querySelectorAll('[role="option"]')[1]!
      .dispatchEvent(new dom.window.MouseEvent("mousedown", { bubbles: true })),
  );
  expect(selected).toEqual(["release"]);
});

test("an empty response replaces initial rows with the existing empty message", async () => {
  const { pending } = await mount();
  expect(list().querySelector(".base-picker-loading")).not.toBeNull();
  await act(async () => pending.resolve({ type: "branches", value: { groups: [] } }));
  expect(list().querySelector(".base-picker-loading")).toBeNull();
  expect(list().textContent).toBe("branchPickerNoMatches");
});

test("failure replaces initial rows with the existing error and reopening retries", async () => {
  const { pending, requests } = await mount();
  expect(list().querySelector(".base-picker-loading")).not.toBeNull();
  await act(async () => pending.reject(new Error("fixture fetch failure")));
  expect(list().textContent).toBe("branchPickerLoadFailed");
  expect(list().querySelector(".base-picker-loading")).toBeNull();
  await open();
  await open();
  expect(requests()).toBe(2);
});

test("reopening cached refs keeps options and does not request or show placeholders", async () => {
  const { pending, requests } = await mount();
  await act(async () => pending.resolve(loaded));
  await open();
  await open();
  expect(requests()).toBe(1);
  expect(list().querySelectorAll('[role="option"]').length).toBe(2);
  expect(list().querySelector(".base-picker-loading")).toBeNull();
});
