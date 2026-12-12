import { expect, test } from "bun:test";
import { EMPTY_OMNIBAR, omnibarContext, type OmnibarContext } from "../src/agent-session/acpmux/omnibar";
import {
  canonicalAddress,
  inlineCompletion,
  screenRows,
} from "../src/agent-session/acpmux/newtab/screenModel";

const ask = { harness: "claude", agent: "Claude Code" };
const agents = [
  { id: "claude", name: "Claude Code" },
  { id: "codex", name: "Codex" },
];

const richHistory: OmnibarContext["history"] = [
  { url: "https://mail.google.com/", title: "Inbox - user@example.com - Gmail", visits: 240, typed: 2, frecency: 520 },
  { url: "https://github.com/", title: "GitHub", visits: 180, typed: 20, frecency: 780 },
  { url: "https://x.com/", title: "Home / X", visits: 500, typed: 70, frecency: 980 },
  { url: "https://youtube.com/", title: "YouTube", visits: 300, typed: 25, frecency: 820 },
  { url: "https://news.ycombinator.com/", title: "Hacker News", visits: 120, typed: 34, frecency: 840 },
  { url: "https://linear.app/", title: "All issues - Linear", visits: 210, typed: 12, frecency: 720 },
  { url: "https://dash.cloudflare.com/", title: "Cloudflare Dashboard", visits: 90, typed: 6, frecency: 610 },
  { url: "https://stripe.com/", title: "Stripe", visits: 95, typed: 40, frecency: 850 },
  { url: "https://calendar.google.com/", title: "Calendar", visits: 140, typed: 15, frecency: 710 },
  { url: "https://accounts.google.com/", title: "Sign in - Google Accounts", visits: 250, typed: 0, frecency: 420 },
  { url: "https://canva.com/", title: "Canva", visits: 2, typed: 0, frecency: 90 },
  { url: "https://google.com/", title: "Google", visits: 400, typed: 5, frecency: 640 },
];

const ctx = (extra: Partial<OmnibarContext> = {}) => ({
  omnibar: { ...EMPTY_OMNIBAR, history: richHistory, ...extra },
  ask,
  agents,
});

test("short history-backed prefixes lead with the user's visited site", () => {
  // "gm" predicts Gmail even when history holds mail.google.com rather than gmail.com.
  const gm = screenRows("gm", ctx());
  expect(gm[0]).toMatchObject({ type: "history", url: "https://mail.google.com/" });
  expect(gm[1]?.type).toBe("ask");

  // "x" leads to x.com when strongly visited/typed.
  expect(screenRows("x", ctx())[0]).toMatchObject({ type: "history", url: "https://x.com/" });
  // "gh" and "gi" predict github.com (and bare "gh" beats the bare shell command).
  expect(screenRows("gh", ctx())[0]).toMatchObject({ type: "history", url: "https://github.com/" });
  expect(screenRows("gi", ctx())[0]).toMatchObject({ type: "history", url: "https://github.com/" });
  // "gh pr list" stays a shell command.
  expect(screenRows("gh pr list", ctx())[0]?.type).toBe("run");
  // "yt", "hn", "lin", "clo", "str", "cal" all resolve to the user's visited destinations.
  expect(screenRows("yt", ctx())[0]).toMatchObject({ type: "history", url: "https://youtube.com/" });
  expect(screenRows("hn", ctx())[0]).toMatchObject({ type: "history", url: "https://news.ycombinator.com/" });
  expect(screenRows("lin", ctx())[0]).toMatchObject({ type: "history", url: "https://linear.app/" });
  expect(screenRows("clo", ctx())[0]).toMatchObject({ type: "history", url: "https://dash.cloudflare.com/" });
  expect(screenRows("str", ctx())[0]).toMatchObject({ type: "history", url: "https://stripe.com/" });
  expect(screenRows("cal", ctx())[0]).toMatchObject({ type: "history", url: "https://calendar.google.com/" });
});

test("short prefixes are conditioned on personal history and never hijack unvisited sites", () => {
  expect(screenRows("gm", { omnibar: EMPTY_OMNIBAR, ask })[0]?.type).toBe("ask");
  expect(screenRows("lin", { omnibar: EMPTY_OMNIBAR, ask })[0]?.type).toBe("ask");
  // Auth/OAuth hosts never become primary navigation targets.
  expect(screenRows("acc", ctx())[0]?.type).toBe("ask");
});

test("a trailing space immediately hands Return back to Ask while keeping history visible", () => {
  expect(screenRows("gm", ctx())[0]?.type).toBe("history");
  const spaced = screenRows("gm ", ctx());
  expect(spaced[0]?.type).toBe("ask");
  expect(spaced.some((row) => row.type === "history" && canonicalAddress(row.url) === "mail.google.com")).toBe(true);
});

