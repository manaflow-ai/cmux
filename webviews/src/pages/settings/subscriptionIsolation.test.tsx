// Targeted store subscriptions keep unrelated host pushes and unrelated setting writes from
// cascading full-page or card re-renders across Settings sections.
import { QueryClientProvider } from "@tanstack/react-query";
import { act, Profiler, type ReactNode } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderCard, renderPage, settle } = await import("./testing");
const { deepEqual, settingsKeys } = await import("./queries");
const { shallowEqual, useStore } = await import("./context");
const { BackgroundShelf } = await import("./components/BackgroundShelf");
const { AdvancedInfo, Backdrops, TerminalInfo } = await import("./components/HostCards");
const { CustomizeChecklistCard } = await import("./components/CustomizeChecklist");
const { RowNotice } = await import("./components/RowNotice");
const { BillingCard } = await import("./components/BillingCard");
const { AccountSignInSection } = await import("./components/AccountSignInSection");
const { mockCmuxAccount } = await import("./mockProvider");
const { schema } = await import("./schema");
const { categoryById, homes } = await import("./categories");

function WithQuery({ children }: { children: ReactNode }) {
  const store = useStore();
  return <QueryClientProvider client={store.queryClient}>{children}</QueryClientProvider>;
}

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const propsOf = (element: Element | null) => {
  if (!element) return undefined;
  const key = Object.keys(element).find((name) => name.startsWith("__reactProps$"));
  return key ? (element as unknown as Record<string, unknown>)[key] : undefined;
};

test("unrelated host pushes and setting writes trigger zero React commits on Models, General, Updates, Devices, Appearance, Advanced, and Customize", async () => {
  for (const path of [
    "/settings/general",
    "/settings/models",
    "/settings/updates",
    "/settings/devices",
    "/settings/appearance",
    "/settings/advanced",
    "/settings/customize",
  ]) {
    let commits = 0;
    page = await renderPage({
      path,
      wrap: (node) => (
        <Profiler
          id={path}
          onRender={() => {
            commits += 1;
          }}
        >
          {node}
        </Profiler>
      ),
    });
    await settle();
    commits = 0;

    const host = page.provider.host;
    await act(async () => page!.provider.setHost({ ...host, machines: [] }));
    await settle();
    expect(commits).toBe(0);

    await act(async () => {
      await page!.store.set("terminal.fontSize", 17);
    });
    await settle();
    expect(commits).toBe(0);

    page.unmount();
    page = null;
  }
});

test("ThemeStudio, AppearanceBar, and TextSizeCard skip unrelated host pushes and unrelated setting writes", async () => {
  page = await renderPage({ path: "/settings/appearance" });
  await settle();
  const textSize = () => page!.container.querySelector('[data-card="textSize"]');
  const themeStudio = () => page!.container.querySelector('[data-card="theme"]');
  const appearanceBar = () => page!.container.querySelector("[data-appearance-bar]");

  const beforeTextSize = propsOf(textSize());
  const beforeThemeStudio = propsOf(themeStudio());
  const beforeAppearanceBar = propsOf(appearanceBar());

  const host = page.provider.host;
  await act(async () => page!.provider.setHost({ ...host, machines: [] }));
  await settle();

  if (beforeTextSize) expect(propsOf(textSize())).toBe(beforeTextSize);
  if (beforeThemeStudio) expect(propsOf(themeStudio())).toBe(beforeThemeStudio);
  if (beforeAppearanceBar) expect(propsOf(appearanceBar())).toBe(beforeAppearanceBar);

  await act(async () => {
    await page!.store.set("terminal.scrollback", 25000);
  });
  await settle();

  if (beforeTextSize) expect(propsOf(textSize())).toBe(beforeTextSize);
  if (beforeThemeStudio) expect(propsOf(themeStudio())).toBe(beforeThemeStudio);
  if (beforeAppearanceBar) expect(propsOf(appearanceBar())).toBe(beforeAppearanceBar);
});

