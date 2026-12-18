import { readFileSync } from "node:fs";
import { describe, expect, test } from "bun:test";
import { experimentArm } from "../../experiments/experiment";
import { applyChatDisplay, resolveChatDisplay } from "./chatDisplay";
import {
  CODE_HARMONIZED_COLOR_KEY,
  resolveTranscriptColorArm,
  transcriptColorAttribute,
  transcriptColorLook,
  type TranscriptColorArm,
} from "./transcriptColor.experiment";

function fakeRoot() {
  const styles = new Map<string, string>();
  const attrs = new Map<string, string>();
  return {
    styles,
    attrs,
    el: {
      style: {
        setProperty: (k: string, v: string) => void styles.set(k, v),
        removeProperty: (k: string) => void styles.delete(k),
      },
      setAttribute: (k: string, v: string) => void attrs.set(k, v),
      removeAttribute: (k: string) => void attrs.delete(k),
    } as unknown as HTMLElement,
  };
}

describe("transcript semantic color setting and experiment", () => {
  test("defaults to off and exposes three distinct visual arms", () => {
    expect(CODE_HARMONIZED_COLOR_KEY).toBe("agentPane.display.code.harmonizedColor");
    expect(transcriptColorLook.defaultArm).toBe("off");
    expect(Object.keys(transcriptColorLook.arms)).toEqual(["off", "periwinkle", "harmonized", "editorial"]);
    expect(experimentArm(transcriptColorLook, { overrides: {}, stored: {} })).toBe("off");
    expect(transcriptColorAttribute("off")).toBeNull();
    expect(transcriptColorAttribute("periwinkle")).toBe("periwinkle");
    expect(transcriptColorAttribute("harmonized")).toBe("harmonized");
    expect(transcriptColorAttribute("editorial")).toBe("editorial");
  });

  test("resolves harmonized arm from agentPane.display.code.harmonizedColor when off by default", () => {
    expect(resolveTranscriptColorArm({}, "off")).toBe("off");
    expect(resolveTranscriptColorArm({ [CODE_HARMONIZED_COLOR_KEY]: false }, "off")).toBe("off");
    expect(resolveTranscriptColorArm({ [CODE_HARMONIZED_COLOR_KEY]: "on" }, "off")).toBe("off");
    expect(resolveTranscriptColorArm({ [CODE_HARMONIZED_COLOR_KEY]: true }, "off")).toBe("harmonized");
    // Explicit non-default experiment arm still wins for gallery A/B comparison.
    expect(resolveTranscriptColorArm({ [CODE_HARMONIZED_COLOR_KEY]: false }, "periwinkle")).toBe("periwinkle");
    expect(resolveTranscriptColorArm({ [CODE_HARMONIZED_COLOR_KEY]: true }, "editorial")).toBe("editorial");
  });

  test("applyChatDisplay leaves data-transcript-color unset on off and toggles each arm cleanly", () => {
    const root = fakeRoot();
    const display = resolveChatDisplay({});

    applyChatDisplay(root.el, display, "off", "off");
    expect(root.attrs.has("data-transcript-color")).toBe(false);

    for (const arm of ["periwinkle", "harmonized", "editorial"] as Exclude<TranscriptColorArm, "off">[]) {
      applyChatDisplay(root.el, display, "off", arm);
      expect(root.attrs.get("data-transcript-color")).toBe(arm);
    }

    // High-contrast mode takes precedence and clears semantic tinting.
    applyChatDisplay(root.el, display, "high", "harmonized");
    expect(root.attrs.has("data-transcript-color")).toBe(false);

    applyChatDisplay(root.el, display, "off", "off");
    expect(root.attrs.has("data-transcript-color")).toBe(false);
  });

  test("conversation.css defines all three arm selectors and preserves linked code ink", () => {
    const css = readFileSync(new URL("./conversation/conversation.css", import.meta.url), "utf8");
    expect(css).toContain(':root[data-transcript-color="periwinkle"]');
    expect(css).toContain(':root[data-transcript-color="harmonized"]');
    expect(css).toContain(':root[data-transcript-color="editorial"]');
    expect(css).toContain(":root[data-transcript-color] .cv-md .cv-link .cv-code");
    expect(css).toContain(":root[data-transcript-color] .cv-md .cv-link.cv-session-ref > .cv-code");
  });
});
