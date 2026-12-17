// l10n-allow-file: test fixture titles and logins, not shipped UI.
// Leo 2026-10-20: a pull request's cut-off title is worth a hover, but on a styled card, not the
// system tooltip. A pull request bar above the composer and a pull request chip in a reply open
// one card (chips/PullRequestCard.tsx): the full title, owner/repo#N, its state, its author and
// its checks, as `gh pr view` reads them (`pr.inspect`). Until the host answers, the card shows
// what the chat already knows.
import { afterAll, beforeAll, expect, test } from "bun:test";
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

const URL = "https://github.com/manaflow-ai/leo-workspace/pull/634";
const TITLE = "rulebook: reviewed PRs merge right away; the label is the fallback when the owner cannot merge";
const answer = {
  pullRequest: {
    url: URL,
    number: 634,
    title: TITLE,
    state: "draft",
    review: "",
    mergeable: "",
    author: "teamleaderleo",
    checks: { state: "failing", passed: 7, total: 9 },
    checkList: [],
  },
};

const TIMED_REFERENCES = [
  {
    url: URL,
    label: "manaflow-ai/leo-workspace#634",
    number: 634,
    title: "cached header 634",
    state: "merged",
  },
  {
    url: "https://github.com/manaflow-ai/cmux/pull/22777",
    label: "manaflow-ai/cmux#22777",
    number: 22777,
    title: "cached header 22777",
    state: "open",
  },
  {
    url: "https://github.com/manaflow-ai/cmux/pull/86278",
    label: "manaflow-ai/cmux#86278",
    number: 86278,
    title: "cached header 86278",
    state: "draft",
  },
] as const;

async function rig() {
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
  const { resetPullRequestStore } = await import("../src/agent-session/acpmux/chips/pullRequestStore");
  const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
  resetPullRequestStore();
  setChipHost(async (method, params) => {
    calls.push({ method, params });
    return method === "pr.inspect" ? answer : undefined;
  });
  return { calls, done: () => setChipHost(undefined) };
}

function expectFullCard(card: HTMLElement | null) {
  expect(card).not.toBeNull();
  const text = card!.textContent ?? "";
  expect(text).toContain(TITLE);
  expect(text).toContain("manaflow-ai/leo-workspace#634");
  // The glyph follows the PR state with an accessible label (no redundant visible state word).
  expect(card!.querySelector(".acpmux-pr-card__glyph svg")?.getAttribute("aria-label")).toBe("Draft");
  expect(card!.querySelector(".acpmux-pr-card__state")).toBeNull();
  expect(text).toContain("teamleaderleo");
  expect(card!.querySelector(".acpmux-pr-card__checks .acpmux-pr-card__sr")?.textContent).toBe(
    "7 of 9 checks passed, 2 failing",
  );
  // In words, as CI checks (Leo 2026-11-07: "The check mark, the X mark, whatever. What does that mean?").
  expect(card!.querySelector(".acpmux-pr-card__checksName")?.textContent).toBe("Checks");
  expect(card!.querySelector(".acpmux-pr-card__failed")?.textContent).toBe("2 failed");
}

test("a pull request chip in a reply opens the same card", async () => {
  const { act } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { UrlChip } = await import("../src/agent-session/acpmux/chips/LinkChips");
  const { resetLinkStore } = await import("../src/agent-session/acpmux/chips/linkStore");
  resetLinkStore();
  const host = await rig();
  const element = dom.window.document.getElementById("root")!;
  const root = createRoot(element);
  await act(async () =>
    root.render(
      <UiProvider container={element}>
        <UrlChip href={URL}>manaflow-ai/leo-workspace#634</UrlChip>
      </UiProvider>,
    ),
  );
  await act(async () => element.querySelector<HTMLElement>("a.cv-chip")!.focus());
  await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  const card = element.querySelector<HTMLElement>(".cv-link-preview.acpmux-pr-card");
  expectFullCard(card);
  // It keeps the link card's Open, and its title sits in the head beside the GitHub mark.
  expect(card!.querySelector(".cv-link-preview__split .cv-link-preview__open")?.textContent).toContain("Open");
  const head = card!.querySelector<HTMLElement>(".cv-link-preview__head")!;
  // The head's icon is the pull request glyph in its state's colour (draft here).
  expect(head.querySelector('.cv-link-preview__icon .acpmux-pr-card__glyph[data-state="draft"] svg')).not.toBeNull();
  expect(head.querySelector(".cv-link-preview__site")?.textContent).toBe(TITLE);
  // No address line: the head and owner/repo#N already say where it is (Leo 2026-10-21).
  expect(card!.querySelector(".cv-link-preview__target")).toBeNull();
  expect(card!.textContent).not.toContain("https://");
  await act(async () => root.unmount());
  host.done();
});

