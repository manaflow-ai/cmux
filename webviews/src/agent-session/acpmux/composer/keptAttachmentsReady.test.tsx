// The stash waits until the chat's own chips were read back (useKeptAttachments' answer), so a
// read still out never sets them over a restored draft's. A chat shown again reads them again, and
// is not ready until that read answers.
import { afterEach, expect, test } from "bun:test";
import { settleReact } from "../../../../test/support/domTeardown";
import { act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { ComposerAttachment } from "../attachments";
import { useKeptAttachments, type KeptAttachments } from "./keptAttachments";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "IS_REACT_ACT_ENVIRONMENT"]) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  await settleReact();
  root = undefined;
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("a chat shown again is not ready until its chips are read again", async () => {
  const answers: (() => void)[] = [];
  const store: KeptAttachments = {
    read: () => new Promise((resolve) => answers.push(() => resolve([]))),
    write: async () => ({}),
  };
  let ready = false;
  let show: (session: string) => void = () => {};
  function Probe() {
    const [session, setSession] = useState("chat-a");
    const [chips, setChips] = useState<ComposerAttachment[]>([]);
    show = setSession;
    ready = useKeptAttachments(session, chips, setChips, store, () => false);
    return null;
  }
  root = createRoot(installDom());
  await act(async () => root!.render(<Probe />));
  expect(ready).toBe(false);
  await act(async () => answers.shift()!());
  expect(ready).toBe(true);
  // A, then B, then A again before B's read answers: A is read again, and not ready meanwhile.
  await act(async () => show("chat-b"));
  await act(async () => show("chat-a"));
  expect(ready).toBe(false);
  await act(async () => answers.at(-1)!());
  expect(ready).toBe(true);
});

const chip = (id: string): ComposerAttachment => ({
  id,
  kind: "text",
  name: `${id}.txt`,
  mimeType: "text/plain",
  size: 4,
  text: id,
});

test("switching Chat A -> Chat B clears Chat A chips synchronously while read is pending and keeps chips added to Chat B", async () => {
  const reads = new Map<string, ((chips: ComposerAttachment[]) => void)[]>();
  const writes: { sessionId: string; ids: string[] }[] = [];
  const store: KeptAttachments = {
    read: (sessionId) =>
      new Promise((resolve) => {
        const list = reads.get(sessionId) ?? [];
        list.push(resolve);
        reads.set(sessionId, list);
      }),
    write: async (sessionId, attachments) => {
      writes.push({ sessionId, ids: attachments.map((c) => c.id) });
      return { held: attachments.map((c) => c.id) };
    },
  };
  let currentChips: ComposerAttachment[] = [];
  let setSessionRef: (session: string | undefined) => void = () => {};
  let addChip: (next: ComposerAttachment) => void = () => {};
  let ready = false;
  function Probe() {
    const [session, setSession] = useState<string | undefined>("chat-a");
    const [chips, setChips] = useState<ComposerAttachment[]>([]);
    setSessionRef = setSession;
    addChip = (next) => setChips((prev) => [...prev, next]);
    currentChips = chips;
    ready = useKeptAttachments(session, chips, setChips, store, () => false);
    return null;
  }
  root = createRoot(installDom());
  await act(async () => root!.render(<Probe />));
  await act(async () => reads.get("chat-a")!.shift()!([chip("a-1")]));
  expect(currentChips.map((c) => c.id)).toEqual(["a-1"]);
  expect(ready).toBe(true);

  // Switch to chat-b: chat-a's chip must disappear immediately while chat-b's read is still pending.
  await act(async () => setSessionRef("chat-b"));
  expect(ready).toBe(false);
  expect(currentChips).toEqual([]);

  // User pastes a new chip into chat-b while chat-b's read is still in flight.
  await act(async () => addChip(chip("b-new")));
  expect(currentChips.map((c) => c.id)).toEqual(["b-new"]);

  // chat-b's read resolves with a previously saved chip: both saved and newly pasted chips survive.
  await act(async () => reads.get("chat-b")!.shift()!([chip("b-old")]));
  expect(ready).toBe(true);
  expect(currentChips.map((c) => c.id)).toEqual(["b-old", "b-new"]);
  expect(writes).toEqual([]);
});

