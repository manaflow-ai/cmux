// l10n-allow-file: test fixture pull request titles, not shipped UI.
// Session Info's Changes rows, after Claude Code desktop's (Leo 2026-10-21: "WHY WOULD IT SHOW
// 'MERGED' IF WE ALREADY KNOW IT'S MERGED?"): the title, then `repo #N`, the line counts, the
// comments and the failing checks; the state is the glyph's shape and color, never a word. Open
// ones come first, then the merged and closed; five show, then Show more / Show less. A row's
// click opens it beside the chat.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { SessionInfoPullRequestStatus } from "../src/agent-session/acpmux/session-info/changesSectionModel";
import type { PrFeedbackKind } from "../src/agent-session/acpmux/session-info/prFeedback";
import type { SummaryPullRequest } from "../src/agent-session/acpmux/summary/sessionSummary";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { ChangesSection } = await importWithDom(() => import("../src/agent-session/acpmux/session-info/ChangesSection"));
const { CHANGES_SHOWN, changesOrder, glyphState, visibleChanges } = await importWithDom(
  () => import("../src/agent-session/acpmux/session-info/changesSectionModel"),
);
const { transcriptPullRequests } = await importWithDom(
  () => import("../src/agent-session/acpmux/summary/transcriptPullRequests"),
);

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    MouseEvent: dom.window.MouseEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const pr = (repo: string, number: number, state: SummaryPullRequest["state"] = "open"): SummaryPullRequest => ({
  url: `https://github.com/${repo}/pull/${number}`,
  repo,
  number,
  state,
  opened: true,
});

async function render(
  container: HTMLElement,
  pullRequests: readonly SummaryPullRequest[],
  statuses: Record<string, SessionInfoPullRequestStatus> = {},
  onOpenBeside?: (url: string) => void,
  onDraftFeedback?: (url: string, kind: PrFeedbackKind) => void,
) {
  await act(async () => {
    root ??= createRoot(container);
    root.render(
      <ChangesSection
        pullRequests={pullRequests}
        statuses={statuses}
        onOpenBeside={onOpenBeside}
        onDraftFeedback={onDraftFeedback}
      />,
    );
  });
}

const rows = (container: HTMLElement) => [...container.querySelectorAll<HTMLElement>("li.acpmux-session-info-pr")];
const refs = (container: HTMLElement) =>
  rows(container).map((row) => row.querySelector(".acpmux-session-info-pr__ref")?.textContent);
const fold = (container: HTMLElement) =>
  container.querySelector<HTMLButtonElement>("button.acpmux-session-info-pr-fold");

test("each state is the glyph's shape and the row's color, and no row says Merged or Closed", async () => {
  const container = installDom();
  const merged = pr("manaflow-ai/cmux", 23377, "merged");
  const closed = pr("manaflow-ai/glaeda", 1546, "closed");
  const draft = pr("teamleaderleo/leo-workspace", 636);
  const conflicting = pr("manaflow-ai/cmux", 20560);
  const open = pr("manaflow-ai/cmuxterm-hq", 2681);
  // Oldest first: the ended ones are the newest, and still go last.
  await render(container, [draft, conflicting, open, closed, merged], {
    [draft.url]: { state: "draft" },
    [conflicting.url]: { state: "open", mergeable: "conflicting" },
    [open.url]: { state: "open", mergeable: "mergeable" },
  });
  const states = rows(container).map((row) => [
    row.querySelector(".acpmux-session-info-pr__ref")?.textContent,
    row.dataset.state,
    row.querySelector("svg.acpmux-session-info-pr__glyph")?.getAttribute("data-icon"),
  ]);
  expect(states).toEqual([
    // Each state is a pack icon (the Sources and Environment rows' family), not a hand-drawn glyph.
    ["cmuxterm-hq #2681", "open", "git.pullrequest"],
    ["cmux #20560", "conflicting", "git.pullrequest.closed"],
    ["leo-workspace #636", "draft", "git.pullrequest.draft"],
    ["cmux #23377", "merged", "git.pullrequest.merged"],
    ["glaeda #1546", "closed", "git.pullrequest.closed"],
  ]);
  // The words are for screen readers only, inside the glyph's label; the line shows none.
  for (const row of rows(container)) {
    const line = row.querySelector(".acpmux-session-info-pr__line")!.textContent ?? "";
    expect(line).not.toMatch(/Merged|Closed|Open|Draft|conflicts/);
  }
  expect(container.querySelector(".acpmux-session-info-pr__state")).toBeNull();
  expect(rows(container)[3]!.querySelector(".acpmux-session-info-sr-only")?.textContent).toBe("Merged");
});