test("a rendered pull request chip primes cached header data before hover", async () => {
  const { act } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { UrlChip } = await import("../src/agent-session/acpmux/chips/LinkChips");
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
  const { pullRequestAnswer, resetPullRequestStore } =
    await import("../src/agent-session/acpmux/chips/pullRequestStore");
  const { resetLinkStore } = await import("../src/agent-session/acpmux/chips/linkStore");
  const element = dom.window.document.getElementById("root")!;
  const timings: string[] = [];
  for (const reference of TIMED_REFERENCES) {
    const cached = {
      ...answer,
      pullRequest: {
        ...answer.pullRequest,
        url: reference.url,
        number: reference.number,
        title: reference.title,
        state: reference.state,
      },
      fetchedAt: 1,
      reading: false,
    };
    const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
    resetPullRequestStore();
    resetLinkStore();
    setChipHost(async (method, params) => {
      calls.push({ method, params });
      return method === "pr.inspect" && params.cached && params.url === reference.url ? cached : undefined;
    });
    const root = createRoot(element);
    const started = performance.now();
    await act(async () =>
      root.render(
        <UiProvider container={element}>
          <UrlChip href={reference.url}>{reference.label}</UrlChip>
        </UiProvider>,
      ),
    );
    await act(async () => new Promise((resolve) => setImmediate(resolve)));
    const headerAt = performance.now();
    const elapsed = Math.round(headerAt - started);
    timings.push(`${reference.label} ${elapsed}ms`);
    expect(calls.some((call) => call.method === "pr.inspect" && call.params.cached === true)).toBe(true);
    expect(pullRequestAnswer(reference.url)?.pullRequest?.title).toBe(reference.title);
    expect(headerAt - started).toBeLessThan(300);

    await act(async () => element.querySelector<HTMLElement>("a.cv-chip")!.focus());
    await act(async () => new Promise((resolve) => setImmediate(resolve)));
    const card = element.querySelector<HTMLElement>(".cv-link-preview.acpmux-pr-card")!;
    expect(card.querySelector(".cv-link-preview__site")?.textContent).toBe(reference.title);
    expect(card.querySelector(`.acpmux-pr-card__glyph[data-state="${reference.state}"]`)).not.toBeNull();
    expect(card.querySelectorAll("[data-placeholder]")).toHaveLength(0);
    await act(async () => root.unmount());
    setChipHost(undefined);
  }
  console.error(`pr-hover-card timings: ${timings.join(", ")}`);
});

test("an inline link opens the same card: favicon, page title, host, the address with its secrets masked", async () => {
  const { act } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { UrlChip } = await import("../src/agent-session/acpmux/chips/LinkChips");
  const { resetLinkStore, seedLinkStore } = await import("../src/agent-session/acpmux/chips/linkStore");
  const link = "https://docs.example.test/guide?page=2&token=abc123";
  resetLinkStore();
  seedLinkStore({ sites: { [link]: { title: "Example Guide", icon: "data:image/png;base64,AA==" } } });
  const host = await rig();
  const element = dom.window.document.getElementById("root")!;
  const root = createRoot(element);
  await act(async () =>
    root.render(
      <UiProvider container={element}>
        <UrlChip href={link}>{link}</UrlChip>
      </UiProvider>,
    ),
  );
  await act(async () => element.querySelector<HTMLElement>("a.cv-chip")!.focus());
  const card = element.querySelector<HTMLElement>(".cv-link-preview")!;
  expect(card.classList.contains("acpmux-pr-card")).toBe(false);
  expect(card.classList.contains("ui-glass")).toBe(true);
  expect(card.querySelector(".cv-link-preview__icon img")).not.toBeNull();
  expect(card.querySelector(".cv-link-preview__site")?.textContent).toBe("Example Guide");
  expect(card.querySelector(".cv-link-preview__target")?.textContent).toBe(
    "https://docs.example.test/guide?page=2&token=•••",
  );
  // One split button: Open, and its chevron named Open in (Leo 2026-11-07: "why don't we just combine both").
  expect(card.querySelectorAll(".cv-link-preview__split")).toHaveLength(1);
  expect(card.querySelector(".cv-link-preview__split .cv-link-preview__open")?.textContent).toContain("Open");
  expect(card.querySelector(".cv-link-preview__split .acpmux-open-in")?.getAttribute("aria-label")).toBe("Open in");
  expect(card.querySelector(".cv-link-preview__split .acpmux-open-in")?.textContent).toBe("");
  // No pull request, no gh read.
  expect(host.calls.some((call) => call.method === "pr.inspect")).toBe(false);
  await act(async () => root.unmount());
  host.done();
});

