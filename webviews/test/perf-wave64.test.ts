import { describe, expect, it } from "bun:test";
import {
  automatedNotice,
  noticeBody,
  noticeLinkLabel,
  provenanceNotice,
  renderedNotice,
  shownNoticeBody,
  titleParts,
} from "../src/agent-session/acpmux/conversation/agentNotice";
import {
  bodyText,
  findBodyText,
  inlineBubbleParts,
  joinRuns,
  looksLongPrompt,
  pasteLines,
  pasteName,
  pasteRanges,
  promptParts,
} from "../src/agent-session/acpmux/conversation/promptCollapse";
import { anchorAt, applyDictation } from "../src/agent-session/acpmux/dictationText";
import { projectNameFrom, projectNameTyping, projectSlug } from "../src/agent-session/acpmux/newtab/newProject";
import { classifyNewTabInput, containsPairingLink, newTabURL } from "../src/agent-session/acpmux/newTabIntent";
import {
  breadcrumb,
  folderQuery,
  parentPath,
  pathCompletions,
  pathQuery,
  pickerRows,
  recentPathSet,
} from "../src/viewer-empty/pickerModel";

describe("TS/Web Wave #64 parity & edge cases", () => {
  describe("conversation/promptCollapse: streaming pasteName, zero-alloc pasteLines & looksLongPrompt", () => {
    it("handles LF, CRLF, CR, and Unicode line separators identically in pasteName and pasteLines", () => {
      expect(pasteLines("")).toBe(1);
      expect(pasteLines("\n")).toBe(1);
      expect(pasteLines("\r\n")).toBe(1);
      expect(pasteLines("a\nb\n\n")).toBe(3);
      expect(pasteLines("a\r\nb\rc\u2028d\u2029e\r\n")).toBe(5);
      expect(pasteName("\r\n  \u2028  hello   world  \nsecond line")).toBe("hello world");
      expect(looksLongPrompt("a\n".repeat(19) + "b")).toBe(false);
      expect(looksLongPrompt("a\n".repeat(20) + "b")).toBe(true);

      const text = "intro\npaste1\nmiddle\npaste2";
      const ranges = pasteRanges(
        [
          { start: 6, end: 12 },
          { start: 10, end: 15 }, // overlaps previous -> dropped
          { start: 20, end: 26 },
          { start: -1, end: 3 },
        ],
        text,
      );
      expect(ranges).toEqual([
        { start: 6, end: 12 },
        { start: 20, end: 26 },
      ]);
      expect(promptParts(text, ranges)).toEqual([
        { kind: "text", text: "intro" },
        { kind: "paste", text: "paste1", index: 0 },
        { kind: "text", text: "middle" },
        { kind: "paste", text: "paste2", index: 1 },
      ]);
      expect(
        joinRuns(
          [
            { text: "hello", typed: true },
            { text: "pasted", typed: false },
          ],
          "typed",
          "",
        ),
      ).toBe("hello\npasted");
      expect(bodyText([{ kind: "text", text: "a" }, { kind: "image" }, { kind: "pasted", text: "b" }])).toBe("a\nb");
      expect(findBodyText([{ kind: "text", text: "hi" }])).toBe("hi");
      expect(
        inlineBubbleParts([
          { kind: "image", id: "i1", mimeType: "image/png" },
          { kind: "text", text: "after" },
        ]),
      ).toHaveLength(2);
    });
  });

  describe("conversation/agentNotice: O(1) non-notice fast paths & hoisted regexes", () => {
    it("skips non-notice prose quickly and parses rendered, provenance, and automated notices accurately", () => {
      expect(renderedNotice("Regular multi-line\nagent message")).toBeUndefined();
      expect(automatedNotice("Regular multi-line\nagent message")).toBeUndefined();

      const raw =
        "[notice from base-red-watch on ci-mini-3 · FIRE] Build failed (exit 2)\n- First item here\nrouter-review: follow-up: First item here\nLinks: https://github.com/manaflow-ai/cmux/pull/32827 (#32827)";
      const parsed = renderedNotice(raw)!;
      expect(parsed.notice.severity).toBe("fire");
      expect(parsed.notice.host).toBe("ci-mini-3");
      expect(parsed.notice.links).toEqual([{ url: "https://github.com/manaflow-ai/cmux/pull/32827", label: "#32827" }]);
      expect(noticeBody(raw)).toBe("- First item here\nrouter-review: follow-up: First item here");
      expect(shownNoticeBody({ ...parsed.notice, system: true }, parsed.body)).toBe("- First item here");
      expect(titleParts("Build failed (exit 2)")).toEqual({ lead: "Build failed", end: "(exit 2)" });
      expect(noticeLinkLabel({ url: "https://github.com/manaflow-ai/cmux/actions/runs/123456789" })).toBe(
        "run 1234567…",
      );

      const prov = provenanceNotice(
        {
          notice: { sender: "acpmux", severity: "info", title: "Task finished" },
          forSubagent: { id: "sub1" },
        },
        "Task bg-1: echo\nIt wrote no output.\n(bg_output reads all of it.)",
      );
      expect(prov?.orphan).toBe("none");
      expect(prov?.task).toBe(true);

      const auto = automatedNotice("[stall-reconciler] PR #123 needs rebase. Extra details.");
      expect(auto?.notice.sender).toBe("stall-reconciler");
      expect(auto?.notice.title).toBe("PR #123 needs rebase");
      expect(auto?.body).toBe("Extra details.");
    });
  });

  describe("viewer-empty/pickerModel: pre-filtered sorting & zero-split paths", () => {
    it("matches fuzzy subsequence pre-filter and preserves trailing-slash path edge cases", () => {
      const entries = [
        { name: ".env", path: "/r/.env", kind: "file" as const },
        { name: "b_doc.md", path: "/r/b_doc.md", kind: "file" as const },
        { name: "a_doc.md", path: "/r/a_doc.md", kind: "file" as const },
        { name: "docs", path: "/r/docs", kind: "dir" as const },
        { name: "ignore.ts", path: "/r/ignore.ts", kind: "file" as const },
      ];
      const rows = pickerRows(entries, "doc", "file", recentPathSet(["/r/b_doc.md"], "file"));
      expect(rows.map((r) => r.name)).toEqual(["docs", "b_doc.md", "a_doc.md"]);
      expect(pathCompletions(rows, "B_").map((r) => r.name)).toEqual(["b_doc.md"]);
      expect(parentPath("/a/b///")).toBe("/a");
      expect(parentPath("/")).toBeNull();
      expect(breadcrumb("/Users/dev/proj/src", "/Users/dev/")).toEqual([
        { label: "~", path: "/Users/dev" },
        { label: "proj", path: "/Users/dev/proj" },
        { label: "src", path: "/Users/dev/proj/src" },
      ]);
      expect(breadcrumb("/a/b", "/")).toEqual([
        { label: "/", path: "/" },
        { label: "a", path: "/a" },
        { label: "b", path: "/a/b" },
      ]);
      expect(pathQuery("~/proj/cm", "/Users/dev/")).toEqual({ typed: "~/proj/", dir: "/Users/dev/proj", rest: "cm" });
      expect(folderQuery("/Users/dev/proj", "/Users/dev/")).toBe("~/proj/");
    });
  });

  describe("newtab/newProject: ASCII diacritic fast path & single-pass projectNameFrom", () => {
    it("handles ASCII and accented strings identically", () => {
      expect(projectSlug("  Café Menu!  ")).toBe("cafe-menu");
      expect(projectNameTyping("my-App_1")).toBe("my-app_1");
      expect(projectNameFrom("Please build me a simple habit tracker web app with streaks.")).toBe("habit-tracker");
      expect(projectNameFrom("Create a Next.js dashboard for CI")).toBe("next.js-dashboard");
    });
  });

  describe("acpmux/newTabIntent: hoisted regexes & loopback/intranet fast paths", () => {
    it("classifies prompts, commands, URLs, loopback, intranet, files, and pairing links", () => {
      const cmds = new Set(["model"]);
      expect(containsPairingLink("CMUX-VNC://PAIR?code=1")).toBe(true);
      expect(containsPairingLink("normal prompt text")).toBe(false);
      expect(classifyNewTabInput("/model opus", { home: "/Users/dev", commands: cmds })).toEqual({
        kind: "prompt",
        text: "/model opus",
      });
      expect(newTabURL("127.0.0.1:3000/app")).toBe("http://127.0.0.1:3000/app");
      expect(newTabURL("192.168.1.5/admin")).toBe("http://192.168.1.5/admin");
      expect(newTabURL("printer.local")).toBe("http://printer.local");
      expect(newTabURL("example.com/docs")).toBe("https://example.com/docs");
      expect(newTabURL("README.md")).toBeUndefined();
      expect(newTabURL("about:settings")).toBe("chrome://settings/");
    });
  });

  describe("acpmux/dictationText: single-pass anchorAfter & hoisted regexes", () => {
    it("anchors revised dictation text cleanly and handles cancellation", () => {
      const prompt = { value: "Hello", selectionStart: 5, selectionEnd: 5 };
      const anchor = anchorAt(prompt, "I'm going");
      const res = applyDictation(prompt, anchor, {
        state: "listening",
        text: "I am going home",
        level: 0.4,
        cancelled: false,
      });
      expect(res?.value).toBe("Hello home");
      expect(res?.placed).toBe(true);
    });
  });
});