test("abbreviates huge comment counts before trailing checks", async () => {
  const container = installDom();
  const open = pr("manaflow-ai/cmuxterm-hq", 2681);
  await render(container, [open], {
    [open.url]: {
      additions: Number.MAX_SAFE_INTEGER,
      deletions: Number.MAX_SAFE_INTEGER,
      comments: Number.MAX_SAFE_INTEGER,
      checks: "failing",
      failing: Number.MAX_SAFE_INTEGER,
      failingOnBase: Number.MAX_SAFE_INTEGER,
    },
  });
  const line = container.querySelector(".acpmux-session-info-pr__line")!;
  const comments = line.querySelector(".acpmux-session-info-pr__comments");
  expect(comments?.textContent).toBe("9QComments: 9007199254740991");
  // The line counts and the failing checks shorten the same way; screen readers get the exact counts.
  expect(line.querySelector(".acpmux-diff-add")?.textContent).toBe("+9Q");
  expect(line.querySelector(".acpmux-diff-del")?.textContent).toBe("-9Q");
  expect(line.querySelector(".acpmux-diff-counts .acpmux-session-info-sr-only")?.textContent).toBe(
    "+9007199254740991 -9007199254740991",
  );
  expect(line.querySelector('.acpmux-session-info-pr__checks [aria-hidden="true"]')?.textContent).toBe("9Q failing");
  // The on-base share shortens too, and screen readers still get its exact count.
  const base = line.querySelector(".acpmux-session-info-pr__base")!;
  expect(base.querySelector('[aria-hidden="true"]')?.textContent).toBe("(9Q already on base)");
  expect(base.querySelector(".acpmux-session-info-sr-only")?.textContent).toBe("(9007199254740991 already on base)");
  // The abbreviated count still sits before the trailing failing checks.
  expect([...line.children].map((child) => child.className).slice(-2)).toEqual([
    "acpmux-session-info-pr__comments",
    "acpmux-session-info-pr__checks",
  ]);
});

test("the title leads, then repo #N, the line counts, the comments, and the failing checks or a green dot", async () => {
  const container = installDom();
  const failing = pr("manaflow-ai/cmux", 22033);
  const green = pr("manaflow-ai/cmux-app-screenshots", 62);
  const unknown = pr("manaflow-ai/cmux", 22523);
  await render(container, [unknown, green, failing], {
    [failing.url]: {
      title: "cmux-next: backgrounds batch",
      additions: 758,
      deletions: 265,
      comments: 13,
      checks: "failing",
      failing: 11,
    },
    [green.url]: { title: "README: point design references", checks: "passing", comments: 0 },
  });
  const [first, second, third] = rows(container);
  expect(first!.querySelector(".acpmux-session-info-pr__title")?.textContent).toBe("cmux-next: backgrounds batch");
  const line = first!.querySelector(".acpmux-session-info-pr__line")!;
  expect([...line.children].map((child) => child.className)).toEqual([
    "acpmux-session-info-pr__ref",
    "acpmux-diff-counts",
    "acpmux-session-info-pr__comments",
    "acpmux-session-info-pr__checks",
  ]);
  expect(line.querySelector(".acpmux-session-info-pr__comments")?.textContent).toBe("13Comments: 13");
  expect(line.querySelector(".acpmux-session-info-pr__checks")?.textContent).toBe("11 failing");
  // Green checks: a dot with no text, and no comment count at zero.
  expect(second!.querySelector(".acpmux-session-info-pr__comments")).toBeNull();
  expect(second!.querySelector('.acpmux-session-info-pr__checks[data-checks="passing"]')).not.toBeNull();
  // Nothing read yet: its reference stands in for the title, once, never `#N` over `repo #N` (Leo
  // 2026-10-21, ask-520cee7be7: "#23377 / cmux #23377"), and the end of the line is empty.
  expect(third!.querySelector(".acpmux-session-info-pr__title")?.textContent).toBe("cmux #22523");
  expect(third!.querySelectorAll(".acpmux-session-info-pr__ref")).toHaveLength(1);
  expect(third!.textContent).not.toMatch(/#22523.*#22523/);
  expect(third!.querySelector(".acpmux-session-info-pr__checks")).toBeNull();
});

test("a long repository reference gives way before counts and check status", () => {
  const css = readFileSync(
    new URL("../src/agent-session/acpmux/session-info/sessionInfo.css", import.meta.url),
    "utf8",
  );
  expect(css).toMatch(
    /\.acpmux-session-info-pr__ref \{[^}]*flex: 0 100 auto;[^}]*min-width: 0;[^}]*text-overflow: ellipsis;[^}]*white-space: nowrap;/s,
  );
  expect(css).not.toMatch(/\.acpmux-session-info-pr__ref \{[^}]*flex: 0 0 auto;/s);
});

