// l10n-allow-file: test fixtures, not shipped UI.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { Markdown } from "../src/agent-session/acpmux/conversation/Markdown";
import { renderInline } from "../src/agent-session/acpmux/conversation/inlineMarkdown";
import { parseMarkdown } from "../src/agent-session/acpmux/conversation/markdownModel";
import { inlinePlainText } from "../src/agent-session/acpmux/conversation/messageMenu";
import { safeTail } from "../src/agent-session/acpmux/conversation/safeTail";
import { tableHtml, tableMarkdown, tableTsv, type Table } from "../src/agent-session/acpmux/conversation/tableFormats";

const html = (source: string) => renderToStaticMarkup(<Markdown plainCode>{source}</Markdown>).replaceAll("<wbr/>", "");

test("HTML <br> variants render as real <br/> breaks in plain prose, bold, and tables while code and escapes stay literal", () => {
  // Plain prose with no other Markdown syntax must not bypass <br> parsing.
  expect(renderToStaticMarkup(<>{renderInline("Line 1<br>Line 2")}</>)).toBe("Line 1<br/>Line 2");
  expect(renderToStaticMarkup(<>{renderInline("A<br/>B<br />C<BR>D<Br />E")}</>)).toBe("A<br/>B<br/>C<br/>D<br/>E");
  expect(renderToStaticMarkup(<>{renderInline("Top<br><br>Bottom")}</>)).toBe("Top<br/><br/>Bottom");

  // Inside bold emphasis.
  expect(renderToStaticMarkup(<>{renderInline("**First line<br>Second line**")}</>)).toBe(
    "<strong>First line<br/>Second line</strong>",
  );

  // Inside inline code, <br> variants stay literal text.
  const codeHtml = renderToStaticMarkup(<>{renderInline("Use `<br>`, `<br/>`, and `<BR />` in HTML")}</>);
  expect(codeHtml).toContain('<code class="cv-code">&lt;br&gt;</code>');
  expect(codeHtml).toContain('<code class="cv-code">&lt;br/&gt;</code>');
  expect(codeHtml).toContain('<code class="cv-code">&lt;BR /&gt;</code>');
  expect(codeHtml).not.toContain("<br/>");

  // Escaped \<br> stays literal text.
  const escapedHtml = renderToStaticMarkup(<>{renderInline("Literal \\<br> tag")}</>);
  expect(escapedHtml).toBe("Literal &lt;br&gt; tag");

  // Non-break angle brackets & numeric comparisons stay literal text.
  const cmpHtml = renderToStaticMarkup(
    <>{renderInline("Latency `<10 ms`, boot `<4s`, and <browser> or <breaking>")}</>,
  );
  expect(cmpHtml).toContain("&lt;10 ms");
  expect(cmpHtml).toContain("&lt;4s");
  expect(cmpHtml).toContain("&lt;browser&gt;");
  expect(cmpHtml).toContain("&lt;breaking&gt;");
  expect(cmpHtml).not.toContain("<br/>");
});

test("multi-point Markdown table cells render <br> breaks, nested emphasis, and numeric inline code pills cleanly", () => {
  const source = [
    "| Pillar | Architecture | Impact |",
    "| --- | --- | --- |",
    "| Isolation | **1. Shuffle Sharding:** Assign each user a deterministic virtual shard of `k=2` out of `N=20` hosts (`C(20,2)=190` shards) instead of static pools.<br>**2. Convergent Chunked Rootfs (*ATC '23*):** 95%+ of rootfs blocks deduplicated across images. | **1.** Shrinks a toxic whale's blast radius **`20×`** (**`10% → 0.5%`** of users!).<br>**2.** Sub-second cold boot of **any arbitrary custom Docker/rootfs image** with **`15×`** less disk I/O! |",
    "| Latency | Hot path under `0.1 ms` with `99.5%` cache hit rate and `<10 ms` p99 (`$0` idle cost).<br/>Scales `1 → 100` in `O(log N)` (`<4s`, `1.5–2×`, `56% → 85%+`, `62.85%`, `0`). | Literal `<br>` inside code stays visible. |",
  ].join("\n");

  const blocks = parseMarkdown(source);
  expect(blocks).toHaveLength(1);
  expect(blocks[0]!.type).toBe("table");

  const rendered = html(source);
  // Real <br/> elements separate the numbered points in both columns and in the <br/> row.
  expect(rendered.match(/<br\/>/g)?.length).toBe(3);
  // Only the code-wrapped `<br>` appears as literal &lt;br&gt;.
  expect(rendered.match(/&lt;br&gt;/g)?.length).toBe(1);
  expect(rendered).toContain('<code class="cv-code">&lt;br&gt;</code>');
  // Nested emphasis inside bold and bold-wrapped numeric code pills render cleanly.
  expect(rendered).toContain("<strong>2. Convergent Chunked Rootfs (<em>ATC &#x27;23</em>):</strong>");
  expect(rendered).toContain('<strong><code class="cv-code">20×</code></strong>');
  expect(rendered).toContain('<strong><code class="cv-code">10% → 0.5%</code></strong>');
  expect(rendered).toContain('<strong><code class="cv-code">15×</code></strong>');
  expect(rendered).toContain('<code class="cv-code">&lt;10 ms</code>');
  expect(rendered).toContain('<code class="cv-code">$0</code>');
});

