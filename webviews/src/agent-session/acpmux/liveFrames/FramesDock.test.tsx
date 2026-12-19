import { afterAll, afterEach, beforeEach, expect, jest, mock, test } from "bun:test";
import { Window } from "happy-dom";
import { act, type ReactElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { TurnFrame } from "./turnFrames";

let enabled = true;
mock.module("../chatDisplay", () => ({ useFramesPreviewOn: () => enabled }));
mock.module("../i18n", () => ({ useT: () => (key: string) => key }));
const { FramesDock } = await import("./FramesDock");

const window = new Window();
const globals = {
  window,
  document: window.document,
  localStorage: window.localStorage,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const previous = Object.keys(globals).map((key) => [key, Object.getOwnPropertyDescriptor(globalThis, key)] as const);
for (const [key, value] of Object.entries(globals)) {
  Object.defineProperty(globalThis, key, { configurable: true, writable: true, value });
}

let container: HTMLDivElement;
let root: Root;

beforeEach(() => {
  enabled = true;
  window.localStorage.clear();
  jest.useFakeTimers();
  container = document.createElement("div");
  document.body.appendChild(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
  jest.useRealTimers();
});

afterAll(() => {
  for (const [key, descriptor] of previous) {
    if (descriptor) Object.defineProperty(globalThis, key, descriptor);
    else Reflect.deleteProperty(globalThis, key);
  }
});

const image = "data:image/png;base64,AAAA";
const frame: TurnFrame = {
  index: 0,
  trigger: "edit",
  at: 1,
  thumb: image,
  full: image,
  width: 10,
  height: 10,
  distance: 0,
};
const render = async (element: ReactElement) => {
  await act(async () => root.render(element));
};
const tick = async () => {
  await act(async () => {
    jest.advanceTimersByTime(1500);
  });
};

test("an active turn discovers the first frame after initially receiving nothing", async () => {
  const requests: number[] = [];
  const latest = async (since: number) => {
    requests.push(since);
    return requests.length === 1 ? { seq: since } : { seq: 4, frame };
  };

  await render(<FramesDock pane="pane" latest={latest} working />);
  expect(requests).toEqual([0]);
  expect(container.querySelector("img")).toBeNull();
  await tick();
  expect(requests).toEqual([0, 0]);
  expect(container.querySelector("img")?.getAttribute("src")).toBe(image);
  await render(<FramesDock pane="pane" latest={latest} working={false} />);
  await tick();
  expect(requests).toEqual([0, 0]);
});

test("a turn starting after an empty idle read discovers its first frame", async () => {
  const requests: number[] = [];
  const latest = async (since: number) => {
    requests.push(since);
    return requests.length < 3 ? { seq: since } : { seq: 4, frame };
  };

  await render(<FramesDock pane="pane" latest={latest} working={false} />);
  await tick();
  expect(requests).toEqual([0]);
  await render(<FramesDock pane="pane" latest={latest} working />);
  expect(requests).toEqual([0, 0]);
  expect(container.querySelector("img")).toBeNull();
  await tick();
  expect(requests).toEqual([0, 0, 0]);
  expect(container.querySelector("img")?.getAttribute("src")).toBe(image);
});

test("hiding a preview stops polling during the current turn", async () => {
  const requests: number[] = [];
  const latest = async (since: number) => {
    requests.push(since);
    return since === 0 ? { seq: 4, frame } : { seq: since };
  };

  await render(<FramesDock pane="pane" latest={latest} working />);
  const hide = container.querySelector<HTMLButtonElement>('[aria-label="managed.hide"]');
  expect(hide).not.toBeNull();
  await act(async () => hide?.click());
  const readCount = requests.length;
  await tick();
  expect(container.querySelector("img")).toBeNull();
  expect(requests.length).toBe(readCount);
});

test("the disabled preview setting prevents both discovery and polling", async () => {
  enabled = false;
  let reads = 0;
  const latest = async (since: number) => {
    reads += 1;
    return { seq: since };
  };
  await render(<FramesDock pane="pane" latest={latest} working />);
  await tick();
  expect(reads).toBe(0);
  expect(container.querySelector("img")).toBeNull();
});

test("an active discovery never overlaps a pending first read", async () => {
  let finish!: (reply: { seq: number }) => void;
  const pending = new Promise<{ seq: number }>((resolve) => {
    finish = resolve;
  });
  const requests: number[] = [];
  const latest = async (since: number) => {
    requests.push(since);
    return requests.length === 1 ? pending : { seq: 4, frame };
  };

  await render(<FramesDock pane="pane" latest={latest} working />);
  await tick();
  expect(requests).toEqual([0]);
  await act(async () => finish({ seq: 0 }));
  await tick();
  expect(requests).toEqual([0, 0]);
  expect(container.querySelector("img")?.getAttribute("src")).toBe(image);
});

test("replacing a source while its first frame is pending ignores the retired result", async () => {
  let finish!: (reply: { seq: number; frame: TurnFrame }) => void;
  const old = () =>
    new Promise<{ seq: number; frame: TurnFrame }>((resolve) => {
      finish = resolve;
    });
  const newer = async () => ({ seq: 5, frame: { ...frame, full: "data:image/png;base64,BBBB" } });

  await render(<FramesDock pane="first" latest={old} working />);
  await render(<FramesDock pane="second" latest={newer} working />);
  await act(async () => finish({ seq: 4, frame }));
  expect(container.querySelector("img")?.getAttribute("src")).toBe("data:image/png;base64,BBBB");
});
