// The stash waits until the chat's own chips were read back (useKeptAttachments' answer), so a
// read still out never sets them over a restored draft's. A chat shown again reads them again, and
// is not ready until that read answers.
import { afterEach, expect, jest, test } from "bun:test";
import { settleReact } from "../../../../test/support/domTeardown";
import { act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { ComposerAttachment } from "../attachments";
import { KEPT_ATTACHMENTS_SETTLE_MS, useKeptAttachments, type KeptAttachments } from "./keptAttachments";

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

test("switching away before a chat read finishes saves newly added chips to that chat and clears visible state", async () => {
  const savedByChat = new Map<string, ComposerAttachment[]>([["chat-a", [chip("a-saved")]]]);
  const reads = new Map<string, ((chips: ComposerAttachment[]) => void)[]>();
  const store: KeptAttachments = {
    read: (sessionId) =>
      new Promise((resolve) => {
        const list = reads.get(sessionId) ?? [];
        list.push(resolve);
        reads.set(sessionId, list);
      }),
    write: async (sessionId, attachments) => {
      savedByChat.set(sessionId, attachments);
      return { held: attachments.map((c) => c.id) };
    },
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
  // User adds a chip to chat-a before chat-a's initial read resolves.
  await act(async () => addChip(chip("a-early")));
  expect(currentChips.map((c) => c.id)).toEqual(["a-early"]);

  // Leave chat-a for chat-b before chat-a's read resolves: chat-b starts empty, and a handoff
  // merges chat-a's unsaved chip into chat-a's store.
  await act(async () => setSessionRef("chat-b"));
  expect(currentChips).toEqual([]);
  await act(async () => reads.get("chat-b")!.shift()!([]));
  expect(currentChips).toEqual([]);

  // Resolve the handoff read for chat-a (second read queued for chat-a) so it writes [a-saved, a-early].
  const chatAReads = reads.get("chat-a")!;
  expect(chatAReads).toHaveLength(2);
  await act(async () => chatAReads[1]!(savedByChat.get("chat-a") ?? []));
  expect(savedByChat.get("chat-a")?.map((c) => c.id)).toEqual(["a-saved", "a-early"]);

  // Switching back to chat-a restores both the previously saved chip and the unsaved early chip.
  await act(async () => setSessionRef("chat-a"));
  await act(async () => reads.get("chat-a")!.at(-1)!(savedByChat.get("chat-a") ?? []));
  expect(currentChips.map((c) => c.id)).toEqual(["a-saved", "a-early"]);
});

test("Chat A -> New Chat clears Chat A chips, preserves next attachment when New Chat gets its session ID, and honors suppressCarry", async () => {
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
  let suppressedFrom: { from: string | undefined } | undefined;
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
    ready = useKeptAttachments(
      session,
      chips,
      setChips,
      store,
      () => false,
      (from) => Boolean(suppressedFrom && suppressedFrom.from === from),
    );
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

  // User stages a next-draft chip in New Chat while chat.new is pending, then the new session ID arrives.
  await act(async () => addChip(chip("new-1")));
  await act(async () => setSessionRef("chat-new"));
  expect(currentChips.map((c) => c.id)).toEqual(["new-1"]);
  expect(ready).toBe(false);
  await act(async () => reads.get("chat-new")!.shift()!([]));
  expect(currentChips.map((c) => c.id)).toEqual(["new-1"]);
  expect(ready).toBe(true);

  // When carry from undefined is explicitly suppressed (text-only recovery), chips clear instead.
  await act(async () => setSessionRef(undefined));
  await act(async () => addChip(chip("suppressed-1")));
  suppressedFrom = { from: undefined };
  await act(async () => setSessionRef("chat-dest"));
  expect(currentChips).toEqual([]);
  suppressedFrom = undefined;
  await act(async () => reads.get("chat-dest")!.shift()!([]));
  expect(currentChips).toEqual([]);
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

test("a failed handoff read when leaving mid-read does not overwrite saved attachments and restores unsaved chips on return", async () => {
  const savedByChat = new Map<string, ComposerAttachment[]>([["chat-a", [chip("a-saved")]]]);
  const writes: { sessionId: string; ids: string[] }[] = [];
  let failNextChatARead = false;
  const reads = new Map<string, { resolve: (chips: ComposerAttachment[]) => void; reject: (err: Error) => void }[]>();
  const store: KeptAttachments = {
    read: (sessionId) =>
      new Promise((resolve, reject) => {
        if (sessionId === "chat-a" && failNextChatARead) {
          failNextChatARead = false;
          reject(new Error("reconnect"));
          return;
        }
        const list = reads.get(sessionId) ?? [];
        list.push({ resolve, reject });
        reads.set(sessionId, list);
      }),
    write: async (sessionId, attachments) => {
      writes.push({ sessionId, ids: attachments.map((c) => c.id) });
      savedByChat.set(sessionId, attachments);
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
  // User adds a chip to chat-a while chat-a's initial read is still in flight.
  await act(async () => addChip(chip("a-early")));

  // Leave chat-a for chat-b while the handoff read fails (e.g., transient reconnect error):
  // store.write MUST NOT be called with only [a-early], preserving [a-saved] on the host.
  failNextChatARead = true;
  await act(async () => setSessionRef("chat-b"));
  expect(currentChips).toEqual([]);
  await act(async () => reads.get("chat-b")!.shift()!.resolve([]));
  expect(writes).toEqual([]);
  expect(savedByChat.get("chat-a")?.map((c) => c.id)).toEqual(["a-saved"]);

  // Returning to chat-a once reads succeed merges the deferred unsaved chip with the saved list.
  await act(async () => setSessionRef("chat-a"));
  expect(ready).toBe(false);
  await act(async () =>
    reads
      .get("chat-a")!
      .at(-1)!
      .resolve(savedByChat.get("chat-a") ?? []),
  );
  expect(ready).toBe(true);
  expect(currentChips.map((c) => c.id)).toEqual(["a-saved", "a-early"]);
});

test("returning to a chat with deferred handoff chips while reads fail retries on reconnect and never re-adds removed chips", async () => {
  jest.useFakeTimers();
  try {
    const savedByChat = new Map<string, ComposerAttachment[]>([["chat-a", [chip("a-saved")]]]);
    const writes: { sessionId: string; ids: string[] }[] = [];
    const reconnectListeners = new Set<() => void>();
    const fireReconnect = () => {
      for (const listener of reconnectListeners) listener();
    };
    let failChatAReads = false;
    const reads = new Map<string, { resolve: (chips: ComposerAttachment[]) => void; reject: (err: Error) => void }[]>();
    const store: KeptAttachments = {
      read: (sessionId) =>
        new Promise((resolve, reject) => {
          if (sessionId === "chat-a" && failChatAReads) {
            reject(new Error("offline"));
            return;
          }
          const list = reads.get(sessionId) ?? [];
          list.push({ resolve, reject });
          reads.set(sessionId, list);
        }),
      write: async (sessionId, attachments) => {
        writes.push({ sessionId, ids: attachments.map((c) => c.id) });
        savedByChat.set(sessionId, attachments);
        return { held: attachments.map((c) => c.id) };
      },
      onReconnect: (listener) => {
        reconnectListeners.add(listener);
        return () => reconnectListeners.delete(listener);
      },
    };
    let currentChips: ComposerAttachment[] = [];
    let setSessionRef: (session: string | undefined) => void = () => {};
    let addChip: (next: ComposerAttachment) => void = () => {};
    let removeChip: (id: string) => void = () => {};
    let ready = false;
    function Probe() {
      const [session, setSession] = useState<string | undefined>("chat-a");
      const [chips, setChips] = useState<ComposerAttachment[]>([]);
      setSessionRef = setSession;
      addChip = (next) => setChips((prev) => [...prev, next]);
      removeChip = (id) => setChips((prev) => prev.filter((c) => c.id !== id));
      currentChips = chips;
      ready = useKeptAttachments(session, chips, setChips, store, () => false);
      return null;
    }
    root = createRoot(installDom());
    await act(async () => root!.render(<Probe />));
    await act(async () => {
      addChip(chip("a-keep"));
      addChip(chip("a-drop"));
    });

    // Leave chat-a while reads are failing -> handoff defers both chips without writing.
    failChatAReads = true;
    await act(async () => setSessionRef("chat-b"));
    await act(async () => reads.get("chat-b")!.shift()!.resolve([]));
    expect(writes).toEqual([]);

    // Return to chat-a while reads are STILL failing: both deferred chips appear, ready stays false,
    // and nothing overwrites [a-saved] on the host.
    await act(async () => setSessionRef("chat-a"));
    expect(currentChips.map((c) => c.id)).toEqual(["a-keep", "a-drop"]);
    expect(ready).toBe(false);
    expect(writes).toEqual([]);

    // User removes a-drop while still offline.
    await act(async () => removeChip("a-drop"));
    expect(currentChips.map((c) => c.id)).toEqual(["a-keep"]);

    // Even if an intermediate reconnect retry still fails, the removed chip stays gone.
    await act(async () => fireReconnect());
    expect(currentChips.map((c) => c.id)).toEqual(["a-keep"]);
    expect(ready).toBe(false);

    // Connection recovers: reconnect signal retries the read, merges [a-saved, a-keep] without
    // re-adding a-drop, marks ready, and persists the merged list.
    failChatAReads = false;
    await act(async () => fireReconnect());
    await act(async () =>
      reads
        .get("chat-a")!
        .at(-1)!
        .resolve(savedByChat.get("chat-a") ?? []),
    );
    expect(ready).toBe(true);
    expect(currentChips.map((c) => c.id)).toEqual(["a-saved", "a-keep"]);
    await act(async () => void jest.advanceTimersByTime(KEPT_ATTACHMENTS_SETTLE_MS + 10));
    expect(writes).toEqual([{ sessionId: "chat-a", ids: ["a-saved", "a-keep"] }]);
  } finally {
    jest.useRealTimers();
  }
});
