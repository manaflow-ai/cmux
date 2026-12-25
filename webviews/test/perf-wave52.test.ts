import { describe, expect, test } from "bun:test";
import { outputTail, stripAnsi } from "../src/agent-session/acpmux/conversation/toolOutputModel";
import { lineCount } from "../src/agent-session/acpmux/conversation/blockPartsModel";
import { tailLines, tailText } from "../src/agent-session/acpmux/conversation/backgroundTaskOutput";
import { fileCardText, readPeek, searchResult } from "../src/agent-session/acpmux/conversation/fileResults";
import { isPrivateUrl, isSecretParam, REDACTED, redactUrlText } from "../src/agent-session/acpmux/chips/linkDisplay";
import { lineDiffWork, lineHunks } from "../src/pages/artifacts/lineDiff";

describe("TS/Web Wave #52 parity & regressions", () => {
  test("toolOutputModel.stripAnsi and outputTail preserve ANSI stripping and surrogate safety", () => {
    expect(stripAnsi("plain text")).toBe("plain text");
    expect(stripAnsi("\x1b[32mok\x1b[0m and \x1b]8;;https://example.com\x07link\x1b]8;;\x07")).toBe("ok and link");
    const longLine = "a".repeat(40_005) + "😀" + "b".repeat(10);
    const tail = outputTail(longLine);
    expect(tail).toBeDefined();
    expect(tail!.charCodeAt(0)).not.toBeGreaterThanOrEqual(0xdc00);
  });

  test("blockPartsModel.lineCount matches trailing-newline semantics across all edge cases", () => {
    expect(lineCount(undefined)).toBe(0);
    expect(lineCount("")).toBe(0);
    expect(lineCount("\n")).toBe(1);
    expect(lineCount("\n\n")).toBe(2);
    expect(lineCount("a")).toBe(1);
    expect(lineCount("a\n")).toBe(1);
    expect(lineCount("a\nb")).toBe(2);
    expect(lineCount("a\nb\n")).toBe(2);
  });

  test("backgroundTaskOutput.tailLines and tailText handle CRLF, ANSI, empty tails, and UTF-8 decoding", () => {
    expect(tailLines(undefined, 10)).toBeUndefined();
    expect(tailLines("a\nb", 0)).toBeUndefined();
    expect(tailLines("\r\n\r\n", 5)).toBe("");
    expect(tailLines("a\r\nb\r\nc\r\n\r\n", 2)).toBe("b\nc");
    expect(tailLines("a\n\nc\n", 2)).toBe("\nc");
    expect(tailLines("\x1b[31merr\x1b[0m\n\x1b[0m", 1)).toBe("err");
    expect(tailLines("a\r\r\n", 1)).toBe("a\r");

    const utf8 = "first partial line\nsecond line 🚀\nthird line";
    const encoded = Buffer.from(utf8, "utf8").toString("base64");
    expect(tailText({ data: encoded, fromByte: 10 })).toEqual({ output: "second line 🚀\nthird line", cut: true });
    expect(tailText({ data: encoded, fromByte: 0 })).toEqual({ output: utf8, cut: false });
  });

  test("fileResults readPeek, searchResult, and fileCardText preserve root cwd, sharedFolder, and numbering rules", () => {
    expect(readPeek("a.ts", "   10→foo\n   11→bar\n\n")).toEqual({
      path: "a.ts",
      start: 10,
      end: 11,
      code: "foo\nbar",
    });
    expect(readPeek("a.ts", "1→a\n3→skip\n4→b")).toBeUndefined();
    expect(readPeek("a.ts", "plain 1\nplain 2\n", 5)).toEqual({
      path: "a.ts",
      start: 5,
      end: 6,
      code: "plain 1\nplain 2",
    });

    const rootSearch = searchResult("src/a.ts:1:hello\nsrc/b.ts:2:world\n", "/");
    expect(rootSearch?.files.map((f) => f.open)).toEqual(["/src/a.ts", "/src/b.ts"]);
    expect(rootSearch?.files.map((f) => f.shown)).toEqual(["a.ts", "b.ts"]);
    expect(fileCardText({ kind: "search", tool: "search", result: rootSearch! })).toBe("a.ts\nhello\nb.ts\nworld");

    const disjoint = searchResult("/a/x.ts:1:one\nb/y.ts:2:two\n", "/repo/");
    expect(disjoint?.files.map((f) => f.shown)).toEqual(["/a/x.ts", "b/y.ts"]);
    expect(disjoint?.files.map((f) => f.open)).toEqual(["/a/x.ts", "/repo/b/y.ts"]);
  });

  test("chips/linkDisplay redactUrlText, isSecretParam, and isPrivateUrl preserve exact semantics", () => {
    expect(redactUrlText("https://github.com/manaflow-ai/cmux/pull/87381")).toBe(
      "https://github.com/manaflow-ai/cmux/pull/87381",
    );
    expect(redactUrlText("https://user:pw@example.com/p?token=abc&page=2#client_secret=xyz")).toBe(
      `https://user:${REDACTED}@example.com/p?token=${REDACTED}&page=2#client_secret=${REDACTED}`,
    );
    expect(isSecretParam("%74%6f%6b%65%6e")).toBe(true);
    expect(isSecretParam("auth[0]")).toBe(true);
    expect(isSecretParam("page")).toBe(false);

    expect(isPrivateUrl("http://127.0.0.1:47811/")).toBe(true);
    expect(isPrivateUrl("http://[::ffff:127.0.0.1]/")).toBe(true);
    expect(isPrivateUrl("http://localhost./api")).toBe(true);
    expect(isPrivateUrl("https://github.com/manaflow-ai/cmux")).toBe(false);
    expect(isPrivateUrl("mailto:user@example.com")).toBe(false);
  });

  test("pages/artifacts/lineDiff preserves identical fast-path, context trimming, and noNewline semantics", () => {
    expect(lineHunks("same\ntext\n", "same\ntext\n")).toEqual([]);
    expect(lineDiffWork("same\ntext\n", "same\ntext\n")).toEqual({ search: 0, walk: 0, cells: 0 });

    const linesA = Array.from({ length: 40 }, (_, i) => `line-${i}`);
    const linesB = linesA.slice();
    linesB[20] = "line-20-edited";
    const hunks = lineHunks(`${linesA.join("\n")}\n`, `${linesB.join("\n")}\n`, 2);
    expect(hunks).toHaveLength(1);
    expect(hunks[0]).toEqual([
      { type: "context", text: "line-18" },
      { type: "context", text: "line-19" },
      { type: "del", text: "line-20" },
      { type: "add", text: "line-20-edited" },
      { type: "context", text: "line-21" },
      { type: "context", text: "line-22" },
    ]);

    // Trailing newline difference is detected
    const nlHunks = lineHunks("a\nb", "a\nb\n");
    expect(nlHunks).toEqual([
      [
        { type: "context", text: "a" },
        { type: "del", text: "b", noNewline: true },
        { type: "add", text: "b" },
      ],
    ]);
  });
});
