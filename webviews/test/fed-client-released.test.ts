// l10n-allow-file: test fixtures.
// A disposed fed client (AcpmuxDirectClient.fed: `warmRows`, `retainedSnapshot`, the guest page) leaves nothing
// behind. Its constructor adds its row store's host to the document's chat-rows receiver; a dispose that left it
// there kept every warmed chat's client, rows and records alive for the page's life, so a New Tab page or warm spare
// beside busy chats grew without bound (each chat that ran on is warmed again).
import { expect, spyOn, test } from "bun:test";
import { ChatRowsHost } from "../src/agent-session/acpmux/rows/host";
import { addChatRowsHost, receiveChatRows, resetChatRowsReceiver } from "../src/agent-session/acpmux/rows/receiver";
import { ChatRowStore } from "../src/agent-session/acpmux/rows/store";
import { syncLanes } from "./support/chatRowsFeed";
import { importWithDom } from "./support/importWithDom";

const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));

test("row updates visit only the live host after fed clients are disposed", () => {
  const post = async () => ({});
  const live = new ChatRowsHost(post);
  const lookup = spyOn(ChatRowStore.prototype, "has");
  try {
    for (let index = 0; index < 20; index++) AcpmuxDirectClient.fed(`warm-${index}`, () => undefined).dispose();
    addChatRowsHost(live, post);
    lookup.mockClear();
    const changes = [JSON.stringify({ kind: "chatDropped", sid: "unclaimed" })];
    receiveChatRows({ batch: 1, changes }, syncLanes());
    expect(lookup).toHaveBeenCalledTimes(1);
    expect(lookup).toHaveBeenCalledWith("unclaimed");
  } finally {
    lookup.mockRestore();
    resetChatRowsReceiver();
  }
});
