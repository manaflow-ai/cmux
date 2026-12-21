// l10n-allow-file: unit test fixtures for composer keystroke fast paths.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { Editor } from "@milkdown/kit/core";
import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import { EditorState, TextSelection } from "@milkdown/kit/prose/state";
import { EditorView } from "@milkdown/kit/prose/view";
import { teardownDom } from "../../../../test/support/domTeardown";
import { importWithDom } from "../../../../test/support/importWithDom";

const { proseMirrorGlobals } = await importWithDom(() => import("../promptFieldTesting"));
const { emojiTextBefore, emojiTriggerAt, mentionTriggerAt } = await importWithDom(() => import("./emojiTokens"));
const { PromptText } = await importWithDom(() => import("./promptText"));
const { deeplinkTokensPlugin } = await importWithDom(() => import("./deeplinkTokens"));
const { deeplinkTitlesPlugin, TITLED_CLASS } = await importWithDom(() => import("./deeplinkTitles"));
const { plainDocAgentText } = await importWithDom(() => import("./plainDocAgentText"));

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "Node", "Element", "getSelection", "MutationObserver"];
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let editor: Editor;
let parse: (markdown: string) => ProseNode;

beforeAll(async () => {
  dom = new JSDOM("<!doctype html><div id=root></div><div id=view-host></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  const { window } = dom;
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    Element: window.Element,
    ...proseMirrorGlobals(window as unknown as Window & typeof globalThis),
  });
  const core = await import("@milkdown/kit/core");
  const { commonmark } = await import("@milkdown/kit/preset/commonmark");
  const { gfm } = await import("@milkdown/kit/preset/gfm");
  editor = await core.Editor.make()
    .config((ctx) => {
      ctx.set(core.rootCtx, window.document.getElementById("root")!);
    })
    .use(commonmark)
    .use(gfm)
    .create();
  parse = editor.action((ctx) => ctx.get(core.parserCtx)) as (markdown: string) => ProseNode;
});

afterAll(async () => {
  await editor?.destroy();
  await teardownDom(saved, { window: dom.window, scope });
});

test("emojiTextBefore matches full linear child scan at every offset of a long multi-node paragraph", () => {
  const sample = parse("a\\\nb `code` c").child(0);
  const schema = sample.type.schema;
  const hardbreak = sample.child(1);
  const codeMark = sample.child(3).marks;
  const nodes: ProseNode[] = [];
  for (let i = 0; i < 80; i += 1) {
    nodes.push(
      schema.text(`line-${i} :sm`),
      hardbreak,
      schema.text(`code_${i}`, codeMark),
      schema.text(` @file${i}.ts `),
    );
  }
  const para = sample.type.create(null, nodes);
  const doc = schema.topNodeType.create(null, [para]);

  // Reference O(children) scan matching the prior implementation.
  const reference = (offset: number, max: number) => {
    const from = Math.max(0, offset - max - 1);
    let out = "";
    let childStart = 0;
    for (let index = 0; index < para.childCount && childStart < offset; index += 1) {
      const child = para.child(index);
      const end = childStart + child.nodeSize;
      if (end > from) {
        const piece = child.isText
          ? child.marks.some((mark) => mark.type.spec.code)
            ? "\uFFFC".repeat(child.nodeSize)
            : child.text!
          : (child.type.name === "hardbreak" ? "\n" : "\uFFFC") + "\uFFFC".repeat(Math.max(0, child.nodeSize - 1));
        out += piece.slice(Math.max(0, from - childStart), Math.min(piece.length, offset - childStart));
      }
      childStart = end;
    }
    return from > 0 ? `\uFFFC${out.slice(1)}` : out;
  };

  const size = para.content.size;
  const offsets = [0, 1, 2, 10, 63, 64, 65, 66, 255, 256, 257, Math.floor(size / 2), size - 10, size - 1, size];
  for (let o = 0; o < size; o += 19) offsets.push(o);
  for (const offset of offsets) {
    const state = EditorState.create({ doc, selection: TextSelection.create(doc, 1 + offset) });
    expect(emojiTextBefore(state, 64)).toBe(reference(offset, 64));
    expect(emojiTextBefore(state, 256)).toBe(reference(offset, 256));
  }
  const endState = EditorState.create({ doc, selection: TextSelection.create(doc, 1 + size - 1) });
  expect(mentionTriggerAt(endState)?.query).toBe("file79.ts");
  expect(emojiTriggerAt(endState)).toBeUndefined();
});

test("PromptText.facts matches trim and leading command rules across ASCII and Unicode whitespace", () => {
  const cases = [
    "",
    "   ",
    "\t\n\r \u00A0\u2003",
    "hello world",
    "  hello world  ",
    "/",
    "   /   ",
    "/model",
    "  /model gpt-5",
    "\n\t/compact\tnow",
    "\u00A0/side check this",
    "not /a-command",
    "a".repeat(50_000),
    "   /cmd " + "b".repeat(50_000),
  ];
  const probe = () => false;
  for (const text of cases) {
    const prompt = new PromptText(text);
    const facts = prompt.facts(probe);
    const trimmed = text.trim();
    expect(facts.blank).toBe(text === "");
    expect(facts.empty).toBe(!trimmed);
    expect(facts.command).toBe(/^\/\S+/.exec(trimmed)?.[0]);
  }
});

