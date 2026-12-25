import { expect, test } from "bun:test";
import { EMPTY_OMNIBAR, foldedScore, omnibarContext, type OmnibarAction, type OmnibarContext } from "../omnibar";
import { actionRows, screenRows } from "./screenModel";

// The New Tab dropdown lists the Commands palette's actions (Lawrence 2026-10-29): the host sends
// every one (`omnibar.actions`), and the rows show those the typed text names.
const many = Array.from({ length: 300 }, (_, index) => ({
  id: `action.${index}`,
  title: `Action number ${index}`,
  keywords: [],
}));

const omnibar: OmnibarContext = omnibarContext({
  ...EMPTY_OMNIBAR,
  actions: [
    {
      id: "newWindow",
      title: "New Window",
      detail: "Windows",
      keywords: ["window"],
      keycaps: ["⇧", "⌘", "N"],
      symbol: "macwindow",
    },
    { id: "toggleSidebar", title: "Toggle Sidebar", detail: "View", keywords: [] },
    { id: "", title: "No id" },
    ...many,
  ],
})!;

test("the host's whole palette list is kept, past the 40-entry cap of the other sources", () => {
  expect(omnibar.actions?.length).toBe(302);
  expect(omnibar.actions?.[0]).toEqual({
    id: "newWindow",
    title: "New Window",
    detail: "Windows",
    keywords: ["window"],
    keycaps: ["⇧", "⌘", "N"],
    symbol: "macwindow",
  });
});

test("an action the text names is a row, best match first", () => {
  expect(actionRows("side", omnibar)).toEqual([
    { type: "action", id: "toggleSidebar", title: "Toggle Sidebar", detail: "View" },
  ]);
  expect(actionRows("new win", omnibar)[0]).toMatchObject({
    type: "action",
    id: "newWindow",
    keycaps: ["⇧", "⌘", "N"],
    symbol: "macwindow",
  });
  // The last of 300 is still found: no cap before the match.
  expect(actionRows("number 299", omnibar)).toEqual([{ type: "action", id: "action.299", title: "Action number 299" }]);
  // Two letters match only a word start.
  expect(actionRows("de", omnibar)).toEqual([]);
});

test("the dropdown shows the action rows under the matches", () => {
  const rows = screenRows("toggle sid", { omnibar, ask: { harness: "claude", agent: "Claude" } });
  expect(rows.map((row) => row.type)).toEqual(["ask", "action", "search"]);
});

// The palette's pick history (`omnibar.uses`, its FrecencyStore by usage key) orders matches of one
// kind, as the palette does (cmuxterm-hq lenses slack-firefox-frecency.md): the best text match still
// wins, and among equal matches what the person picks often and lately comes first.
test("pick history orders actions of one match tier, never above a better match", () => {
  const bar = omnibarContext({
    ...EMPTY_OMNIBAR,
    actions: [
      { id: "newWindow", title: "New Window", keywords: [] },
      { id: "newTab", title: "New Tab", keywords: [] },
      { id: "renameTab", title: "Rename New", keywords: [] },
    ],
    uses: { "action:newTab": 4, "action:renameTab": 9, bogus: "x", "action:gone": -1 },
  })!;
  expect(bar.uses).toEqual({ "action:renameTab": 9, "action:newTab": 4 });
  expect(actionRows("new", bar).map((row) => (row as { id: string }).id)).toEqual(["newTab", "newWindow", "renameTab"]);
});

test("pick history orders open tabs and workspaces inside their kind", () => {
  const context = (uses?: Record<string, number>) => ({
    omnibar: omnibarContext({
      ...EMPTY_OMNIBAR,
      tabs: [
        { id: "a", kind: "terminal", title: "api server" },
        { id: "b", kind: "terminal", title: "api client" },
      ],
      workspaces: [
        { id: "w1", name: "api one" },
        { id: "w2", name: "api two" },
      ],
      ...(uses ? { uses } : {}),
    })!,
  });
  const ids = (uses?: Record<string, number>) =>
    screenRows("api", context(uses))
      .filter((row) => row.type === "tab" || row.type === "workspace")
      .map((row) => (row as { id: string }).id);
  expect(ids()).toEqual(["a", "b", "w1", "w2"]);
  expect(ids({ "tab:b": 3, "workspace:w2": 1 })).toEqual(["b", "a", "w2", "w1"]);
});

test("creation commands need a matching search and do not duplicate native actions", () => {
  const context = {
    omnibar: {
      ...EMPTY_OMNIBAR,
      actions: [
        { id: "newSurface", title: "New Terminal Tab", keywords: [] },
        { id: "openBrowser", title: "New Browser Tab", keywords: [] },
        { id: "palette.newAgentChat", title: "New Chat", keywords: [] },
      ],
    },
    create: ["terminal", "browser", "chat"] as const,
  };
  for (const query of ["", "   ", "unrelated question", "!echo hi"])
    expect(screenRows(query, context).filter((row) => row.type === "create")).toEqual([]);
  expect(screenRows("new terminal tab", context).some((row) => row.type === "create" && row.kind === "terminal")).toBe(
    true,
  );
  for (const kind of context.create) {
    const rows = screenRows(kind, context);
    expect(rows.filter((row) => row.type === "create")).toEqual([
      {
        type: "create",
        kind,
        title: context.omnibar.actions[context.create.indexOf(kind)]!.title,
      },
    ]);
    expect(rows.some((row) => row.type === "action")).toBe(false);
  }
  expect(screenRows("terminal", { ...context, create: ["chat"] }).some((row) => row.type === "create")).toBe(false);
});

