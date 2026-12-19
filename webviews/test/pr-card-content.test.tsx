// l10n-allow-file: test fixture titles, logins and branch names, not shipped UI.
// Leo 2026-10-20 asked for one pull request card for every pull request cmux mentions, as good as
// Claude's: the title, state and checks, the author and when GitHub last saw it change, a compact
// diff summary, and secondary branch, review and label context. And it must read cmux's own cache: Leo's
// card showed "GitHub rate limit · resets 9:11 PM" because every hover called GitHub.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/", pretendToBeVisual: true });
const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "localStorage",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
beforeAll(() => {
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle,
    localStorage: dom.window.localStorage,
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0) as unknown as number,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
});
afterAll(async () => {
  await settleReact();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

// Not `URL`: a const of that name shadows the global constructor for the whole file.
const PR_URL = "https://github.com/manaflow-ai/cmux/pull/22777";
const KNOWN = { repo: "manaflow-ai/cmux", number: 22777 };
const FILES = [
  { path: "webviews/src/agent-session/acpmux/chips/PullRequestCard.tsx", additions: 200, deletions: 40 },
  { path: "webviews/test/pr-card-content.test.tsx", additions: 150, deletions: 0 },
  { path: "webviews/src/agent-session/acpmux/mockFixture.ts", additions: 12, deletions: 3 },
  { path: "docs/ci/risk-tiers.md", additions: 9, deletions: 2 },
  { path: "bun.lock", additions: 1_000, deletions: 20 },
];

function pullRequest(extra: Record<string, unknown> = {}) {
  return {
    url: PR_URL,
    number: 22777,
    title: "One pull request card for every pull request cmux mentions",
    state: "open",
    review: "changes_requested",
    mergeable: "conflicting",
    author: "teamleaderleo",
    updatedAt: new Date(Date.now() - 3 * 60_000).toISOString(),
    baseRef: "feat-cmux-next",
    headRef: "cmux/pr-cards",
    labels: ["risk:normal", "agent"],
    additions: 1_371,
    deletions: 65,
    changedFiles: FILES.length,
    files: FILES,
    checks: { state: "failing", passed: 89, total: 100 },
    checkList: [{ name: "cmux-next generated files", state: "failed" }],
    ...extra,
  };
}

let teardown: (() => Promise<void>) | undefined;
/** Unmounts the card a test drew, so the test can draw another. */
async function unmount() {
  await teardown?.();
  teardown = undefined;
}
afterEach(unmount);

/** Renders the card body against a host that answers `pr.inspect` with `answer`. */
async function card(answer: Record<string, unknown>, url = PR_URL, known = KNOWN) {
  const { act } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { setPaneLanguage } = await import("../src/agent-session/acpmux/i18n");
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
  // The card words every age in the pane's language, so the pane's language is pinned here
  // rather than left to the runner's (a test must not read the machine).
  setPaneLanguage("en");
  const { resetPullRequestStore } = await import("../src/agent-session/acpmux/chips/pullRequestStore");
  const { PullRequestCardBody } = await import("../src/agent-session/acpmux/chips/PullRequestCard");
  const calls: string[] = [];
  resetPullRequestStore();
  setChipHost(async (method) => {
    calls.push(method);
    return method === "pr.inspect" ? answer : undefined;
  });
  const element = dom.window.document.getElementById("root")!;
  const root = createRoot(element);
  await act(async () =>
    root.render(
      <UiProvider container={element}>
        <PullRequestCardBody url={url} known={known} open />
      </UiProvider>,
    ),
  );
  await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  teardown = async () => {
    await act(async () => root.unmount());
    setChipHost(undefined);
  };
  return { element, body: element.querySelector<HTMLElement>(".acpmux-pr-card__body")!, calls, act };
}

test("the card prioritizes the title, state glyph and byline, checks, diff, and provenance", async () => {
  const { body } = await card({ pullRequest: pullRequest(), fetchedAt: Date.now() / 1000 - 5 });
  const text = body.textContent ?? "";
  expect(body.querySelector(".acpmux-pr-card__state")).toBeNull();
  expect(body.querySelector(".acpmux-pr-card__glyph svg")?.getAttribute("aria-label")).toBe("Open");
  expect(body.querySelector(".acpmux-pr-card__glyph")?.getAttribute("data-state")).toBe("open");
  expect(body.querySelector(".acpmux-pr-card__conflicts")?.textContent).toBe("Has conflicts");
  expect(text).toContain("manaflow-ai/cmux#22777");
  expect(text).toContain("One pull request card for every pull request cmux mentions");
  expect(text).toContain("teamleaderleo");
  expect(text).toContain("updated 3 minutes ago");
  expect(body.querySelector(".acpmux-pr-card__monogram")?.textContent).toBe("T");
  expect(body.querySelector(".acpmux-pr-card__branch")?.textContent).toBe("cmux/pr-cards");
  expect(body.querySelector(".acpmux-pr-card__branches")?.hasAttribute("title")).toBe(false);
  expect(body.querySelector(".acpmux-pr-card__branches")?.tagName).toBe("BUTTON");
  expect(body.querySelector(".acpmux-pr-card__facts .acpmux-pr-card__copyBtn")).toBeNull();
  expect(body.querySelector(".acpmux-pr-card__checks .acpmux-pr-card__sr")?.textContent).toBe(
    "89 of 100 checks passed, 1 failing",
  );
  expect(text).toContain("Changes requested");
  expect([...body.querySelectorAll(".acpmux-pr-card__label")].map((part) => part.textContent)).toEqual([
    "risk:normal",
    "agent",
  ]);
  expect(text).toContain("5 files");
  expect(text).toContain("+1,371");
  expect(text).toContain("−65");
});

// Leo 2026-10-20: "ones with links ... the hovers need to be styled". The card's owner/repo#N is
// the pull request's link, blue like every link in the pane (.cv-link), not grey text: a click on
// it takes the host's link-click path, as the bar's and the chip's own anchors do.
test("clicking the branch row copies the head branch, and only the latest click sets the feedback", async () => {
  // Each write settles when the test says so, so an older click can settle after a newer one.
  const writes: { text: string; settle: (ok: boolean) => void }[] = [];
  Object.defineProperty(dom.window.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText: (text: string) =>
        new Promise<void>((resolve, reject) =>
          writes.push({ text, settle: (ok) => (ok ? resolve() : reject(new Error("refused"))) }),
        ),
    },
  });
  try {
    const { body, act } = await card({ pullRequest: pullRequest(), fetchedAt: Date.now() / 1000 - 5 });
    const row = body.querySelector<HTMLButtonElement>(".acpmux-pr-card__branches")!;
    const status = () => row.querySelector('[role="status"]')?.textContent;
    expect(row.getAttribute("aria-label")).toBe("Copy: cmux/pr-cards");

    await act(async () => row.click());
    await act(async () => row.click());
    expect(writes.map((write) => write.text)).toEqual(["cmux/pr-cards", "cmux/pr-cards"]);

    await act(async () => writes[1]!.settle(true));
    expect(row.hasAttribute("data-copied")).toBe(true);
    expect(status()).toBe("Copied");
    expect(row.getAttribute("aria-label")).toBe("Copy: cmux/pr-cards");

    // The first click's write fails late: the newer success stays.
    await act(async () => writes[0]!.settle(false));
    expect(row.hasAttribute("data-copied")).toBe(true);
    expect(status()).toBe("Copied");
  } finally {
    delete (dom.window.navigator as unknown as Record<string, unknown>).clipboard;
  }
});

