// An open whose first page cuts an ended turn of big edits draws that turn whole once its older records
// land, never a page at a time (direct.ts `fetchOlder`, `cutTurnOpener`). A page at a time, each older
// page of the turn drew its own part of the turn's edited-files card above the reader: "Edited 1 file",
// then 8 files, 21, and at last all 25, over 1.6 s (a 3 MB turn of 300 KB edit records, 256 KB pages).
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = (["window", "document"] as const).map((key) => [key, key in scope, scope[key]] as const);

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
}, 120_000);
afterAll(async () => {
  await teardownDom(saved, { window: dom.window });
}, 120_000);

const EDITS = 30;
/// Each edit's file: about 20 KB before and after, so one edit record is about 40 KB and a rest page
/// (256 KB) holds six of them. Before the fix the open drew 7 of the 30 edits, then more per page.
const file = (name: string, version: number) =>
  Array.from({ length: 400 }, (_, line) => `export const ${name}_${line} = ${version}; // padding padding`).join("\n");

/// Waits until `done` or the deadline: the open's backfill runs after two frames and an idle slot.
/// Each step only yields to the next task, so it ends with the task that draws the turn.
const settle = async (done: () => boolean) => {
  const deadline = Date.now() + 30_000;
  while (!done() && Date.now() < deadline) await new Promise((resolve) => setTimeout(resolve, 0));
};

type Row = { kind: string; items?: { tool?: { kind?: string } }[] };
/// The edit calls a snapshot's edited-files cards list.
const editsDrawn = (rows: readonly Row[]) =>
  rows
    .filter((row) => row.kind === "activity")
    .reduce((sum, row) => sum + (row.items ?? []).filter((item) => item.tool?.kind === "edit").length, 0);

test("an ended turn of big edits cut by the first page lands whole, in one step", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  let socket: any;
  const drawn: number[] = [];
  let shown: string | undefined;
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      if (snapshot.sessionId === shown) drawn.push(editsDrawn(snapshot.rows as Row[]));
    },
    undefined,
    () => {
      socket = new MockAcpmuxSocket(() => Promise.resolve());
      return socket as unknown as WebSocket;
    },
  );
  try {
    // A short chat, then one ended turn of EDITS big edits and a reply long enough to fill the first page.
    const id: string = socket.seedLoadSession(3, true);
    // Paged as a long chat is: the mock opens a small light chat whole.
    socket.openWhole.delete(id);
    shown = id;
    const at = Date.now();
    socket.record(id, { mux: "user_message", msg: { text: "edit every file" } }, at);
    socket.record(id, { mux: "turn_started", msg: {} }, at);
    for (let edit = 0; edit < EDITS; edit++)
      socket.record(
        id,
        {
          update: {
            sessionUpdate: "tool_call",
            toolCallId: `edit-${edit}`,
            kind: "edit",
            title: `Edit src/file${edit}.ts`,
            status: "completed",
            locations: [{ path: `/mock/project/src/file${edit}.ts`, line: 1 }],
            content: [
              {
                type: "diff",
                path: `/mock/project/src/file${edit}.ts`,
                oldText: file(`f${edit}`, 1),
                newText: file(`f${edit}`, 2),
              },
            ],
          },
        },
        at,
      );
    for (let chunk = 0; chunk < 8; chunk++)
      socket.record(
        id,
        {
          update: {
            sessionUpdate: "agent_message_chunk",
            messageId: "reply",
            content: { type: "text", text: `Done, part ${chunk}. ${"More detail on the change. ".repeat(40)}` },
          },
        },
        at,
      );
    socket.record(id, { mux: "turn_result", msg: { status: "completed" } }, at);

    await client.select(id);
    await settle(() => drawn.at(-1) === EDITS);
    // The open's backfill brought the whole turn: its card lists every edit.
    expect(drawn.at(-1)).toBe(EDITS);
    // And no frame drew part of it.
    expect(drawn.filter((count) => count > 0 && count < EDITS)).toEqual([]);
  } finally {
    client.close();
  }
}, 120_000);