test("common short prompt words and math checks stay Ask", () => {
  for (const prompt of ["go", "hi", "ok", "no", "yo", "can", "fix", "merge", "continue", "1+1", "eta?", "b", "c"]) {
    expect(screenRows(prompt, ctx())[0]?.type).toBe("ask");
  }
});

test("open browser tab matching a predicted site promotes Switch to tab and supports inline completion", () => {
  const rows = screenRows(
    "lin",
    ctx({
      tabs: [{ id: "tab-lin", kind: "browser", title: "All issues - Linear", detail: "linear.app", workspace: "work" }],
    }),
  );
  expect(rows[0]).toMatchObject({ type: "tab", id: "tab-lin" });
  expect(inlineCompletion("lin", rows)).toBe("linear.app");
});

test("prose prompts drop noisy history/tab/action rows and long prompts collapse to Ask alone", () => {
  const noisy = ctx({
    tabs: [{ id: "t1", kind: "browser", title: "GitHub PRs", detail: "github.com/org/repo" }],
    actions: [{ id: "a1", title: "Open GitHub", keywords: ["github"] }],
  });
  const prose = screenRows("can you check why github failed?", noisy);
  expect(prose.map((row) => row.type)).toEqual(["ask", "search"]);

  const longPrompt = screenRows(
    "can you check why the build failed on feat-cmux-next and propose a clean fix",
    noisy,
  );
  expect(longPrompt.map((row) => row.type)).toEqual(["ask"]);

  // Explicit long URLs still navigate.
  const longUrl = screenRows("https://github.com/manaflow-ai/cmux/pull/77240", noisy);
  expect(longUrl[0]).toMatchObject({ type: "open", url: "https://github.com/manaflow-ai/cmux/pull/77240" });
});

test("omnibarContext preserves frecency metadata and bookmarks up to the expanded history cap", () => {
  const parsed = omnibarContext({
    history: [{ url: "https://linear.app/", title: "Linear", visits: 42, typed: 7, frecency: 612 }],
    bookmarks: [{ url: "https://notion.so/", title: "Notion" }],
  });
  expect(parsed?.history[0]).toMatchObject({ visits: 42, typed: 7, frecency: 612 });
  expect(parsed?.bookmarks?.[0]).toMatchObject({ url: "https://notion.so/", bookmarked: true });
  const rows = screenRows("no", { omnibar: parsed!, ask });
  expect(rows[0]?.type).toBe("ask"); // "no" is a common 2-char word
  const not = screenRows("noti", { omnibar: parsed!, ask });
  expect(not[0]).toMatchObject({ type: "history", url: "https://notion.so/" });
});

test("review regressions: exact workspace, multi-word titles, long launch paths, palette verbs, and unvisited bookmarks", () => {
  // Exact workspace name keeps precedence over short-prefix history prediction.
  const wsMatch = screenRows("lin", ctx({ workspaces: [{ id: "ws-lin", name: "lin" }] }));
  expect(wsMatch[0]).toMatchObject({ type: "workspace", id: "ws-lin" });

  // Multi-word title segments ("Home / X", "All issues - Linear") do not become fake brands.
  expect(screenRows("ho", ctx())[0]?.type).toBe("ask");
  expect(screenRows("al", ctx())[0]?.type).toBe("ask");

  // Long agent launch paths keep launch rows even past 32 chars.
  const longLaunch = screenRows("codex in /Users/lawrence/fun/cmux", {
    ...ctx(),
    folders: ["/Users/lawrence/fun/cmux"],
    home: "/Users/lawrence",
  });
  expect(longLaunch[0]).toMatchObject({ type: "launch", harness: "codex" });

  // Palette action verbs like "open browser profile" stay offered in prose mode.
  const paletteCmd = screenRows(
    "open browser profile",
    ctx({ actions: [{ id: "browserProfile.open", title: "Open Browser Profile", keywords: ["profile"] }] }),
  );
  expect(paletteCmd.some((row) => row.type === "action" && row.id === "browserProfile.open")).toBe(true);

  // Unvisited bookmarks do not hijack arbitrary 2-char prefixes.
  const bmOnly = omnibarContext({ bookmarks: [{ url: "https://figma.com/", title: "Figma" }] })!;
  expect(screenRows("fi", { omnibar: bmOnly, ask })[0]?.type).toBe("ask");
  expect(screenRows("fig", { omnibar: bmOnly, ask })[0]).toMatchObject({ type: "history", url: "https://figma.com/" });
});