test("five rows show, then Show more opens the rest and Show less folds them again", async () => {
  const container = installDom();
  const all = Array.from({ length: 8 }, (_, index) => pr("manaflow-ai/cmux", 100 + index));
  await render(container, all);
  expect(rows(container)).toHaveLength(CHANGES_SHOWN);
  expect(refs(container)[0]).toBe("cmux #107");
  expect(fold(container)?.textContent).toBe("Show more");
  expect(fold(container)?.getAttribute("aria-expanded")).toBe("false");
  await act(async () => fold(container)!.click());
  expect(rows(container)).toHaveLength(8);
  expect(fold(container)?.textContent).toBe("Show less");
  await act(async () => fold(container)!.click());
  expect(rows(container)).toHaveLength(CHANGES_SHOWN);

  // Five or fewer: no fold at all.
  await render(container, all.slice(0, CHANGES_SHOWN));
  expect(fold(container)).toBeNull();
});

test("a row's click opens its pull request beside the chat", async () => {
  const container = installDom();
  const opened: string[] = [];
  const one = pr("manaflow-ai/cmux", 22377);
  await render(container, [one], {}, (url) => opened.push(url));
  const link = container.querySelector<HTMLAnchorElement>("a.acpmux-session-info-pr__link")!;
  const event = new dom!.window.MouseEvent("click", { bubbles: true, cancelable: true });
  await act(async () => void link.dispatchEvent(event));
  expect(opened).toEqual([one.url]);
  expect(event.defaultPrevented).toBe(true);
});

