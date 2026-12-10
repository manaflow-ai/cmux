// A section visited again draws its cards' last host answers in its first frame (useCardMemory),
// not their loading lines: each card's mount read still runs and replaces what shows. Before, every
// visit showed "Checking..." or an empty card until the host answered, then the section shifted.
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, ops, renderPage, settle } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

async function visit(path: string): Promise<void> {
  await act(async () => page!.history.push(path));
  await settle();
}

const never = () => new Promise<never>(() => {});

test("Developer visited again shows its tokens while the read runs, not the checking line", async () => {
  page = await renderPage({ path: "/settings/developer" });
  await settle();
  const checking = () => page!.container.querySelector("[data-tokens-checking]");
  expect(checking()).toBeNull();
  const shown = page.container.querySelector('[data-card="developerTokens"]')!.textContent;

  await visit("/settings/general");
  // The host does not answer the next read: what shows is what the card remembered.
  page.store.runTokens = never;
  await visit("/settings/developer");
  expect(checking()).toBeNull();
  expect(page.container.querySelector('[data-card="developerTokens"]')!.textContent).toBe(shown);
});

test("a first visit still shows the checking line until the host answers", async () => {
  page = await renderPage({ path: "/settings/general" });
  page.store.runTokens = never;
  await visit("/settings/developer");
  expect(page.container.querySelector("[data-tokens-checking]")).not.toBeNull();
});

test("the host's fresh answer replaces what the card remembered", async () => {
  page = await renderPage({ path: "/settings/developer" });
  await settle();
  const card = () => page!.container.querySelector('[data-card="developerTokens"]')!;
  const first = page.provider.tokens.tokens[0]!.name;
  expect(card().textContent).toContain(first);

  await visit("/settings/general");
  page.provider.tokens = { ...page.provider.tokens, tokens: page.provider.tokens.tokens.slice(1) };
  const runTokens = page.store.runTokens.bind(page.store);
  let answer = () => {};
  const held = new Promise<void>((resolve) => (answer = resolve));
  page.store.runTokens = async (run) => {
    await held;
    return runTokens(run);
  };
  await visit("/settings/developer");
  expect(card().textContent).toContain(first);
  await act(async () => answer());
  await settle();
  expect(card().textContent).not.toContain(first);
});

test("after a sign-out a card waits for its own read: it never shows the last account's answer", async () => {
  // Accounts first, so the tokens below are remembered for the signed-in account.
  page = await renderPage({ path: "/settings/accounts" });
  await settle();
  expect(page.store.getSnapshot().accounts?.cmux.name).toBeTruthy();
  await visit("/settings/developer");
  expect(page.container.querySelector("[data-tokens-checking]")).toBeNull();
  await visit("/settings/general");
  await act(async () => void (await page!.store.runAccounts({ action: "cmux.signOut" })));
  await settle();
  page.store.runTokens = never;
  await visit("/settings/developer");
  expect(page.container.querySelector("[data-tokens-checking]")).not.toBeNull();
});

test("Worktree Setup visited again shows the saved recipe at once, locked until its read answers", async () => {
  page = await renderPage({ path: "/settings/agents" });
  await settle();
  const card = () => page!.container.querySelector<HTMLElement>('[data-card="worktreeSetup"]')!;
  const setup = () => card().querySelector<HTMLTextAreaElement>('[data-worktree-field="setup"] textarea')!;
  await changeValue(setup() as unknown as HTMLInputElement, "bun install --frozen-lockfile");
  await click(card().querySelector<HTMLButtonElement>('[data-worktree="save"]')!);
  expect(ops(page.provider, "cmux.settings.worktree.save")).toHaveLength(1);
  expect(setup().value).toBe("bun install --frozen-lockfile");

  await visit("/settings/general");
  let answer = () => {};
  page.provider.worktreeReadHold = new Promise<void>((resolve) => (answer = resolve));
  await visit("/settings/agents");
  // The remembered recipe shows, but nothing can be edited before the project's own read answers:
  // an edit then would be replaced by that answer.
  expect(setup().value).toBe("bun install --frozen-lockfile");
  expect(setup().disabled).toBe(true);

  await act(async () => answer());
  await settle();
  expect(setup().value).toBe("bun install --frozen-lockfile");
  expect(setup().disabled).toBe(false);
});
