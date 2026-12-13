// l10n-allow-file: test fixtures.
// A disposed fed client (AcpmuxDirectClient.fed: `warmRows`, `retainedSnapshot`, the guest page) leaves nothing
// behind. Its constructor adds its row store's host to the document's chat-rows receiver; a dispose that left it
// there kept every warmed chat's client, rows and records alive for the page's life, so a New Tab page or warm spare
// beside busy chats grew without bound (each chat that ran on is warmed again).
import { expect, test } from "bun:test";
import { importWithDom } from "./support/importWithDom";

const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));

test("disposing a fed client disposes its row source", () => {
  const client = AcpmuxDirectClient.fed("warm-chat", () => undefined);
  const rows = (client as unknown as { chatRows: { dispose(): void } }).chatRows;
  const original = rows.dispose;
  let calls = 0;
  rows.dispose = function () {
    calls += 1;
    original.call(this);
  };

  client.dispose();

  expect(calls).toBe(1);
});
