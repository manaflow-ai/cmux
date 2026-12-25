// l10n-allow-file: test fixture commands and output, not shipped UI.
// An opened command's Shell block draws the command in its code colors (shellHighlight.ts) over its
// output. The command is tokenized once per command string: output streaming under it, chunk by
// chunk, never re-renders or re-tokenizes it, nor a sibling step's command.
import { afterAll, afterEach, beforeEach, expect, mock, spyOn, test } from "bun:test";
import { settleReact } from "../../../../test/support/domTeardown";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import * as highlight from "./shellHighlight";

const realTokens = highlight.shellTokens;
// mock.module replaces the module for the rest of the bun process: the real one goes back after this file.
const realHighlight = { ...highlight };
afterAll(async () => {
  await mock.module("./shellHighlight", () => realHighlight);
});
let calls = 0;
await mock.module("./shellHighlight", () => ({
  ...highlight,
  shellTokens: (command: string) => {
    calls += 1;
    return realTokens(command);
  },
}));
const { ShellBlock } = await import("./ShellBlock");
const { Lines } = await import("./BlockParts");
const { createHiddenLineCounter, OUTPUT_LINE_WINDOW } = await import("./blockPartsModel");

const { shellTokens, MAX_HIGHLIGHTED_COMMAND } = highlight;

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const GLOBALS = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Node",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

beforeEach(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { url: "cmux-page://cmux.agent/" });
  // The sideways edge watch (sideways.ts) measures on the next frame.
  Object.assign(dom.window, {
    requestAnimationFrame: (run: FrameRequestCallback) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
  });
  for (const key of GLOBALS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    requestAnimationFrame: dom.window.requestAnimationFrame,
    cancelAnimationFrame: dom.window.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  calls = 0;
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  dom?.window.close();
});

const roles = (command: string) =>
  shellTokens(command)
    .filter((token) => token.role)
    .map((token) => [token.role, token.text]);

test("a command's words take their roles, and every character stays in order", () => {
  const command = `cd ~/src && FOO=1 grep -nE "a|$HOME" src/*.ts 2>/dev/null | head -n 5 # first`;
  expect(roles(command)).toEqual([
    ["command", "cd"],
    ["operator", "&&"],
    ["variable", "FOO"],
    ["command", "grep"],
    ["flag", "-nE"],
    ["string", '"a|'],
    ["variable", "$HOME"],
    ["string", '"'],
    ["operator", "2>"],
    ["operator", "|"],
    ["command", "head"],
    ["flag", "-n"],
    ["number", "5"],
    ["comment", "# first"],
  ]);
  for (const text of [
    command,
    `for f in *.log; do wc -l "$f"; done`,
    `echo "$(git rev-parse --short HEAD)" > out.txt`,
    `cat <<'EOF' > notes.md\nline $one\n  two\nEOF\necho done`,
    `sudo -u root env X=1 make --jobs=8 'all'`,
    `echo "unterminated $(oops`,
    `x='a\\'b' \`date\` \${y:-z} $'tab\\t' $((1 + 2)) $ alone \\\n  next`,
  ])
    expect(
      shellTokens(text)
        .map((token) => token.text)
        .join(""),
    ).toBe(text);
  expect(roles(`for f in *.log; do wc -l "$f"; done`)).toEqual([
    ["keyword", "for"],
    ["operator", ";"],
    ["keyword", "do"],
    ["command", "wc"],
    ["flag", "-l"],
    ["string", '"'],
    ["variable", "$f"],
    ["string", '"'],
    ["operator", ";"],
    ["keyword", "done"],
  ]);
  expect(roles(`echo "$(git rev-parse HEAD)"`)).toEqual([
    ["command", "echo"],
    ["string", '"'],
    ["variable", "$("],
    ["command", "git"],
    ["variable", ")"],
    ["string", '"'],
  ]);
  expect(roles(`cat <<'EOF'\nbody $x\nEOF`)).toEqual([
    ["command", "cat"],
    ["operator", "<<'EOF'"],
    ["string", "body $x\n"],
    ["operator", "EOF"],
  ]);
  expect(roles("sudo make -j8")).toEqual([
    ["command", "sudo"],
    ["command", "make"],
    ["flag", "-j8"],
  ]);
});

test("random shell-ish text never throws and keeps every character", () => {
  const alphabet = ` \t\n\\'"\`$(){}|&;<>#=-0123abcXYZ_*?!@`;
  let seed = 7;
  const next = () => (seed = (seed * 1_103_515_245 + 12_345) % 2_147_483_648);
  for (let run = 0; run < 2_000; run++) {
    const text = Array.from({ length: next() % 60 }, () => alphabet[next() % alphabet.length]).join("");
    expect(
      shellTokens(text)
        .map((token) => token.text)
        .join(""),
    ).toBe(text);
  }
});

