import { expect, test } from "bun:test";
import { isBehindSend, sendBehind, settleAllBehindSend, type BehindSendResult } from "./composer/sendBehind";
import { StartingSends, type StartingPlace, type StartingSend } from "./startingSends";

function gate<T>() {
  let finish!: (value: T) => void;
  const promise = new Promise<T>((resolve) => (finish = resolve));
  return { promise, finish };
}

const tick = () => new Promise<void>((resolve) => setImmediate(resolve));

for (const mode of ["stay", "leave", "started", "another new chat", "already returned"] as const) {
  test(`a refusal while the next file settles restores only the owning chat (${mode})`, async () => {
    const fresh = mode === "started" || mode === "another new chat";
    let place: StartingPlace = fresh ? { visit: 1 } : { chat: "A", visit: 1 };
    let started: { sessionId: string; visit: number } | undefined;
    const refusal = gate<void>();
    const upload = gate<BehindSendResult>();
    const saved = gate<void>();
    const local: string[] = [];
    const drafts: (readonly StartingSend[])[] = [];
    const sent: string[] = [];
    const sends = new StartingSends(
      () => {},
      (text) => local.unshift(text),
      () => place,
      {
        started: () => started,
        alreadyReturned: (error) => error === "returned",
        saveDrafts: async (rows) => {
          drafts.push(rows);
          await saved.promise;
        },
      },
    );
    const link = { id: crypto.randomUUID(), kind: "link" as const, name: "x.txt", size: 1, mimeType: "text/plain" };
    sendBehind(link.id, upload.promise);
    sends.add("first", [], async (text) => {
      sent.push(text);
      await refusal.promise;
      throw mode === "already returned" ? "returned" : "refused";
    });
    sends.add("second", [link], async (text) => sent.push(text));
    refusal.finish();
    await tick();
    const settling = sends.busy;
    if (mode === "started") started = { sessionId: "A", visit: 1 };
    if (mode === "another new chat") place = { visit: 2 };
    else if (mode !== "stay") place = { chat: mode === "started" ? "A" : "C", visit: 2 };
    upload.finish({ chip: { ...link, path: "/tmp/x.txt" } });
    await tick();
    const saving = sends.busy;
    saved.finish();
    await tick();
    expect(sent).toEqual(["first"]);
    const here = mode === "stay" || mode === "started";
    expect(local).toEqual(here ? ["first", "second"] : []);
    expect(drafts).toHaveLength(here ? 0 : 1);
    if (!here) {
      const batch = drafts[0]!;
      expect(batch.map((row) => row.text)).toEqual(mode === "already returned" ? ["second"] : ["first", "second"]);
      expect(batch.every((row) => row.sentIn.visit === 1 && row.sentIn.chat === (fresh ? undefined : "A"))).toBe(true);
      expect(batch.at(-1)?.attachments[0]?.path).toBe("/tmp/x.txt");
      expect(saving).toBe(true);
    }
    expect(settling).toBe(true);
    expect(sends.busy).toBe(false);
  });
}

test("a failed upload comes back with the draft and still requires repair", async () => {
  const link = { id: crypto.randomUUID(), kind: "link" as const, name: "x.txt", size: 1, mimeType: "text/plain" };
  const ready = { ...link, id: crypto.randomUUID(), path: "/tmp/ready.txt" };
  const upload = gate<BehindSendResult>();
  sendBehind(link.id, upload.promise);
  let place = { chat: "A", visit: 1 };
  const drafts: StartingSend[] = [];
  const sends = new StartingSends(
    () => {},
    () => {},
    () => place,
    {
      started: () => undefined,
      alreadyReturned: () => false,
      saveDrafts: async (rows) => drafts.push(...rows),
    },
  );
  sends.add("compare", [link, ready], async () => Promise.reject(new Error("refused")));
  await tick();
  place = { chat: "C", visit: 2 };
  upload.finish({ error: "interrupted" });
  await tick();
  expect(drafts[0]?.sentIn.chat).toBe("A");
  const files = drafts[0]!.attachments;
  expect(files.map((file) => file.id)).toEqual([link.id, ready.id]);
  expect(isBehindSend(files[0]!)).toBe(true);
  expect(await settleAllBehindSend(files)).toEqual({ error: "interrupted", attachments: [ready] });
});

test("a rejected draft save preserves only that chat's batch and allows the next send", async () => {
  let place = { chat: "A", visit: 1 };
  const saved: string[] = [];
  const local: string[] = [];
  const sent: string[] = [];
  const sends = new StartingSends(
    () => {},
    (text) => local.unshift(text),
    () => place,
    {
      started: () => undefined,
      alreadyReturned: () => false,
      saveDrafts: async (rows) => {
        if (rows[0]?.sentIn.chat === "A") throw new Error("draft unavailable");
        saved.push(...rows.map((row) => row.text));
      },
    },
  );
  sends.add("one", [], async () => Promise.reject(new Error("refused")));
  sends.add("two", [], async (text) => sent.push(text));
  place = { chat: "B", visit: 2 };
  sends.add("three", [], async (text) => sent.push(text));
  place = { chat: "C", visit: 3 };
  await tick();
  sends.add("four", [], async (text) => sent.push(text));
  await tick();
  expect(sent).toEqual(["four"]);
  expect(saved).toEqual(["three"]);
  expect(local).toEqual([]);
  expect(sends.busy).toBe(true);
  place = { chat: "A", visit: 4 };
  sends.restoreHere();
  sends.restoreHere();
  expect(local).toEqual(["one", "two"]);
  expect(sends.busy).toBe(false);
});