test("tableFormats converts <br> cleanly for HTML, TSV, and plain text without breaking code spans", () => {
  expect(inlinePlainText("**1. First**<br>**2. Second**")).toBe("1. First\n2. Second");
  expect(inlinePlainText("A<br/>B<BR />C")).toBe("A\nB\nC");
  expect(inlinePlainText("Use `<br>` here")).toBe("Use <br> here");

  const table: Table = {
    align: ["left", "left"],
    header: ["Item", "Details"],
    rows: [
      ["Isolation", "**1.** Blast radius **`20×`**<br>**2.** Latency `<10 ms` & safe"],
      ["Code", "Keep `<br>` literal<br/>Second line"],
    ],
  };

  expect(tableTsv(table)).toBe(
    "Item\tDetails\nIsolation\t1. Blast radius 20× 2. Latency <10 ms & safe\nCode\tKeep <br> literal Second line",
  );
  expect(tableHtml(table)).toBe(
    '<table><thead><tr><th style="text-align:left">Item</th><th style="text-align:left">Details</th></tr></thead><tbody><tr><td style="text-align:left">Isolation</td><td style="text-align:left">1. Blast radius 20×<br>2. Latency &lt;10 ms &amp; safe</td></tr><tr><td style="text-align:left">Code</td><td style="text-align:left">Keep &lt;br&gt; literal<br>Second line</td></tr></tbody></table>',
  );
  expect(tableMarkdown(table)).toContain("**1.** Blast radius **`20×`**<br>**2.** Latency `<10 ms` & safe");
});

test("safeTail holds partial <br tags while streaming and leaves complete <br>, comparisons, and code spans intact", () => {
  expect(safeTail("Point 1<b")).toBe("Point 1");
  expect(safeTail("Point 1<br")).toBe("Point 1");
  expect(safeTail("Point 1<br/")).toBe("Point 1");
  expect(safeTail("Point 1<br /")).toBe("Point 1");
  expect(safeTail("Point 1<BR")).toBe("Point 1");
  expect(safeTail("Point 1<br>")).toBe("Point 1<br>");
  expect(safeTail("Point 1<br/>")).toBe("Point 1<br/>");
  expect(safeTail("Point 1<br />")).toBe("Point 1<br />");
  expect(safeTail("Point 1<br>**2.** Next")).toBe("Point 1<br>**2.** Next");

  // Numeric comparisons and escaped tags are never held back.
  expect(safeTail("Latency <10 ms")).toBe("Latency <10 ms");
  expect(safeTail("Count < 5")).toBe("Count < 5");
  expect(safeTail("Literal \\<br")).toBe("Literal \\<br");

  // Inside an unclosed backtick code span, `<br` stays literal code.
  expect(safeTail("Use `<br")).toBe("Use `<br`");

  // Streaming fresh tail containing `<br>` renders a real <br/>, never raw text in .cv-fresh.
  const freshHtml = renderToStaticMarkup(
    <Markdown plainCode streaming fresh={[{ id: 1, count: 10, born: 0 }]} now={0}>
      {"Line 1<br>Line 2"}
    </Markdown>,
  );
  expect(freshHtml).toContain("<br/>");
  expect(freshHtml).not.toContain("&lt;br&gt;");
});

test("table CSS scales inline .cv-code proportionally and enables tabular-nums", () => {
  const convCss = readFileSync(
    join(import.meta.dir, "../src/agent-session/acpmux/conversation/conversation.css"),
    "utf8",
  );
  expect(convCss).toMatch(
    /\.cv-table\s*\{[^}]*font-variant-numeric:\s*var\(--instrument-type-numerals,\s*tabular-nums\)/,
  );
  expect(convCss).toMatch(
    /\.cv-table\s+\.cv-code\s*\{[^}]*font-size:\s*calc\(var\(--cv-code-size,[^;]*\)\s*\*\s*0\.875\)/,
  );
  expect(convCss).toMatch(/\.cv-table\s+\.cv-code\s*\{[^}]*border-radius:\s*var\(--ds-radius-sm\)/);

  const mdCss = readFileSync(join(import.meta.dir, "../src/pages/markdown/styles.css"), "utf8");
  expect(mdCss).toMatch(
    /\.md-prose\s+table\s*\{[^}]*font-variant-numeric:\s*var\(--instrument-type-numerals,\s*tabular-nums\)/,
  );
});
