// The host shows a page tab once the page reports its first frame (PagePaintProbe.swift, which waits for
// `__cmuxPaintAfter`); its pane keeps the tab before it until then. The Markdown page holds that report until
// its first screen is in (`MarkdownStore.firstScreen`, held in main.tsx with `holdFirstPaint`): the file in
// the editor, or a state that shows no file. It reported at once before, and a Markdown tab selected or
// reopened showed its row over an empty editor or "Loading…" for 1 to 4 refreshes (films of a bench build,
// 2026-12-08; User 2026-12-07: "Check whether Markdown files trigger an edge case").
import { expect, test } from "bun:test";
import { pageError, type PageClient } from "../shared/pageClient";
import { MARKDOWN_CONFIG_OP, MARKDOWN_UNAVAILABLE } from "./host";
import { type DocumentEditor, MarkdownStore } from "./store";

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
      return (op === MARKDOWN_CONFIG_OP ? await config : undefined) as R;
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

/** The editor surface the store drives, recording what it was given. */
function fakeEditor(): DocumentEditor & { loaded: string[] } {
  return {
    loaded: [],
    load(text: string) {
      this.loaded.push(text);
    },
    snapshot: () => ({ text: "", blocks: [] }),
    commit: () => undefined,
    setReadOnly: () => undefined,
  };
}

const file = { path: "/tmp/notes.md", text: "# Notes\n\nA line.\n", hash: "h1" };
const settle = async () => {
  for (let i = 0; i < 12; i++) await Promise.resolve();
};

/** Whether `promise` has settled by now. */
async function settled(promise: Promise<unknown>): Promise<boolean> {
  let done = false;
  void promise.then(() => {
    done = true;
  });
  await settle();
  return done;
}

test("the first screen is in once the file is in the editor: the editor mounted first", async () => {
  const host = heldClient();
  const store = new MarkdownStore(host.client);
  const first = store.firstScreen();
  void store.start();
  const editor = fakeEditor();
  store.attachEditor(editor);
  expect(await settled(first)).toBe(false); // an editor with no file yet: the frame would be "Loading…"

  host.answer(file);

  expect(await settled(first)).toBe(true);
  expect(store.getState().phase).toBe("ready");
  expect(editor.loaded).toEqual([file.text]);
});

test("the first screen is in once the file is in the editor: the file read first", async () => {
  const host = heldClient();
  const store = new MarkdownStore(host.client);
  void store.start();
  const first = store.firstScreen();
  host.answer(file);
  expect(await settled(first)).toBe(false); // the file with no editor to show it: the frame would be an empty editor
  expect(store.getState().phase).toBe("ready");

  const editor = fakeEditor();
  store.attachEditor(editor);

  expect(await settled(first)).toBe(true);
  expect(editor.loaded).toEqual([file.text]);
});

test("a file that did not open is the first screen as it is, with or without an editor", async () => {
  const host = heldClient();
  const store = new MarkdownStore(host.client);
  void store.start();
  const first = store.firstScreen();
  expect(await settled(first)).toBe(false);

  host.refuse(pageError(MARKDOWN_UNAVAILABLE, "not found"));

  expect(await settled(first)).toBe(true);
  expect(store.getState().phase).toBe("failed");
});

test("a page with no file to show (it asks for one) and a page with no host are first screens at once", async () => {
  const host = heldClient();
  const picking = new MarkdownStore(host.client);
  void picking.start();
  const first = picking.firstScreen();
  host.answer({ pick: true });
  expect(await settled(first)).toBe(true);
  expect(picking.getState().phase).toBe("empty");

  const alone = new MarkdownStore(null);
  void alone.start();
  expect(await settled(alone.firstScreen())).toBe(true);
});

test("asked after the first screen is in, it answers at once", async () => {
  const host = heldClient();
  const store = new MarkdownStore(host.client);
  void store.start();
  store.attachEditor(fakeEditor());
  host.answer(file);
  await settle();

  expect(await settled(store.firstScreen())).toBe(true);
});
