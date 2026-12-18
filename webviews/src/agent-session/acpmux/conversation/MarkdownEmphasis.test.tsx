// l10n-allow-file: markdown parser test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { Markdown } from "./Markdown";
import { renderInline } from "./inlineMarkdown";
import { IncrementalMarkdown } from "./incrementalMarkdown";
import { inlineImages } from "./markdownModel";
import { parseInline } from "./inlineParser";
import { safeTail } from "./safeTail";

const inlineHtml = (source: string) => renderToStaticMarkup(<>{renderInline(source)}</>);
const blockHtml = (source: string) => renderToStaticMarkup(<Markdown>{source}</Markdown>);

describe("inline emphasis, nested bold/italic, and punctuation", () => {
  test("renders nested italic inside bold ending with punctuation (Leo screenshot repro)", () => {
    const line = "- **Why it feels huge even if the false-positive *rate* is small:** When the base rate is low.";
    const html = blockHtml(line);
    expect(html).toContain(
      "<strong>Why it feels huge even if the false-positive <em>rate</em> is small:</strong> When the base rate is low.",
    );
    expect(html).not.toContain("**");
  });

  test("renders bold with nested emphasis and trailing punctuation variants", () => {
    expect(inlineHtml("**foo *bar* baz:**")).toBe("<strong>foo <em>bar</em> baz:</strong>");
    expect(inlineHtml('**foo "bar":**')).toBe("<strong>foo &quot;bar&quot;:</strong>");
    expect(inlineHtml("**foo (bar):**")).toBe("<strong>foo (bar):</strong>");
    expect(inlineHtml("**_foo_:**")).toBe("<strong><em>foo</em>:</strong>");
    expect(inlineHtml("**1. Foo *bar*:**")).toBe("<strong>1. Foo <em>bar</em>:</strong>");
    expect(inlineHtml('**"quoted":** text')).toBe("<strong>&quot;quoted&quot;:</strong> text");
    expect(inlineHtml("**(paren):** text")).toBe("<strong>(paren):</strong> text");
    expect(inlineHtml("**bold:** after")).toBe("<strong>bold:</strong> after");
    expect(inlineHtml("**bold**: after")).toBe("<strong>bold</strong>: after");
    expect(inlineHtml("(**foo (bar):**)")).toBe("(<strong>foo (bar):</strong>)");
  });

  test("renders triple-star and nested bold/italic boundaries", () => {
    expect(inlineHtml("***both***")).toBe("<em><strong>both</strong></em>");
    expect(inlineHtml("**bold *italic***")).toBe("<strong>bold <em>italic</em></strong>");
    expect(inlineHtml("***italic* bold**")).toBe("<strong><em>italic</em> bold</strong>");
    expect(inlineHtml("*italic **bold** italic*")).toBe("<em>italic <strong>bold</strong> italic</em>");
    expect(inlineHtml("***bold** italic*")).toBe("<em><strong>bold</strong> italic</em>");
    expect(inlineHtml("~~strike **bold** *italic*~~")).toBe("<del>strike <strong>bold</strong> <em>italic</em></del>");
    expect(inlineHtml("**bold ~~strike~~ bold**")).toBe("<strong>bold <del>strike</del> bold</strong>");
  });

  test("keeps code spans and backslash escapes atomic inside emphasis", () => {
    expect(inlineHtml("**bold `a*b` and `c**d` end**")).toBe(
      '<strong>bold <code class="cv-code">a*b</code> and <code class="cv-code">c**d</code> end</strong>',
    );
    expect(inlineHtml("*foo `a*b` bar*")).toBe('<em>foo <code class="cv-code">a*b</code> bar</em>');
    expect(inlineHtml("~~`a~~b`~~")).toBe('<del><code class="cv-code">a~~b</code></del>');
    expect(inlineHtml("**cost \\* estimate**")).toBe("<strong>cost * estimate</strong>");
    expect(inlineHtml("**a * b = c**")).toBe("<strong>a * b = c</strong>");
    expect(inlineHtml("**`code`:** text")).toBe('<strong><code class="cv-code">code</code>:</strong> text');
  });

  test("allows intraword underscores inside underscore italic while preserving code identifiers", () => {
    expect(inlineHtml("_use snake_case here_")).toBe("<em>use snake_case here</em>");
    expect(inlineHtml("snake_case_name and __init__.py and café_bar_")).toBe(
      "snake_case_name and __init__.py and café_bar_",
    );
    expect(inlineHtml("2 * 3 = 6 and 2 ** 3 = 8 and 2 ** 4 = 16")).toBe("2 * 3 = 6 and 2 ** 3 = 8 and 2 ** 4 = 16");
    expect(inlineHtml("Compute 2*3 and 4*5 here")).toBe("Compute 2*3 and 4*5 here");
  });

  test("handles links, images, multiline bold, and CJK emphasis", () => {
    expect(inlineHtml("**line one\nline two**")).toBe("<strong>line one<br/>line two</strong>");
    expect(inlineHtml("日本語**太字**と*斜体*テスト")).toBe("日本語<strong>太字</strong>と<em>斜体</em>テスト");
    const linkInBold = inlineHtml("**See [the *docs*](https://example.com/a_b*c):**");
    expect(linkInBold).toContain("<strong>See ");
    expect(linkInBold).toContain("<em>docs</em>");
    expect(linkInBold).toContain('href="https://example.com/a_b*c"');
    expect(linkInBold).toContain(":</strong>");

    const dataPng = "data:image/png;base64,iVBORw0KGgo=";
    expect(inlineImages(`**see *this* ![shot](${dataPng})**`)).toEqual([{ src: dataPng, alt: "shot" }]);
  });

  test("streaming partial bold and nested italic settles cleanly", () => {
    const partial = "- **Why it feels huge even if the false-positive *rate";
    expect(safeTail(partial)).toBe("- **Why it feels huge even if the false-positive *rate***");
    expect(safeTail("- **Why it feels huge ")).toBe("- **Why it feels huge** ");
    expect(safeTail("- **Why it feels huge even if the false-positive *rate* is small:*")).toBe(
      "- **Why it feels huge even if the false-positive *rate* is small:**",
    );

    const full = "- **Why it feels huge even if the false-positive *rate* is small:** When...";
    const inc = new IncrementalMarkdown();
    for (let i = 1; i <= full.length; i += 1) inc.update(full.slice(0, i), { streaming: true });
    const settled = inc.update(full, { streaming: false });
    expect(settled).toHaveLength(1);
    expect(settled[0]!.block.type).toBe("list");
    if (settled[0]!.block.type === "list") {
      expect(inlineHtml(settled[0]!.block.items[0]!.text)).toBe(
        "<strong>Why it feels huge even if the false-positive <em>rate</em> is small:</strong> When...",
      );
    }
  });

  test("pathological delimiter and bracket runs parse in linear time", () => {
    const n = 50_000;
    const inputs = [
      "*".repeat(n),
      "**a ".repeat(n / 4),
      "*a ".repeat(n / 3),
      "a* ".repeat(n / 3),
      "[".repeat(n) + "x",
      "[a".repeat(n / 2) + "]",
      "[a".repeat(n / 2) + "](url",
      "$a ".repeat(n / 3),
      "\\(".repeat(n / 2),
      "`".repeat(n),
    ];
    const started = performance.now();
    for (const input of inputs) parseInline(input);
    expect(performance.now() - started).toBeLessThan(500);
  });
});
