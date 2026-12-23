// l10n-allow-file: test fixtures.
import { act, type ReactNode } from "react";
import { afterEach, expect, test } from "bun:test";
import { appAlone, editor, field, keyed, type } from "../../../../test/support/metalAlone";
import {
  metalRowsHarness,
  type HarnessOptions,
  type MetalRowsHarness,
} from "../../../../test/support/metalRowsHarness";
import { sentMessages } from "../../../../test/support/metalRowsPosts";
import type { IncomingMessage } from "../conversation/incomingMessage";
import { installMessageMenuReporter } from "../conversation/messageMenu";
import { resetSessionRefs, setSessionRefResolver } from "../conversation/sessionRefs";
import type { AcpmuxRow } from "../model";
import type { AcpmuxSessionEntry } from "../sessionList";
import { SimBuilder, type SimScenario } from "../sim/script";
import { SubsessionContext, SubsessionStore } from "../subagents/subsessions";

let open: MetalRowsHarness | undefined;
const undo: (() => void)[] = [];
afterEach(async () => {
  await open?.close();
  open = undefined;
  for (const back of undo.splice(0)) back();
});

const last = (scenario: SimScenario) => scenario.steps.length - 1;
const row = (id: string) => open!.app.rows.find((one) => one.id === id)!;
/** The rows after `id`, up to the next message. */
const under = (id: string) => {
  const rows = open!.app.rows.slice(open!.app.rows.indexOf(row(id)) + 1);
  const next = rows.findIndex(({ k, indent, look }) => !(k === "body" || indent || look === "details"));
  return next < 0 ? rows : rows.slice(0, next);
};

test("a message to another chat opens to its words, and Raw under them to the command that sent it", async () => {
  const scenario = sentMessages();
  open = await metalRowsHarness(scenario, { markdown: true });
  await open.at(last(scenario));
  const line = (label: string) => open!.app.rows.find((one) => one.k === "line" && one.label === label);
  // Three in a row are one line under the turn's, which opens to a line each.
  const turn = open.app.rows.find(({ k }) => k === "head")!;
  await open.press(turn.id, turn.toggle);
  const group = line("Sent 3 messages shed, gate, pond")!;
  await open.press(group.id, group.toggle);
  expect(row(group.id)).toMatchObject({ open: true });
  const [shell, file, tool] = [
    "Sent to shed The pump is off until noon.",
    "Sent to gate note.md",
    "Sent to pond The fish are fed.",
  ].map((label) => line(label)!.id) as [string, string, string];

  await open.press(shell, row(shell).toggle);
  // The lines after an opened one are the same rows as before.
  expect(line("Sent to gate note.md")?.id).toBe(file);
  expect(line("Sent to pond The fish are fed.")?.id).toBe(tool);
  const [body, raw, ...more] = under(shell);
  expect(body).toMatchObject({ k: "body", md: expect.any(Array) });
  expect(raw).toEqual({
    id: `${shell}:details`,
    v: expect.any(Number),
    row: expect.any(String),
    seq: expect.any(Number),
    k: "note",
    look: "details",
    label: "Raw",
    toggle: expect.any(String),
    above: 16,
  });
  expect(more).toEqual([]);
  await open.press(raw!.id, raw!.toggle);
  const [, opened, ...shown] = under(shell);
  expect(opened).toMatchObject({ id: raw!.id, open: true });
  expect(opened).not.toHaveProperty("text");
  expect(shown.length).toBeGreaterThan(0);
  for (const one of shown) expect(one.indent).toBe(16);
  expect(JSON.stringify(shown)).toContain("acpmux send shed");
  await open.press(raw!.id, row(raw!.id).toggle);
  expect(under(shell)).toHaveLength(2);

  // One sent by a server's tool opens to its words alone, all of them.
  await open.press(tool, row(tool).toggle);
  expect(under(tool)).toEqual([expect.objectContaining({ k: "body", md: expect.any(Array) })]);
  expect(JSON.stringify(under(tool))).toContain("Nothing else today.");

  // The words of this one are in a file: there is the call, and no words.
  await open.press(file, row(file).toggle);
  const [call, ...rest] = under(file);
  expect(call).toMatchObject({ indent: 16, above: 12 });
  expect(JSON.stringify([call, ...rest])).toContain("cat note.md");
  expect([call!, ...rest].some(({ k, look }) => k === "body" || look === "details")).toBe(false);
});

const TEXT = "The pump is off.";
const RAW = `<message from="shed">${TEXT}</message>`;

/** A chat with a message from chat "shed", opened. */
async function received(options: HarnessOptions = {}, from: Partial<IncomingMessage> = { sessionId: "s-shed" }) {
  const message = { name: "shed", msgId: "m-1", threadId: "t-1", text: TEXT, raw: RAW, ...from };
  const incoming = { kind: "message", message: message as IncomingMessage } as const;
  const rows: AcpmuxRow[] = [{ id: "m1", kind: "user", version: 1, at: 0, text: TEXT, incoming }];
  const store = new SubsessionStore();
  store.set([{ sessionId: "s-shed", name: "shed" } as AcpmuxSessionEntry]);
  const chats = { store, open: () => {} };
  const around = (transcript: ReactNode) => (
    <SubsessionContext.Provider value={chats}>{transcript}</SubsessionContext.Provider>
  );
  open = await metalRowsHarness(scenario, { markdown: true, rows: () => rows, around, ...options });
}
const scenario = new SimBuilder("said", "a chat another one writes to").prompt("Water the beds.").build();

