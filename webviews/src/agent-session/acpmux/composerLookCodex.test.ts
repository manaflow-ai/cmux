// agentPane.composerLook "codex" (CMUX-642 composer parity, Leo: "make customization for codex, t3code,
// claude code app (everything)"): Studio's in-box row with the attach + leading it and no paperclip.
import { afterEach, describe, expect, it } from "bun:test";
import { readComposerSettings, setComposerSettings } from "./composerSettings";
import { setPreviewComposerLook } from "./composerLook";

describe("composerLook codex", () => {
  afterEach(() => {
    setComposerSettings({});
    setPreviewComposerLook(undefined);
  });

  it("reads codex, studio and auto, and anything else as auto", () => {
    expect(readComposerSettings({ composerLook: "codex" }).composerLook).toBe("codex");
    expect(readComposerSettings({ composerLook: "studio" }).composerLook).toBe("studio");
    expect(readComposerSettings({ composerLook: "Codex" }).composerLook).toBe("auto");
    expect(readComposerSettings({}).composerLook).toBe("auto");
  });
});
