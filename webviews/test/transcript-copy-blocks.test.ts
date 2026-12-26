// Leo, 2026-12-07: "i noticed right clicking on certain chief responses eg these errors + tables and
// maybe more... the right click menu has no copy. ... i think this is moreso logic about what is
// copyable from the chief area". The page reported a copy only for a prompt or reply (Copy Message)
// and a code card, command or path part; an error row, a table, a notice, a tool line or a status
// row reported nothing, so with no selection the native menu had no Copy. Each row kind now
// reports its block's copies (copyBlock.ts), which the host shows as Copy Table, Copy Table as
// Markdown, Copy Error and Copy Text (AgentPaneMenuPart.swift).
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  HTMLElement: dom.window.HTMLElement,
  HTMLImageElement: dom.window.HTMLImageElement,
  HTMLAnchorElement: dom.window.HTMLAnchorElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  MouseEvent: dom.window.MouseEvent,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
afterAll(async () => {
  await teardownDom(saved, { scope });
});

const { installMessageMenuReporter, setMessageMenuSource, withCopyBlock } =
  await import("../src/agent-session/acpmux/conversation/messageMenu");
const { copyBlockAt, markdownTable, readableText } = await import("../src/agent-session/acpmux/conversation/copyBlock");
const { menuPartRef } = await import("../src/agent-session/acpmux/conversation/menuParts");

const doc = dom.window.document;
doc.getElementById("root")!.innerHTML = `
  <div class="acpmux-row" data-row-id="reply">
    <p id="reply-words">Here are the lanes.</p>
    <table>
      <thead><tr><th>Lane</th><th>State</th></tr></thead>
      <tbody>
        <tr><td id="cell">chief-copy</td><td>working <code>a|b</code></td></tr>
        <tr><td>menus</td><td>done</td></tr>
      </tbody>
    </table>
  </div>
  <div class="acpmux-row" data-row-id="summary-7">
    <div class="cv-turn-note cv-turn-error cv-turn-error--card" data-failure-kind="rateLimit">
      <span class="cv-turn-error__cause"><svg aria-hidden="true"><text>!</text></svg>
        <span id="error-words">Claude is rate limited.</span> Try again in 4 minutes.</span>
      <span class="cv-turn-error__actions"><button type="button" id="retry">Retry</button></span>
    </div>
  </div>
  <div class="acpmux-row" data-row-id="tool-3">
    <div class="cv-tool is-toggle"><span id="tool-line">Ran <b>bun test</b></span></div>
    <div class="cv-tool-error-card" data-failure-kind="exit"><span class="cv-tool-error-card__cause" id="tool-error">exit code 1</span>
      <button class="cv-tool-error-card__copy">Copy</button></div>
  </div>
  <div class="acpmux-row" data-row-id="notice-1">
    <div class="cv-notice"><span id="notice">Context compacted</span> <span data-copy-skip>Undo</span></div>
  </div>
  <div class="acpmux-row" data-row-id="worked-1">
    <button class="cv-worked" id="worked">Worked for 15s</button>
  </div>
  <div class="acpmux-row" data-row-id="status-1">
    <div class="cv-status"><span id="status">Waiting on</span> <a id="status-link" href="https://cmux.com/x">cmux.com</a></div>
    <div data-copy-block="text"><span id="own-block">Only this</span></div>
  </div>
  <div class="acpmux-row" data-row-id="code-1"><pre id="code">make test</pre></div>
  <div class="acpmux-row" data-row-id="note-table">
    <table><tr><td id="note-cell">a</td><td>b</td></tr></table>
  </div>
  <div class="acpmux-row" data-row-id="draft"><div contenteditable="true"><span id="editable">draft</span></div></div>
  <header><span id="chrome">Chief</span></header>`;
menuPartRef({ code: "make test" })(doc.getElementById("code"));

setMessageMenuSource((rowId) =>
  rowId === "reply" ? { text: "Here are the lanes.", markdown: "Here are the lanes." } : undefined,
);
const reports: (Record<string, unknown> | null)[] = [];
installMessageMenuReporter(doc, () => ({
  postMessage: (body: unknown) => reports.push(body as Record<string, unknown>),
}));

