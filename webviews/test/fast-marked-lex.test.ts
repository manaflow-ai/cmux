import { describe, expect, test } from "bun:test";
import { Lexer, lexer, type Token, walkTokens } from "marked";
import { markdownBlocks } from "../src/agent-session/acpmux/model";
import { inlinePlainText, plainText, webLinks } from "../src/agent-session/acpmux/conversation/messageMenu";
import {
  fastInlinePlainText,
  fastMarkdownBlocks,
  fastPlainText,
  fastWebLinks,
} from "../src/agent-session/acpmux/conversation/fastMarkedLex";

const markedBlocksOracle = (source: string) =>
  lexer(source, { gfm: true, breaks: true }).filter((token) => token.type !== "space");

const HTML_TAG_RE = /<[^>]*>/g;
const HTML_BR_RE = /^<br\s*\/?>$/i;
const HTTP_HREF = /^https?:\/\//i;

function oracleInline(tokens: Token[]): string {
  return tokens
    .map((token) => {
      switch (token.type) {
        case "br":
          return "\n";
        case "image":
          return token.text;
        case "html":
          return HTML_BR_RE.test(token.raw.trim()) ? "\n" : "";
        case "codespan":
        case "escape":
          return token.text;
        default:
          return "tokens" in token && token.tokens
            ? oracleInline(token.tokens)
            : "text" in token
              ? String(token.text)
              : "";
      }
    })
    .join("");
}

function oracleBlocks(tokens: Token[]): string[] {
  return tokens.flatMap((token): string[] => {
    switch (token.type) {
      case "space":
      case "hr":
        return [];
      case "code":
        return [token.text];
      case "list":
        return [
          (token.items as { tokens: Token[] }[])
            .map(
              (item, index) =>
                `${token.ordered ? `${(Number(token.start) || 1) + index}.` : "-"} ${oracleBlocks(item.tokens).join("\n")}`,
            )
            .join("\n"),
        ];
      case "blockquote":
        return oracleBlocks(token.tokens ?? []);
      case "table":
        return [
          [token.header, ...token.rows]
            .map((cells: { tokens: Token[] }[]) => cells.map((cell) => oracleInline(cell.tokens)).join("\t"))
            .join("\n"),
        ];
      case "html": {
        const stripped = token.text.replace(HTML_TAG_RE, "").trim();
        return stripped ? [stripped] : [];
      }
      default:
        return "tokens" in token && token.tokens
          ? [oracleInline(token.tokens)]
          : "text" in token
            ? [String(token.text)]
            : [];
    }
  });
}

const oraclePlainText = (markdown: string): string =>
  markdown ? oracleBlocks(lexer(markdown)).join("\n\n").trim() : "";
const oracleInlinePlainText = (markdown: string): string => (markdown ? oracleInline(Lexer.lexInline(markdown)) : "");
const oracleWebLinks = (markdown: string): string[] => {
  const links: string[] = [];
  const seen = new Set<string>();
  void walkTokens(lexer(markdown), (token) => {
    if (token.type !== "link" && token.type !== "image") return;
    const href = String(token.href);
    if (HTTP_HREF.test(href) && !seen.has(href)) {
      seen.add(href);
      links.push(href);
    }
  });
  return links;
};

const TYPICAL_REPLY = [
  "## Summary",
  "",
  "Fixed **three** issues in `src/model.ts`:",
  "",
  "- Updated `layoutConversation` for long threads",
  "- Removed redundant allocations in [the parser](https://example.com/pr/123)",
  "- Verified with 100% pass rate and `snake_case_name`",
  "",
  "```ts",
  "export function run(x: number) {",
  "  return x * 2;",
  "}",
  "```",
  "",
  "Everything is green on CI!",
].join("\n");

const EDGE_CASES: string[] = [
  "",
  "   ",
  "\n\n\n",
  "plain single line",
  "   leading spaces kept   ",
  "line 1\nline 2",
  "line 1\nline 2\n",
  "line 1  \nline 2",
  "line 1  \n   ",
  "lane 0: green on the head\nlane 1: green on the head\n",
  "the **review pass** on lane 0 found `one` thing, ",
  "Use `foo_bar` and snake_case_ident with **bold!** and *italic* words.",
  "` spaced ` and `   ` and `a\nb`",
  "Title\n===\n\nbody",
  "Title\nmore\n---\n",
  "Title\r\n---\r\nafter",
  "# H1\n## H2 ##\n### H3 ###  \n#### H4#not-closing\n###### H6\n####### Not a heading",
  "---\n***\n___\n- - -",
  "- a\n- b\n- c\n",
  "- a\n- b\n\nparagraph",
  "- a\n\n- b",
  "1. first\n2. second\n3. third",
  "0. zero\n1. one",
  "1)",
  "01.",
  "-",
  "- \n- item",
  "- [x] done\n- [ ] todo",
  "- item\n  continued",
  "1. a\n2) b",
  "```\n```",
  "```\n\n```",
  "```\n\n\n```",
  "```ts\nconst x = 1;\n```\n",
  "```ts\nconst x = 1;\n```\n\nafter",
  "~~~bash\necho hi\n~~~",
  "```\nunclosed\ncode\n",
  "   ```js\n   indented();\n   ```",
  "    indented code\n    line 2",
  "> quoted **text**\n> line 2",
  "| a | b |\n|---|---|\n| 1 | 2 |",
  "a | b\n---|---\n1 | 2",
  "[link](https://example.com/a) and [dup](https://example.com/a)",
  "![alt](https://example.com/img.png)",
  "Visit www.example.com and https://github.com/manaflow-ai/cmux",
  "See (https://example.com/x) and https://example.com/y.",
  "```\nhttps://ignored.example.com\n```\n`https://also-ignored.example.com`\nhttps://real.example.com",
  "[ref][1]\n\n[1]: https://ref.example.com",
  "~~struck~~ and \\*escaped\\* and <br> break <br/> end",
  "<b>bold</b> &amp; entity",
  "a_b_c and _italic_ and __bold__",
  "***triple*** and **a *b* c** and **unclosed",
  "mailto: test@example.com",
  "[x](https:\\/\\/example.com) and [enc](&#x68;ttps://example.com/x)",
  "streaming **open bold tail",
  "streaming `open code tail",
  "streaming *open italic",
  "streaming **",
  "- lane 0 is green\n- lane 1 is green; ",
  TYPICAL_REPLY,
];

