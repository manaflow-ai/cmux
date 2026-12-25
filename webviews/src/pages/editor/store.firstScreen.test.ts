// The host shows a page tab once the page reports its first frame (PagePaintProbe.swift, which waits for
// `__cmuxPaintAfter`); its pane keeps the tab before it until then. The Code Editor page holds that report
// until its first screen is in (`EditorStore.firstScreen`, held in main.tsx with `holdFirstPaint`): the file
// in Monaco, or a state that shows no file (empty, failed, disconnected).
import { expect, test } from "bun:test";
import { pageError, type PageClient } from "../shared/pageClient";
import { EDITOR_CONFIG_OP, EDITOR_UNAVAILABLE } from "./host";
import { type CodeView, type EditorDocument, EditorStore } from "./store";

/** A host whose config read answers when the test says so. */
function heldClient() {
  let answer: (value: unknown) => void = () => undefined;
  let refuse: (error: unknown) => void = () => undefined;
  const config = new Promise<unknown>((resolve, reject) => {
    answer = resolve;
    refuse = reject;
  });
  const client: PageClient = {
    async call<R>(op: string): Promise<R> {
      return (op === EDITOR_CONFIG_OP ? await config : undefined) as R;
    },
    async subscribe() {
      return () => undefined;
    },
    handle() {
      return () => undefined;
    },
  };
  return { client, answer, refuse };
}

function fakeView(): CodeView & { loaded: EditorDocument[] } {
  let current = "";
  return {
    loaded: [],
    load(doc: EditorDocument) {
      current = doc.text;
      this.loaded.push(doc);
    },
    text: () => current,
    version: () => 1,
    setReadOnly: () => undefined,
  };
}

const file = { path: "/tmp/index.ts", text: "export const ok = true;\n", hash: "h1", size: 24 };
const settle = async () => {
  for (let i = 0; i < 12; i++) await Promise.resolve();
};

async function settled(promise: Promise<unknown>): Promise<boolean> {
  let done = false;
  void promise.then(() => {
    done = true;
  });
  await settle();
  return done;
}

test("the first screen is in once the file is in Monaco: view mounted first", async () => {
  const host = heldClient();
  const store = new EditorStore(host.client);
  const first = store.firstScreen();
  void store.start();
  const view = fakeView();
  store.attachView(view);
  expect(await settled(first)).toBe(false);

  host.answer(file);

  expect(await settled(first)).toBe(true);
  expect(store.getState().phase).toBe("ready");
  expect(view.loaded.map((doc) => doc.text)).toEqual([file.text]);
});

test("the first screen is in once the file is in Monaco: file read first", async () => {
  const host = heldClient();
  const store = new EditorStore(host.client);
  void store.start();
  const first = store.firstScreen();
  host.answer(file);
  expect(await settled(first)).toBe(false);
  expect(store.getState().phase).toBe("ready");

  const view = fakeView();
  store.attachView(view);

  expect(await settled(first)).toBe(true);
  expect(view.loaded.map((doc) => doc.text)).toEqual([file.text]);
});

test("a file that did not open is the first screen as it is, with or without Monaco", async () => {
  const host = heldClient();
  const store = new EditorStore(host.client);
  void store.start();
  const first = store.firstScreen();
  expect(await settled(first)).toBe(false);

  host.refuse(pageError(EDITOR_UNAVAILABLE, "not found"));

  expect(await settled(first)).toBe(true);
  expect(store.getState().phase).toBe("failed");
});

test("empty state and disconnected editor settle firstScreen immediately", async () => {
  const host = heldClient();
  const picking = new EditorStore(host.client);
  void picking.start();
  const first = picking.firstScreen();
  host.answer({ pick: true });
  expect(await settled(first)).toBe(true);
  expect(picking.getState().phase).toBe("empty");

  const alone = new EditorStore(null);
  void alone.start();
  expect(await settled(alone.firstScreen())).toBe(true);
});

test("asked after the first screen is in, firstScreen resolves at once", async () => {
  const host = heldClient();
  const store = new EditorStore(host.client);
  void store.start();
  store.attachView(fakeView());
  host.answer(file);
  await settle();

  expect(await settled(store.firstScreen())).toBe(true);
});
