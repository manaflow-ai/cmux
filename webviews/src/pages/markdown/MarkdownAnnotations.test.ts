import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { findRange } from "./MarkdownAnnotations";

// The rich editor's document: paragraphs with no whitespace text between them, as the editor draws it.
function doc() {
  const dom = new JSDOM(
    "<div id=root><p>It assumes nothing except that you can use git.</p><p>cmux is a macOS terminal.</p></div>",
  );
  (globalThis as { NodeFilter?: unknown }).NodeFilter = dom.window.NodeFilter;
  return dom.window.document.getElementById("root")!;
}

test("a selection over two paragraphs finds its words: the break between them does not count", () => {
  const root = doc();
  // What the selection gave: its text has the paragraph break, its offsets count only the text nodes.
  const start = "It assumes nothing ".length;
  const end = "It assumes nothing except that you can use git.cmux is".length;
  const range = findRange(root, {
    text: "except that you can use git.\n\ncmux is",
    source: { messageId: "file:/notes.md", startOffset: start, endOffset: end },
  });
  expect(range?.toString()).toBe("except that you can use git.cmux is");
});

test("words an edit moved are found by their text, across the break too", () => {
  const root = doc();
  const range = findRange(root, {
    text: "git.\n\ncmux",
    source: { messageId: "file:/notes.md", startOffset: 0, endOffset: 10 },
  });
  expect(range?.toString()).toBe("git.cmux");
});

test("words no longer in the document find nothing", () => {
  expect(
    findRange(doc(), { text: "not here", source: { messageId: "file:/notes.md", startOffset: 0, endOffset: 8 } }),
  ).toBeUndefined();
});