test("the card's owner/repo#N is a styled link to the pull request", async () => {
  const { body } = await card({ pullRequest: pullRequest(), fetchedAt: Date.now() / 1000 - 5 });
  const ref = body.querySelector<HTMLAnchorElement>("a.acpmux-pr-card__ref");
  expect(ref).not.toBeNull();
  expect(ref!.getAttribute("href")).toBe(PR_URL);
  expect(ref!.textContent).toBe("manaflow-ai/cmux#22777");
  // The card is what replaces system tooltips, so its link grows none.
  expect(ref!.hasAttribute("title")).toBe(false);
  const { readFileSync } = await import("node:fs");
  const { join } = await import("node:path");
  const styles = readFileSync(join(import.meta.dir, "../src/agent-session/acpmux/chips/linkCard.css"), "utf8");
  const rule = styles.match(/\.acpmux-pr-card__ref\{([^}]*)\}/)?.[1] ?? "";
  expect(rule).toContain("color:var(--agent-link)");
  expect(rule).toContain("text-decoration:underline");
  expect(rule).toContain("tabular-nums");
});

test("a card whose address is not a pull request link keeps owner/repo#N as text", async () => {
  const { act } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { PullRequestCardBody } = await import("../src/agent-session/acpmux/chips/PullRequestCard");
  const element = dom.window.document.getElementById("root")!;
  const root = createRoot(element);
  await act(async () =>
    root.render(
      <UiProvider container={element}>
        <PullRequestCardBody url="https://example.test/not-a-pull" known={KNOWN} open={false} />
      </UiProvider>,
    ),
  );
  const ref = element.querySelector(".acpmux-pr-card__ref");
  expect(ref?.tagName).toBe("SPAN");
  expect(element.querySelector("a")).toBeNull();
  await act(async () => root.unmount());
});