// Leo 2026-10-21: quiet borderless Open and Open in, tight spacing with no divider under the head,
// "+905 −50" with no dotted underline, and glass rather than a solid card.
test("the card's chrome is quiet: borderless buttons, no divider, no underline, a glass surface", async () => {
  const { readFileSync } = await import("node:fs");
  const path = await import("node:path");
  const styles = readFileSync(path.join(import.meta.dir, "../src/agent-session/acpmux/chips/linkCard.css"), "utf8");
  const rule = (selector: string) =>
    new RegExp(`(?:^|\\})${selector.replace(/[[\]().:]/g, "\\$&")}\\{([^}]*)\\}`, "m").exec(styles)?.[1] ?? "";
  const open = rule(".cv-link-preview__open");
  expect(open).toContain("border:0");
  expect(open).toContain("background:transparent");
  expect(open).not.toContain("box-shadow");
  expect(rule(".cv-link-preview .acpmux-open-in")).toContain("box-shadow:none");
  expect(rule(".cv-link-preview__head")).not.toContain("border");
  // The Open | chevron split is plain controls on the card's glass, not a framed capsule of its own
  // (Leo 2026-11-22: "doubled up glass/wack looking glass"): no frame, fill, rim, shadow or blur.
  const split = rule(".cv-link-preview__split");
  expect(split).not.toMatch(/border|background|box-shadow|backdrop-filter/);
  expect(styles).not.toMatch(/\.cv-link-preview__split[^{}]*\{[^}]*(backdrop-filter|box-shadow)/);
  expect(rule(".acpmux-pr-card__lines")).toContain("display:inline-flex");
  // Glass: the shared liquid glass (.ui-glass) paints the card, so the card itself sets no fill;
  // its level is the popover glass every hover card wears (glass.css GLASS LEVELS), never its own.
  const card = rule(".cv-link-preview");
  expect(card).not.toContain("background");
  expect(card).not.toContain("box-shadow");
  expect(rule(".cv-link-preview.ui-card")).toContain("--glass-elevation:");
  expect(styles).not.toMatch(/\.cv-link-preview[^{}]*\{[^}]*--glass-(tint|backdrop):/);
});

// Leo 2026-11-22, a GitHub card that read "teamleaderleo/leo-workspace#7909" as its title and again as
// the link under it: a line under the title that only repeats it is left out; one that says more stays.
test("a line that repeats the card's title is left out, one that differs stays", async () => {
  const { repeatsTitle } = await import("../src/agent-session/acpmux/chips/linkHoverCardModel");
  expect(repeatsTitle("teamleaderleo/leo-workspace#7909", "teamleaderleo/leo-workspace#7909")).toBe(true);
  expect(repeatsTitle("Example.test/Guide", "https://www.example.test/guide/")).toBe(true);
  expect(repeatsTitle("A  title ", "a title")).toBe(true);
  expect(repeatsTitle("Fix the hover card", "teamleaderleo/leo-workspace#7909")).toBe(false);
  expect(repeatsTitle(undefined, "x")).toBe(false);

  const { act } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { UrlChip } = await import("../src/agent-session/acpmux/chips/LinkChips");
  const { resetLinkStore, seedLinkStore } = await import("../src/agent-session/acpmux/chips/linkStore");
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
  const { resetPullRequestStore } = await import("../src/agent-session/acpmux/chips/pullRequestStore");
  const element = dom.window.document.getElementById("root")!;
  const show = async (href: string, answerTitle: string) => {
    resetLinkStore();
    resetPullRequestStore();
    setChipHost(async (method) =>
      method === "pr.inspect" ? { pullRequest: { ...answer.pullRequest, title: answerTitle } } : undefined,
    );
    const root = createRoot(element);
    await act(async () =>
      root.render(
        <UiProvider container={element}>
          <UrlChip href={href}>{href}</UrlChip>
        </UiProvider>,
      ),
    );
    await act(async () => element.querySelector<HTMLElement>("a.cv-chip")!.focus());
    await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
    const card = element.querySelector<HTMLElement>(".cv-link-preview")!;
    const seen = {
      title: card.querySelector(".cv-link-preview__site")?.textContent,
      refs: [...card.querySelectorAll(".acpmux-pr-card__ref")].map((ref) => ref.textContent),
      target: card.querySelector(".cv-link-preview__target")?.textContent ?? null,
    };
    await act(async () => root.unmount());
    return seen;
  };
  try {
    // No title read: the head is titled by owner/repo#N, so the link under it would say it again.
    expect(await show(URL, "")).toEqual({ title: "manaflow-ai/leo-workspace#634", refs: [], target: null });
    // A title of its own: owner/repo#N under it says more, and stays.
    expect(await show(URL, TITLE)).toEqual({ title: TITLE, refs: ["manaflow-ai/leo-workspace#634"], target: null });
    // A web page whose title is its own address: the address line under it is left out.
    const page = "https://docs.example.test/guide/intro";
    seedLinkStore({ sites: { [page]: { title: "docs.example.test/guide/intro" } } });
    resetPullRequestStore();
    setChipHost(async () => undefined);
    const root = createRoot(element);
    await act(async () =>
      root.render(
        <UiProvider container={element}>
          <UrlChip href={page}>{page}</UrlChip>
        </UiProvider>,
      ),
    );
    await act(async () => element.querySelector<HTMLElement>("a.cv-chip")!.focus());
    const card = element.querySelector<HTMLElement>(".cv-link-preview")!;
    expect(card.querySelector(".cv-link-preview__site")?.textContent).toBe("docs.example.test/guide/intro");
    expect(card.querySelector(".cv-link-preview__target")).toBeNull();
    await act(async () => root.unmount());
  } finally {
    setChipHost(undefined);
  }
});

