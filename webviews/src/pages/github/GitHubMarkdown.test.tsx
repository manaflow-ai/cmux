import { expect, test } from "bun:test";
import { lexer, type Token, type Tokens } from "marked";
import { Fragment, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { TaskCheckMark } from "../../ui/TaskCheckbox";
import { tryFastMarkdown } from "./fastMarkdown";
import { GitHubMarkdown } from "./GitHubMarkdown";
import { Link, type Open } from "./githubLink";

const open = () => {};

/** Normalizes React `useId()` aria-describedby values so two independent renders compare byte-for-byte. */
function normalizeIds(html: string): string {
  // Normalize paired React `useId()` aria-describedby / hidden-description span ids while asserting they match.
  return html.replace(/aria-describedby="([^"]+)"(.*?<\/a><span id=")\1(" hidden="">)/g, 'aria-describedby="ID"$2ID$3');
}

function renderFastOrFull(source: string): string {
  return normalizeIds(renderToStaticMarkup(<GitHubMarkdown source={source} open={open} />));
}

const HTML_COMMENT = /^\s*<!--[\s\S]*?-->\s*$/;

function refInline(tokens: readonly Token[] | undefined, onOpen: Open): ReactNode {
  const out: ReactNode[] = [];
  if (!tokens) return out;
  for (let i = 0; i < tokens.length; i += 1) {
    out.push(<Fragment key={i}>{refInlineToken(tokens[i]!, onOpen)}</Fragment>);
  }
  return out;
}

function refInlineToken(token: Token, onOpen: Open): ReactNode {
  switch (token.type) {
    case "strong":
      return <strong>{refInline((token as Tokens.Strong).tokens, onOpen)}</strong>;
    case "em":
      return <em>{refInline((token as Tokens.Em).tokens, onOpen)}</em>;
    case "del":
      return <del>{refInline((token as Tokens.Del).tokens, onOpen)}</del>;
    case "codespan":
      return <code>{(token as Tokens.Codespan).text}</code>;
    case "br":
      return <br />;
    case "link": {
      const link = token as Tokens.Link;
      return (
        <Link href={link.href} open={onOpen}>
          {refInline(link.tokens, onOpen)}
        </Link>
      );
    }
    case "image": {
      const image = token as Tokens.Image;
      return (
        <Link href={image.href} open={onOpen}>
          {image.text || image.href}
        </Link>
      );
    }
    case "text": {
      const text = token as Tokens.Text;
      return text.tokens ? refInline(text.tokens, onOpen) : text.text;
    }
    case "escape":
      return (token as Tokens.Escape).text;
    case "html": {
      const html = (token as Tokens.HTML).text;
      return HTML_COMMENT.test(html) ? null : html;
    }
    default:
      return "raw" in token ? String(token.raw) : null;
  }
}

