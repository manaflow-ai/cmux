import { createMemoryHistory, createRootRoute, createRouter, RouterProvider } from "@tanstack/react-router";
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import type { Root } from "react-dom/client";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(restore);

const { click, settle, ops, changeValue } = await import("./testing");
const { createRoot } = await import("react-dom/client");
const { createMockClient } = await import("./mockProvider");
const { SettingsStore } = await import("./store");
const { SettingsContext } = await import("./context");
const { parseSettingsSearch, stringifySettingsSearch, validateSettingsSearch } = await import("./router");
const { setLocale } = await import("./strings");
const { SlackAccountsCard } = await import("./components/SlackAccountsCard");

const connection = { connected: true, teams: [{ slackTeamId: "T1", name: "Example workspace", cmuxTeamId: "team-1" }] };

async function renderSlack(
  options: {
    path?: string;
    mock?: Parameters<typeof createMockClient>[0];
    setup?: (provider: ReturnType<typeof createMockClient>["provider"]) => void;
  } = {},
) {
  setLocale("en");
  const mock = createMockClient(options.mock);
  options.setup?.(mock.provider);
  const store = new SettingsStore(mock.client);
  await act(async () => await store.start());
  await act(async () => await store.runAccounts({ action: "refresh" }));
  const history = createMemoryHistory({ initialEntries: [options.path ?? "/settings/accounts"] });
  const rootRoute = createRootRoute({
    validateSearch: validateSettingsSearch,
    component: () => <SlackAccountsCard />,
  });
  const router = createRouter({
    routeTree: rootRoute,
    history,
    parseSearch: parseSettingsSearch,
    stringifySearch: stringifySettingsSearch,
  });
  const container = document.createElement("div");
  document.body.append(container);
  let root: Root | null = null;
  await act(async () => {
    root = createRoot(container);
    root.render(
      <SettingsContext.Provider value={{ store, router }}>
        <RouterProvider router={router} />
      </SettingsContext.Provider>,
    );
  });
  await settle();
  return {
    provider: mock.provider,
    store,
    container,
    history,
    unmount() {
      act(() => root?.unmount());
      container.remove();
      store.dispose();
      mock.close();
    },
  };
}

test("Slack card connects Slack in the browser and disconnects the returned workspace", async () => {
  const page = await renderSlack({ path: "/settings/accounts" });
  try {
    const row = () => page.container.querySelector('[data-card="slack-connection"]')!;
    const button = () => row().querySelector("button")!;
    expect(button().textContent).toBe("Connect Slack");
    await click(button());
    expect(ops(page.provider, "cmux.settings.slack.request")).toContainEqual({ method: "POST" });
    expect(ops(page.provider, "cmux.settings.slack.open")).toHaveLength(1);
    page.provider.slack = connection;
    await click(button());
    expect(row().textContent).toContain("Example workspace");
    expect(row().textContent).toContain("Slack connected.");
    expect(button().textContent).toBe("Disconnect");
    await click(button());
    expect(button().textContent).toBe("Connect Slack");
  } finally {
    page.unmount();
  }
});

test("palette route starts the same connection once and consumes its intent", async () => {
  const page = await renderSlack({ path: "/settings/accounts?slack=connect&open=unique-invocation" });
  try {
    await settle();
    expect(
      ops(page.provider, "cmux.settings.slack.request").filter(
        (params) => (params as { method: string }).method === "POST",
      ),
    ).toHaveLength(1);
    expect(page.history.location.href).not.toContain("slack=connect");
    expect(page.container.textContent).toContain("Finish connecting in your browser");
  } finally {
    page.unmount();
  }
});

test("OAuth callback reads the server and confirms without trusting the URL's team name", async () => {
  const page = await renderSlack({
    path: "/settings/accounts?slack=connected&open=callback&team=Untrusted",
    setup(provider) {
      provider.slack = connection;
    },
  });
  try {
    expect(page.container.textContent).toContain("Example workspace");
    expect(page.container.textContent).toContain("Slack connected.");
    expect(page.container.textContent).not.toContain("Untrusted");
    expect(ops(page.provider, "cmux.settings.slack.open")).toHaveLength(0);
  } finally {
    page.unmount();
  }
});

