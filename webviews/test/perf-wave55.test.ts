import { describe, expect, test } from "bun:test";
import { sentVideosOf } from "../src/agent-session/acpmux/conversation/sentVideos";
import { dedupeReferences, fenceStep } from "../src/agent-session/acpmux/conversation/messageRefs";
import { drawnThought, hasThoughtHeading, thoughtParts } from "../src/agent-session/acpmux/conversation/thoughts";
import { drawnTerminalLine, toolFailure } from "../src/agent-session/acpmux/conversation/toolFailure";
import {
  bareImageSource,
  imageOnlyItems,
  isInlineUrl,
  proseImages,
} from "../src/agent-session/acpmux/conversation/inlineMedia";
import {
  isCappedPreview,
  wholeBlocksAfter,
  wholeBlocksBefore,
} from "../src/agent-session/acpmux/conversation/markdownCut";

describe("wave 55: sentVideos fast-path & parity", () => {
  test("returns empty without splitting when no video note or file part is present", () => {
    expect(sentVideosOf({ text: "plain\nmulti-line\nprompt" })).toEqual([]);
    expect(sentVideosOf({ text: "hello", inlineParts: [{ kind: "text", text: "world" }] })).toEqual([]);
  });

  test("extracts framed notes across text + inlineParts and falls back to bare video file parts", () => {
    const poster = {
      id: "p1",
      name: "demo.mp4 frame at 0:00",
      mimeType: "image/jpeg",
      src: "data:image/jpeg;base64,AA==",
    };
    const videos = sentVideosOf({
      text: "Here is my recording:\nFrames from the video demo.mp4 (0:12, 1280×720), in order, at: 0:00, 0:06",
      images: [poster],
      inlineParts: [
        { kind: "file", name: "demo.mp4", uri: "file:///tmp/demo.mp4", mimeType: "video/mp4" },
        {
          kind: "file",
          name: "bare.mov",
          uri: "file:///tmp/bare.mov",
          mimeType: "video/quicktime",
          width: 640,
          height: 480,
        },
      ],
    });
    expect(videos).toEqual([
      { name: "demo.mp4", path: "/tmp/demo.mp4", length: "0:12", width: 1280, height: 720, poster },
      { name: "bare.mov", path: "/tmp/bare.mov", width: 640, height: 480 },
    ]);
  });
});

describe("wave 55: messageRefs streaming dedupe parity", () => {
  test("returns original string untouched when no duplicate refs exist and respects code fences", () => {
    const headingOnly = "## Summary\n### Details\nFixed #123 cleanly.";
    expect(dedupeReferences(headingOnly, "manaflow-ai/cmux")).toBe(headingOnly);

    const fenced = "```ts\n// MERGED #12 (#12)\n```\nMERGED #12 (#12) ok";
    expect(dedupeReferences(fenced, "manaflow-ai/cmux")).toBe("```ts\n// MERGED #12 (#12)\n```\nMERGED #12 ok");

    expect(dedupeReferences("MERGED #23825 (4c656ea8) manaflow-ai/cmux#23825 — done", "manaflow-ai/cmux")).toBe(
      "MERGED #23825 (4c656ea8) — done",
    );
    expect(dedupeReferences("Keep `#99` and #99 separate", "manaflow-ai/cmux")).toBe("Keep `#99` and #99 separate");
    expect(fenceStep("~~~md", undefined)).toEqual({ open: "~~~", fenced: true });
    expect(fenceStep("~~~", "~~~")).toEqual({ open: undefined, fenced: true });
  });
});

describe("wave 55: thoughts heading & part streaming parity", () => {
  test("handles plain thoughts, whole-line headings, inline bold lead-ins, and Unicode leading whitespace", () => {
    expect(hasThoughtHeading("Just checking the diff\nno headings here")).toBe(false);
    expect(thoughtParts("\n\nJust checking the diff\n\n")).toEqual([{ text: "Just checking the diff" }]);

    const structured = [
      "**Step 1**",
      "Checking callers.",
      "**Step 2:** Inspecting edge cases.",
      "Still checking.",
      "\u00a0# Final check",
      "All done.",
    ].join("\n");
    expect(hasThoughtHeading(structured)).toBe(true);
    expect(thoughtParts(structured)).toEqual([
      { title: "Step 1" },
      { text: "Checking callers." },
      { title: "Step 2" },
      { text: "Inspecting edge cases.\nStill checking." },
      { title: "Final check" },
      { text: "All done." },
    ]);
    expect(drawnThought(structured)).toBe(
      "Step 1\nChecking callers.\nStep 2\nInspecting edge cases.\nStill checking.\nFinal check\nAll done.",
    );
  });
});

