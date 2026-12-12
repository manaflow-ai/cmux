// A change in flight in a Settings card disables its rows' controls and draws no row again (visible-
// only rule 2): a harness's accounts (a routing switch), the Customization Library (a switch),
// Shared Links (a Revoke) and Channels (a Switch or Go Back). The controls sit in a disabled fieldset
// (cardWindow.ts cardBusy, ProviderAccounts' BusyControls, ChannelsCard's SwitchWaits), so the
// browser disables them with no React render of a row. Each
// test holds the change until it lets it answer, so only `busy` changes, on and off, and counts the
// rows React's commits touched (test/support/commitRenders.ts). It also checks every row control:
// the ones a change waits for match `:disabled` and fire nothing, and the ones that never waited
// (an account's rename field and its Cancel) stay usable. Each waiting button also says
// aria-disabled="true" until the change answers (cardWindow.ts useWaitingControls), so Chromium's
// accessibility tree drops `focusable` from it (test/settings-busy-ax-browser.test.ts), with no row
// render either.
import { act, type ReactNode } from "react";
import { afterAll, afterEach, expect, setSystemTime, test } from "bun:test";
import { QueryClientProvider } from "@tanstack/react-query";
import { installDom } from "./testDom";
import type { ProviderAccount } from "./ops";
import type { Rendered } from "./testing";
import { installVirtualSizes } from "../../../test/support/virtualSizes";
import { installCardRects, settingsCardSizes } from "../../../test/support/settingsCardSizes";
import { importWithDom } from "../../../test/support/importWithDom";
const { manyShares } = await importWithDom(() => import("../../../test/support/settingsCardFixtures"));
const { mockGoBack } = await importWithDom(() => import("./mockChannels"));
const { rowRenders } = await importWithDom(() => import("../../../test/support/commitRenders"));

const restore = installDom();
afterAll(async () => {
  setSystemTime();
  await restore();
});
installVirtualSizes({ HTMLElement: globalThis.window.HTMLElement }, settingsCardSizes);
installCardRects({ HTMLElement: globalThis.window.HTMLElement });
const { changeValue, click, renderCard, run, settle } = await import("./testing");
const { useStore } = await import("./context");
const { HarnessesCard } = await import("./components/HarnessesCard");
const { CustomizeLibraryCard } = await import("./components/CustomizeLibraryCard");
const { SharedLinksCard } = await import("./components/SharedLinksCard");
const { ChannelsCard } = await import("./components/ChannelsCard");
const { mockLongLibrary } = await import("./mockLibrary");

function WithQuery({ children }: { children: ReactNode }) {
  const store = useStore();
  return (
    <QueryClientProvider client={store.queryClient}>
      <main className="content">{children}</main>
    </QueryClientProvider>
  );
}

const NOW = new Date(2026, 10, 18, 10, 0).getTime();
setSystemTime(new Date(NOW));

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const disabled = (element: Element) => element.matches(":disabled");
const controls = (within: ParentNode) => [...within.querySelectorAll<HTMLElement>("button, input, select, textarea")];
const marked = (element: Element) => element.getAttribute("aria-disabled") === "true";
/** A change the test lets answer: `answer()` resolves it with `value`. */
function held<T>(value: T) {
  let answer: () => void = () => {};
  let calls = 0;
  return {
    run: () => {
      calls += 1;
      return new Promise<T>((resolve) => (answer = () => resolve(value)));
    },
    answer: () => answer(),
    calls: () => calls,
  };
}

const account = (id: string, name: string, extra: Partial<ProviderAccount> = {}): ProviderAccount => ({
  id,
  family: "codex",
  name,
  home: `~/.cmux/accounts/${id}`,
  defaultHome: "~/.codex",
  shadowOf: null,
  signedIn: true,
  plan: "pro",
  email: `${id}@example.com`,
  enabled: true,
  builtin: false,
  ...extra,
});