test("signed out state is calm with no red alert, Refresh, or own-bot button", async () => {
  const page = await renderSlack({
    path: "/settings/accounts",
    mock: { failing: { "cmux.settings.slack.request": "slack.unauthorized" } },
  });
  try {
    const row = page.container.querySelector('[data-card="slack-connection"]')!;
    expect(row.textContent).toContain("Sign in to cmux first to connect to Slack");
    expect(row.querySelector('[role="alert"]')).toBeNull();
    expect(row.querySelector("button")).toBeNull();
  } finally {
    page.unmount();
  }
});

test("failed connection read shows an actionable error", async () => {
  const page = await renderSlack({
    path: "/settings/accounts",
    mock: { failing: { "cmux.settings.slack.request": "slack.network_error" } },
  });
  try {
    const row = page.container.querySelector('[data-card="slack-connection"]')!;
    expect(row.querySelector('[role="alert"]')).not.toBeNull();
    expect(row.querySelector("button")?.textContent).toBe("Refresh");
  } finally {
    page.unmount();
  }
});

test("own bot door: name and pasted token create the app, open Allow, and leave no token behind", async () => {
  const page = await renderSlack({ path: "/settings/accounts" });
  try {
    const card = () => page.container.querySelector('[data-card="slack-connection"]')!;
    await click(card().querySelector('[data-slack-action="own-bot"]')!);
    const [nameField, tokenField] = [...card().querySelectorAll<HTMLInputElement>("form input")];
    expect(tokenField!.type).toBe("password");
    const create = () => card().querySelector<HTMLButtonElement>('[data-slack-action="create"]')!;
    expect(create().disabled).toBe(true);
    await changeValue(nameField!, "Acme");
    await changeValue(tokenField!, "xoxb-not-a-config-token");
    await click(create());
    expect(card().querySelector('[role="alert"]')?.textContent).toContain("Slack did not accept that token");
    expect(ops(page.provider, "cmux.settings.slack.create_app")).toHaveLength(0);
    await changeValue(tokenField!, "xoxe.xoxp-1-AAAAAAAAAAAA");
    await click(create());
    expect(ops(page.provider, "cmux.settings.slack.create_app")).toEqual([
      { configToken: "xoxe.xoxp-1-AAAAAAAAAAAA", name: "Acme" },
    ]);
    expect(ops(page.provider, "cmux.settings.slack.open")).toEqual([
      { url: "https://platform.example/v1/slack/apps/r0/install?ticket=example" },
    ]);
    expect(card().textContent).toContain("Finish connecting in your browser");
    expect(card().querySelector("form")).toBeNull();
    expect(card().innerHTML).not.toContain("xoxe.xoxp");
  } finally {
    page.unmount();
  }
});

test("own bot door links to where Slack shows the token", async () => {
  const page = await renderSlack({ path: "/settings/accounts" });
  try {
    const card = page.container.querySelector('[data-card="slack-connection"]')!;
    await click(card.querySelector('[data-slack-action="own-bot"]')!);
    const link = [...card.querySelectorAll("form button")].find((b) => b.textContent === "api.slack.com/apps")!;
    await click(link);
    expect(ops(page.provider, "cmux.settings.slack.open")).toEqual([{ url: "https://api.slack.com/apps" }]);
  } finally {
    page.unmount();
  }
});

test("a connected Slack shows the Chief's awake allowance and resets it to the default", async () => {
  const page = await renderSlack({
    path: "/settings/accounts",
    setup(provider) {
      provider.slack = connection;
      provider.slackAllowance = 3600;
    },
  });
  try {
    await settle();
    const card = () => page.container.querySelector('[data-card="slack-awake"]')!;
    expect(card().textContent).toContain("Slack awake time");
    expect(card().textContent).toContain("Others can keep your Chief awake 1 h a day.");
    expect(card().textContent).toContain("Nobody has woken your Chief from Slack today.");
    const reset = [...card().querySelectorAll("button")].find((b) => b.textContent === "Use default")!;
    await click(reset);
    expect(ops(page.provider, "cmux.settings.slack.awake")).toEqual([{}, { allowance_seconds: null }]);
    expect(card().textContent).toContain("Others can keep your Chief awake 2 h a day.");
    expect([...card().querySelectorAll("button")].some((b) => b.textContent === "Use default")).toBe(false);
  } finally {
    page.unmount();
  }
});

test("a disconnected Slack never asks for the awake allowance", async () => {
  const page = await renderSlack({ path: "/settings/accounts" });
  try {
    await settle();
    expect(page.container.querySelector('[data-card="slack-awake"]')).toBeNull();
    expect(ops(page.provider, "cmux.settings.slack.awake")).toHaveLength(0);
  } finally {
    page.unmount();
  }
});