test("switching Chat A -> Chat B while Chat A read is still pending clears Chat A chips", async () => {
  const reads = new Map<string, ((chips: ComposerAttachment[]) => void)[]>();
  const store: KeptAttachments = {
    read: (sessionId) =>
      new Promise((resolve) => {
        const list = reads.get(sessionId) ?? [];
        list.push(resolve);
        reads.set(sessionId, list);
      }),
    write: async () => ({}),
  };
  let currentChips: ComposerAttachment[] = [];
  let setSessionRef: (session: string | undefined) => void = () => {};
  let addChip: (next: ComposerAttachment) => void = () => {};
  function Probe() {
    const [session, setSession] = useState<string | undefined>("chat-a");
    const [chips, setChips] = useState<ComposerAttachment[]>([]);
    setSessionRef = setSession;
    addChip = (next) => setChips((prev) => [...prev, next]);
    currentChips = chips;
    useKeptAttachments(session, chips, setChips, store, () => false);
    return null;
  }
  root = createRoot(installDom());
  await act(async () => root!.render(<Probe />));
  await act(async () => addChip(chip("a-early")));
  expect(currentChips.map((c) => c.id)).toEqual(["a-early"]);

  // Leave chat-a before its initial read ever resolved.
  await act(async () => setSessionRef("chat-b"));
  expect(currentChips).toEqual([]);

  // Even after chat-b's empty read resolves, chat-a's chip never reappears.
  await act(async () => reads.get("chat-b")!.shift()!([]));
  expect(currentChips).toEqual([]);
});

test("preserves undefined -> firstSession promotion, clears Chat A -> New Chat, and does not leak New Chat chips into later chats", async () => {
  const reads = new Map<string, ((chips: ComposerAttachment[]) => void)[]>();
  const store: KeptAttachments = {
    read: (sessionId) =>
      new Promise((resolve) => {
        const list = reads.get(sessionId) ?? [];
        list.push(resolve);
        reads.set(sessionId, list);
      }),
    write: async () => ({}),
  };
  let currentChips: ComposerAttachment[] = [];
  let setSessionRef: (session: string | undefined) => void = () => {};
  let addChip: (next: ComposerAttachment) => void = () => {};
  let ready = false;
  function Probe() {
    const [session, setSession] = useState<string | undefined>(undefined);
    const [chips, setChips] = useState<ComposerAttachment[]>([]);
    setSessionRef = setSession;
    addChip = (next) => setChips((prev) => [...prev, next]);
    currentChips = chips;
    ready = useKeptAttachments(session, chips, setChips, store, () => false);
    return null;
  }
  root = createRoot(installDom());
  await act(async () => root!.render(<Probe />));

  // Initial undefined -> firstSession promotion keeps staged chips.
  await act(async () => addChip(chip("init-1")));
  await act(async () => setSessionRef("chat-a"));
  expect(currentChips.map((c) => c.id)).toEqual(["init-1"]);
  await act(async () => reads.get("chat-a")!.shift()!([chip("a-saved")]));
  expect(currentChips.map((c) => c.id)).toEqual(["a-saved", "init-1"]);
  expect(ready).toBe(true);

  // Switch Chat A -> New Chat (undefined): clears Chat A's chips immediately.
  await act(async () => setSessionRef(undefined));
  expect(currentChips).toEqual([]);
  expect(ready).toBe(true);

  // Returning to Chat A after New Chat must wait for Chat A's read again.
  await act(async () => addChip(chip("new-1")));
  await act(async () => setSessionRef("chat-b"));
  expect(currentChips).toEqual([]);
  expect(ready).toBe(false);
  await act(async () => reads.get("chat-b")!.shift()!([]));
  expect(currentChips).toEqual([]);
  expect(ready).toBe(true);
});

test("aborted carry clears prior chat chips instead of leaking them to an unrelated chat", async () => {
  const reads = new Map<string, ((chips: ComposerAttachment[]) => void)[]>();
  const store: KeptAttachments = {
    read: (sessionId) =>
      new Promise((resolve) => {
        const list = reads.get(sessionId) ?? [];
        list.push(resolve);
        reads.set(sessionId, list);
      }),
    write: async () => ({}),
  };
  let carry = false;
  let currentChips: ComposerAttachment[] = [];
  let setSessionRef: (session: string | undefined) => void = () => {};
  function Probe() {
    const [session, setSession] = useState<string | undefined>("chat-a");
    const [chips, setChips] = useState<ComposerAttachment[]>([]);
    setSessionRef = setSession;
    currentChips = chips;
    useKeptAttachments(session, chips, setChips, store, () => carry);
    return null;
  }
  root = createRoot(installDom());
  await act(async () => root!.render(<Probe />));
  await act(async () => reads.get("chat-a")!.shift()!([chip("a-1")]));
  expect(currentChips.map((c) => c.id)).toEqual(["a-1"]);

  // Harness switch begins (carry = true): chips stay held across sessionless intermediate state.
  carry = true;
  await act(async () => setSessionRef(undefined));
  expect(currentChips.map((c) => c.id)).toEqual(["a-1"]);

  // Switch is aborted and user opens unrelated chat-b (carry = false): chat-a's chips must clear.
  carry = false;
  await act(async () => setSessionRef("chat-b"));
  expect(currentChips).toEqual([]);
  await act(async () => reads.get("chat-b")!.shift()!([]));
  expect(currentChips).toEqual([]);
});
