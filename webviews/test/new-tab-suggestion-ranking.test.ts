// The New Tab field's suggestion order, one row per input class (user 2026-12-04: "i feel like
// suggestion ordering could be better here?"). He typed `~/.local/bin/yab help me get rid of all but
// the first space`; the top row opened `file:///Users/lawrence/.local/bin/yab%20help%20me%20get…`,
// the whole sentence URL-encoded into a path that does not exist, above Ask Codex. A sentence after
// an address is a prompt: Ask leads, and the address alone is a row right under it.
//
// | Input class                          | Example                                   | Order (top first)               |
// | ------------------------------------ | ----------------------------------------- | ------------------------------- |
// | path, then a sentence                | ~/.local/bin/yab help me get rid of …     | Ask, Open ~/.local/bin/yab      |
// | path alone                           | ~/.local/bin/yab                          | Open file, Ask                  |
// | path with a spaced name              | ~/Library/Application Support             | Open file, Ask                  |
// | path to a spaced file name           | ~/Desktop/CleanShot … PM.mp4              | Open file, Ask                  |
// | path run with a flag                 | ~/.local/bin/yab --help                   | Run, Ask, Open ~/.local/bin/yab |
// | path run into a pipe                 | ~/bin/report | head                       | Run, Ask, Open ~/bin/report     |
// | URL alone                            | https://github.com/manaflow-ai/cmux       | Open URL, Ask                   |
// | URL, then a sentence                 | https://github.com/manaflow-ai/cmux fix … | Ask, Open URL, …, web search    |
// | URL, then a question                 | https://github.com/…/pull/1 why is it red?| Ask, Open URL, …, web search    |
// | URL with spaces in its query         | https://example.com/search?q=what is this | Open URL (spaces encoded), Ask  |
// | bare domain                          | github.com                                | Open https://github.com, Ask    |
// | bare domain, then a sentence         | github.com is down                        | Ask, Open https://github.com    |
// | shell command                        | git status                                | Run, Ask                        |
// | cd into a folder                     | cd ~/fun                                  | Run, Ask                        |
// | slash command                        | /model opus                               | Ask                             |
// | slash command to resume              | /resume <id>                              | Resume                          |
// | @mention                             | @computer-use fix the build               | Ask                             |
// | question (search)                    | why does the upload test flake?           | Ask, …, web search last         |
// | plain prompt                         | fix the flaky upload test                 | Ask, …, web search last         |
// | another agent in a folder            | codex ~/fun/cmux                          | Start Codex in ~/fun/cmux, Ask  |
import { expect, test } from "bun:test";
import { EMPTY_OMNIBAR, type OmnibarContext } from "../src/agent-session/acpmux/omnibar";
import { leadingAddress, proseAfterAddress } from "../src/agent-session/acpmux/newTabIntent";
import { defaultSelection, screenRows, type ScreenRow } from "../src/agent-session/acpmux/newtab/screenModel";

const HOME = "/Users/me";
const ask = { harness: "codex", agent: "Codex", model: "GPT-6.2 Sol" };
const AGENTS = [
  { id: "claude", name: "Claude Code" },
  { id: "codex", name: "Codex" },
];
const context = (omnibar: Partial<OmnibarContext> = {}) => ({
  omnibar: { ...EMPTY_OMNIBAR, ...omnibar },
  home: HOME,
  ask,
  agents: AGENTS,
  folders: ["/Users/me/fun/cmux", "/Users/me/fun"],
  defaultAgent: "codex",
});

/// A row as one short string: its type and what it opens, runs or asks.
function label(row: ScreenRow): string {
  switch (row.type) {
    case "open":
      return `open ${row.url}`;
    case "run":
      return `run ${row.command}`;
    case "launch":
      return `launch ${row.harness} ${row.folder}`;
    case "resume":
      return `resume ${row.ref}`;
    default:
      return row.type;
  }
}

const RESUME_ID = "3224ed6e-c1e0-4741-bc35-60295c2878fb";