test("a harness's accounts: a routing change in flight disables every gesture control, keeps the rename field and its Cancel usable, and draws no row", async () => {
  page = await renderCard(<HarnessesCard />);
  await settle();
  const accounts = [
    account("codex-login", "ChatGPT", { home: null, builtin: true }),
    account("codex-2", "ChatGPT 2", { shadowOf: "codex-login" }),
    account("codex-3", "ChatGPT 3", { signedIn: false }),
  ];
  await act(async () => page!.provider.setHarnesses({ ...page!.provider.harnesses, accounts }));
  await settle();
  const selector = '[data-card="harnesses"] [data-harness="codex"] [data-account]';
  const rows = () => [...page!.container.querySelectorAll<HTMLElement>(selector)];
  expect(rows().length).toBe(3);
  // The first account's rename is open before the change starts.
  await click(rows()[0]!.querySelector('[data-account-action="rename"]')!);
  const renameForm = () => rows()[0]!.querySelector<HTMLFormElement>("[data-account-rename]");
  expect(renameForm()).not.toBeNull();

  const change = held({ ok: true as const, value: undefined });
  page.store.runHarnesses = change.run;
  const renders = rowRenders();
  renders.begin(page.container, selector);
  await click(rows()[1]!.querySelector('[role="switch"]')!);
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(change.calls()).toBe(1);

  // Waits for the change: every gesture button, every routing switch and the rename's Save.
  const waits = rows().flatMap((row) => [
    ...row.querySelectorAll("[data-account-action]"),
    ...row.querySelectorAll('[role="switch"]'),
  ]);
  const save = renameForm()!.querySelector<HTMLButtonElement>('button[type="submit"]')!;
  expect(waits.length).toBeGreaterThan(6);
  expect([...waits, save].every(disabled)).toBe(true);
  expect([...waits, save].every(marked)).toBe(true);
  // Never waited: the rename field and its Cancel; nothing else in a row is a control.
  const field = renameForm()!.querySelector<HTMLInputElement>("input")!;
  const cancel = [...renameForm()!.querySelectorAll("button")].find((button) => button.type === "button")!;
  const usable: HTMLElement[] = [field, cancel];
  expect(usable.some(disabled)).toBe(false);
  expect(usable.some(marked)).toBe(false);
  const all = rows().flatMap(controls);
  // The Switch's hidden form input waits with its switch.
  const hidden = all.filter((one) => one instanceof window.HTMLInputElement && one !== field);
  expect(all.filter((one) => !usable.includes(one) && !hidden.includes(one)).every(disabled)).toBe(true);
  expect(hidden.every(disabled)).toBe(true);

  // A waiting control fires nothing; the usable ones work.
  await click(rows()[2]!.querySelector('[role="switch"]')!);
  await click(rows()[2]!.querySelector('[data-account-action="signIn"]')!);
  expect(change.calls()).toBe(1);
  await changeValue(field, "Work");
  expect(renameForm()!.querySelector("input")!.value).toBe("Work");
  await click(cancel);
  expect(renameForm()).toBeNull();

  // The change answers with the same accounts: the controls come back, and no row draws.
  renders.begin(page.container, selector);
  await act(async () => change.answer());
  await settle();
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(rows().flatMap(controls).some(disabled)).toBe(false);
  expect(rows().flatMap(controls).some(marked)).toBe(false);
});

test("a harness's accounts: a rename cancelled while a change is in flight brings back a Rename that waits and says so, then gives it back on answer, with no row drawn by the change", async () => {
  page = await renderCard(<HarnessesCard />);
  await settle();
  const accounts = [
    account("codex-login", "ChatGPT", { home: null, builtin: true }),
    account("codex-2", "ChatGPT 2", { shadowOf: "codex-login" }),
    account("codex-3", "ChatGPT 3", { signedIn: false }),
  ];
  await act(async () => page!.provider.setHarnesses({ ...page!.provider.harnesses, accounts }));
  await settle();
  const selector = '[data-card="harnesses"] [data-harness="codex"] [data-account]';
  const rows = () => [...page!.container.querySelectorAll<HTMLElement>(selector)];
  const renameOf = (row: number) => rows()[row]!.querySelector<HTMLButtonElement>('[data-account-action="rename"]');
  const renameForm = () => rows()[1]!.querySelector<HTMLFormElement>("[data-account-rename]");
  // The second account's rename is open (its Rename unmounted) before the change starts.
  await click(renameOf(1)!);
  expect(renameOf(1)).toBeNull();

  const change = held({ ok: true as const, value: undefined });
  page.store.runHarnesses = change.run;
  const renders = rowRenders();
  renders.begin(page.container, selector);
  // Another account's routing switch starts the change.
  await click(rows()[2]!.querySelector('[role="switch"]')!);
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(change.calls()).toBe(1);

  // Cancel while it waits: the row's Rename mounts again, into a change it never saw.
  const cancel = [...renameForm()!.querySelectorAll("button")].find((button) => button.type === "button")!;
  await click(cancel);
  expect(renameForm()).toBeNull();
  const rename = renameOf(1)!;
  expect(rename).not.toBeNull();
  expect(disabled(rename)).toBe(true);
  expect(marked(rename)).toBe(true);
  // Every gesture control of every row waits and says so, the remounted one included.
  const waits = () =>
    rows().flatMap((row) => [
      ...row.querySelectorAll<HTMLElement>("[data-account-action]"),
      ...row.querySelectorAll<HTMLElement>('[role="switch"]'),
    ]);
  expect(waits().every(disabled)).toBe(true);
  expect(waits().filter((one) => !marked(one))).toEqual([]);
  await click(rename);
  expect(renameForm()).toBeNull();
  expect(change.calls()).toBe(1);

  // The change answers with the same accounts: no row draws, and the mark comes off the remounted
  // Rename as off every other control.
  renders.begin(page.container, selector);
  await act(async () => change.answer());
  await settle();
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(renameOf(1)).toBe(rename);
  expect(disabled(rename)).toBe(false);
  expect(marked(rename)).toBe(false);
  expect(rows().flatMap(controls).some(disabled)).toBe(false);
  expect(rows().flatMap(controls).some(marked)).toBe(false);
});