function refBlock(token: Token, index: number, onOpen: Open): ReactNode {
  switch (token.type) {
    case "space":
      return null;
    case "heading": {
      const heading = token as Tokens.Heading;
      const Tag = `h${Math.min(6, Math.max(3, heading.depth + 2))}` as "h3";
      return <Tag key={index}>{refInline(heading.tokens, onOpen)}</Tag>;
    }
    case "paragraph":
      return <p key={index}>{refInline((token as Tokens.Paragraph).tokens, onOpen)}</p>;
    case "text": {
      const text = token as Tokens.Text;
      return <p key={index}>{text.tokens ? refInline(text.tokens, onOpen) : text.text}</p>;
    }
    case "blockquote":
      return <blockquote key={index}>{refBlocks((token as Tokens.Blockquote).tokens, onOpen)}</blockquote>;
    case "code":
      return (
        <pre key={index}>
          <code>{(token as Tokens.Code).text}</code>
        </pre>
      );
    case "hr":
      return <hr key={index} />;
    case "list": {
      const list = token as Tokens.List;
      const rendered: ReactNode[] = [];
      for (let at = 0; at < list.items.length; at += 1) {
        const item = list.items[at]!;
        const body: Token[] = [];
        for (let i = 0; i < item.tokens.length; i += 1) {
          if (item.tokens[i]!.type !== "checkbox") body.push(item.tokens[i]!);
        }
        rendered.push(
          <li key={at} data-task={item.task ? (item.checked ? "done" : "open") : undefined}>
            {item.task ? <TaskCheckMark checked={Boolean(item.checked)} className="gh-md-task" /> : null}
            {refBlocks(body, onOpen)}
          </li>,
        );
      }
      return list.ordered ? (
        <ol key={index} start={typeof list.start === "number" ? list.start : undefined}>
          {rendered}
        </ol>
      ) : (
        <ul key={index}>{rendered}</ul>
      );
    }
    case "table": {
      const table = token as Tokens.Table;
      const ths: ReactNode[] = [];
      for (let at = 0; at < table.header.length; at += 1) {
        ths.push(
          <th key={at} style={{ textAlign: table.align[at] ?? undefined }}>
            {refInline(table.header[at]!.tokens, onOpen)}
          </th>,
        );
      }
      const trs: ReactNode[] = [];
      for (let rowAt = 0; rowAt < table.rows.length; rowAt += 1) {
        const row = table.rows[rowAt]!;
        const tds: ReactNode[] = [];
        for (let at = 0; at < row.length; at += 1) {
          tds.push(
            <td key={at} style={{ textAlign: table.align[at] ?? undefined }}>
              {refInline(row[at]!.tokens, onOpen)}
            </td>,
          );
        }
        trs.push(<tr key={rowAt}>{tds}</tr>);
      }
      return (
        <div key={index} className="gh-md-table">
          <table>
            <thead>
              <tr>{ths}</tr>
            </thead>
            <tbody>{trs}</tbody>
          </table>
        </div>
      );
    }
    case "html": {
      const html = (token as Tokens.HTML).text;
      return HTML_COMMENT.test(html) ? null : (
        <p key={index} className="gh-md-html">
          {html}
        </p>
      );
    }
    default:
      return "raw" in token ? <p key={index}>{String(token.raw)}</p> : null;
  }
}

function refBlocks(tokens: readonly Token[], onOpen: Open): ReactNode {
  const out: ReactNode[] = [];
  for (let i = 0; i < tokens.length; i += 1) out.push(refBlock(tokens[i]!, i, onOpen));
  return out;
}

function renderReference(source: string): string {
  const tokens = lexer(source, { gfm: true });
  return normalizeIds(renderToStaticMarkup(<div className="gh-md">{refBlocks(tokens, open)}</div>));
}

function benchBody(seed: number): string {
  const lines = [
    `## Change ${seed}`,
    "",
    `This fixes **issue ${seed}** in \`src/thing${seed}.ts\`; see [the run](https://github.com/o/r/actions/runs/${seed}).`,
    "",
  ];
  for (let i = 0; i < 6; i += 1) {
    lines.push(`- [${i % 2 ? "x" : " "}] step ${i} of ${seed} with _emphasis_ and ~~old~~ text`);
  }
  lines.push(
    "",
    "```ts",
    ...Array.from({ length: 12 }, (_, i) => `const value${i} = compute(${seed}, ${i}); // line ${i}`),
    "```",
    "",
  );
  lines.push(
    "| case | before | after |",
    "|---|---|---|",
    ...Array.from({ length: 5 }, (_, i) => `| c${i} | ${seed + i} ms | ${i} ms |`),
    "",
  );
  lines.push("> A quoted review note that runs on for a while to look like a real comment body. ".repeat(3));
  return lines.join("\n");
}

test("tryFastMarkdown hits the fast path on standard PR/comment bodies and matches marked byte-for-byte", () => {
  const sample = benchBody(42);
  expect(tryFastMarkdown(sample, open)).not.toBeNull();
  expect(renderFastOrFull(sample)).toBe(renderReference(sample));
});