describe("fastMarkedLex equivalence", () => {
  test("fast paths hit on common reply shapes, lists, formatted paragraphs, cells, and URLs", () => {
    expect(fastMarkdownBlocks(TYPICAL_REPLY)).not.toBeNull();
    expect(fastPlainText(TYPICAL_REPLY)).not.toBeNull();
    expect(fastWebLinks(TYPICAL_REPLY)).not.toBeNull();
    expect(
      fastInlinePlainText("Status: **passing** in `webviews/src/app.ts` ([PR #123](https://example.com))"),
    ).not.toBeNull();
    expect(fastMarkdownBlocks("the **review pass** on lane 0 found `one` thing, ".repeat(100))).not.toBeNull();
    expect(fastMarkdownBlocks("- lane 0 is green; the review pass is next\n".repeat(100))).not.toBeNull();
    expect(fastMarkdownBlocks("lane 0: green on the head\n".repeat(100))).not.toBeNull();
    expect(fastMarkdownBlocks(`${"heading words ".repeat(100)}\n---\n`)).not.toBeNull();
    expect(fastWebLinks("Visit www.example.com and https://github.com/manaflow-ai/cmux")).not.toBeNull();
  });

  test("markdownBlocks matches marked@17 exactly across all edge cases", () => {
    for (const source of EDGE_CASES) {
      expect(JSON.stringify(markdownBlocks(source))).toBe(JSON.stringify(markedBlocksOracle(source)));
    }
  });

  test("plainText, inlinePlainText, and webLinks match marked@17 exactly across all edge cases", () => {
    for (const source of EDGE_CASES) {
      expect(plainText(source)).toBe(oraclePlainText(source));
      expect(inlinePlainText(source)).toBe(oracleInlinePlainText(source));
      expect(webLinks(source)).toEqual(oracleWebLinks(source));
    }
  });

  test("12KB+ setext and non-setext paragraphs match marked@17 without quadratic blowup", () => {
    const longPara = Array.from(
      { length: 260 },
      (_, i) => `the **review pass** on lane ${i} found \`one\` thing, `,
    ).join("");
    const longSetext = `${"heading words ".repeat(900)}\n---\n`;
    expect(JSON.stringify(markdownBlocks(longPara))).toBe(JSON.stringify(markedBlocksOracle(longPara)));
    expect(JSON.stringify(markdownBlocks(longSetext))).toBe(JSON.stringify(markedBlocksOracle(longSetext)));
    expect(plainText(longPara)).toBe(oraclePlainText(longPara));
    expect(plainText(longSetext)).toBe(oraclePlainText(longSetext));
  });

  test("deterministic 500-case fuzz matches marked@17 across blocks, inline formatting, plainText, and webLinks", () => {
    const pieces = [
      "plain words",
      "lane 1: green on the head",
      "the **bold** and *em* and `code` and ` spaced `",
      "snake_case_name and [doc](https://example.com/a)",
      "Visit https://example.com/b and www.example.org",
      "## Heading",
      "### Heading ###",
      "---",
      "===",
      "  ---  ",
      "- bullet item",
      "- second **bold** item",
      "1. numbered item",
      "2. next `code` item",
      "```ts",
      "const a = 1;",
      "```",
      "> quote line",
      "| a | b |",
      "|---|---|",
      "    indented",
      "~~strike~~",
      "line  ",
      "![img](https://example.com/i.png)",
      "a <br> b",
      "",
      " ",
    ];
    let seed = 42;
    const next = () => (seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648) / 2_147_483_648;
    for (let round = 0; round < 500; round += 1) {
      const lines: string[] = [];
      const count = 1 + Math.floor(next() * 9);
      for (let i = 0; i < count; i += 1) lines.push(pieces[Math.floor(next() * pieces.length)]!);
      const source = lines.join("\n");
      expect(JSON.stringify(markdownBlocks(source))).toBe(JSON.stringify(markedBlocksOracle(source)));
      expect(plainText(source)).toBe(oraclePlainText(source));
      expect(inlinePlainText(source)).toBe(oracleInlinePlainText(source));
      expect(webLinks(source)).toEqual(oracleWebLinks(source));
    }
  });
});