test("deeplinkTitlesPlugin skips querySelectorAll during plain typing and toggles selection cleanly", () => {
  const doc = parse("hello world");
  const titles = {
    known: (href: string) =>
      href.startsWith("cmux://workspace/") ? { kind: "workspace" as const, title: "Main" } : undefined,
    label: (info: { title: string }) => info.title,
    subscribe: () => () => {},
  };
  const state = EditorState.create({
    doc,
    plugins: [deeplinkTokensPlugin(), deeplinkTitlesPlugin(titles)],
  });
  const host = dom.window.document.getElementById("view-host")!;
  const view = new EditorView(host, { state });
  let queries = 0;
  const origQSA = view.dom.querySelectorAll.bind(view.dom);
  view.dom.querySelectorAll = ((selector: string) => {
    queries += 1;
    return origQSA(selector);
  }) as typeof view.dom.querySelectorAll;

  try {
    // Plain typing with no deeplinks must perform zero querySelectorAll walks.
    for (const ch of [" ", "t", "e", "s", "t", "!"]) {
      const end = view.state.doc.content.size - 1;
      view.dispatch(view.state.tr.insertText(ch, end));
    }
    expect(queries).toBe(0);

    // Selecting plain text with no chips still performs zero querySelectorAll walks.
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1, 6)));
    expect(queries).toBe(0);

    // Inserting a known deeplink and selecting across it marks the chip; collapsing clears it.
    const pos = view.state.doc.content.size - 1;
    view.dispatch(view.state.tr.insertText(" cmux://workspace/ws_1 ", pos));
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, 1, view.state.doc.content.size - 1)));
    const chipEl = origQSA<HTMLElement>(`.${TITLED_CLASS}`)[0];
    expect(chipEl).toBeDefined();
    expect("selected" in chipEl!.dataset).toBe(true);

    // Collapsing selection runs once to clear data-selected, then subsequent typing does zero queries.
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, view.state.doc.content.size - 1)));
    expect("selected" in chipEl!.dataset).toBe(false);
    const afterClear = queries;
    for (const ch of ["a", "b", "c"]) {
      const end = view.state.doc.content.size - 1;
      view.dispatch(view.state.tr.insertText(ch, end));
    }
    expect(queries).toBe(afterClear);
  } finally {
    view.destroy();
  }
});

test("plainDocAgentText matches remark unescaping for plain prompts, URLs and punctuation and falls back on formatted nodes", async () => {
  const core = await import("@milkdown/kit/core");
  const { escapeDefinitions } = await import("../quoteReply");
  const remark = editor.action((ctx) => ctx.get(core.remarkCtx));
  const serialize = editor.action((ctx) => ctx.get(core.serializerCtx));
  const schema = parse("a").type.schema;

  const clean = (markdown: string) =>
    markdown
      .replace(/\n+$/, "")
      .replace(/^\u200b$/, "")
      .replace(/(^|\n\n)<br \/>(?=\n\n|$)/g, "$1")
      .replace(/^\n+|\n+$/g, "");
  type MdNode = { type: string; value?: string; url?: string; children?: MdNode[] };
  const asWritten = (node: MdNode): MdNode => {
    if (node.type === "text") return { type: "html", value: node.value ?? "" };
    if (node.type === "break") return { type: "html", value: "\n" };
    if (node.type === "link") {
      const only = node.children?.length === 1 ? node.children[0] : undefined;
      if (
        only?.type === "text" &&
        node.url &&
        [only.value, `http://${only.value}`, `mailto:${only.value}`].includes(node.url)
      ) {
        return { type: "html", value: only.value ?? "" };
      }
    }
    if (!node.children) return node;
    const children: MdNode[] = [];
    for (const child of node.children.map(asWritten)) {
      const last = children.at(-1);
      if (child.type === "html" && last?.type === "html")
        children[children.length - 1] = { ...last, value: `${last.value}${child.value}` };
      else children.push(child);
    }
    return { ...node, children };
  };
  const remarkTyped = (markdown: string) => {
    const parsed = remark.parse(markdown);
    const safe = escapeDefinitions(markdown, parsed as unknown as MdNode);
    const tree = remark.runSync(safe === markdown ? parsed : remark.parse(safe), safe) as unknown as MdNode;
    return clean(String(remark.stringify(asWritten(tree) as unknown as Parameters<typeof remark.stringify>[0])));
  };

  const plainCases = [
    "explain why new tab composer typing lags",
    "https://github.com/manaflow-ai/cmux/pull",
    "http://localhost:3000/foo?a=1&b=2&amp;c=3",
    "hello ",
    "foo_bar *baz* [1] (2) ~tilde~ `code` #hash >quote - item",
    "1. ordered",
    "user@example.com",
    "line1\nline2",
    "a\\b\\c",
    "/Users/cmux/Projects/cmux",
    "~/Projects/cmux",
    "[ref]: https://example.com",
    "emoji 🎉 and café and 日本語",
  ];
  for (const text of plainCases) {
    const nodes: ProseNode[] = [];
    text.split("\n").forEach((line, index) => {
      if (index > 0) nodes.push(schema.nodes.hardbreak!.create());
      if (line) nodes.push(schema.text(line));
    });
    const doc = schema.topNodeType.create(null, [schema.nodes.paragraph!.create(null, nodes)]);
    const md = clean(serialize(doc));
    const tail = /[ \t]+$/.exec(doc.lastChild?.textContent ?? "")?.[0] ?? "";
    const promptMd = tail && !md.endsWith(tail) ? md + tail : md;
    expect(plainDocAgentText(doc)).toBe(remarkTyped(promptMd));
  }

  // Formatted nodes (marks, code blocks) and edge-case whitespace fall back cleanly to remark.
  expect(plainDocAgentText(parse("`code`"))).toBeUndefined();
  expect(plainDocAgentText(parse("**bold**"))).toBeUndefined();
  expect(plainDocAgentText(parse("```ts\nconst x = 1;\n```"))).toBeUndefined();
  const leadingSpaceDoc = schema.topNodeType.create(null, [
    schema.nodes.paragraph!.create(null, [schema.text("  leading")]),
  ]);
  expect(plainDocAgentText(leadingSpaceDoc)).toBeUndefined();
});
