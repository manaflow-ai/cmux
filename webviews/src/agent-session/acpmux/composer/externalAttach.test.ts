import { expect, test } from "bun:test";
import { inlineToken, type ComposerAttachment } from "../../../chat/transcript/attachments";
import {
  composerReadback,
  externalFiles,
  noteStartRefused,
  resetStartRefused,
  takeExternalFiles,
  takeExternalInto,
} from "./externalAttach";

const PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";

test("the host's files become Files with their names, types and bytes", async () => {
  const [file, ...rest] = externalFiles({ files: [{ name: "Screenshot 1.png", type: "image/png", data: PNG }] });
  expect(rest).toEqual([]);
  expect(file?.name).toBe("Screenshot 1.png");
  expect(file?.type).toBe("image/png");
  const bytes = new Uint8Array(await file!.arrayBuffer());
  expect(bytes.length).toBe(atob(PNG).length);
  expect(String.fromCharCode(...bytes.slice(1, 4))).toBe("PNG");
});

test("an entry without a name or base64 data is left out, and an older host's answer is none", () => {
  expect(
    externalFiles({
      files: [{ type: "image/png", data: PNG }, { name: "a.png", data: "%%%" }, { name: "b.png" }, null],
    }),
  ).toEqual([]);
  for (const answer of [undefined, null, {}, { files: "x" }]) expect(externalFiles(answer)).toEqual([]);
});

test("the page takes the files with chat.attach.external, and a refusal is none", async () => {
  const asked: string[] = [];
  const files = await takeExternalFiles(async (method) => {
    asked.push(method);
    return { files: [{ name: "x.png", type: "image/png", data: PNG }] };
  });
  expect(asked).toEqual(["chat.attach.external"]);
  expect(files.map((file) => file.name)).toEqual(["x.png"]);
  expect(
    await takeExternalFiles(async () => {
      throw new Error("cmux.protocol.unknown_op");
    }),
  ).toEqual([]);
});

test("the readback is the contract chat.composer.get answers", () => {
  const chip = (name: string, source?: string): ComposerAttachment => ({
    id: name,
    kind: "image",
    name,
    mimeType: "image/png",
    size: 1234,
    ...(source ? { source: { name: source, bundleId: "com.apple.screenshot.launcher" } } : {}),
  });
  // A chip set in the text leaves no mark in the readback's text.
  expect(
    composerReadback({
      text: `${inlineToken("a.png")}look`,
      attachments: [chip("a.png", "Screenshot"), chip("b.png")],
    }),
  ).toEqual({
    text: "look",
    attachments: [
      { name: "a.png", mimeType: "image/png", bytes: 1234, source: "Screenshot" },
      { name: "b.png", mimeType: "image/png", bytes: 1234, source: "" },
    ],
    start_refused: null,
  });
});

test("a refused start's reason reads back with the prompt it handed back", () => {
  resetStartRefused();
  expect(composerReadback({ text: "", attachments: [] }).start_refused).toBeNull();
  noteStartRefused(Object.assign(new Error("the folder is not trusted"), { code: "trust_required" }), 1000);
  expect(composerReadback({ text: "Customize cmux: x", attachments: [] }).start_refused).toEqual({
    error: "trust_required: the folder is not trusted",
    at: 1000,
  });
  noteStartRefused("unavailable_now", 2000);
  expect(composerReadback({ text: "", attachments: [] }).start_refused).toEqual({ error: "unavailable_now", at: 2000 });
  resetStartRefused();
});

test("a host refusal's reason and detail read back with its code", () => {
  resetStartRefused();
  const refusal = Object.assign(new Error("Refused by the cmux host"), {
    code: "transport.path_invalid",
    reason: "path.no_start_folder",
  });
  noteStartRefused(refusal, 3000);
  expect(composerReadback({ text: "", attachments: [] }).start_refused?.error).toBe(
    "transport.path_invalid: Refused by the cmux host (path.no_start_folder)",
  );
  noteStartRefused(Object.assign(refusal, { detail: "/tmp/gone" }), 4000);
  expect(composerReadback({ text: "", attachments: [] }).start_refused?.error).toBe(
    "transport.path_invalid: Refused by the cmux host (path.no_start_folder) (/tmp/gone)",
  );
  resetStartRefused();
});

test("only a composer takes the files, with the keyboard; without one the host keeps them", async () => {
  const asked: string[] = [];
  const call = async (method: string) => {
    asked.push(method);
    return { files: [{ name: "x.png", type: "image/png", data: PNG }] };
  };
  expect(takeExternalInto(() => null, call)).toBe(false);
  expect(asked).toEqual([]);
  const took: string[] = [];
  let focused = 0;
  const asking = takeExternalInto(
    () => ({
      attachFiles: (files, kind) => took.push(...files.map((file) => `${kind}:${file.name}`)),
      focus: () => focused++,
    }),
    call,
  );
  expect(asking).toBe(true);
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(asked).toEqual(["chat.attach.external"]);
  expect(took).toEqual(["external:x.png"]);
  expect(focused).toBe(1);
});