test("the whole lit row is one target: its owner chip opens the pull request, and the link covers the row", async () => {
  const container = installDom();
  const opened: string[] = [];
  const one = pr("manaflow-ai/cmux", 22377);
  await render(container, [one], { [one.url]: { owner: "session-info" } }, (url) => opened.push(url));
  const click = async (element: Element) => {
    const event = new dom!.window.MouseEvent("click", { bubbles: true, cancelable: true });
    await act(async () => void element.dispatchEvent(event));
    return event;
  };
  // The owner chip is a label inside the row's link, not a dead control of its own.
  const chip = container.querySelector(".acpmux-session-info-pr__owner")!;
  expect(chip.closest("a.acpmux-session-info-pr__link")).not.toBeNull();
  await click(chip);
  expect(opened).toEqual([one.url]);
  // The ⋯ button is still its own target: it opens the menu, not the pull request.
  const more = container.querySelector("button.acpmux-session-info-pr__more")!;
  expect(more.hasAttribute("data-popup-open")).toBe(false);
  await click(more);
  expect(opened).toEqual([one.url]);
  // Open, the trigger carries data-popup-open, which keeps the hover-revealed ⋯ shown (sessionInfo.css;
  // session-info-changes-narrow-browser.test.tsx lays the states out).
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(more.hasAttribute("data-popup-open")).toBe(true);
  // The row's own padding and gap light on hover too, so the link's hit area covers the whole row
  // (JSDOM lays nothing out, so this reads the rule that does it), with the ⋯ button above it.
  const css = readFileSync(
    new URL("../src/agent-session/acpmux/session-info/sessionInfo.css", import.meta.url),
    "utf8",
  );
  expect(css).toMatch(/\.acpmux-session-info-pr \{\s*position: relative;/);
  expect(css).toMatch(/\.acpmux-session-info-pr__link::before \{[^}]*position: absolute;[^}]*inset: 0;/);
  expect(css).toMatch(/\.acpmux-session-info-pr__more \{\s*position: relative;/);
  // The link's own content stays above that overlay, so its tooltips (the state glyph's and the
  // check dot's titles, the line counts' by-kind breakdown) still get the pointer.
  expect(css).toMatch(/\.acpmux-session-info-pr__link > \* \{\s*position: relative;/);
});

test("the ⋯ menu drafts a message about the branch's own reds or its review comments", async () => {
  const container = installDom();
  const drafted: string[] = [];
  const own = pr("example/project", 42);
  const base = pr("example/project", 43);
  const merged = pr("example/project", 44, "merged");
  const statuses: Record<string, SessionInfoPullRequestStatus> = {
    [own.url]: { state: "open", checks: "failing", failing: 3, failingOnBase: 1 },
    [base.url]: { state: "open", checks: "failing", failing: 2, failingOnBase: 2 },
    [merged.url]: { state: "merged", checks: "failing", failing: 1 },
  };
  const items = async (number: number) => {
    const row = rows(container).find((each) => each.textContent?.includes(`#${number}`))!;
    await act(async () => {
      row.querySelector<HTMLButtonElement>("button.acpmux-session-info-pr__more")!.click();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    const menu = dom!.window.document.body.querySelector('[role="menu"]')!;
    const found = [...menu.querySelectorAll<HTMLElement>('[role="menuitem"]')];
    const labels = found.map((item) => item.textContent ?? "");
    await act(async () => {
      dom!.window.document.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    return { labels, found };
  };
  // Without the callback (no callback), neither item.
  await render(container, [own, base, merged], statuses);
  expect((await items(42)).labels).not.toContain("Send Review Comments");
  await render(container, [own, base, merged], statuses, undefined, (url, kind) => drafted.push(`${kind} ${url}`));
  const ownItems = await items(42);
  expect(ownItems.labels).toContain("Fix Failing Checks");
  expect(ownItems.labels).toContain("Send Review Comments");
  // Every red also fails on base: nothing of its own to fix.
  const baseItems = await items(43);
  expect(baseItems.labels).not.toContain("Fix Failing Checks");
  expect(baseItems.labels).toContain("Send Review Comments");
  const mergedItems = await items(44);
  expect(mergedItems.labels).not.toContain("Fix Failing Checks");
  expect(mergedItems.labels).not.toContain("Send Review Comments");
  // Selecting one asks for that pull request's message of that kind.
  const row = rows(container).find((each) => each.textContent?.includes("#42"))!;
  await act(async () => {
    row.querySelector<HTMLButtonElement>("button.acpmux-session-info-pr__more")!.click();
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  const fix = [...dom!.window.document.body.querySelectorAll<HTMLElement>('[role="menu"] [role="menuitem"]')].find(
    (item) => item.textContent === "Fix Failing Checks",
  )!;
  await act(async () => fix.click());
  expect(drafted).toEqual([`checks ${own.url}`]);
});

test("open ones come first, the most recently touched first, then the merged and closed", () => {
  // A merged and a closed one newer than the open ones still go after them.
  const list = [pr("a/x", 1), pr("a/x", 2, "merged"), pr("a/x", 3), pr("a/x", 4, "closed"), pr("a/x", 5)];
  const order = changesOrder(list, { [list[4]!.url]: { state: "merged" } }).map((item) => item.number);
  // #5 the App reads as merged since: it goes with the ended ones, newest first.
  expect(order).toEqual([3, 1, 5, 4, 2]);
  // Where the chat last touched or named each one decides, not where it first did.
  const touched = [
    { ...pr("a/x", 1), touched: 9 },
    { ...pr("a/x", 2), touched: 2 },
    { ...pr("a/x", 3, "merged"), touched: 1 },
    { ...pr("a/x", 4, "merged"), touched: 5 },
  ];
  expect(changesOrder(touched, {}).map((item) => item.number)).toEqual([1, 2, 4, 3]);
  expect(glyphState(pr("a/x", 5), { mergeable: "conflicting" })).toBe("conflicting");
  expect(glyphState(pr("a/x", 6, "merged"), { mergeable: "conflicting" })).toBe("merged");
});

test("visible Changes excludes read-only PR references", () => {
  const created = { ...pr("a/x", 1), changed: true };
  const inspected = transcriptPullRequests([
    {
      id: "read-only",
      version: 1,
      at: 1,
      kind: "activity",
      items: [
        {
          tool: {
            id: "view",
            kind: "execute",
            status: "completed",
            exitCode: 0,
            title: "gh pr view",
            command: "gh pr view 2 -R a/x",
            output: "",
          },
        },
      ],
    },
  ] as never)[0]!;
  const edited = { ...pr("a/x", 3), opened: false, changed: true };
  const mutatedIssue = {
    url: "https://github.com/a/x/issues/4",
    repo: "a/x",
    number: 4,
    kind: "issue" as const,
    opened: false,
    changed: true,
    state: "open" as const,
  };
  expect(visibleChanges([created, inspected, edited, mutatedIssue], {})).toEqual([created, edited]);
});
