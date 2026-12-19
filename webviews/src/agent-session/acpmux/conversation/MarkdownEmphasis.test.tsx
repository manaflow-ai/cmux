// l10n-allow-file: test fixtures for Markdown rendering, not shipped UI.
import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { renderInline } from "./inlineMarkdown";
import { parseMarkdown } from "./markdownModel";

const html = (source: string) => renderToStaticMarkup(<>{renderInline(source)}</>);

describe("inline bold, italic, strikethrough, and code nesting", () => {
  test("bold wrapping nested italic renders strong and em with no stray asterisks", () => {
    const line = "**Phase 1 — High-margin packed compute live in cmux NEXT *(fastest win, zero UI redesign)*:**";
    const out = html(line);
    expect(out).toBe(
      "<strong>Phase 1 — High-margin packed compute live in cmux NEXT <em>(fastest win, zero UI redesign)</em>:</strong>",
    );
  });

  test("triple stars and bold ending or starting with italic render cleanly", () => {
    expect(html("***bold italic***")).toBe("<strong><em>bold italic</em></strong>");
    expect(html("**foo *bar***")).toBe("<strong>foo <em>bar</em></strong>");
    expect(html("***foo* bar**")).toBe("<strong><em>foo</em> bar</strong>");
    expect(html("*italic **bold** italic*")).toBe("<em>italic <strong>bold</strong> italic</em>");
  });

  test("inline code with asterisks and multi-backtick spans inside bold/italic stay intact", () => {
    expect(html("**run `rm -rf *` or `a**b` now**")).toContain("<strong>run <code");
    expect(html("**run `rm -rf *` or `a**b` now**").replace(/<[^>]+>/g, "")).toBe("run rm -rf * or a**b now");
    expect(html("**run `rm -rf *` or `a**b` now**")).toContain("a**b");
    expect(html("**run `rm -rf *` or `a**b` now**")).not.toContain("**run");
    expect(html("*use `a * b` here*")).toContain("<em>use <code");
    expect(html("use ``a ` b`` here")).toContain("a ` b");
    expect(html("keep \\`not code\\` literal")).toBe("keep `not code` literal");
  });

  test("escaped markers, multiplication stars, and adjacent bold spans behave cleanly", () => {
    expect(html("**2 \\* 3 = 6**")).toBe("<strong>2 * 3 = 6</strong>");
    expect(html("**a * b = c**")).toBe("<strong>a * b = c</strong>");
    expect(html("**a** and **b**")).toBe("<strong>a</strong> and <strong>b</strong>");
    expect(html("~~approx ~5ms~~")).toBe("<del>approx ~5ms</del>");
    expect(html("2 ** 3 ** 4")).toBe("2 ** 3 ** 4");
    expect(html("*foo and 2 * 3")).toBe("*foo and 2 * 3");
    expect(html("keep foo_bar_baz literal")).toBe("keep foo_bar_baz literal");
  });

  test("adversarial unclosed emphasis runs in linear time", () => {
    const n = 32_768;
    const inputs = [
      "**" + "a * ".repeat(n / 4),
      "**a ** ".repeat(n / 7),
      "*" + "a **b** ".repeat(n / 8),
      "*" + "a *".repeat(n / 3),
      "~~" + "a ~ ".repeat(n / 4),
    ];
    const started = performance.now();
    for (const input of inputs) html(input);
    expect(performance.now() - started).toBeLessThan(250);
  });
});

describe("nested lists across blank lines", () => {
  test("blank lines before or between indented sub-items stay nested inside the parent item", () => {
    const md = [
      "1. **Phase 1**",
      "",
      "   - First bullet",
      "",
      "   - Second bullet",
      "",
      "2. **Phase 2**",
      "   - Third bullet",
    ].join("\n");
    const blocks = parseMarkdown(md);
    expect(blocks).toHaveLength(1);
    const list = blocks[0]!;
    expect(list.type).toBe("list");
    if (list.type === "list") {
      expect(list.ordered).toBe(true);
      expect(list.items).toHaveLength(2);
      expect(list.items[0]!.children).toHaveLength(1);
      const sub = list.items[0]!.children[0]!;
      expect(sub.type).toBe("list");
      if (sub.type === "list") {
        expect(sub.items.map((item) => item.text)).toEqual(["First bullet", "Second bullet"]);
      }
    }
  });

  test("blank line inside an indented fenced code block inside a list item stays intact", () => {
    const md = ["1. Step one:", "   ```ts", "   const a = 1;", "", "   const b = 2;", "   ```"].join("\n");
    const blocks = parseMarkdown(md);
    expect(blocks).toHaveLength(1);
    const list = blocks[0]!;
    if (list.type === "list") {
      const child = list.items[0]!.children[0]!;
      expect(child.type).toBe("code");
      if (child.type === "code") {
        expect(child.open).toBeUndefined();
        expect(child.code).toBe("const a = 1;\n\nconst b = 2;");
      }
    }
  });
});