describe("wave 55: toolFailure streaming cause & CR redraw parity", () => {
  test("resolves CR redraws, Unicode words, timeout lines, and backward shell error scan", () => {
    const crLog = "Exit code 1\nloading 10%\rloading 100% failed to compile\nok";
    expect(toolFailure({ id: "t", title: "shell", status: "failed", output: crLog })).toMatchObject({
      kind: "exit",
      exitCode: 1,
      cause: "loading 100% failed to compile",
    });

    const timeoutLog = "   \nstep 1\nCommand timed out after 30s\n   ";
    expect(toolFailure({ id: "t", title: "shell", status: "failed", output: timeoutLog })).toMatchObject({
      kind: "timeout",
    });

    // Non-ASCII words without ASCII letters/digits
    const cjk = toolFailure({ id: "t", title: "shell", status: "failed", output: "\n   \n访问被拒绝\n" });
    expect(cjk).toMatchObject({ kind: "error", cause: "访问被拒绝" });

    // Surrogate-pair truncation boundary
    const longEmoji = `${"a".repeat(298)}😀tail`;
    const truncated = toolFailure({ id: "t", title: "shell", status: "failed", output: longEmoji });
    expect(truncated?.cause?.endsWith("…")).toBe(true);
    expect(truncated?.cause).not.toMatch(/[\uD800-\uDBFF]…$/);

    // Leading-CR / blank-CR inputs must terminate cleanly without lastIndexOf(-1) looping
    expect(drawnTerminalLine("\r   ")).toBe("");
    expect(drawnTerminalLine("\r\r   ")).toBe("");
    expect(drawnTerminalLine("\rleading CR redraw")).toBe("leading CR redraw");
    expect(drawnTerminalLine("\rleading CR redraw\r   ")).toBe("leading CR redraw");
    expect(toolFailure({ id: "t", title: "shell", status: "failed", output: "\r   " })).toMatchObject({
      kind: "error",
      cause: undefined,
    });
    expect(
      toolFailure({ id: "t", title: "shell", status: "failed", output: "\r   \n\rbuild failed\r   " }),
    ).toMatchObject({
      kind: "error",
      cause: "build failed",
    });
  });
});

describe("wave 55: inlineMedia fast-path & URL/file percent-encoding parity", () => {
  test("skips non-media prose cleanly while matching images, SVGs, videos, and percent-encoded file URLs", () => {
    expect(
      proseImages("Updated `src/app.ts` and `webviews/src/fileKinds.ts` (see https://example.com/guide)."),
    ).toEqual([]);
    expect(
      proseImages("Look at `/tmp/shot.png` and [clip](https://cdn.example.com/demo.mp4) and `/tmp/icon.svg`."),
    ).toEqual([
      { src: "/tmp/shot.png", alt: "" },
      { src: "https://cdn.example.com/demo.mp4", alt: "clip" },
      { src: "/tmp/icon.svg", alt: "" },
    ]);
    // Percent-encoded extensions in file:// URLs, local Markdown links, and HTTPS video URLs must still be recognized
    expect(proseImages("Check `file:///tmp/shot%2Epng` now.")).toEqual([{ src: "/tmp/shot.png", alt: "" }]);
    expect(proseImages("See [shot](/tmp/shot%2Epng) here.")).toEqual([{ src: "/tmp/shot%2Epng", alt: "shot" }]);
    expect(proseImages("Watch https://cdn.example.com/clip%2Emp4 now.")).toEqual([
      { src: "https://cdn.example.com/clip%2Emp4", alt: "" },
    ]);
    expect(isInlineUrl("https://cdn.example.com/clip.webm?sig=1")).toBe(true);
    expect(isInlineUrl("  https://cdn.example.com/clip.mp4")).toBe(true);
    expect(isInlineUrl("https:cdn.example.com/clip.mp4")).toBe(true);
    expect(isInlineUrl("http://cdn.example.com/clip.mp4")).toBe(false);
    expect(bareImageSource("https:cdn.example.com/clip.mp4")).toBeUndefined();
    expect(bareImageSource("/tmp/pic.png:12")).toBeUndefined();
    expect(imageOnlyItems("Before: ![before](/tmp/a.png)\nAfter: ![after](/tmp/b.png)")).toEqual([
      { src: "/tmp/a.png", alt: "before", label: "Before" },
      { src: "/tmp/b.png", alt: "after", label: "After" },
    ]);
    expect(imageOnlyItems("Not an image paragraph\n![a](/tmp/a.png)")).toBeUndefined();
  });
});

describe("wave 55: markdownCut code-point & unfenced fast-path parity", () => {
  test("counts astral code points without Array.from and matches before/after block cuts", () => {
    // 4 emoji (8 UTF-16 units) + ellipsis (1) = 5 code points
    expect(isCappedPreview("😀😀😀😀…", 5)).toBe(true);
    expect(isCappedPreview("😀😀😀😀…", 20)).toBe(false);
    expect(isCappedPreview("no ellipsis", 11)).toBe(false);

    expect(wholeBlocksBefore("First paragraph.\n\n- item 1\n- item 2\n- cut **bo…")).toBe(
      "First paragraph.\n\n- item 1\n- item 2",
    );
    expect(wholeBlocksBefore("Only one cut paragraph…")).toBe("");
    expect(wholeBlocksBefore("First.\n\n   …")).toBe("First.");
    expect(wholeBlocksBefore("Para 1\n\n```ts\nconst x = 1;…")).toBe("Para 1");

    expect(wholeBlocksAfter("…cut start\n\nWhole second.\n\nWhole third.")).toBe("Whole second.\n\nWhole third.");
    expect(wholeBlocksAfter("…inside code\n```\n\nAfter fence.")).toBe("After fence.");
    expect(wholeBlocksAfter("…no blank line")).toBe("");
  });
});