test("the diff breakdown stays inline without a nested card", async () => {
  const { body } = await card({ pullRequest: pullRequest(), fetchedAt: Date.now() / 1000 - 5 });
  expect(body.querySelector(".acpmux-pr-card__kinds")).toBeNull();
  expect(body.querySelector(".acpmux-pr-card__lines")?.tagName).toBe("SPAN");
  expect(body.querySelector(".acpmux-pr-card__breakdown")?.textContent).toContain(
    "Code240Tests150Mocks15Docs11Generated1,020",
  );
  // One bar split by kind (Leo 2026-11-07), each part as wide as its kind's changed lines.
  const parts = [...body.querySelectorAll<HTMLElement>(".acpmux-pr-card__barPart")];
  expect(parts.map((part) => part.dataset.kind)).toEqual(["code", "tests", "mocks", "docs", "generated"]);
  expect(Number(parts[4]!.style.flexGrow)).toBeGreaterThan(Number(parts[0]!.style.flexGrow));
});

test("one file counts as singular and code-only changes do not show a no-tests pill", async () => {
  const code = [{ path: "webviews/src/agent-session/acpmux/Composer.tsx", additions: 41, deletions: 9 }];
  const oneFile = await card({
    pullRequest: pullRequest({ files: code, changedFiles: 1, additions: 41, deletions: 9 }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  expect(oneFile.body.querySelector(".acpmux-pr-card__warning")).toBeNull();
  // One file counts as one, not "1 files".
  expect(oneFile.body.querySelector(".acpmux-pr-card__files")?.textContent).toBe("1 file");
});

test("a truncated file read says the inline breakdown is partial", async () => {
  const files = Array.from({ length: 2 }, (_, index) => ({
    path: `webviews/src/agent-session/acpmux/file-${index}.tsx`,
    additions: 10,
    deletions: 1,
  }));
  const { body } = await card({
    pullRequest: pullRequest({ files, changedFiles: 3, additions: 20, deletions: 2 }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  // Said beside the numbers, with the real total (Leo 2026-11-07), never a bare "the first 2 files".
  expect(body.querySelector(".acpmux-pr-card__kindPartial")?.textContent).toBe("from 2 of 3 files");
});

test("an answer cmux read a while ago says its age instead of looking current", async () => {
  const fresh = await card({ pullRequest: pullRequest(), fetchedAt: Date.now() / 1000 - 5 });
  expect(fresh.body.querySelector(".acpmux-pr-card__age")).toBeNull();
  await unmount();
  const stale = await card({ pullRequest: pullRequest(), fetchedAt: Date.now() / 1000 - 23 * 60 });
  expect(stale.body.querySelector(".acpmux-pr-card__age")?.textContent).toBe("synced 23 minutes ago");
  // And nothing in the card is a GitHub call: it asked the app once and drew what it had.
  expect(stale.calls).toEqual(["pr.inspect"]);
  await unmount();
  // A merged or closed PR stays fresh for an hour on the host, so a 23-minute cache stays quiet.
  const settledFresh = await card({
    pullRequest: pullRequest({ state: "merged" }),
    fetchedAt: Date.now() / 1000 - 23 * 60,
  });
  expect(settledFresh.body.querySelector(".acpmux-pr-card__age")).toBeNull();
  await unmount();
  const settledStale = await card({
    pullRequest: pullRequest({ state: "merged" }),
    fetchedAt: Date.now() / 1000 - 2 * 3600,
  });
  expect(settledStale.body.querySelector(".acpmux-pr-card__age")?.textContent).toBe("synced 2 hours ago");
});

test("a date the card cannot read costs it that one line, not the whole card", async () => {
  // Every date on a card comes from GitHub through the host, as a string the page never checked.
  // `Intl.DateTimeFormat` raises RangeError on an unparsed one, and a raise in a render takes the
  // card down to a blank, so the line is drawn only when its time is a real time.
  const { body } = await card({
    pullRequest: pullRequest({ updatedAt: "last Tuesday" }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  expect(body.querySelector(".acpmux-pr-card__when")).toBeNull();
  // The rest of the card is still there.
  expect(body.textContent).toContain("teamleaderleo");
  expect(body.textContent).toContain("manaflow-ai/cmux#22777");
});

test("a read that answered nothing and is not running says nothing, instead of reading forever", async () => {
  // No gh on the PATH, or a pull request this account cannot see: the host tried, has no answer,
  // and will not try again for five minutes. "reading…" there is a lie that never resolves, so
  // the card falls back to what the reply itself knows.
  const { body } = await card({ pullRequest: null, reading: false });
  expect(body.querySelector(".acpmux-pr-card__age")).toBeNull();
  expect(body.textContent).toContain("manaflow-ai/cmux#22777");
});

test("known title and state reserve detail rows while a hover read is running", async () => {
  const known = { ...KNOWN, title: "Cached hover title", state: "open" };
  const { body } = await card({ pullRequest: null, reading: true }, PR_URL, known);
  expect(body.dataset.cardState).toBe("header-known");
  expect(body.querySelector(".acpmux-pr-card__title")?.textContent).toBe("Cached hover title");
  expect(body.querySelector(".acpmux-pr-card__glyph")?.getAttribute("data-state")).toBe("open");
  expect([...body.querySelectorAll<HTMLElement>("[data-placeholder]")].map((row) => row.dataset.placeholder)).toEqual([
    "who",
    "status",
    "changes",
    "branches",
  ]);
  expect(body.getAttribute("aria-busy")).toBe("true");
});

test("cached pull request details remain visible while a refresh is running", async () => {
  const cached = pullRequest();
  const { body } = await card({ pullRequest: cached, reading: true });
  expect(body.dataset.cardState).toBe("ready");
  expect(body.querySelector(".acpmux-pr-card__title")?.textContent).toBe(cached.title);
  expect(body.querySelector("[data-placeholder]")).toBeNull();
  expect(body.getAttribute("aria-busy")).toBe("true");
});

test("a settled refresh keeps cached details from replaying the load fade", async () => {
  const cached = pullRequest();
  const answer = { pullRequest: cached, reading: true };
  const { body, act } = await card(answer);
  const { prefetchPullRequest } = await import("../src/agent-session/acpmux/chips/pullRequestStore");

  answer.reading = false;
  await act(async () => {
    prefetchPullRequest(PR_URL);
    await Promise.resolve();
    await Promise.resolve();
  });

  expect(body.dataset.cardState).toBe("ready");
  expect(body.querySelector("[data-placeholder]")).toBeNull();
  expect(body.hasAttribute("data-load-fade")).toBe(false);
});

test("no answer yet: the card says it is reading and keeps asking the app, not GitHub", async () => {
  const { body, calls } = await card({ pullRequest: null, reading: true });
  // The placeholders hold the rows, so "reading…" is for screen readers: no line shows and then
  // goes when the answer lands (Leo 2026-11-08: "a bit too discontinuous and jumpy").
  expect(body.querySelector(".acpmux-pr-card__sr")?.textContent).toBe("reading…");
  expect(body.querySelector(".acpmux-pr-card__age")).toBeNull();
  // What the chat already knows is still there.
  expect(body.textContent).toContain("manaflow-ai/cmux#22777");
  expect(calls.every((method) => method === "pr.inspect")).toBe(true);
});

// Leo 2026-10-21, on a #22826 card: the state is carried by the glyph and a quiet status label,
// with merged using the theme purple, as GitHub draws it.
test("the glyph follows state with accessible labels and state colours", async () => {
  for (const [state, label] of [
    ["open", "Open"],
    ["merged", "Merged"],
    ["closed", "Closed"],
    ["draft", "Draft"],
  ] as const) {
    const { body } = await card({ pullRequest: pullRequest({ state, mergeable: "" }), fetchedAt: Date.now() / 1000 });
    const glyph = body.querySelector(".acpmux-pr-card__glyph")!;
    expect(glyph.getAttribute("data-state")).toBe(state);
    expect(glyph.querySelector("svg")?.getAttribute("aria-label")).toBe(label);
    expect(glyph.querySelector("svg")).not.toBeNull();
    expect(body.querySelector(".acpmux-pr-card__state")).toBeNull();
    await unmount();
  }
  const { readFileSync } = await import("node:fs");
  const path = await import("node:path");
  const styles = readFileSync(path.join(import.meta.dir, "../src/agent-session/acpmux/chips/linkCard.css"), "utf8");
  const colour = (state: string) =>
    new RegExp(`\\.acpmux-pr-card__glyph\\[data-state=${state}\\]\\{color:([^}]*)\\}`).exec(styles)?.[1];
  expect(colour("open")).toContain("--agent-status-success");
  expect(colour("merged")).toContain("--agent-status-merged");
  expect(colour("closed")).toContain("--agent-status-failure");
});

test("an open pull request's checks are counts in words; a merged or closed one's are gone", async () => {
  const open = await card({
    pullRequest: pullRequest({ checks: { state: "failing", passed: 90, total: 100 }, checkList: [] }),
    fetchedAt: Date.now() / 1000,
  });
  const checks = open.body.querySelector<HTMLElement>(".acpmux-pr-card__checks")!;
  expect(checks.querySelector(".acpmux-pr-card__passed")?.textContent).toBe("90 passed");
  expect(checks.querySelector(".acpmux-pr-card__failed")?.textContent).toBe("10 failed");
  expect(checks.querySelector(".acpmux-pr-card__sr")?.textContent).toBe("90 of 100 checks passed, 10 failing");
  await unmount();
  const running = await card({
    pullRequest: pullRequest({ checks: { state: "pending", passed: 12, total: 40 }, checkList: [] }),
    fetchedAt: Date.now() / 1000,
  });
  const pending = running.body.querySelector<HTMLElement>(".acpmux-pr-card__checks")!;
  expect(pending.querySelector(".acpmux-pr-card__passed")?.textContent).toBe("12 passed");
  expect(pending.querySelector(".acpmux-pr-card__failed")).toBeNull();
  expect(pending.querySelector(".acpmux-pr-card__pending")?.textContent).toBe("28 running");
  await unmount();
  for (const state of ["merged", "closed"]) {
    const ended = await card({
      pullRequest: pullRequest({
        state,
        mergeable: "conflicting",
        checks: { state: "failing", passed: 90, total: 100 },
      }),
      fetchedAt: Date.now() / 1000,
    });
    expect(ended.body.querySelector(".acpmux-pr-card__checks")).toBeNull();
    // Nor does a finished pull request still "have conflicts".
    expect(ended.body.querySelector(".acpmux-pr-card__conflicts")).toBeNull();
    await unmount();
  }
});

// A red the base branch's tip has too is not this pull request's: the merge rules say so, and the
// card says which of its reds those are, so nobody opens a log that was already red before the
// branch existed. The host decides (AgentPanePullRequest `failingOnBase`, which compares only each
// workflow's newest run so a cancelled, superseded run can never excuse a red); the card reads it.
test("the card says how many of the failing checks are also red on the base", async () => {
  const { body } = await card({
    pullRequest: pullRequest({
      checks: { state: "failing", passed: 98, total: 100, failingOnBase: 1 },
      checkList: [
        { name: "cmux-next generated files", state: "failed", onBase: true },
        { name: "web lint (fast)", state: "failed" },
      ],
    }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  const checks = body.querySelector<HTMLElement>(".acpmux-pr-card__checks")!;
  expect(checks.querySelector(".acpmux-pr-card__sr")?.textContent).toBe(
    "98 of 100 checks passed, 2 failing, 1 also red on base",
  );
  expect(checks.querySelector(".acpmux-pr-card__failed")?.textContent).toBe("2 failed");
  expect(checks.querySelector(".acpmux-pr-card__onBase")?.textContent).toBe("(1 already on base)");
  // One red is still this pull request's, so its failures stay danger.
  expect(checks.dataset.onBase).toBeUndefined();
});

test("every red being the base's reads the failures muted", async () => {
  const { body } = await card({
    pullRequest: pullRequest({
      checks: { state: "failing", passed: 98, total: 100, failingOnBase: 2 },
      checkList: [
        { name: "cmux-next generated files", state: "failed", onBase: true },
        { name: "web lint (fast)", state: "failed", onBase: true },
      ],
    }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  const checks = body.querySelector<HTMLElement>(".acpmux-pr-card__checks")!;
  expect(checks.querySelector(".acpmux-pr-card__sr")?.textContent).toBe(
    "98 of 100 checks passed, 2 failing, 2 also red on base",
  );
  expect(checks.querySelector(".acpmux-pr-card__onBase")?.textContent).toBe("(2 already on base)");
  expect(checks.dataset.onBase).toBe("all");
  // Nothing here is this pull request's to fix (Leo 2026-10-21): the line reads in the muted text
  // colour, neither danger pink nor the warning colour.
  const { readFileSync } = await import("node:fs");
  const path = await import("node:path");
  const styles = readFileSync(path.join(import.meta.dir, "../src/agent-session/acpmux/chips/linkCard.css"), "utf8");
  const rule = (selector: string) =>
    new RegExp(`${selector.replace(/[[\]().]/g, "\\$&")}\\{([^}]*)\\}`).exec(styles)?.[1] ?? "";
  const failed = rule(".acpmux-pr-card__checks[data-state=failing][data-on-base=all] .acpmux-pr-card__failed");
  expect(failed).toContain("color:var(--agent-muted)");
  expect(failed).not.toContain("danger");
  expect(failed).not.toContain("warning");
});

test("a host that claims nothing about the base draws the card it always did", async () => {
  // The single-link path reads one `gh pr view`, which cannot see the base branch's checks at all.
  // Saying nothing there is the only safe reading: "not marked" must never render as "not yours".
  const quiet = await card({ pullRequest: pullRequest(), fetchedAt: Date.now() / 1000 - 5 });
  const checks = quiet.body.querySelector<HTMLElement>(".acpmux-pr-card__checks")!;
  expect(checks.querySelector(".acpmux-pr-card__sr")?.textContent).toBe("89 of 100 checks passed, 1 failing");
  expect(checks.querySelector(".acpmux-pr-card__onBase")).toBeNull();
  expect(checks.dataset.onBase).toBeUndefined();
  await teardown?.();
  teardown = undefined;
  // And a count that outruns the reds it claims to explain is clamped to them, rather than drawing
  // "1 failing, 7 also red on base".
  const loud = await card({
    pullRequest: pullRequest({ checks: { state: "failing", passed: 99, total: 100, failingOnBase: 7 } }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  expect(loud.body.querySelector(".acpmux-pr-card__checks .acpmux-pr-card__sr")?.textContent).toBe(
    "99 of 100 checks passed, 1 failing, 1 also red on base",
  );
});

test("a host that marks rows without counting them is still read", async () => {
  // The count is the host's own and covers the whole rollup, which is why it wins; the rows are
  // what a host that only marks them leaves, and the card reads those rather than nothing.
  const { body } = await card({
    pullRequest: pullRequest({
      checks: { state: "failing", passed: 98, total: 100 },
      checkList: [
        { name: "cmux-next generated files", state: "failed", onBase: true },
        { name: "web lint (fast)", state: "failed" },
      ],
    }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  expect(body.querySelector(".acpmux-pr-card__checks .acpmux-pr-card__sr")?.textContent).toBe(
    "98 of 100 checks passed, 2 failing, 1 also red on base",
  );
});

// Leo 2026-11-07: "can you not just also pull the GitHub icon for the profile picture?" The host's
// copy of the picture shows in the monogram's box; without one (not read yet, offline) the monogram.
test("the author's GitHub picture shows when the host has it, else the monogram", async () => {
  const avatar = "data:image/png;base64,iVBORw0KGgo=";
  const { body } = await card({ pullRequest: pullRequest({ authorAvatar: avatar }), fetchedAt: Date.now() / 1000 - 5 });
  expect(body.querySelector<HTMLImageElement>(".acpmux-pr-card__avatar")?.getAttribute("src")).toBe(avatar);
  expect(body.querySelector(".acpmux-pr-card__monogram")).toBeNull();
  await teardown?.();
  teardown = undefined;
  // Only a data URL is drawn: a remote address would be a request the page's CSP refuses anyway.
  const remote = await card({
    pullRequest: pullRequest({ authorAvatar: "https://avatars.githubusercontent.com/u/1" }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  expect(remote.body.querySelector(".acpmux-pr-card__avatar")).toBeNull();
  expect(remote.body.querySelector(".acpmux-pr-card__monogram")?.textContent).toBe("T");
});

// Leo 2026-11-07: "Are we able to pull the colors? Or at least ... just have some colors". A label
// GitHub coloured wears that colour; one it did not gets a tone its name picks, the same every time;
// risk:high without a colour is the failure ink.
test("labels wear GitHub's colour, else a stable tone, and risk:high stands out", async () => {
  const { body } = await card({
    pullRequest: pullRequest({
      labels: ["risk:normal", "agent", "risk:high", "bad"],
      labelColors: { "risk:normal": "fbca04", bad: "#zzz" },
    }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  const labels = [...body.querySelectorAll<HTMLElement>(".acpmux-pr-card__label")];
  expect(labels.map((label) => label.textContent)).toEqual(["risk:normal", "agent", "risk:high", "bad"]);
  expect(labels[0]!.style.getPropertyValue("--label")).toBe("#fbca04");
  expect(labels[1]!.dataset.tone).toMatch(/^[0-7]$/);
  expect(labels[2]!.dataset.tone).toBe("danger");
  // A colour that is not six hex digits is dropped for a tone, never written into a style.
  expect(labels[3]!.style.getPropertyValue("--label")).toBe("");
  expect(labels[3]!.dataset.tone).toMatch(/^[0-7]$/);
  await teardown?.();
  teardown = undefined;
  const again = await card({
    pullRequest: pullRequest({ labels: ["agent"], labelColors: {} }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  expect(again.body.querySelector<HTMLElement>(".acpmux-pr-card__label")!.dataset.tone).toBe(labels[1]!.dataset.tone);
});

// Leo 2026-11-07: "Is that the tests or what? As in, like the CI?" The row names itself and each count,
// and clicking the failed toggle opens an inline drawer listing the failing and running check names.
test("checks read as CI checks in words and expand inline to show check names", async () => {
  const { body, act } = await card({
    pullRequest: pullRequest({
      checks: { state: "failing", passed: 11, total: 13 },
      checkList: [
        { name: "cmux-next / daemon tests", state: "failed" },
        { name: "cmux-next / fast tier", state: "pending" },
      ],
    }),
    fetchedAt: Date.now() / 1000 - 5,
  });
  const row = body.querySelector<HTMLElement>(".acpmux-pr-card__checks")!;
  expect(row.querySelector(".acpmux-pr-card__checksName")?.textContent).toBe("Checks");
  expect(row.querySelector(".acpmux-pr-card__passed")?.textContent).toBe("11 passed");
  expect(row.querySelector(".acpmux-pr-card__failed")?.textContent).toBe("1 failed");
  expect(row.querySelector(".acpmux-pr-card__pending")?.textContent).toBe("1 running");
  const toggle = row.querySelector<HTMLButtonElement>(".acpmux-pr-card__checksToggle")!;
  expect(toggle).not.toBeNull();
  expect(toggle.getAttribute("aria-expanded")).toBe("false");
  expect(body.querySelector(".acpmux-pr-card__checksDrawer")).toBeNull();
  await act(async () => toggle.click());
  expect(toggle.getAttribute("aria-expanded")).toBe("true");
  expect([...body.querySelectorAll(".acpmux-pr-card__checkName")].map((el) => el.textContent)).toEqual([
    "cmux-next / daemon tests",
    "cmux-next / fast tier",
  ]);
  expect(
    body.querySelector('.acpmux-pr-card__checkRow[data-state="pending"] .acpmux-pr-card__checkDot'),
  ).not.toBeNull();
  const { readFileSync } = await import("node:fs");
  const { join } = await import("node:path");
  const styles = readFileSync(join(import.meta.dir, "../src/agent-session/acpmux/chips/linkCard.css"), "utf8");
  const iconRule = styles.match(/\.acpmux-pr-card \.cv-link-preview__icon\{([^}]*)\}/)?.[1] ?? "";
  expect(iconRule).not.toContain("align-self:center");
});

// Leo 2026-11-08, of a private repo's issue whose card showed only its link: an issue reads as one,
// in GitHub's colours (open green, closed purple, not planned grey), with its author and labels and
// none of a pull request's checks, files or branches.
test("an issue's card draws the issue glyph, author and labels", async () => {
  const url = "https://github.com/manaflow-ai/cmuxterm-hq/issues/7707";
  for (const [state, label, glyph] of [
    ["open", "Open", "git.issue"],
    ["closed", "Closed", "git.issue.closed"],
    ["not_planned", "Not planned", "git.issue.notplanned"],
  ] as const) {
    const { body } = await card(
      {
        pullRequest: {
          url,
          number: 7707,
          title: "Hover cards flash",
          state,
          kind: "issue",
          author: "octocat",
          labels: ["bug"],
          labelColors: { bug: "d73a4a" },
          checks: { state: "none", passed: 0, total: 0 },
          checkList: [],
        },
        fetchedAt: Date.now() / 1000 - 5,
        reading: false,
      },
      url,
      { repo: "manaflow-ai/cmuxterm-hq", number: 7707 },
    );
    expect(body.querySelector(".acpmux-pr-card__glyph")?.getAttribute("data-kind")).toBe("issue");
    expect(body.querySelector(".acpmux-pr-card__glyph")?.getAttribute("data-state")).toBe(state);
    expect(body.querySelector(".acpmux-pr-card__glyph svg")?.getAttribute("aria-label")).toBe(label);
    expect(body.querySelector(".acpmux-pr-card__glyph [data-icon]")?.getAttribute("data-icon")).toBe(glyph);
    expect(body.querySelector(".acpmux-pr-card__author")?.textContent).toBe("octocat");
    expect(body.querySelector(".acpmux-pr-card__label")?.textContent).toBe("bug");
    expect(body.querySelector(".acpmux-pr-card__checks")).toBeNull();
    expect(body.querySelector(".acpmux-pr-card__changes")).toBeNull();
    expect(body.querySelector(".acpmux-pr-card__ref")?.getAttribute("href")).toBe(url);
    await teardown?.();
  }
});

test("while an issue is read, its card holds an issue's rows: no files and no branches", async () => {
  const url = "https://github.com/manaflow-ai/cmuxterm-hq/issues/7707";
  const { body } = await card({ pullRequest: null, reading: true }, url, {
    repo: "manaflow-ai/cmuxterm-hq",
    number: 7707,
  });
  const rows = [...body.querySelectorAll<HTMLElement>("[data-placeholder]")].map((row) => row.dataset.placeholder);
  expect(rows).toEqual(["who", "labels"]);
});