/// Input class → the rows that must lead, in order; `last` must be the final row when given.
const TABLE: { name: string; input: string; lead: string[]; last?: string }[] = [
  {
    name: "path, then a sentence",
    input: "~/.local/bin/yab help me get rid of all but the first space",
    lead: ["ask", "open file:///Users/me/.local/bin/yab"],
  },
  { name: "path alone", input: "~/.local/bin/yab", lead: ["open file:///Users/me/.local/bin/yab", "ask"] },
  {
    name: "path with a spaced name",
    input: "~/Library/Application Support",
    lead: ["open file:///Users/me/Library/Application%20Support", "ask"],
  },
  {
    name: "path to a spaced file name",
    input: "~/Desktop/CleanShot 2026-12-04 at 10.03.01 PM.mp4",
    lead: ["open file:///Users/me/Desktop/CleanShot%202026-12-04%20at%2010.03.01%20PM.mp4", "ask"],
  },
  {
    name: "path run with a flag",
    input: "~/.local/bin/yab --help",
    lead: ["run ~/.local/bin/yab --help", "ask", "open file:///Users/me/.local/bin/yab"],
  },
  {
    name: "path run into a pipe",
    input: "~/bin/report | head",
    lead: ["run ~/bin/report | head", "ask", "open file:///Users/me/bin/report"],
  },
  {
    name: "URL alone",
    input: "https://github.com/manaflow-ai/cmux",
    lead: ["open https://github.com/manaflow-ai/cmux", "ask"],
  },
  {
    name: "URL, then a sentence",
    input: "https://github.com/manaflow-ai/cmux fix the failing check",
    lead: ["ask", "open https://github.com/manaflow-ai/cmux"],
    last: "search",
  },
  {
    name: "URL, then a question",
    input: "https://github.com/manaflow-ai/cmux/pull/1 why is it red?",
    lead: ["ask", "open https://github.com/manaflow-ai/cmux/pull/1"],
    last: "search",
  },
  {
    name: "URL with spaces in its query",
    input: "https://example.com/search?q=what is this",
    lead: ["open https://example.com/search?q=what%20is%20this", "ask"],
  },
  { name: "bare domain", input: "github.com", lead: ["open https://github.com", "ask"] },
  {
    name: "bare domain, then a sentence",
    input: "github.com is down",
    lead: ["ask", "open https://github.com"],
    last: "search",
  },
  { name: "shell command", input: "git status", lead: ["run git status", "ask"] },
  { name: "cd into a folder", input: "cd ~/fun", lead: ["run cd ~/fun", "ask"] },
  { name: "slash command", input: "/model opus", lead: ["ask"] },
  { name: "slash command to resume", input: `/resume ${RESUME_ID}`, lead: [`resume ${RESUME_ID}`] },
  { name: "@mention", input: "@computer-use fix the build", lead: ["ask"] },
  { name: "question", input: "why does the upload test flake?", lead: ["ask"], last: "search" },
  { name: "plain prompt", input: "fix the flaky upload test", lead: ["ask"], last: "search" },
  { name: "another agent in a folder", input: "codex ~/fun/cmux", lead: ["launch codex /Users/me/fun/cmux"] },
];

for (const row of TABLE) {
  test(`ranking: ${row.name} (${JSON.stringify(row.input)})`, () => {
    const rows = screenRows(row.input, context());
    const labels = rows.map(label);
    expect(labels.slice(0, row.lead.length)).toEqual(row.lead);
    if (row.last) expect(labels.at(-1)).toBe(row.last);
    // Return takes the top row; nothing ever opens a sentence URL-encoded into an address.
    expect(defaultSelection(rows)).toBe(0);
    if (proseAfterAddress(row.input.trim())) {
      expect(rows.some((shown) => shown.type === "open" && shown.url.includes("%20"))).toBe(false);
    }
  });
}

test("the screenshot's text never becomes one long file URL, and asks no web search", () => {
  const text = "~/.local/bin/yab help me get rid of all but the first space";
  const rows = screenRows(text, context());
  expect(rows.some((row) => row.type === "open" && row.url.includes("%20"))).toBe(false);
  // A sentence about a local file is nothing to search the web for.
  expect(rows.some((row) => row.type === "search")).toBe(false);
  expect(rows.find((row) => row.type === "open")).toEqual({
    type: "open",
    url: "file:///Users/me/.local/bin/yab",
    text: "~/.local/bin/yab",
  });
});

test("the order holds in the chat and minimal orders too", () => {
  const text = "~/.local/bin/yab help me get rid of all but the first space";
  for (const order of ["chat", "minimal"] as const) {
    const labels = screenRows(text, { ...context(), order }).map(label);
    expect(labels.slice(0, 2)).toEqual(["ask", "open file:///Users/me/.local/bin/yab"]);
  }
});

test("with no agent to ask, the address a sentence starts with still comes first of the opens", () => {
  const { ask: _ask, ...noAgent } = context();
  const labels = screenRows("github.com is down", noAgent).map(label);
  expect(labels[0]).toBe("search");
  expect(labels[1]).toBe("open https://github.com");
});

