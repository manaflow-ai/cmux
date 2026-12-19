import { expect, test } from "bun:test";
import { DocumentSave, type DocumentSaveResult } from "../src/pages/shared/documentSave";
import type { PageClient } from "../src/pages/shared/pageClient";

test("replays the latest disk change against the saved hash before a queued save", async () => {
  const steps: unknown[] = [];
  let finishWrite!: (result: DocumentSaveResult) => void;
  const response = new Promise<DocumentSaveResult>((resolve) => {
    finishWrite = resolve;
  });
  let finishRetry!: () => void;
  const retry = new Promise<void>((resolve) => {
    finishRetry = resolve;
  });
  const client: PageClient = {
    call: async <R>(op: string, params: unknown) => {
      steps.push([op, params]);
      return (await response) as R;
    },
    subscribe: async () => () => undefined,
    handle: () => () => undefined,
  };
  const path = "/file";
  const save = new DocumentSave(
    { save: "test.save", conflict: "test.conflict", log: "test save failed" },
    {
      state: () => ({ status: "edited", conflict: null, unavailable: null }),
      set: (patch) => steps.push(patch),
      diskChanged: (change) => {
        steps.push(["replay", change.hash, save.hash]);
        save.receiveChange(change);
      },
      isDirty: () => true,
      replace: () => steps.push("replace"),
      cancelAutosave: () => steps.push("cancel autosave"),
      shouldSaveAgain: () => true,
      save: () => {
        steps.push("save again");
        return retry;
      },
      edited: () => steps.push("schedule autosave"),
    },
  );
  save.setBaseline("old text", "old hash");
  let completed = false;
  const first = save
    .write(client, path, "new text", () => "edited")
    .then(() => {
      completed = true;
    });
  const queued = save.queueSave();
  expect(queued).toBeInstanceOf(Promise);
  save.receiveChange({ path, hash: "earlier hash", text: "earlier change" });
  save.receiveChange({ path, hash: "new hash", text: "new text" });
  save.receiveChange({ path, hash: null, unavailable: "offline" });

  finishWrite({ hash: "new hash" });
  await queued;
  expect(completed).toBe(false);
  expect(steps).toEqual([
    { status: "saving" },
    ["test.save", { path, text: "new text", baseHash: "old hash" }],
    { unavailable: "offline" },
    { status: "edited" },
    ["replay", "new hash", "new hash"],
    "save again",
  ]);
  finishRetry();
  await first;
});