test("Customization Library: a switch's change in flight disables every row control and draws no row, on and off", async () => {
  page = await renderCard(
    <WithQuery>
      <CustomizeLibraryCard />
    </WithQuery>,
    { setup: (provider) => (provider.library = mockLongLibrary(1_000)) },
  );
  await settle();
  const selector = '[data-card="customizeLibrary"] [data-library-entry]';
  const rows = () => [...page!.container.querySelectorAll<HTMLElement>(selector)];
  expect(rows().length).toBeGreaterThan(20);
  // A button disabled for its own reason (the first entry's Move Up, the last's Move Down).
  const own = (one: HTMLElement) => (one as HTMLButtonElement).disabled;
  const change = held({ library: null, refusal: null });
  page.store.customizeLibrary = change.run;

  const renders = rowRenders();
  renders.begin(page.container, selector);
  await click(page.container.querySelector(`${selector}[data-index="5"] [role="switch"]`)!);
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(change.calls()).toBe(1);
  // Every control in a row waits (Move Up, Move Down, Remove, the switch): none stays usable.
  const all = rows().flatMap(controls);
  expect(all.length).toBeGreaterThan(rows().length * 4 - 1);
  expect(all.every(disabled)).toBe(true);
  expect(all.filter((one) => one instanceof window.HTMLButtonElement).every(marked)).toBe(true);
  await click(page.container.querySelector(`${selector}[data-index="7"] [role="switch"]`)!);
  await click(page.container.querySelector(`${selector}[data-index="7"] [data-library-action="down"]`)!);
  expect(change.calls()).toBe(1);

  renders.begin(page.container, selector);
  await act(async () => change.answer());
  await settle();
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(
    rows()
      .flatMap(controls)
      .every((one) => disabled(one) === own(one)),
  ).toBe(true);
  expect(rows().flatMap(controls).some(marked)).toBe(false);
});

test("Shared Links: a revoke in flight disables every Revoke and draws no row, on and off", async () => {
  page = await renderCard(
    <WithQuery>
      <SharedLinksCard />
    </WithQuery>,
    { setup: (provider) => (provider.shares = manyShares(1_000, NOW)) },
  );
  await settle();
  const selector = '[data-card="sharedLinks"] [data-shared-link]';
  const rows = () => [...page!.container.querySelectorAll<HTMLElement>(selector)];
  const revokes = () => rows().map((row) => row.querySelector('[data-shared-link-action="revoke"]')!);
  expect(rows().length).toBeGreaterThan(20);
  const change = held(null);
  page.store.revokeShares = change.run;

  const renders = rowRenders();
  renders.begin(page.container, selector);
  await click(revokes()[5]!);
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(change.calls()).toBe(1);
  // Revoke is a row's only control, and it waits.
  expect(rows().flatMap(controls)).toEqual(revokes() as HTMLElement[]);
  expect(revokes().every(disabled)).toBe(true);
  expect(revokes().every(marked)).toBe(true);
  await click(revokes()[6]!);
  expect(change.calls()).toBe(1);

  renders.begin(page.container, selector);
  await act(async () => change.answer());
  await settle();
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(revokes().some(disabled)).toBe(false);
  expect(revokes().some(marked)).toBe(false);
});