/// A right-click on `id`: `before` is a selection made first; `webkitSelects` is the word WebKit
/// selects on the right-click itself (after the button goes down, before `contextmenu`).
function rightClick(id: string, options: { before?: string; webkitSelects?: string } = {}) {
  const selection = doc.getSelection()!;
  selection.removeAllRanges();
  if (options.before) selection.selectAllChildren(doc.getElementById(options.before)!);
  const element = doc.getElementById(id)!;
  element.dispatchEvent(new dom.window.MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 2 }));
  if (options.webkitSelects) {
    selection.removeAllRanges();
    selection.selectAllChildren(doc.getElementById(options.webkitSelects)!);
  }
  element.dispatchEvent(new dom.window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, button: 2 }));
  return reports.at(-1);
}

test("a table in a reply copies as tab-separated text and as Markdown, beside Copy Message", () => {
  const report = rightClick("cell")!;
  expect(report.text).toBe("Here are the lanes.");
  expect(report.part).toEqual({
    table: "Lane\tState\nchief-copy\tworking a|b\nmenus\tdone",
    tableMarkdown: "| Lane | State |\n| --- | --- |\n| chief-copy | working a\\|b |\n| menus | done |",
  });
});

test("a reply's own words add no Copy Text: Copy Message stands for them", () => {
  expect(rightClick("reply-words")!.part).toBeUndefined();
});

test("a turn error copies its words, not its icon or its Retry button", () => {
  const report = rightClick("error-words")!;
  expect(report.part).toEqual({ error: "Claude is rate limited. Try again in 4 minutes." });
  expect(rightClick("retry")!.part).toEqual({
    error: "Claude is rate limited. Try again in 4 minutes.",
  });
});

test("a tool failure copies as an error; its tool line copies the row's text", () => {
  expect(rightClick("tool-error")!.part).toEqual({ error: "exit code 1" });
  expect(rightClick("tool-line")!.part).toEqual({ text: "Ran bun test\nexit code 1" });
});

test("a notice copies its text, without the parts it leaves out", () => {
  expect(rightClick("notice")!.part).toEqual({ text: "Context compacted" });
});

test("a status line that is a button copies its words", () => {
  expect(rightClick("worked")!.part).toEqual({ text: "Worked for 15s" });
});

test("a link in a status row keeps Open Link and Copy Link and adds Copy Text", () => {
  expect(rightClick("status-link")!.part).toEqual({
    link: "https://cmux.com/x",
    text: "Waiting on cmux.com\nOnly this",
  });
});

test("an element can name its own copy block", () => {
  expect(rightClick("own-block")!.part).toEqual({ text: "Only this" });
});

test("a code card keeps Copy Code with no Copy Text over it", () => {
  expect(rightClick("code")!.part).toEqual({ code: "make test" });
});

test("a table outside a reply copies as a table", () => {
  expect(rightClick("note-cell")!.part).toEqual({
    table: "a\tb",
    tableMarkdown: "| a | b |\n| --- | --- |",
  });
});

test("a selection made first stands for the block's copies", () => {
  const report = rightClick("error-words", { before: "error-words" })!;
  expect(report.selection).toBe("Claude is rate limited.");
  expect(report.part).toBeUndefined();
});

test("the word WebKit selects on the right-click keeps the block's copies", () => {
  const report = rightClick("error-words", { webkitSelects: "error-words" })!;
  expect(report.selection).toBe("Claude is rate limited.");
  expect(report.part).toEqual({ error: "Claude is rate limited. Try again in 4 minutes." });
});

test("an editable field and the page's chrome report no block", () => {
  expect(copyBlockAt(doc.getElementById("editable"))).toBeUndefined();
  expect(copyBlockAt(doc.getElementById("chrome"))).toBeUndefined();
  expect(rightClick("chrome")).toBeNull();
});

test("withCopyBlock keeps the part and drops Copy Text over a command or output", () => {
  expect(withCopyBlock(undefined, undefined)).toBeUndefined();
  expect(withCopyBlock({ command: "ls", output: "a" }, { text: "ls\na" })).toEqual({
    command: "ls",
    output: "a",
  });
  expect(withCopyBlock({ path: "/a" }, { text: "/a" })).toEqual({ path: "/a", text: "/a" });
});

test("readableText keeps preformatted lines and breaks blocks", () => {
  const holder = doc.createElement("div");
  holder.innerHTML = "<p>one   two</p><pre>  indented\n    more</pre><ul><li>a</li><li>b</li></ul>";
  expect(readableText(holder, false)).toBe("one two\n  indented\n    more\na\nb");
});

test("markdownTable pads short rows to the header's width", () => {
  expect(markdownTable([["a", "b"], ["c"]])).toBe("| a | b |\n| --- | --- |\n| c |  |");
  expect(markdownTable([])).toBe("");
});
