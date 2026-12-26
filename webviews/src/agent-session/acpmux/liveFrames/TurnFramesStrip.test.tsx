import { afterAll, afterEach, beforeEach, expect, mock, test } from "bun:test";
import { Window } from "happy-dom";
import { act, type ReactElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { ImageViewerContext } from "../conversation/imageViewerContext";
import { TurnFramesContext } from "./framesCache";
import type { TurnFrame, TurnFramesReader } from "./turnFrames";

mock.module("../i18n", () => ({ useT: () => (key: string) => key }));
const { TurnFramesStrip } = await import("./TurnFramesStrip");

const window = new Window();
const globals = { window, document: window.document, IS_REACT_ACT_ENVIRONMENT: true };
const previous = Object.keys(globals).map((key) => [key, Object.getOwnPropertyDescriptor(globalThis, key)] as const);
for (const [key, value] of Object.entries(globals)) {
  Object.defineProperty(globalThis, key, { configurable: true, writable: true, value });
}

let container: HTMLDivElement;
let root: Root;
let opened: string[];
const openImage = (src: string) => opened.push(src);

beforeEach(() => {
  opened = [];
  container = document.createElement("div");
  document.body.appendChild(container);
  root = createRoot(container);
});

afterEach(async () => {
  await act(async () => root.unmount());
  container.remove();
});

afterAll(() => {
  for (const [key, descriptor] of previous) {
    if (descriptor) Object.defineProperty(globalThis, key, descriptor);
    else Reflect.deleteProperty(globalThis, key);
  }
});

const picture = (data: string) => `data:image/png;base64,${data}`;
const frame = (index: number, data: string): TurnFrame => ({
  index,
  trigger: "edit",
  at: index,
  thumb: picture(data),
  full: picture(data),
  width: 10,
  height: 10,
  distance: 0,
});

function deferred() {
  let resolve!: (value: string | undefined) => void;
  const promise = new Promise<string | undefined>((done) => {
    resolve = done;
  });
  return { promise, resolve };
}

const readerWith = (frames: TurnFrame[], full?: TurnFramesReader["full"]): TurnFramesReader => ({
  peek: () => ({ frames }),
  read: async () => frames,
  full,
});

const render = async (reader: TurnFramesReader, children: ReactElement) => {
  await act(async () => {
    root.render(
      <ImageViewerContext.Provider value={openImage}>
        <TurnFramesContext.Provider value={reader}>{children}</TurnFramesContext.Provider>
      </ImageViewerContext.Provider>,
    );
  });
};
const click = async (index: number) => {
  const button = container.querySelectorAll("button")[index]!;
  await act(async () => button.click());
};

test("a reader replacement with the same row id shows only its own frames", async () => {
  const first = frame(0, "AAAA");
  const second = frame(0, "BBBB");
  const initial: TurnFramesReader = {
    peek: () => undefined,
    read: async () => [first],
  };
  await render(initial, <TurnFramesStrip rowId="same-row" />);
  expect(container.querySelector("img")?.getAttribute("src")).toBe(first.thumb);
  await render(readerWith([second]), <TurnFramesStrip rowId="same-row" />);
  expect(container.querySelector("img")?.getAttribute("src")).toBe(second.thumb);
});

test("a full-frame reply from a retired reader cannot open the viewer", async () => {
  const pending = deferred();
  await render(
    readerWith([frame(0, "AAAA")], () => pending.promise),
    <TurnFramesStrip rowId="same-row" />,
  );
  await click(0);
  await render(readerWith([frame(0, "BBBB")]), <TurnFramesStrip rowId="same-row" />);
  await act(async () => pending.resolve(picture("CCCC")));
  expect(opened).toEqual([]);
});

test("a full-frame reply after the strip is removed cannot open the viewer", async () => {
  const pending = deferred();
  const reader = readerWith([frame(0, "AAAA")], () => pending.promise);
  await render(reader, <TurnFramesStrip rowId="row" />);
  await click(0);
  await render(reader, <div />);
  await act(async () => pending.resolve(picture("CCCC")));
  expect(opened).toEqual([]);
});

test("the latest click in one strip wins even when the earlier reply arrives last", async () => {
  const first = deferred();
  const second = deferred();
  const reader = readerWith([frame(0, "AAAA"), frame(1, "BBBB")], (_, index) =>
    index === 0 ? first.promise : second.promise,
  );
  await render(reader, <TurnFramesStrip rowId="row" />);
  await click(0);
  await click(1);
  await act(async () => second.resolve(picture("DDDD")));
  await act(async () => first.resolve(picture("CCCC")));
  expect(opened).toEqual([picture("DDDD")]);
});

test("the latest click across strips sharing an image viewer wins", async () => {
  const first = deferred();
  const second = deferred();
  const reader = readerWith([frame(0, "AAAA")], (row) => (row === "first" ? first.promise : second.promise));
  await render(
    reader,
    <>
      <TurnFramesStrip rowId="first" />
      <TurnFramesStrip rowId="second" />
    </>,
  );
  await click(0);
  await click(1);
  await act(async () => second.resolve(picture("DDDD")));
  await act(async () => first.resolve(picture("CCCC")));
  expect(opened).toEqual([picture("DDDD")]);
});

test("a current selection keeps its thumbnail when the full picture is absent", async () => {
  const thumb = frame(0, "AAAA");
  await render(
    readerWith([thumb], async () => undefined),
    <TurnFramesStrip rowId="row" />,
  );
  await click(0);
  expect(opened).toEqual([thumb.full]);
});

test("changing rows retires the pending selection even when the reader is unchanged", async () => {
  const pending = deferred();
  const reader = readerWith([frame(0, "AAAA")], () => pending.promise);
  await render(reader, <TurnFramesStrip rowId="first" />);
  await click(0);
  await render(reader, <TurnFramesStrip rowId="second" />);
  await act(async () => pending.resolve(picture("CCCC")));
  expect(opened).toEqual([]);
});

test("separate image viewers keep their selections independent", async () => {
  const first = deferred();
  const second = deferred();
  const otherOpened: string[] = [];
  const otherViewer = (src: string) => otherOpened.push(src);
  const reader = readerWith([frame(0, "AAAA")], (row) => (row === "first" ? first.promise : second.promise));
  await render(
    reader,
    <>
      <TurnFramesStrip rowId="first" />
      <ImageViewerContext.Provider value={otherViewer}>
        <TurnFramesStrip rowId="second" />
      </ImageViewerContext.Provider>
    </>,
  );
  await click(0);
  await click(1);
  await act(async () => second.resolve(picture("DDDD")));
  await act(async () => first.resolve(picture("CCCC")));
  expect(opened).toEqual([picture("CCCC")]);
  expect(otherOpened).toEqual([picture("DDDD")]);
});
