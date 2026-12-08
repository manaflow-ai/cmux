import { afterEach, expect, test } from "bun:test";
import { buildAgyTerminalReroutePayload } from "../src/agent-session/acpmux/agyTerminalReroute";
import { inlineToken, type ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import { DEFAULT_COMPOSER, readComposerSettings, setComposerSettings } from "../src/agent-session/acpmux/composerSettings";
import { newTabScreenActions } from "../src/agent-session/acpmux/newtab/screenActions";

afterEach(() => {
  setComposerSettings(DEFAULT_COMPOSER);
});

test("composer settings reads reroutePromptsToAgyTerminal flag", () => {
  expect(DEFAULT_COMPOSER.reroutePromptsToAgyTerminal).toBe(false);
  expect(readComposerSettings({}).reroutePromptsToAgyTerminal).toBe(false);
  expect(readComposerSettings({ reroutePromptsToAgyTerminal: true }).reroutePromptsToAgyTerminal).toBe(true);
  expect(readComposerSettings({ reroutePromptsToAgyTerminal: "true" }).reroutePromptsToAgyTerminal).toBe(false);
});

test("buildAgyTerminalReroutePayload strips inline tokens and preserves image paths and base64 bytes", () => {
  const pastedImage: ComposerAttachment = {
    id: "img-1",
    kind: "image",
    inline: true,
    name: "screenshot.png",
    mimeType: "image/png",
    size: 12,
    data: "iVBORw0KGgo=",
  };
  const diskImage: ComposerAttachment = {
    id: "img-2",
    kind: "image",
    name: "bug.png",
    mimeType: "image/png",
    size: 24,
    data: "previewBase64",
    originalPath: "/Users/lawrence/Desktop/bug.png",
    originalName: "bug.png",
  };
  const linkedFile: ComposerAttachment = {
    id: "file-1",
    kind: "link",
    name: "spec.pdf",
    mimeType: "application/pdf",
    size: 100,
    path: "/Users/lawrence/Desktop/spec.pdf",
  };

  const payload = buildAgyTerminalReroutePayload(
    `Look at ${inlineToken("img-1")} and fix this`,
    [pastedImage, diskImage, linkedFile],
    { cwd: "/Users/lawrence/fun/cmux", harness: "antigravity" },
  );

  expect(payload).toEqual({
    text: "Look at  and fix this",
    cwd: "/Users/lawrence/fun/cmux",
    harness: "antigravity",
    attachments: [
      { name: "screenshot.png", mimeType: "image/png", data: "iVBORw0KGgo=" },
      { name: "bug.png", mimeType: "image/png", path: "/Users/lawrence/Desktop/bug.png", data: "previewBase64" },
      { name: "spec.pdf", mimeType: "application/pdf", path: "/Users/lawrence/Desktop/spec.pdf" },
    ],
  });
});

test("buildAgyTerminalReroutePayload returns undefined for blank prompt with no attachments", () => {
  expect(buildAgyTerminalReroutePayload("   \n\t  ", [])).toBeUndefined();
});

test("newTabScreenActions reroutes local prompt with image to agy terminal when enabled", async () => {
  setComposerSettings({ reroutePromptsToAgyTerminal: true });
  const calls: Array<[string, Record<string, unknown> | undefined]> = [];
  const actions = newTabScreenActions({
    callNative: async (method, params) => {
      calls.push([method, params]);
      return { rerouted: true };
    },
    cwd: "/Users/lawrence/fun/cmux",
    leave: () => undefined,
    selectSession: () => undefined,
    showAllChats: () => undefined,
    runShell: () => undefined,
  });

  const shot: ComposerAttachment = {
    id: "shot-1",
    kind: "image",
    name: "ui.png",
    mimeType: "image/png",
    size: 10,
    data: "iVBORw0KGgo=",
  };

  await actions.onAsk("antigravity", "fix the tab bar", "/Users/lawrence/fun/cmux", undefined, false, [shot]);

  expect(calls).toEqual([
    [
      "chat.rerouteToTerminal",
      {
        text: "fix the tab bar",
        cwd: "/Users/lawrence/fun/cmux",
        harness: "antigravity",
        attachments: [{ name: "ui.png", mimeType: "image/png", data: "iVBORw0KGgo=" }],
      },
    ],
  ]);
});
