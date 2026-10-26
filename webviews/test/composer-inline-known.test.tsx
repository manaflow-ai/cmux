// A chat's draft comes back with its attachments' places (U+FFFC id U+FFFC tokens, composerDraft.ts)
// before the host has handed back the attachments themselves (chat.draftAttachments.get,
// keptAttachments.ts). The editor reads its tokens against the composer's attachment ids once, when
// it is made (MarkdownField isInlineAttachment, composer/inlineNode.ts placeTokens): an id the
// composer turned down then stays text, the token's id showing in the prompt. So while the chat's
// kept attachments are still on their way, every token is taken for an attachment's place; once
// they are here, only theirs (and their copies) are, and a token-shaped run of the person's is text.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef, useState } from "react";
import type { Root } from "react-dom/client";
import { type ComposerAttachment, inlineCopyId } from "../src/agent-session/acpmux/attachments";
import { useInlineAttachments } from "../src/agent-session/acpmux/composer/inlineAttachments";
import type { KeptAttachments } from "../src/agent-session/acpmux/composer/keptAttachments";
import { useKeptAttachments } from "../src/agent-session/acpmux/composer/keptAttachments";
import type { MarkdownFieldHandle } from "../src/agent-session/acpmux/MarkdownField";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "localStorage",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { url: "https://cmux.test/" });
  const { window } = dom;
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
    localStorage: window.localStorage,
  });
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
});

afterAll(() => {
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

const shot: ComposerAttachment = {
  id: "shot-1",
  kind: "image",
  name: "Screenshot.png",
  mimeType: "image/png",
  size: 4,
  data: "AQID",
};

/// The host's store, its read held until the test hands back what it kept.
function heldStore() {
  let answer: (chips: ComposerAttachment[]) => void = () => {};
  const store: KeptAttachments = {
    read: () => new Promise<ComposerAttachment[]>((resolve) => (answer = resolve)),
    write: async () => ({ held: [] }),
  };
  return { store, answer: (chips: ComposerAttachment[]) => answer(chips) };
}

async function render(store: KeptAttachments) {
  const { createRoot } = await import("react-dom/client");
  const known: { current?: (id: string) => boolean } = {};
  function Host() {
    const field = useRef<MarkdownFieldHandle>(null);
    const [attachments, setAttachments] = useState<ComposerAttachment[]>([]);
    const attachmentsRef = useRef(attachments);
    attachmentsRef.current = attachments;
    const reading = useRef<() => boolean>(() => false);
    const inline = useInlineAttachments({
      field,
      text: "",
      attachments,
      attachmentsRef,
      setAttachments,
      pending: [],
      cancel: () => {},
      retry: () => {},
      placing: () => true,
      reading: () => reading.current(),
    });
    reading.current = useKeptAttachments("chat-1", attachments, setAttachments, store, () => false).reading;
    known.current = inline.isInlineAttachment;
    return null;
  }
  root ??= createRoot(dom.window.document.getElementById("root")!);
  await act(async () => root!.render(<Host />));
  return (id: string) => known.current!(id);
}

test("while the chat's kept attachments are on their way, a token is taken for an attachment's place", async () => {
  const held = heldStore();
  const known = await render(held.store);
  expect(known("shot-1")).toBe(true);
  expect(known("not-an-attachment")).toBe(true);
  await act(async () => held.answer([shot]));
  // Here now: its own, and a copy of it, are places; another token-shaped run is the person's text.
  expect(known("shot-1")).toBe(true);
  expect(known(inlineCopyId("shot-1"))).toBe(true);
  expect(known("not-an-attachment")).toBe(false);
});

test("a chat whose host kept nothing has no places once its read is answered", async () => {
  const held = heldStore();
  const known = await render(held.store);
  await act(async () => held.answer([]));
  expect(known("shot-1")).toBe(false);
});