test("whitespace other than space, tab and newline never stalls the lexer", () => {
  // A CRLF command once looped forever: BREAK ends a word at "\r", but the lexer never stepped
  // over it, so opening the step hung the pane.
  for (const command of ["echo a\r\necho b", "a\rb", "x\fy", "ls\u00a0-la", "cat\vfile"]) {
    expect(
      shellTokens(command)
        .map((token) => token.text)
        .join(""),
    ).toBe(command);
  }
});

test("past its highlighted head, a long command draws plain", () => {
  const command = `echo ${"x".repeat(MAX_HIGHLIGHTED_COMMAND + 50)} "tail"`;
  const tokens = shellTokens(command);
  expect(tokens.map((token) => token.text).join("")).toBe(command);
  expect(tokens.at(-1)?.role).toBeUndefined();
  expect(tokens.at(-1)?.text.endsWith(`"tail"`)).toBe(true);
});

test("the command draws in its colors, one Find run, its prompt skipped", async () => {
  await act(async () =>
    root!.render(<ShellBlock command={`cd ~/wt/lane && rg -n "todo" src`} output={"src/a.ts:1:todo\n"} />),
  );
  const block = container.querySelector(".cv-shell__command")!;
  expect(block.textContent).toBe(`$ rg -n "todo" src`);
  expect(block.hasAttribute("data-find-join")).toBe(true);
  expect(block.querySelector(".cv-shell__prompt")?.hasAttribute("data-find-skip")).toBe(true);
  const command = block.querySelector('[data-role="command"]') as HTMLElement;
  expect(command.textContent).toBe("rg");
  expect(command.style.color).toContain("--agent-ansi-4");
  expect(container.querySelector('.cv-shell__command [data-role="string"]')?.textContent).toBe(`"todo"`);
  expect(container.querySelector(".cv-shell__output")?.textContent).toBe("src/a.ts:1:todo\n");
});

test("a failed command reads $ command, then Exit code N, then its output, as Claude Code desktop opens one", async () => {
  // Leo, 2026-11-03: "claude code desktop's summarization of tool calls/parsing of them seem kinda good?"
  await act(async () =>
    root!.render(<ShellBlock command="ls fixtures" output="ls: fixtures: No such file" exitCode={1} />),
  );
  const order = [...container.querySelectorAll(".cv-shell__command, .cv-shell__exit, .cv-shell__body")].map(
    (node) => node.className.split(" ")[0],
  );
  expect(order).toEqual(["cv-shell__command", "cv-shell__exit", "cv-shell__body"]);
  expect(container.querySelector(".cv-shell__exit")!.textContent).toBe("Exit code 1");
});

test("streaming output tokenizes the command once, and a sibling step's not at all", async () => {
  const lines = (n: number) => Array.from({ length: n }, (_, at) => `line ${at + 1}`).join("\n");
  const view = (n: number) => (
    <>
      <ShellBlock command={`bun test --watch | tee "$LOG"`} output={lines(n)} live />
      <ShellBlock command="git status --short" output={" M a.ts\n"} />
    </>
  );
  await act(async () => root!.render(view(1)));
  expect(calls).toBe(2);
  for (let n = 2; n <= 60; n++) await act(async () => root!.render(view(n)));
  expect(container.querySelector(".cv-shell__output")?.textContent).toBe(lines(60));
  expect(calls).toBe(2);
  // A new command is tokenized once.
  await act(async () =>
    root!.render(
      <>
        <ShellBlock command="bun test" output={lines(60)} />
        <ShellBlock command="git status --short" output={" M a.ts\n"} />
      </>,
    ),
  );
  expect(calls).toBe(3);
});

test("streaming output keeps finished line chunks stable and windows the live tail", async () => {
  const lines = (n: number) => Array.from({ length: n }, (_, at) => `line ${at + 1}`).join("\n");
  await act(async () => root!.render(<Lines text={lines(100)} windowed />));
  const first = container.querySelector<HTMLElement>(".cv-line")!;
  await act(async () => root!.render(<Lines text={lines(101)} windowed />));
  expect(container.querySelector<HTMLElement>(".cv-line")).toBe(first);

  await act(async () => root!.render(<Lines text={lines(401)} windowed />));
  const frozenMiddle = [...container.querySelectorAll<HTMLElement>(".cv-line")].find(
    (line) => line.textContent === "line 65\n",
  );
  await act(async () => root!.render(<Lines text={lines(402)} windowed />));
  expect(
    [...container.querySelectorAll<HTMLElement>(".cv-line")].find((line) => line.textContent === "line 65\n"),
  ).toBe(frozenMiddle);

  await act(async () => root!.render(<Lines text={lines(OUTPUT_LINE_WINDOW + 80)} windowed />));
  const rendered = [...container.querySelectorAll(".cv-line")];
  expect(rendered).toHaveLength(OUTPUT_LINE_WINDOW);
  expect(rendered[0]!.textContent).toBe("line 81\n");
  expect(rendered.at(-1)!.textContent).toBe(`line ${OUTPUT_LINE_WINDOW + 80}`);
});

