import { expect, test } from "bun:test";
import { pendingAttachmentBlocksSend } from "./attachmentIntake";

test("an uploading image still blocks Send while its source lookup is pending", () => {
  expect(
    pendingAttachmentBlocksSend({
      id: "image",
      name: "screenshot.png",
      image: true,
      uploading: true,
      sourcePending: true,
    }),
  ).toBe(true);
});