const channelRows = '[data-card="channels"] [data-channel-build]';

test("Channels: a Go Back in flight disables every build's Switch, keeps every link usable, and draws no build row, on and off", async () => {
  page = await renderCard(
    <WithQuery>
      <ChannelsCard />
    </WithQuery>,
    { setup: (provider) => (provider.channelSwitch = mockGoBack) },
  );
  await settle();
  await run(() => page!.store.set("updates.channel", "nightly"));
  await settle();
  const rows = () => [...page!.container.querySelectorAll<HTMLElement>(channelRows)];
  const switches = () => rows().flatMap((row) => [...row.querySelectorAll<HTMLElement>("[data-channel-switch-build]")]);
  const links = () => rows().flatMap((row) => [...row.querySelectorAll<HTMLAnchorElement>("a[href]")]);
  expect(rows().length).toBeGreaterThan(5);
  expect(switches().length).toBeGreaterThan(5);
  expect(links().length).toBeGreaterThan(5);
  expect(switches().some(disabled)).toBe(false);
  const change = held(null);
  page.store.channelsGoBack = change.run;
  const switched = held(null);
  page.store.channelsSwitchBuild = switched.run;

  // The Go Back is the way back's row, not a build row: no build row runs it.
  const renders = rowRenders();
  renders.begin(page.container, channelRows);
  await click(page.container.querySelector("[data-channel-go-back]")!);
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(change.calls()).toBe(1);
  // A build row's Switch waits; its links and PRs disclosure toggle never did.
  const prToggles = rows().flatMap((row) => [...row.querySelectorAll<HTMLElement>("[data-channel-prs-toggle]")]);
  const nonToggleControls = rows()
    .flatMap(controls)
    .filter((one) => !one.hasAttribute("data-channel-prs-toggle"));
  expect(nonToggleControls.length).toBe(switches().length);
  expect(nonToggleControls.every((one, index) => one === switches()[index])).toBe(true);
  expect(prToggles.some(disabled)).toBe(false);
  expect(switches().every(disabled)).toBe(true);
  // Each one also says so itself, so Chromium's accessibility tree drops `focusable` from it.
  expect(switches().every((one) => one.getAttribute("aria-disabled") === "true")).toBe(true);
  await click(switches()[0]!);
  expect(switched.calls()).toBe(0);
  expect(change.calls()).toBe(1);
  expect(links().some((link) => link.closest("fieldset") !== null)).toBe(false);
  let followed = 0;
  const link = links()[0]!;
  link.addEventListener("click", (event) => {
    event.preventDefault();
    followed += 1;
  });
  await click(link);
  expect(followed).toBe(1);

  renders.begin(page.container, channelRows);
  await act(async () => change.answer());
  await settle();
  expect(renders.end()).toMatchObject({ rerendered: 0, added: 0 });
  expect(switches().some(disabled)).toBe(false);
  expect(switches().some((one) => one.hasAttribute("aria-disabled"))).toBe(false);
});

test("Channels: a build's Switch in flight draws its own row alone, on and off", async () => {
  page = await renderCard(
    <WithQuery>
      <ChannelsCard />
    </WithQuery>,
  );
  await settle();
  const rows = () => [...page!.container.querySelectorAll<HTMLElement>(channelRows)];
  const switches = () => rows().flatMap((row) => [...row.querySelectorAll<HTMLElement>("[data-channel-switch-build]")]);
  expect(rows().length).toBeGreaterThan(5);
  const change = held(null);
  page.store.channelsSwitchBuild = change.run;
  const row = page.container.querySelector<HTMLElement>('[data-channel="dev"] [data-channel-build="3422"]')!;

  const renders = rowRenders();
  renders.begin(page.container, channelRows);
  await click(row.querySelector("[data-channel-switch-build]")!);
  // The clicked row shows its spinner; no other build row draws.
  expect(renders.end()).toMatchObject({ rerendered: 1, added: 0 });
  expect(row.dataset.running).toBe("");
  expect(switches().every(disabled)).toBe(true);
  await click(switches()[0]!);
  expect(change.calls()).toBe(1);

  renders.begin(page.container, channelRows);
  await act(async () => change.answer());
  await settle();
  expect(renders.end()).toMatchObject({ rerendered: 1, added: 0 });
  expect(row.dataset.running).toBeUndefined();
  expect(switches().some(disabled)).toBe(false);
});