test("a windowed tail ending in a newline keeps all 400 real lines", async () => {
  const lines = (n: number) => Array.from({ length: n }, (_, at) => `line ${at + 1}`).join("\n");
  await act(async () => root!.render(<Lines text={`${lines(OUTPUT_LINE_WINDOW + 1)}\n`} windowed />));
  const rendered = [...container.querySelectorAll<HTMLElement>(".cv-line")];
  expect(rendered).toHaveLength(OUTPUT_LINE_WINDOW + 1);
  expect(rendered[0]!.textContent).toBe("line 2\n");
  expect(rendered.at(-2)!.textContent).toBe(`line ${OUTPUT_LINE_WINDOW + 1}\n`);
  expect(rendered.at(-1)!.textContent).toBe("");
});

test("ShellBlock keeps chunk identity when the live output tail slides", async () => {
  const lines = (n: number) => Array.from({ length: n }, (_, at) => `line ${at + 1}`).join("\n");
  const line = (text: string, value: string) =>
    [...container.querySelectorAll<HTMLElement>(".cv-line")].find((node) => node.textContent === text) ??
    (() => {
      throw new Error(`missing ${value}`);
    })();

  await act(async () => root!.render(<ShellBlock command="sleep 5" output={lines(500)} live />));
  const middle = line("line 200\n", "line 200");
  await act(async () => root!.render(<ShellBlock command="sleep 5" output={lines(501)} live />));
  expect(line("line 200\n", "line 200")).toBe(middle);
});

test("a hidden prefix counts only line breaks, even after a rewrite or truncation", () => {
  const count = createHiddenLineCounter();
  for (const prefix of ["a", "a\r", "a\r\n", "a\r\npart", "ab\nc\nxy", "ab\nc\nxy\n", "ab", "", "\n\n"]) {
    expect(count(prefix)).toBe(prefix.split("\n").length - 1);
  }
});

test("sliding the live tail does not redraw completed middle chunks", async () => {
  const output = Array.from({ length: 500 }, (_, i) => `check ${i}`).join("\n");
  await act(async () => root!.render(<ShellBlock command="bun test" output={output} live />));
  // A reused DOM node alone does not prove the line elements were not rebuilt.
  const map = spyOn(Array.prototype, "map");
  let redraws = 0;
  try {
    await act(async () => root!.render(<ShellBlock command="bun test" output={output + "\ncheck 500"} live />));
    redraws = map.mock.contexts.filter((lines) => Array.isArray(lines) && lines.includes("check 250")).length;
  } finally {
    map.mockRestore();
  }
  expect(container.querySelector(".cv-shell__output")?.textContent).toBe(
    output.slice(output.indexOf("check 101")) + "\ncheck 500",
  );
  expect(redraws).toBe(0);
});

test("streaming a long shell output never splits the hidden lines", async () => {
  let output = "passed\n".repeat(20_000);
  const render = () => act(async () => root!.render(<ShellBlock command="bun test" output={output} live />));
  await render();
  const split = spyOn(String.prototype, "split");
  let largeSplits = 0;
  try {
    for (let n = 0; n < 12; n++) {
      output += `test ${n} passed\n`;
      await render();
    }
    largeSplits = split.mock.contexts.filter((text) => String(text).length > 100_000).length;
  } finally {
    split.mockRestore();
  }
  expect(container.querySelector(".cv-shell__output")?.textContent).toBe(output.split("\n").slice(-401).join("\n"));
  expect(largeSplits).toBe(0);
});

test("a live suffix keeps its final line free of an extra newline", async () => {
  const lines = (n: number) => Array.from({ length: n }, (_, at) => `line ${at + 1}`).join("\n");
  await act(async () => root!.render(<ShellBlock command="sleep 5" output={lines(500)} live />));
  expect(container.querySelector(".cv-shell__output")?.textContent?.endsWith("line 500")).toBe(true);
});

test("past eight lines the output scrolls in its box, with no Show all row", async () => {
  // Leo 2026-11-12: "this is a really useless show all 9 lines".
  const output = Array.from({ length: 9 }, (_, at) => `case ${at + 1}`).join("\n");
  await act(async () => root!.render(<ShellBlock command="bun test" output={output} />));
  const body = container.querySelector(".cv-shell__body")!;
  expect(body.getAttribute("data-preview")).toBe("cut");
  // Every line is drawn in the box, and no row under it offers to show them.
  expect(body.textContent).toContain("case 9");
  expect(container.querySelector(".cv-output-more")).toBeNull();
  // A command with no output yet draws no output box.
  await act(async () => root!.render(<ShellBlock command="sleep 5" live />));
  expect(container.querySelector(".cv-shell__body")?.textContent).toBe("");
});

