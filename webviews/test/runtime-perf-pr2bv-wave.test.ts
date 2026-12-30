import { describe, expect, test } from "bun:test";
import { mediaKind } from "../src/agent-session/acpmux/chips/mediaKind";
import { agentRef, resolvedTarget } from "../src/agent-session/acpmux/conversation/sessionRefs";
import { writeCall } from "../src/agent-session/acpmux/conversation/writeLabelModel";
import { agentKey } from "../src/agent-session/shared/agentKey";
import { MOTION_SPRINGS, curtainKeyframes, springCurve, springSlideKeyframes } from "../src/files-panel-motion";
import { chiefShortModelName } from "../src/pages/home-channels/chiefNames";
import { quoteMarkdown } from "../src/pages/home-channels/quoteSelection";
import { parseRoute } from "../src/pages/tasks/route";

describe("PR #2bv webviews runtime perf wave", () => {
  test("agentKey extracts lowercased first word across ASCII, uppercase, separators, and Unicode", () => {
    expect(agentKey(undefined)).toBeUndefined();
    expect(agentKey("")).toBeUndefined();
    expect(agentKey("  ---___  ")).toBeUndefined();
    expect(agentKey("claude")).toBe("claude");
    expect(agentKey("claude-sr")).toBe("claude");
    expect(agentKey("  --Codex_Pro ")).toBe("codex");
    expect(agentKey("Café-Agent")).toBe("café");
  });

  test("mediaKind classifies video/audio extensions without RegExp or query/hash split", () => {
    expect(mediaKind("/tmp/clip.MP4?token=1#t=2")).toBe("video");
    expect(mediaKind("file:///Users/me/demo.webm#frag")).toBe("video");
    expect(mediaKind("notes/audio.m4a?dl=1")).toBe("audio");
    expect(mediaKind("notes/audio.FLAC")).toBe("audio");
    expect(mediaKind("/a/b.mp4/readme.txt")).toBeUndefined();
    expect(mediaKind("trailing.")).toBeUndefined();
    expect(mediaKind("noext")).toBeUndefined();
  });

  test("tasks parseRoute strips hash prefix and skips URLSearchParams when unnecessary", () => {
    expect(parseRoute("")).toEqual({});
    expect(parseRoute("#/all")).toEqual({ scope: "all" });
    expect(parseRoute("#mine")).toEqual({ scope: "mine" });
    expect(parseRoute("#/all?foo=bar")).toEqual({ scope: "all" });
    expect(parseRoute("#/mine?new=42")).toEqual({ scope: "mine", newTask: "42" });
    expect(parseRoute("#/?%6eew=7")).toEqual({ newTask: "7" });
    expect(parseRoute("#/other?new=")).toEqual({});
  });

  test("writeCall parses first word cleanly for Write tools", () => {
    expect(
      writeCall({
        id: "w1",
        kind: "edit",
        title: "  Write   src/app.ts",
        status: "in_progress",
        diffs: [{ path: "src/app.ts", oldText: "", newText: "x" }],
      }),
    ).toEqual({ path: "src/app.ts" });
    expect(
      writeCall({
        id: "w2",
        kind: "edit",
        title: "Read src/app.ts",
        status: "in_progress",
      }),
    ).toBeUndefined();
  });

  test("quoteMarkdown formats single, empty, and multi-line selections identically", () => {
    expect(quoteMarkdown("")).toBe(">\n\n");
    expect(quoteMarkdown("   ")).toBe(">\n\n");
    expect(quoteMarkdown("hello\n\nworld  \n")).toBe("> hello\n>\n> world\n\n");
  });

  test("chiefShortModelName strips ASCII and Unicode harness prefixes without per-call RegExp", () => {
    expect(chiefShortModelName("Claude Code Opus 5.5", "Claude Code")).toBe("Opus 5.5");
    expect(chiefShortModelName("claude opus 5.5", "CLAUDE")).toBe("opus 5.5");
    expect(chiefShortModelName("MyHarness+1 Fast", "MyHarness+1")).toBe("Fast");
    expect(chiefShortModelName("Café Model 2", "Café")).toBe("Model 2");
    expect(chiefShortModelName("GPT-5", "Claude")).toBe("GPT-5");
  });

  test("sessionRefs agentRef and resolvedTarget avoid split/spread allocations while matching edge cases", () => {
    expect(agentRef("10/31")).toBeUndefined();
    expect(agentRef("3/4")).toBeUndefined();
    expect(agentRef("src/app.ts")).toBeUndefined();
    expect(agentRef("gcp-lane-1/my-session")).toEqual({ kind: "name", query: "gcp-lane-1/my-session" });
    expect(agentRef("https://cmux.com/deeplink/agent?harness=claude&session=s1")).toEqual({
      kind: "link",
      href: "https://cmux.com/deeplink/agent?harness=claude&session=s1",
      query: "https://cmux.com/deeplink/agent?harness=claude&session=s1",
    });
    expect(agentRef("https://cmux.com/deeplink/agent")).toEqual({
      kind: "link",
      href: "https://cmux.com/deeplink/agent",
    });
    expect(resolvedTarget({ session: { sessionId: "s1", name: "demo" } })).toEqual({
      sessionId: "s1",
      name: "demo",
    });
    expect(resolvedTarget({ session: { sessionId: "s1" } })).toEqual({ sessionId: "s1" });
  });

  test("files-panel-motion springCurve cache returns defensive copies and deterministic keyframes", () => {
    const first = springCurve(MOTION_SPRINGS.appear);
    first.progress[0] = 999;
    const second = springCurve(MOTION_SPRINGS.appear);
    expect(second.progress[0]).toBe(0);
    expect(second.durationMs).toBe(first.durationMs);

    const slide = springSlideKeyframes(MOTION_SPRINGS.appear, 280, 0);
    expect(slide.keyframes.length).toBe(second.progress.length);
    expect(slide.keyframes[0]!.offset).toBe(0);
    expect(slide.keyframes[slide.keyframes.length - 1]!.offset).toBe(1);

    const curtain = curtainKeyframes(MOTION_SPRINGS.disappear, 0, 280, 280);
    expect(curtain.length).toBe(second.progress.length);
    expect(curtain[curtain.length - 1]!.transform).toBe("scaleX(1)");
  });
});