test("New terminal tab is searchable before the native action catalog arrives", () => {
  expect(
    screenRows("new terminal tab", { omnibar: EMPTY_OMNIBAR, create: ["terminal"] }).some(
      (row) => row.type === "create" && row.kind === "terminal",
    ),
  ).toBe(true);
});

test("indexed actionRows matches naive full-scan ranking across 1-char, 2-char, 3+-char, padded, and high-limit queries", () => {
  const words = ["alpha", "beta", "gamma", "delta", "toggle", "sidebar", "window", "search", "terminal", "release"];
  const actions: OmnibarAction[] = Array.from({ length: 120 }, (_, i) => ({
    id: `cmd.${i}`,
    title: `${words[i % words.length]}-${words[(i + 3) % words.length]} ${i}`,
    detail: i % 2 === 0 ? "View" : undefined,
    keywords: [
      `${words[(i + 5) % words.length]}_kw`,
      i % 7 === 0 ? "foo/bar:baz" : `extra${i}`,
      ...(i === 99 ? ["café résumé"] : []),
    ],
  }));
  const uses: Record<string, number> = {
    "action:cmd.10": 8,
    "action:cmd.40": 12,
    "action:cmd.70": 8,
    "action:cmd.99": 5,
  };
  const bar = { ...EMPTY_OMNIBAR, actions, uses };
  const barNoUses = { ...EMPTY_OMNIBAR, actions };

  const reference = (query: string, useMap: Record<string, number> | undefined, limit: number) => {
    if (!query || limit <= 0) return [];
    const needle = query.trim().toLowerCase();
    if (!needle) return [];
    const minScore = query.length >= 3 ? 1 : 2;
    return actions
      .map((action, index) => {
        let score = 0;
        for (const text of [action.title, ...action.keywords]) {
          score = Math.max(score, foldedScore(needle, text.toLowerCase()));
        }
        return { action, index, score, used: useMap?.[`action:${action.id}`] ?? 0 };
      })
      .filter((entry) => entry.score >= minScore)
      .sort((a, b) => b.score - a.score || b.used - a.used || a.index - b.index)
      .slice(0, limit)
      .map(({ action }) => ({
        type: "action" as const,
        id: action.id,
        title: action.title,
        ...(action.detail ? { detail: action.detail } : {}),
      }));
  };

  const queries = [
    "",
    "   ",
    "a",
    "b",
    "z",
    "al",
    "be",
    "kw",
    "ba",
    "zz",
    " a ",
    " l ",
    "alp",
    "bar",
    "baz",
    "lph",
    "ide",
    "extra11",
    "alpha-delta",
    "toggle-sidebar 4",
    "café",
    "résumé",
    "no-such-match",
  ];
  for (const limit of [0, 1, 3, 6, 20]) {
    for (const query of queries) {
      expect(actionRows(query, bar, limit)).toEqual(reference(query, uses, limit));
      expect(actionRows(query, barNoUses, limit)).toEqual(reference(query, undefined, limit));
    }
  }
});

test("cached tab and history indices preserve deduplication, title cleaning, and exact workspace/tab matching", () => {
  const bar = omnibarContext({
    ...EMPTY_OMNIBAR,
    tabs: [
      {
        id: "tb1",
        kind: "browser",
        title: "Reddit - Dive into anything",
        detail: "https://www.reddit.com/?utm_source=test",
        workspace: "social",
      },
      { id: "tt1", kind: "terminal", title: "~", detail: "~/code/cmux", workspace: "work" },
    ],
    workspaces: [{ id: "ws1", name: "Work", detail: "~/code" }],
    history: [
      { url: "https://www.reddit.com/?utm_source=other", title: "Reddit - Front page" },
      { url: "https://github.com/manaflow-ai/cmux", title: "manaflow-ai/cmux - GitHub" },
    ],
  })!;
  // Repeated keystrokes hit cached tab/history maps and collapse the open tab over matching history.
  const first = screenRows("reddit", { omnibar: bar, ask: { harness: "claude", agent: "Claude" } });
  const second = screenRows("reddit", { omnibar: bar, ask: { harness: "claude", agent: "Claude" } });
  expect(first).toEqual(second);
  expect(first[0]).toMatchObject({ type: "tab", id: "tb1", title: "Reddit", url: "reddit.com" });
  expect(first.some((row) => row.type === "history" && row.url.includes("reddit.com"))).toBe(false);

  // Exact workspace match leads over Ask.
  const wsRows = screenRows("work", { omnibar: bar, ask: { harness: "claude", agent: "Claude" } });
  expect(wsRows[0]).toMatchObject({ type: "workspace", id: "ws1", title: "Work" });
});
