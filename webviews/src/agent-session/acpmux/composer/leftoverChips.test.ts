// A held prompt's images that no composer took stay with the tab beside its words, and come back once.
import { afterEach, expect, test } from "bun:test";
import type { ComposerAttachment } from "../attachments";
import { keptAttachments } from "../pane/draftHost";
import type { KeptAttachments } from "./keptAttachments";
import { keepLeftoverChips, takeLeftoverChips } from "./leftoverChips";

const image = (id: string): ComposerAttachment => ({
  id,
  kind: "image",
  name: `${id}.png`,
  mimeType: "image/png",
  size: 3,
  data: "AQID",
});

const fakeStore = (): KeptAttachments & { held: Map<string, ComposerAttachment[]> } => {
  const held = new Map<string, ComposerAttachment[]>();
  return {
    held,
    read: async (key) => held.get(key) ?? [],
    write: async (key, chips) => {
      held.set(key, chips);
      return { held: chips.map((chip) => chip.id) };
    },
  };
};

test("images left for a tab come back once, in the order they were left", async () => {
  const store = fakeStore();
  await keepLeftoverChips(store, "tab-1", [image("a")]);
  await keepLeftoverChips(store, "tab-1", [image("b")]);
  expect((await takeLeftoverChips(store, "tab-1")).map((chip) => chip.id)).toEqual(["a", "b"]);
  expect(await takeLeftoverChips(store, "tab-1")).toEqual([]);
});

test("another tab never gets them", async () => {
  const store = fakeStore();
  await keepLeftoverChips(store, "tab-1", [image("a")]);
  expect(await takeLeftoverChips(store, "tab-2")).toEqual([]);
});

const page = globalThis as { window?: unknown };
const pageWindow = page.window;
afterEach(() => {
  if (pageWindow === undefined) delete page.window;
  else page.window = pageWindow;
});

test("the page's own store gives a tab its images back and never asks acpmux about the tab", async () => {
  const host = fakeStore();
  const asked: string[] = [];
  // The app refuses acpmux a key that is no chat of the pane's; its own chip store takes any key.
  const refuse = async ({ sessionId }: { sessionId: string }) => {
    asked.push(sessionId);
    throw new Error("transport.session_not_in_pane");
  };
  page.window = {
    cmuxAcpmuxActions: {
      "chat.readDraftAttachments": refuse,
      "chat.writeDraftAttachments": refuse,
      "chat.draftAttachments.get": ({ sessionId }: { sessionId: string }) => host.read(sessionId),
      "chat.draftAttachments": ({ sessionId, attachments }: { sessionId: string; attachments: ComposerAttachment[] }) =>
        host.write(sessionId, attachments),
    },
  };
  await keepLeftoverChips(keptAttachments, "tab-1", [image("a")]);
  await keepLeftoverChips(keptAttachments, "tab-1", [image("b")]);
  expect(await takeLeftoverChips(keptAttachments, "tab-1")).toEqual([image("a"), image("b")]);
  expect(await takeLeftoverChips(keptAttachments, "tab-1")).toEqual([]);
  expect(asked).toEqual([]);
});
