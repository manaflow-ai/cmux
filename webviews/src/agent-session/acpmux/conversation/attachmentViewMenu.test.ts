// l10n-allow-file: test fixtures.
// Attachment view lives in Settings > Chats (`agentPane.attachmentView`), not in a sent prompt's
// right-click menu.
import { afterEach, expect, test } from "bun:test";
import type { AcpmuxSnapshot } from "../model";
import { setComposerSettings } from "../composerSettings";
import { messageMenuTarget } from "./messageMenu";

const image = { id: "img-1", name: "shot.png", mimeType: "image/png", src: "cmux-image://img-1" };
const rows = [
  { id: "u1", kind: "user", text: "look at this", at: 1, images: [image] },
  { id: "u2", kind: "user", text: "no pictures", at: 2 },
  {
    id: "u3",
    kind: "user",
    text: "a file",
    at: 3,
    inlineParts: [
      { kind: "text", text: "a file " },
      { kind: "file", id: "f1", name: "notes.md" },
    ],
  },
  { id: "a1", kind: "assistant", text: "answer", at: 4 },
];
const snapshot = { canFork: false, isWorking: false, connection: "connected", rows } as unknown as AcpmuxSnapshot;

afterEach(() => setComposerSettings({ attachmentView: "strip" }));

test("sent prompts and replies never report attachmentView for the context menu", () => {
  for (const view of ["strip", "inline"] as const) {
    setComposerSettings({ attachmentView: view });
    for (const id of ["u1", "u2", "u3", "a1"]) {
      expect(messageMenuTarget(snapshot, id)).not.toHaveProperty("attachmentView");
    }
  }
});