test("Show less closes up a long output that Find in Chat opened", async () => {
  const output = Array.from({ length: 1000 }, (_, at) => `case ${at + 1}`).join("\n");
  await act(async () => root!.render(<ShellBlock command="bun test" output={output} reveal={1} />));
  const shown = () => container.querySelector(".cv-shell__output")?.textContent ?? "";
  expect(shown().startsWith("case 1\n")).toBe(true);
  const less = [...container.querySelectorAll("button")].find((button) => button.textContent === "Show less")!;
  await act(async () => less.click());
  expect(shown().startsWith("case 601\n")).toBe(true);
  expect([...container.querySelectorAll("button")].some((button) => button.textContent === "Show all output")).toBe(
    true,
  );
});

test("while it runs, a reflow that grows the output keeps the newest line in view", async () => {
  const observers: { run: (entries: { target: Element }[]) => void; targets: Element[] }[] = [];
  Object.assign(dom!.window, {
    ResizeObserver: class {
      entry: { run: (entries: { target: Element }[]) => void; targets: Element[] };
      constructor(run: (entries: { target: Element }[]) => void) {
        this.entry = { run, targets: [] };
        observers.push(this.entry);
      }
      observe(target: Element) {
        this.entry.targets.push(target);
      }
      unobserve(target: Element) {
        this.entry.targets = this.entry.targets.filter((watched) => watched !== target);
      }
      disconnect() {
        this.entry.targets = [];
      }
    },
  });
  let height = 400;
  const output = Array.from({ length: 30 }, (_, at) => `case ${at + 1}`).join("\n");
  await act(async () => root!.render(<ShellBlock command="bun test" output={output} live />));
  const body = container.querySelector<HTMLElement>(".cv-shell__body")!;
  Object.defineProperty(body, "clientHeight", { configurable: true, get: () => 100 });
  Object.defineProperty(body, "scrollHeight", { configurable: true, get: () => height });
  let top = 300;
  Object.defineProperty(body, "scrollTop", {
    configurable: true,
    get: () => top,
    set: (value: number) => {
      top = value;
    },
  });
  // The mono font loads and the lines grow taller: no scroll event, only a resize of the output.
  height = 520;
  const lines = container.querySelector(".cv-shell__output")!;
  const watching = observers.filter((entry) => entry.targets.includes(lines));
  expect(watching.length).toBeGreaterThan(0);
  for (const entry of watching) entry.run([{ target: lines }]);
  expect(body.scrollTop).toBe(520);
});

test("one reflow watch per running block, on the output it shows, let go when the command ends", async () => {
  const observers: { targets: Element[] }[] = [];
  Object.assign(dom!.window, {
    ResizeObserver: class {
      entry = { targets: [] as Element[] };
      constructor() {
        observers.push(this.entry);
      }
      observe(target: Element) {
        if (!this.entry.targets.includes(target)) this.entry.targets.push(target);
      }
      unobserve(target: Element) {
        this.entry.targets = this.entry.targets.filter((watched) => watched !== target);
      }
      disconnect() {
        this.entry.targets = [];
      }
    },
  });
  const lines = (n: number) => Array.from({ length: n }, (_, at) => `case ${at + 1}`).join("\n");
  // Elements, compared by identity (a DOM node does not print).
  const watches = (entry: { targets: Element[] }, ...elements: Element[]) =>
    entry.targets.length === elements.length && entry.targets.every((target, at) => target === elements[at]);
  // The same output, first finished, then running: sideways, moreBelow, and follow all share the
  // window's single ResizeObserver hub (zero extra native observers on live start or streaming).
  await act(async () => root!.render(<ShellBlock command="bun test" output={lines(30)} />));
  const body = container.querySelector(".cv-shell__body")!;
  const first = container.querySelector(".cv-shell__output")!;
  expect(observers.length).toBe(1);
  expect(watches(observers[0]!, body, first)).toBe(true);
  await act(async () => root!.render(<ShellBlock command="bun test" output={lines(30)} live />));
  expect(observers.length).toBe(1);
  expect(watches(observers[0]!, body, first)).toBe(true);
  // Streaming keeps that one shared observer on the box and the output it shows.
  for (let n = 31; n <= 50; n++)
    await act(async () => root!.render(<ShellBlock command="bun test" output={lines(n)} live />));
  expect(observers.length).toBe(1);
  expect(watches(observers[0]!, body, first)).toBe(true);
  // The command ends and unmounts: all watches let go of the box and the output.
  await act(async () => root!.render(<ShellBlock command="bun test" output={lines(50)} />));
  expect(observers.length).toBe(1);
  await act(async () => root!.render(null));
  expect(observers[0]!.targets.length).toBe(0);
});
