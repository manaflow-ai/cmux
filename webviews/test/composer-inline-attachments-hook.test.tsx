// The inline composer's attachment hook (composer/inlineAttachments.tsx), on its own: a stand-in field
// records what the hook asks of the editor, and the attachments are a component's state, as the
// composer holds them. Leo, 2026-10-25: "ALSO show the top displayed attachments alongside the inline
// attachments ... just so you can see it all and close aka delete": the strip and the text are one
// list, by id.
// - Taking one out of either place takes it out of the other.
// - Undo (its node back in the text) brings back the same attachment, payload and all.
// - A copy of a copy finds its payload through its parents (inlineCopyParent), when the parent was
//   removed too and the id is a path with its own `~`, and keeps its own id.
// - The strip's reorder puts the nodes in the text in the same order, by id.
// - `isAttachment` says which token ids are attachments (a word between two U+FFFC is text).
// - A place asked for before the editor is made goes in once it is (`onReady`).
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef, useState } from "react";
import type { Root } from "react-dom/client";
import { type ComposerAttachment, inlineToken } from "../src/agent-session/acpmux/attachments";
import type { PendingAttachment } from "../src/agent-session/acpmux/composer/attachmentIntake";

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "Node", "IS_REACT_ACT_ENVIRONMENT"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let host: HTMLElement;

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>");
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    Node: window.Node,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  host = window.document.getElementById("root")!;
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

type Inline = ReturnType<typeof import("../src/agent-session/acpmux/composer/inlineAttachments").useInlineAttachments>;

/// What the hook asked of the editor.
type Field = {
  ready: boolean;
  inserted: string[][];
  removed: string[];
  ordered: string[][];
};

const image = (id: string, data = `bytes-of-${id}`): ComposerAttachment => ({
  id,
  kind: "image",
  name: `${id}.png`,
  mimeType: "image/png",
  size: data.length,
  data,
});
const link = (path: string, id = `link:${path}`): ComposerAttachment => ({
  id,
  kind: "link",
  name: path.slice(path.lastIndexOf("/") + 1),
  mimeType: "",
  size: 0,
  path,
});
/// The draft's text with `ids` placed in it, a word before each.
const draft = (...ids: string[]) => ids.map((id, index) => `word${index} ${inlineToken(id)}`).join(" ");

async function mount(
  start: ComposerAttachment[],
  options: { pending?: PendingAttachment[]; ready?: boolean; text?: string } = {},
) {
  const { createRoot } = await import("react-dom/client");
  const { useInlineAttachments } = await import("../src/agent-session/acpmux/composer/inlineAttachments");
  const field: Field = { ready: options.ready ?? true, inserted: [], removed: [], ordered: [] };
  const handle = {
    insertInline: (ids: readonly string[]) => {
      if (!field.ready) return false;
      field.inserted.push([...ids]);
      return true;
    },
    removeInline: (id: string) => void field.removed.push(id),
    orderInline: (ids: readonly string[]) => void field.ordered.push([...ids]),
  };
  const cancelled: string[] = [];
  const state = { inline: undefined as unknown as Inline, attachments: start };
  function Harness() {
    const [attachments, setAttachments] = useState(start);
    const attachmentsRef = useRef(attachments);
    attachmentsRef.current = attachments;
    state.attachments = attachments;
    const fieldRef = useRef(handle);
    state.inline = useInlineAttachments({
      field: fieldRef as never,
      text: options.text ?? draft(...start.map((attachment) => attachment.id)),
      attachments,
      attachmentsRef,
      setAttachments,
      pending: options.pending ?? [],
      cancel: (id) => cancelled.push(id),
      retry: () => {},
      placing: () => true,
    });
    return <>{state.inline.chips}</>;
  }
  const root: Root = createRoot(host);
  await act(async () => root.render(<Harness />));
  const ids = () => state.attachments.map((attachment) => attachment.id);
  const edit = (text: string) => act(async () => state.inline.edited(text));
  return { state, field, cancelled, ids, edit, unmount: () => act(() => root.unmount()) };
}

test("a node taken out of the text leaves the strip, and a strip × takes the node out of the text", async () => {
  const one = await mount([image("a"), image("b"), image("c")]);
  await one.edit(draft("a", "c"));
  expect(one.ids()).toEqual(["a", "c"]);
  expect(one.field.removed).toEqual([]);
  await act(async () => one.state.inline.remove("c"));
  expect(one.ids()).toEqual(["a"]);
  expect(one.field.removed).toEqual(["c"]);
  await one.unmount();
});