test("proseAfterAddress reads names as names and sentences as sentences", () => {
  for (const name of [
    "/Users/me/My Notes.txt",
    "~/Library/Application Support",
    "~/Library/Application Support/cmux",
    "file:///tmp/My Notes.txt",
    "https://example.com/a path",
    "https://example.com/search?q=what is this",
    "~/Desktop/Screenshot 2026-12-04 at 22.03.01.png",
  ]) {
    expect(proseAfterAddress(name)).toBe(false);
  }
  for (const sentence of [
    "~/.local/bin/yab help me get rid of all but the first space",
    "~/.local/bin/yab --help",
    "~/bin/report > out.txt",
    "/tmp/build.log what went wrong",
    "https://github.com/manaflow-ai/cmux fix the failing check",
    "file:///tmp/notes.txt summarize it",
  ]) {
    expect(proseAfterAddress(sentence)).toBe(true);
  }
});

test("leadingAddress offers only a real address, never a slash command or a word", () => {
  expect(leadingAddress("~/.local/bin/yab help me", { home: HOME })).toEqual({
    url: "file:///Users/me/.local/bin/yab",
    text: "~/.local/bin/yab",
  });
  expect(leadingAddress("/model opus", { home: HOME })).toBeUndefined();
  expect(leadingAddress("/resume abc", { home: HOME })).toBeUndefined();
  expect(leadingAddress("node.js is slow", { home: HOME })).toBeUndefined();
  expect(leadingAddress("open github.com", { home: HOME })).toBeUndefined();
  expect(leadingAddress("~/.local/bin/yab", { home: HOME })).toBeUndefined();
  expect(leadingAddress("localhost:3000 is broken", { home: HOME })).toEqual({
    url: "http://localhost:3000",
    text: "localhost:3000",
  });
});

test("lists folded once per host list still follow a new list from the host", () => {
  const first = context({ tabs: [{ id: "a", kind: "terminal", title: "release build" }] });
  expect(screenRows("release", first).some((row) => row.type === "tab" && row.id === "a")).toBe(true);
  // The host sends new lists (new arrays): the next key reads them, not the folded copy of the old.
  const next = context({ tabs: [{ id: "b", kind: "terminal", title: "release notes" }] });
  const rows = screenRows("release", next);
  expect(rows.some((row) => row.type === "tab" && row.id === "b")).toBe(true);
  expect(rows.some((row) => row.type === "tab" && row.id === "a")).toBe(false);
});

/// Per keystroke, the whole suggestion pass (classify, rank, share) well past the hosts' caps
/// (bench/new-tab-omnibar-keystroke.bench.ts has 40 of each): 300 open tabs, 40 workspaces, 3,000
/// visited pages and 2,000 palette actions. Budget: 8 ms at p95 on a loaded CI runner. Before the
/// lists were folded once per list it took 12.6 ms at p95 here (every key re-parsed every page's URL).
test("suggestions for each keystroke of the screenshot's text stay under 8 ms at p95", () => {
  const omnibar: Partial<OmnibarContext> = {
    tabs: Array.from({ length: 300 }, (_, index) => ({
      id: `tab-${index}`,
      kind: index % 3 === 0 ? ("terminal" as const) : ("browser" as const),
      title: `Release build ${index} local bin`,
      detail: `~/src/project-${index}`,
    })),
    workspaces: Array.from({ length: 40 }, (_, index) => ({ id: `ws-${index}`, name: `workspace ${index}` })),
    history: Array.from({ length: 3000 }, (_, index) => ({
      url: `https://example${index}.com/help/page-${index}`,
      title: `Help page ${index} for the first space`,
    })),
    actions: Array.from({ length: 2000 }, (_, index) => ({
      id: `action-${index}`,
      title: `Action ${index} get rid`,
      keywords: [`keyword${index}`, "space"],
    })),
  };
  const text = "~/.local/bin/yab help me get rid of all but the first space";
  const ctx = context(omnibar);
  for (let i = 1; i <= text.length; i += 1) screenRows(text.slice(0, i), ctx); // warm the JIT and caches
  const times: number[] = [];
  for (let round = 0; round < 5; round += 1) {
    for (let i = 1; i <= text.length; i += 1) {
      const start = performance.now();
      screenRows(text.slice(0, i), ctx);
      times.push(performance.now() - start);
    }
  }
  times.sort((a, b) => a - b);
  const p95 = times[Math.floor(times.length * 0.95)]!;
  console.log(`new-tab suggestions p95 ${p95.toFixed(3)} ms, p50 ${times[times.length >> 1]!.toFixed(3)} ms over ${times.length} keys`);
  expect(p95).toBeLessThan(8);
});