const CASES: readonly [string, string, boolean][] = [
  // [name, markdown, expectFastPath]
  ["empty", "", true],
  ["whitespace only", "   \n\n  ", true],
  ["all heading levels", "# h1\n\n## h2\n\n### h3\n\n#### h4\n\n##### h5\n\n###### h6", true],
  ["seven hashes is paragraph", "####### not a heading", true],
  ["paragraph with inline styles", "A **bold** and *italic* and _under_ and __dbl__ and ~~gone~~ and `code`.", true],
  ["nested bold + italic", "Mix **bold _inner_** and ~~del **bold**~~.", true],
  ["https link", "See [docs](https://example.com/a/b?c=1#d) now.", true],
  ["http link becomes span", "See [local](http://example.com).", true],
  ["javascript link with parens bails and becomes span", "See [js](javascript:alert(1)).", false],
  ["image becomes link with alt", "Look: ![shot](https://example.com/a.png) and ![](https://example.com/b.png).", true],
  ["bullet list", "- alpha\n- **beta**\n- `gamma`", true],
  ["ordered list start 1", "1. first\n2. second\n3. third", true],
  ["ordered list start 5", "5. fifth\n6. sixth", true],
  ["task list done and open", "- [x] done\n- [X] also done\n- [ ] open", true],
  ["fenced code backticks", "```ts\nconst x = 1 < 2 && a > b;\n```", true],
  ["fenced code tildes", "~~~sh\necho hi\n~~~", true],
  ["empty fenced code", "```\n```", true],
  ["thematic breaks", "before\n\n---\n\n***\n\n___\n\nafter", true],
  ["aligned table", "| left | center | right | plain |\n|:---|:---:|---:|---|\n| a | **b** | `c` | d |", true],
  ["header-only table", "| a | b |\n|---|---|", true],
  ["blockquote single line with > inside", "> Note > still note. ", true],
  ["blockquote multi-line", "> line one\n> line two", true],
  ["CRLF line endings", "## Title\r\n\r\nParagraph **one**\r\n\r\n- [x] item\r\n", true],
  ["intraword single underscore", "call foo_bar now", true],
  ["intraword multiple underscores bails safely", "call foo_bar_baz now", false],
  ["closing ATX hashes bail safely", "## Heading ##", false],
  ["HTML comment bails and hides", "<!-- hidden hint -->\n\nvisible", false],
  ["raw HTML block bails and shows text", "<div>hello</div>", false],
  ["inline HTML bails", "before <span>hi</span> after", false],
  ["backslash escape bails", "not \\*italic\\* here", false],
  ["HTML entity bails", "Tom &amp; Jerry", false],
  ["codespan with angle brackets bails", "use `a < b && c > d`", false],
  ["codespan with quotes bails", "use `'single'` and `\"double\"`", false],
  ["bare https autolink bails", "visit https://example.com/path today", false],
  ["bare www autolink bails", "visit www.example.com today", false],
  ["email autolink bails", "ping dev@example.com today", false],
  ["reference link bails", "[label][ref]\n\n[ref]: https://example.com", false],
  ["setext heading bails", "Heading\n=======", false],
  ["indented code block bails", "    const a = 1;", false],
  ["loose list bails", "- one\n\n- two", false],
  ["nested list bails", "- parent\n  - child", false],
  ["blockquote with nested list bails", "> - item one\n> - item two", false],
  ["unclosed fence bails", "```ts\nconst x = 1;", false],
  ["escaped pipe in table bails", "| a | b |\n|---|---|\n| 1 \\| 2 | 3 |", false],
  ["ragged table bails", "| a | b |\n|---|---|\n| only-one |", false],
  ["triple asterisks bails", "***bold italic***", false],
  ["single tilde pair bails", "~one~", false],
  ["trailing two spaces hard break bails", "line one  \nline two", false],
];