// Review from link: a pull request's card has a quiet Review beside Open that asks the pane's own
// `pr.review` action (App.tsx) for a side chat reviewing it. An issue has none, a read-only
// transcript has none, and a page without that action (the changelog) has none.
test("a pull request's card offers Review; an issue's, a read-only one's and a page without the action do not", async () => {
  const { act } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { UrlChip } = await import("../src/agent-session/acpmux/chips/LinkChips");
  const { resetLinkStore } = await import("../src/agent-session/acpmux/chips/linkStore");
  const { TranscriptReadOnly } = await import("../src/agent-session/acpmux/conversation/readOnly");
  const win = dom.window as unknown as { cmuxAcpmuxActions?: Record<string, (params: unknown) => Promise<unknown>> };
  const reviews: unknown[] = [];
  const host = await rig();
  const element = dom.window.document.getElementById("root")!;
  const cardFor = async (href: string, { readOnly = false } = {}) => {
    resetLinkStore();
    const root = createRoot(element);
    await act(async () =>
      root.render(
        <UiProvider container={element}>
          <TranscriptReadOnly.Provider value={readOnly}>
            <UrlChip href={href}>{href}</UrlChip>
          </TranscriptReadOnly.Provider>
        </UiProvider>,
      ),
    );
    await act(async () => element.querySelector<HTMLElement>("a.cv-chip")!.focus());
    await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
    const card = element.querySelector<HTMLElement>(".cv-link-preview");
    return { card, review: card?.querySelector<HTMLButtonElement>(".cv-link-preview__review") ?? null, root };
  };
  try {
    win.cmuxAcpmuxActions = { "pr.review": async (params) => void reviews.push(params) };
    const pull = await cardFor(URL);
    expect(pull.review?.textContent).toBe("Review");
    // Open keeps its place at the row's end; Review sits before it.
    const head = pull.card!.querySelector(".cv-link-preview__head")!;
    expect(head.lastElementChild?.classList.contains("cv-link-preview__split")).toBe(true);
    await act(async () => pull.review!.click());
    expect(reviews).toEqual([{ url: URL }]);
    await act(async () => pull.root.unmount());

    const issue = await cardFor("https://github.com/manaflow-ai/leo-workspace/issues/77");
    expect(issue.card).not.toBeNull();
    expect(issue.review).toBeNull();
    await act(async () => issue.root.unmount());

    const shared = await cardFor(URL, { readOnly: true });
    expect(shared.card).not.toBeNull();
    expect(shared.review).toBeNull();
    await act(async () => shared.root.unmount());

    delete win.cmuxAcpmuxActions;
    const changelog = await cardFor(URL);
    expect(changelog.card).not.toBeNull();
    expect(changelog.review).toBeNull();
    await act(async () => changelog.root.unmount());
  } finally {
    delete win.cmuxAcpmuxActions;
    host.done();
  }
});