test("a message from another chat has its sender to open, and opens to its words and how it came", async () => {
  const calls: [string, Record<string, unknown>][] = [];
  await received({ host: (method, params) => void (method.startsWith("chat.") && calls.push([method, params])) });
  await open!.at(last(scenario));
  expect(row("m1")).toMatchObject({
    k: "received",
    label: "shed",
    sender: expect.stringContaining("shed"),
    buttons: [{ id: "reply", label: "Reply" }],
  });
  await open!.press("m1", "sender");
  expect(calls).toEqual([["chat.offer.open", { sessionId: "s-shed", sender: true }]]);
  // The name is no part of what opens the message.
  expect(row("m1").open).toBeUndefined();

  await open!.press("m1", row("m1").toggle);
  expect(under("m1")).toMatchObject([
    { k: "body", md: expect.any(Array) },
    { id: "m1:details", look: "details", label: "Details", above: 16 },
  ]);
  expect(row("m1:details")).not.toHaveProperty("text");
  await open!.press("m1:details", row("m1:details").toggle);
  expect(row("m1:details")).toMatchObject({ open: true, text: RAW });
});

test("a sender's name is of the chat it opens, which the page finds by the name when the message has no id", async () => {
  undo.push(() => (setSessionRefResolver(undefined), resetSessionRefs()));
  const chats = [
    { from: {}, session: "s-shed" },
    { from: { name: "pond" }, session: "s-pond", found: { sessionId: "s-pond", name: "pond" } },
    { from: { name: "gate" }, found: null },
  ];
  for (const { from, session, found } of chats) {
    let answer: (session: object | null) => void = () => {};
    const asked = new Promise<void>((heard) =>
      setSessionRefResolver(() => {
        heard();
        return new Promise((resolve) => (answer = (session) => resolve({ session })));
      }),
    );
    const reports: unknown[] = [];
    await received({}, from);
    const handler = { postMessage: (body: unknown) => void reports.push(body) };
    const back = installMessageMenuReporter(document, () => handler);
    await open!.at(last(scenario));
    if (found !== undefined) {
      expect(row("m1")).toMatchObject({ sender: expect.any(String) });
      expect(row("m1")).not.toHaveProperty("session");
      await act(async () => asked);
      await act(async () => answer(found));
      await open!.settle();
    }
    expect(row("m1").session).toBe(session);
    await open!.say({ menu: { id: "m1", at: "", press: "sender" } });
    expect(reports.pop()).toEqual(session ? { part: { session, sender: true } } : null);
    back();
    await open!.close();
    open = undefined;
  }
});

test("an answer to another chat's message is written over the app's rows, and says what came of it", async () => {
  const answers: Record<string, unknown>[] = [];
  let reachable = false;
  await received({
    host: (method, params) => {
      if (method !== "chat.message.reply") return undefined;
      answers.push(params);
      return reachable ? undefined : Promise.reject(new Error("away"));
    },
  });
  const resized = await appAlone(open!, scenario);
  const line = row("m1");
  await open!.press("m1", "reply");
  // It has the keyboard at once, before the app has left its place.
  expect(document.activeElement).toBe(field()!);
  await resized();
  expect(row("m1")).toMatchObject({ open: true });
  expect(row("m1")).not.toHaveProperty("buttons");
  expect(under("m1").slice(1)).toMatchObject([
    { look: "details" },
    { id: "m1:reply", k: "note", editing: { h: 60 }, indent: 16, above: 18 },
  ]);

  await type("Since when?");
  await keyed(open!, "Enter");
  await resized();
  expect(answers).toEqual([{ sessionId: "s-shed", msgId: "m-1", threadId: "t-1", text: "Since when?" }]);
  expect(field()!.value).toBe("Since when?");
  expect(under("m1").at(-1)).toMatchObject({ k: "note", look: "aside", state: "failed", indent: 16, above: 4 });

  reachable = true;
  await keyed(open!, "Enter");
  expect(answers).toHaveLength(2);
  expect(editor()).toBeNull();
  expect(under("m1").at(-1)).toMatchObject({ k: "note", look: "aside", label: "Replied", indent: 16, above: 16 });
  expect(under("m1").at(-1)).not.toHaveProperty("state");
  expect(under("m1").some(({ editing }) => editing)).toBe(false);
  expect(row("m1").buttons).toEqual(line.buttons);
});

test("an answer half written is there again after another thing was opened, and none is shown while it is away", async () => {
  await received();
  const resized = await appAlone(open!, scenario);
  await open!.press("m1", "reply");
  await resized();
  await type("Since");
  await open!.press("m1", row("m1").toggle);
  expect(editor()).toBeNull();
  expect(under("m1")).toEqual([]);
  await open!.press("m1", "reply");
  await resized();
  expect(field()!.value).toBe("Since");
  await act(async () => void delete document.documentElement.dataset.metalTranscript);
  await open!.settle();
  expect(under("m1").some(({ editing }) => editing)).toBe(false);
});