test("differential parity across all curated fast-path and fallback cases", () => {
  for (const [name, md, expectFast] of CASES) {
    const fast = tryFastMarkdown(md, open);
    expect(fast !== null, `${name}: expected fastPath=${expectFast}`).toBe(expectFast);
    expect(renderFastOrFull(md), `${name}: HTML mismatch`).toBe(renderReference(md));
  }
});

test("randomized differential parity against marked.lexer across 200 generated documents", () => {
  let state = 0x12345678;
  const next = () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state;
  };
  const pick = <T,>(arr: readonly T[]): T => arr[next() % arr.length]!;
  const words = ["alpha", "beta", "gamma", "delta", "cache", "parser", "metric", "frame", "row", "cell"];
  const inlineFragment = (): string => {
    switch (next() % 9) {
      case 0:
        return `${pick(words)} ${pick(words)}`;
      case 1:
        return `**${pick(words)}**`;
      case 2:
        return `*${pick(words)}*`;
      case 3:
        return `_${pick(words)}_`;
      case 4:
        return `~~${pick(words)}~~`;
      case 5:
        return `\`${pick(words)}_${next() % 10}\``;
      case 6:
        return `[${pick(words)}](https://github.com/o/r/issues/${next() % 500})`;
      case 7:
        return `![${pick(words)}](https://example.com/${next() % 99}.png)`;
      default:
        return `__${pick(words)}__`;
    }
  };
  const sentence = () => Array.from({ length: 2 + (next() % 4) }, inlineFragment).join(" ");

  for (let doc = 0; doc < 200; doc += 1) {
    const blocksCount = 1 + (next() % 6);
    const parts: string[] = [];
    for (let b = 0; b < blocksCount; b += 1) {
      switch (next() % 8) {
        case 0: {
          const hashes = "#".repeat(1 + (next() % 6));
          parts.push(`${hashes} ${sentence()}`);
          break;
        }
        case 1:
          parts.push(sentence());
          break;
        case 2: {
          const marker = pick(["-", "*", "+"]);
          const count = 1 + (next() % 4);
          const task = next() % 2 === 0;
          const lines = Array.from({ length: count }, () => {
            const box = task ? (next() % 2 === 0 ? "[x] " : "[ ] ") : "";
            return `${marker} ${box}${sentence()}`;
          });
          parts.push(lines.join("\n"));
          break;
        }
        case 3: {
          const start = 1 + (next() % 5);
          const count = 1 + (next() % 3);
          const lines = Array.from({ length: count }, (_, idx) => `${start + idx}. ${sentence()}`);
          parts.push(lines.join("\n"));
          break;
        }
        case 4: {
          const fence = next() % 2 === 0 ? "```" : "~~~";
          const code = Array.from({ length: 1 + (next() % 4) }, (_, idx) => `let v${idx} = ${next() % 100};`).join(
            "\n",
          );
          parts.push(`${fence}ts\n${code}\n${fence}`);
          break;
        }
        case 5: {
          const cols = 2 + (next() % 3);
          const aligns = Array.from({ length: cols }, () => pick(["---", ":---", ":---:", "---:"]));
          const header = Array.from({ length: cols }, () => pick(words));
          const rows = Array.from({ length: next() % 4 }, () =>
            Array.from({ length: cols }, () => `${pick(words)} ${next() % 50}`),
          );
          parts.push(
            [`| ${header.join(" | ")} |`, `| ${aligns.join(" | ")} |`, ...rows.map((r) => `| ${r.join(" | ")} |`)].join(
              "\n",
            ),
          );
          break;
        }
        case 6: {
          const qLines = Array.from({ length: 1 + (next() % 2) }, () => `> ${sentence()}`);
          parts.push(qLines.join("\n"));
          break;
        }
        default:
          parts.push(pick(["---", "***", "___"]));
          break;
      }
    }
    const md = parts.join("\n\n");
    expect(renderFastOrFull(md), `doc#${doc}:\n${md}`).toBe(renderReference(md));
  }
});
