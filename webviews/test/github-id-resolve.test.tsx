// l10n-allow-file: test fixture replies, not shipped UI.
// Leo 2026-12-05: "i feel like we're not heuristic-ing the github links and previews well enough
// sometimes?", and of leaving a bare id unlinked: "nah i tnink we can find better solulus". A run
// or a commit a reply names links at once where its words point (proseIds.ts), then moves in place
// to the repository the host finds it in (`github.resolve`, chips/githubIdStore.ts).
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { act } from "react";
import { importWithDom } from "./support/importWithDom";

const { UiProvider } = await importWithDom(() => import("../src/ui/UiProvider"));
const { VirtualTranscript } = await importWithDom(() => import("../src/agent-session/acpmux/App"));
const { setChipHost } = await importWithDom(() => import("../src/agent-session/acpmux/chips/host"));
const { resetLinkStore } = await importWithDom(() => import("../src/agent-session/acpmux/chips/linkStore"));
const store = await importWithDom(() => import("../src/agent-session/acpmux/chips/githubIdStore"));
const { useDom } = await importWithDom(() => import("./support/unknownWrite"));

const dom = useDom();
beforeAll(() => {
  // The list engine schedules its frames on the pages clock: jsdom has one, Buns global does not.
  Object.assign(globalThis, {
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: window.requestAnimationFrame.bind(window),
    cancelAnimationFrame: window.cancelAnimationFrame.bind(window),
  });
  Object.defineProperty(window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 10_000 });
  Object.defineProperty(window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
});
afterEach(() => setChipHost(undefined));
afterAll(() => {
  const g = globalThis as { getComputedStyle?: unknown; requestAnimationFrame?: unknown; cancelAnimationFrame?: unknown };
  delete g.getComputedStyle;
  delete g.requestAnimationFrame;
  delete g.cancelAnimationFrame;
});

const FOLDER = "acme/workspace";
const CMUX = "manaflow-ai/cmux";
const RUN = "47442234064";
const runUrl = (repo: string) => `https://github.com/${repo}/actions/runs/${RUN}`;

type Row = import("../src/agent-session/acpmux/model").AcpmuxRow;
let at = 0;
const row = (kind: string, fields: Partial<Row> = {}): Row => ({ id: `r${++at}`, version: 1, at, kind, ...fields });

/// Renders one reply in a chat whose folder's repository is FOLDER; the host's resolver says the
/// id is in `found` (repositories), and nothing else answers.
async function render(text: string, found: readonly string[] | "nothing") {
  resetLinkStore();
  store.resetIdResolutions();
  const asked: Record<string, unknown>[] = [];
  setChipHost(async (method, params) => {
    if (method !== "github.resolve") return {};
    asked.push(params);
    if (found === "nothing") return undefined;
    const repos = params.repos as string[];
    return {
      candidates: found
        .filter((repo) => repos.includes(repo))
        .map((repo) => ({
          repo,
          url: params.kind === "run" ? runUrl(repo) : `https://github.com/${repo}/commit/${String(params.id)}`,
          title: "Nightly macOS build",
        })),
      unknown: [],
    };
  });
  const element = dom.host();
  await dom.render(
    <UiProvider container={element}>
      <VirtualTranscript
        rows={[row("user", { text: "What broke?" }), row("assistant", { text })]}
        onToggleActivity={() => {}}
        expanded={new Set()}
        githubRepository={FOLDER}
      />
    </UiProvider>,
  );
  for (let pass = 0; pass < 10; pass++) await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  const links = () =>
    [...element.querySelectorAll<HTMLAnchorElement>("a[href^='https://github.com/']")]
      .filter((a) => !a.closest(".cv-user"))
      .map((a) => a.getAttribute("href"));
  return { asked, links };
}

test("Leo's case: run 47442234064 in a workspace chat moves to manaflow-ai/cmux", async () => {
  const view = await render(`Nightly run ${RUN} failed.`, [CMUX]);
  // One ask: the heuristic's repository first, then the ones the app knows.
  expect(view.asked).toEqual([{ kind: "run", id: RUN, repos: [FOLDER, CMUX] }]);
  expect(view.links()).toEqual([runUrl(CMUX)]);
});

test("the heuristic's link stays when its repository has the id, or nobody answers", async () => {
  expect((await render(`Nightly run ${RUN} failed.`, [FOLDER, CMUX])).links()).toEqual([runUrl(FOLDER)]);
  expect((await render(`Nightly run ${RUN} failed.`, "nothing")).links()).toEqual([runUrl(FOLDER)]);
});

test("a build is always the nightly's: nothing is asked", async () => {
  const view = await render("Nightly build 4744223406401 is out.", [FOLDER]);
  expect(view.asked).toEqual([]);
});

test("one ask per id for the page's life", async () => {
  const view = await render(`Run ${RUN} failed, then run ${RUN} failed again.`, [CMUX]);
  expect(view.asked.length).toBe(1);
  expect(view.links()).toEqual([runUrl(CMUX), runUrl(CMUX)]);
});

test("candidates: the heuristic's first, no repeats, no invalid names, at most MAX_REPOS", () => {
  expect(store.candidateRepositories("o/a", ["O/A", undefined, "-/-", "../x", "o/b"])).toEqual(["o/a", "o/b"]);
  const many = Array.from({ length: 10 }, (_, i) => `o/r${i}`);
  expect(store.candidateRepositories(undefined, many).length).toBe(store.MAX_REPOS);
});

test("an answer moves the link only off a repository that does not have it", () => {
  const href = runUrl(FOLDER);
  const found = (repo: string) => ({ repo, url: runUrl(repo) });
  expect(store.resolvedHref(href, undefined)).toBe(href);
  expect(store.resolvedHref(href, { candidates: [], unknown: [] })).toBe(href);
  expect(store.resolvedHref(href, { candidates: [found(CMUX)], unknown: [] })).toBe(runUrl(CMUX));
  // A rate-limited read of its own repository is no "not here".
  expect(store.resolvedHref(href, { candidates: [found(CMUX)], unknown: [FOLDER] })).toBe(href);
  expect(store.resolvedHref(href, { candidates: [found(CMUX), found(FOLDER)], unknown: [] })).toBe(href);
});