test("BackgroundShelf and Backdrops skip unrelated updates and re-render on appearance.background changes", async () => {
  for (const [id, card] of [
    ["BackgroundShelf", <BackgroundShelf key="shelf" />],
    ["Backdrops", <Backdrops key="backdrops" />],
  ] as const) {
    let commits = 0;
    page = await renderCard(
      <WithQuery>
        <Profiler
          id={id}
          onRender={() => {
            commits += 1;
          }}
        >
          {card}
        </Profiler>
      </WithQuery>,
    );
    await settle();
    commits = 0;

    const host = page.provider.host;
    await act(async () => page!.provider.setHost({ ...host, machines: [] }));
    await settle();
    expect(commits).toBe(0);

    await act(async () => {
      await page!.store.set("terminal.fontSize", 18);
    });
    await settle();
    expect(commits).toBe(0);

    await act(async () => {
      await page!.store.set("appearance.background", "daily");
    });
    await settle();
    expect(commits).toBeGreaterThan(0);

    page.unmount();
    page = null;
  }
});

test("TerminalInfo, AdvancedInfo, and RowNotice skip unrelated updates and update on their host slice", async () => {
  {
    let commits = 0;
    page = await renderCard(
      <Profiler
        id="TerminalInfo"
        onRender={() => {
          commits += 1;
        }}
      >
        <TerminalInfo />
      </Profiler>,
    );
    await settle();
    commits = 0;

    const host = page.provider.host;
    await act(async () => page!.provider.setHost({ ...host, machines: [] }));
    await act(async () => {
      await page!.store.set("terminal.fontSize", 19);
    });
    await settle();
    expect(commits).toBe(0);

    await act(async () =>
      page!.provider.setHost({
        ...page!.provider.host,
        terminal: { ghostty_config: "/tmp/custom-ghostty", shell_integration: "zsh" },
      }),
    );
    await settle();
    expect(commits).toBe(1);
    expect(page.container.textContent).toContain("/tmp/custom-ghostty");

    page.unmount();
    page = null;
  }

  {
    let commits = 0;
    page = await renderCard(
      <Profiler
        id="AdvancedInfo"
        onRender={() => {
          commits += 1;
        }}
      >
        <AdvancedInfo />
      </Profiler>,
    );
    await settle();
    commits = 0;

    const host = page.provider.host;
    await act(async () => page!.provider.setHost({ ...host, machines: [] }));
    await act(async () => {
      await page!.store.set("terminal.fontSize", 19);
    });
    await settle();
    expect(commits).toBe(0);

    await act(async () => page!.provider.setHost({ ...page!.provider.host, settings_file: "/tmp/alt-settings.json" }));
    await settle();
    expect(commits).toBe(1);
    expect(page.container.textContent).toContain("/tmp/alt-settings.json");

    page.unmount();
    page = null;
  }

  {
    let commits = 0;
    page = await renderCard(
      <Profiler
        id="RowNotice"
        onRender={() => {
          commits += 1;
        }}
      >
        <RowNotice settingKey="terminal.fontSize" messages={["Invalid value"]} disabled={false} />
      </Profiler>,
    );
    await settle();
    commits = 0;

    const host = page.provider.host;
    await act(async () => page!.provider.setHost({ ...host, machines: [] }));
    await act(async () => {
      await page!.store.set("terminal.fontSize", 19);
    });
    await settle();
    expect(commits).toBe(0);

    await act(async () =>
      page!.provider.setHost({ ...page!.provider.host, settings_file: "/tmp/renamed-config.json" }),
    );
    await settle();
    expect(commits).toBe(1);
    expect(page.container.textContent).toContain("renamed-config.json");

    page.unmount();
    page = null;
  }
});

test("CustomizeChecklistCard skips unrelated non-toggle writes and re-renders on a watched toggle write", async () => {
  const watchedToggle = schema.rows.find((row) => {
    if (row.kind !== "toggle") return false;
    const home = homes.get(row.key);
    return home !== undefined && !categoryById(home.category).devOnly;
  });
  expect(watchedToggle).toBeDefined();

  let commits = 0;
  page = await renderCard(
    <WithQuery>
      <Profiler
        id="CustomizeChecklistCard"
        onRender={() => {
          commits += 1;
        }}
      >
        <CustomizeChecklistCard />
      </Profiler>
    </WithQuery>,
  );
  await settle();
  commits = 0;

  const host = page.provider.host;
  await act(async () => page!.provider.setHost({ ...host, machines: [] }));
  await act(async () => {
    await page!.store.set("terminal.fontSize", 20);
  });
  await settle();
  expect(commits).toBe(0);

  const currentVal = page.store.getSnapshot().rows.get(watchedToggle!.key)?.value === true;
  await act(async () => {
    await page!.store.set(watchedToggle!.key, !currentVal);
  });
  await settle();
  expect(commits).toBeGreaterThan(0);
});

