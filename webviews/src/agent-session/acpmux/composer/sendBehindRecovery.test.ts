import { expect, test } from "bun:test";
import { isBehindSend, sendBehind, settleAllBehindSend } from "./sendBehind";

const file = { id: "draft-link", kind: "link" as const, name: "notes.txt", size: 3, mimeType: "text/plain" };

test("a restored link without a path or a live upload still requires repair", async () => {
  const image = { ...file, id: "preview", kind: "image" as const, mimeType: "image/png", data: "YWJj" };
  const ready = { ...file, id: "ready", path: "/tmp/notes.txt" };
  const result = await settleAllBehindSend([ready, file, image]);
  expect(result.attachments).toEqual([ready, image]);
  expect(result.error).toBeTruthy();
  expect(isBehindSend(file)).toBe(true);
  expect(isBehindSend(ready)).toBe(false);
  expect(isBehindSend(image)).toBe(false);
});

test("a live upload takes precedence over the missing path and preserves inline placement", async () => {
  const pending = { ...file, id: "live", inline: true };
  const ready = { ...file, id: pending.id, path: "/tmp/notes.txt" };
  sendBehind(pending.id, Promise.resolve({ chip: ready }));
  expect(isBehindSend(pending)).toBe(true);
  expect(await settleAllBehindSend([pending])).toEqual({ attachments: [{ ...ready, inline: true }] });
  expect(isBehindSend(ready)).toBe(false);
});