test("undo brings back the same attachment, payload and all, in the text's order", async () => {
  const a = image("a", "AAAA");
  const b = image("b", "BBBB");
  const one = await mount([a, b]);
  await one.edit(draft("b"));
  expect(one.ids()).toEqual(["b"]);
  // Undo: the node is back where it was.
  await one.edit(draft("a", "b"));
  expect(one.ids()).toEqual(["a", "b"]);
  expect(one.state.attachments[0]).toEqual(a);
  // A strip × is undone the same way: the field takes the node out (its edit), then undo puts it back.
  await act(async () => one.state.inline.remove("b"));
  await one.edit(draft("a"));
  expect(one.ids()).toEqual(["a"]);
  await one.edit(draft("a", "b"));
  expect(one.state.attachments.find((attachment) => attachment.id === "b")).toEqual(b);
  await one.unmount();
});

test("a copy of a copy whose parents were removed keeps its own id and its path's payload", async () => {
  // A path with its own `~` and a space: the token encodes it, and only `~copy-` suffixes are copies.
  const path = "/Users/dev/My ~notes/build log.txt";
  const original = link(path);
  const copy = `${original.id}~copy-11111111`;
  const copyOfCopy = `${copy}~copy-22222222`;
  const one = await mount([original]);
  // The person copies the node and pastes it: a copy of it under its own id.
  await one.edit(draft(original.id, copy));
  expect(one.ids()).toEqual([original.id, copy]);
  // Then removes the original from the strip and the copy from the text.
  await act(async () => one.state.inline.remove(original.id));
  await one.edit(draft(copy).replace(inlineToken(copy), ""));
  expect(one.ids()).toEqual([]);
  // A copy of that copy pasted back (its node was copied before): found through its parents.
  await one.edit(draft(copyOfCopy));
  expect(one.ids()).toEqual([copyOfCopy]);
  expect(one.state.attachments[0]).toEqual({ ...original, id: copyOfCopy });
  await one.unmount();
});

test("the strip's reorder moves the nodes in the text, by id", async () => {
  const first = link("/repo/a.txt");
  const second = link("/repo/b c.txt");
  const stripOnly = image("strip-only");
  // Only the first two are placed in the text.
  const one = await mount([first, second, stripOnly], { text: draft(first.id, second.id) });
  expect(one.ids()).toEqual([first.id, second.id, stripOnly.id]);
  await act(async () => one.state.inline.reorder(second.id, 0));
  expect(one.ids()).toEqual([second.id, first.id, stripOnly.id]);
  expect(one.field.ordered).toEqual([[second.id, first.id]]);
  await one.unmount();
});

test("isAttachment: staged, pending and copies whose parent has a payload; not a word or a stranger", async () => {
  const one = await mount([image("a"), link("/Users/dev/My ~notes/x.txt")], {
    pending: [{ id: "loading-1", name: "big.png", image: true }],
  });
  const is = (id: string) => one.state.inline.isAttachment(id);
  expect(is("a")).toBe(true);
  expect(is("link:/Users/dev/My ~notes/x.txt")).toBe(true);
  expect(is("loading-1")).toBe(true);
  expect(is("a~copy-0badc0de")).toBe(true);
  expect(is("a~copy-0badc0de~copy-12345678")).toBe(true);
  expect(is("link:/Users/dev/My ~notes/x.txt~copy-abcdef01")).toBe(true);
  // A word the person wrote between two U+FFFC, and a copy of nothing here, are text.
  expect(is("before")).toBe(false);
  expect(is("gone~copy-0badc0de")).toBe(false);
  expect(is("link:/Users/dev/My ")).toBe(false);
  // Removed, it is still one: an undo may bring its node back.
  await act(async () => one.state.inline.remove("a"));
  expect(is("a")).toBe(true);
  expect(is("a~copy-0badc0de")).toBe(true);
  // The method is the same one across renders, for the field's props.
  const before = one.state.inline.isAttachment;
  await one.edit(draft("link:/Users/dev/My ~notes/x.txt"));
  expect(one.state.inline.isAttachment).toBe(before);
  await one.unmount();
});

test("a place asked for before the editor is made goes in when it is ready", async () => {
  // A paste's chip is loading while it waits, as attachmentIntake.tsx shows it.
  const chip = { id: "p1", name: "shot.png", image: true };
  const one = await mount([], { ready: false, pending: [chip] });
  await act(async () => one.state.inline.place([chip], "paste"));
  expect(one.field.inserted).toEqual([]);
  one.field.ready = true;
  await act(async () => one.state.inline.onReady());
  expect(one.field.inserted).toEqual([["p1"]]);
  // Once: a second ready places nothing again.
  await act(async () => one.state.inline.onReady());
  expect(one.field.inserted).toEqual([["p1"]]);
  await one.unmount();
});