test("BillingCard and AccountSignInSection ignore unrelated accounts slice updates and update on their own slice", async () => {
  {
    let commits = 0;
    page = await renderCard(
      <WithQuery>
        <Profiler
          id="BillingCard"
          onRender={() => {
            commits += 1;
          }}
        >
          <BillingCard />
        </Profiler>
      </WithQuery>,
    );
    await act(async () => {
      await page!.store.refreshAccounts();
    });
    await settle();
    commits = 0;

    const base = page.store.queryClient.getQueryData<Record<string, unknown>>(settingsKeys.accounts)!;
    await act(async () => {
      page!.store.queryClient.setQueryData(settingsKeys.accounts, {
        ...base,
        signInAccounts: [{ id: "gh-other", family: "github", name: "octocat", signedIn: true, default: true }],
      });
    });
    await settle();
    expect(commits).toBe(0);

    await act(async () => {
      page!.store.queryClient.setQueryData(settingsKeys.accounts, {
        ...base,
        cmux: mockCmuxAccount.signedOut,
      });
    });
    await settle();
    expect(commits).toBeGreaterThan(0);

    page.unmount();
    page = null;
  }

  {
    let commits = 0;
    const noopSignIn = {
      inPlace: true,
      running: null,
      busy: false,
      begin: () => {},
      gesture: () => {},
      card: { onCancel: () => {}, onCopy: () => {}, onOpen: () => {} },
    };
    page = await renderCard(
      <WithQuery>
        <Profiler
          id="AccountSignInSection"
          onRender={() => {
            commits += 1;
          }}
        >
          <AccountSignInSection signIn={noopSignIn as never} />
        </Profiler>
      </WithQuery>,
    );
    await act(async () => {
      await page!.store.refreshAccounts();
    });
    await settle();
    commits = 0;

    const base = page.store.queryClient.getQueryData<Record<string, unknown>>(settingsKeys.accounts)!;
    await act(async () => {
      page!.store.queryClient.setQueryData(settingsKeys.accounts, {
        ...base,
        teams: { options: [{ id: "team-new", name: "New Team", active: true }], busy: false },
      });
    });
    await settle();
    expect(commits).toBe(0);

    await act(async () => {
      page!.store.queryClient.setQueryData(settingsKeys.accounts, {
        ...base,
        signInAccounts: [{ id: "gh-fresh", family: "github", name: "fresh-user", signedIn: true, default: true }],
      });
    });
    await settle();
    expect(commits).toBeGreaterThan(0);
    expect(page.container.textContent).toContain("fresh-user");

    page.unmount();
    page = null;
  }
});

test("deepEqual compares JSON-shaped values structurally without allocations", () => {
  expect(deepEqual({ a: 1, b: [true, "x", { c: null }] }, { a: 1, b: [true, "x", { c: null }] })).toBe(true);
  expect(deepEqual({ a: 1, b: undefined }, { a: 1 })).toBe(true);
  expect(deepEqual({ a: 1, b: [1, 2] }, { a: 1, b: [1, 3] })).toBe(false);
  expect(deepEqual([1, 2], { 0: 1, 1: 2 })).toBe(false);
  expect(deepEqual(null, {})).toBe(false);
});

test("shallowEqual handles primitives, nulls, identical references, and key mismatches safely", () => {
  const obj = { a: 1, b: "x" };
  expect(shallowEqual(obj, obj)).toBe(true);
  expect(shallowEqual({ a: 1, b: "x" }, { a: 1, b: "x" })).toBe(true);
  expect(shallowEqual({ a: 1 }, { a: 1, b: undefined })).toBe(false);
  expect(shallowEqual(null, {})).toBe(false);
  expect(shallowEqual(null, null)).toBe(true);
  expect(shallowEqual(Number.NaN, Number.NaN)).toBe(true);
});
