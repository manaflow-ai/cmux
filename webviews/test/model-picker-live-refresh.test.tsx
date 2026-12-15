// l10n-allow-file: test fixtures.
// The model picker's Refresh models (cx-ncc.48): it re-probes the agents' live model lists
// (`_acpmux/models {refresh: true}`, the pane's `models.refresh` action) and the open picker lists
// what came back. A host that does not serve `models.catalog` (the app today) keeps the bundled
// catalog; that is not a failed refresh.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import type { HarnessCatalog } from "../src/agent-session/acpmux/catalog";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "CSSStyleSheet",
  "DocumentFragment",
  "SVGElement",
  "HTMLTemplateElement",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    ShadowRoot: dom.window.ShadowRoot,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    CSSStyleSheet: dom.window.CSSStyleSheet,
    DocumentFragment: dom.window.DocumentFragment,
    SVGElement: dom.window.SVGElement,
    HTMLTemplateElement: dom.window.HTMLTemplateElement,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  const win = dom.window as unknown as Record<string, unknown>;
  delete win.webkit;
  delete win.cmuxAcpmuxActions;
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("a probe failure is shown as checking while a catalog refresh is in flight", async () => {
  const { createRoot } = await import("react-dom/client");
  const { QueryClientProvider } = await import("@tanstack/react-query");
  const { createPaneQueryClient, harnessCatalogKey, HarnessCatalogCache, useHarnessCatalog } =
    await import("../src/agent-session/acpmux/catalog");
  const stale: HarnessCatalog = [
    {
      id: "codex",
      name: "Codex",
      models: [{ id: "gpt-5", name: "GPT-5" }],
      unavailable: "timed out",
      probeFailed: true,
    },
  ];
  let finish!: (entries: typeof stale) => void;
  const pending = new Promise<typeof stale>((resolve) => {
    finish = resolve;
  });
  const client = { harnesses: async () => pending };
  const queryClient = createPaneQueryClient();
  queryClient.setQueryData(harnessCatalogKey(1, "/project"), stale, { updatedAt: 0 });
  const cache = new HarnessCatalogCache(() => undefined);
  function Pane() {
    const catalog = useHarnessCatalog({ id: 1, client }, [], cache, "/project");
    return <span>{catalog[0]?.checking ? "checking" : (catalog[0]?.unavailable ?? "ready")}</span>;
  }
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={queryClient}>
        <Pane />
      </QueryClientProvider>,
    );
  });
  expect(host.textContent).toBe("checking");

  await act(async () => {
    finish([{ id: "codex", name: "Codex", models: [{ id: "gpt-5", name: "GPT-5" }] }]);
    await queryClient.refetchQueries({ queryKey: harnessCatalogKey(1, "/project") }, { cancelRefetch: false });
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(host.textContent).toBe("ready");
});

test("Refresh models re-probes the agents and the open picker lists the new model; a host without models.catalog is not an error", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useState } = await import("react");
  const { QueryClient, QueryClientProvider, QueryObserver } = await import("@tanstack/react-query");
  const { harnessCatalogKey, HARNESS_CATALOG_STALE_MS } = await import("../src/agent-session/acpmux/catalog");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  const { composerPickerEntries } = await import("../src/agent-session/acpmux/composerPickerEntries");
  const { usePickerCatalog, resetModelCatalogForTests } = await import("../src/agent-session/acpmux/modelCatalogHost");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;
  resetModelCatalogForTests();

  // The app's host: it has no `models.catalog` op, and says so as the page host does.
  const asked: string[] = [];
  (dom.window as unknown as Record<string, unknown>).webkit = {
    messageHandlers: {
      agentSession: {
        postMessage: (message: { method: string }) => {
          asked.push(message.method);
          return message.method === "models.catalog"
            ? { ok: false, error: { code: "native.invalid_request", origin: "native" } }
            : { ok: true, value: null };
        },
      },
    },
  };

  const harness = "codex";
  const initial = BUNDLED_MODEL_CATALOG.harnesses.map((entry) => ({
    id: entry.id,
    name: entry.name,
    family: entry.families[0],
    models: entry.models.map((model) => ({ id: model.id, name: model.name })),
  })) as Snapshot["catalog"];
  const probedModel = { id: "gpt-7-nova", name: "GPT-7 Nova" };
  const probes: unknown[] = [];
  let pickerCatalog = "";

  function Host() {
    const [catalog, setCatalog] = useState(initial);
    // The pane's action: acpmux probes every agent again and the catalog re-reads.
    (
      window as unknown as {
        cmuxAcpmuxActions: Record<string, (params: unknown) => Promise<unknown>>;
      }
    ).cmuxAcpmuxActions = {
      "models.refresh": async (params) => {
        probes.push(params);
        setCatalog((current) =>
          current.map((entry) => (entry.id === harness ? { ...entry, models: [...entry.models, probedModel] } : entry)),
        );
      },
    };
    const snapshot = {
      type: "snapshot",
      protocolVersion: 1,
      rows: [],
      sessions: [],
      connection: "test",
      isWorking: false,
      queue: [],
      canLoadOlder: false,
      catalog,
      summary: { sessionId: "s", harness, turnCount: 2 },
    } as unknown as Snapshot;
    const picker = usePickerCatalog(snapshot.catalog, { harness });
    pickerCatalog = JSON.stringify(picker.catalog);
    // The full picker, where Refresh models lives. Every composer's chip opens the shared columns
    // menu (cmux#55750), so the picker is drawn on its own here, on the composer's catalog.
    return (
      <ModelPicker
        catalog={composerPickerEntries(snapshot, picker.catalog)}
        harness={harness}
        label="Codex"
        efforts={[]}
        recents={[]}
        onLand={() => undefined}
        onEffort={() => undefined}
        catalogRefresh={{ status: "idle", date: picker.date, refresh: picker.refresh }}
      />
    );
  }

  const client = new QueryClient();
  const queryKey = harnessCatalogKey(1);
  client.setQueryData(queryKey, initial, { updatedAt: 1 });
  let reads = 0;
  const observer = new QueryObserver(client, {
    queryKey,
    queryFn: async () => {
      reads++;
      return initial;
    },
    staleTime: HARNESS_CATALOG_STALE_MS,
    refetchOnMount: false,
  });
  const unsubscribe = observer.subscribe(() => {});
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={client}>
        <Host />
      </QueryClientProvider>,
    );
  });
  expect(pickerCatalog).not.toContain(probedModel.id);

  const byLabel = (label: string) =>
    dom.window.document.querySelector<HTMLElement>(`button[aria-label="${label}"]`) ??
    [...dom.window.document.querySelectorAll<HTMLElement>("button")].find((item) => item.textContent === label);
  // The chip opens the full list and its Refresh action.
  expect(reads).toBe(0);
  await act(async () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!.click());
  expect(reads).toBe(1);
  expect(probes).toHaveLength(0);
  unsubscribe();
  const refresh = byLabel("Refresh models")!;
  expect(refresh).toBeDefined();
  await act(async () => refresh.click());
  await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));

  expect(probes.length).toBe(1);
  expect(pickerCatalog).toContain(probedModel.id);
  expect(asked).toContain("models.catalog");
  expect(byLabel("Refresh models")!.getAttribute("title")).not.toBe("Couldn’t refresh models");
});

test("an agent with no models yet says so and points at Refresh models, not No matching models", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <ModelPicker
        catalog={[{ id: "claude", name: "Claude Code", models: [] }]}
        harness="claude"
        label="Claude Code"
        efforts={[]}
        recents={[]}
        onLand={() => undefined}
        onEffort={() => undefined}
        catalogRefresh={{ status: "idle", refresh: () => undefined }}
      />,
    );
  });
  await act(async () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!.click());
  const text = dom.window.document.body.textContent ?? "";
  expect(text).toContain("No models yet. Refresh to ask the agent again.");
  expect(text).not.toContain("No matching models");
});

test("opening the picker re-reads a fresh incomplete Grok catalog without forcing a global probe", async () => {
  const { createRoot } = await import("react-dom/client");
  const { QueryClientProvider } = await import("@tanstack/react-query");
  const { createPaneQueryClient, harnessCatalogKey, useHarnessCatalog, useRefreshOnPickerOpen } =
    await import("../src/agent-session/acpmux/catalog");
  const queryClient = createPaneQueryClient();
  const row = { id: "grok", name: "Grok", models: [{ id: "default" }] };
  queryClient.setQueryData(harnessCatalogKey(2), [row]);
  let reads = 0;
  const client = {
    harnesses: async () => {
      reads++;
      return [{ ...row, models: [{ id: "grok-4.7" }] }];
    },
  };
  function Pane() {
    const rows = useHarnessCatalog({ id: 2, client }, []);
    useRefreshOnPickerOpen(true);
    return <span>{rows[0]?.models[0]?.id}</span>;
  }
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <QueryClientProvider client={queryClient}>
        <Pane />
      </QueryClientProvider>,
    ),
  );
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 20));
  });
  expect(host.textContent).toBe("grok-4.7");
  expect(reads).toBe(1);
});

// Muse Code's tab read "No models yet" while acpmux already had its six models: the catalog was read
// before Muse's probe answered, and only Grok's incomplete list was read again on open.
for (const [id, name, model] of [
  ["muse", "Muse Code", "muse-wonder-1.0"],
  ["muse-code", "Muse Code", "muse-spark-1.3"],
  ["acme-agent", "Acme", "acme-1"],
] as const)
  test(`opening the picker re-reads ${id}'s list read before its probe answered`, async () => {
    const { createRoot } = await import("react-dom/client");
    const { QueryClientProvider } = await import("@tanstack/react-query");
    const { createPaneQueryClient, harnessCatalogKey, useHarnessCatalog, useRefreshOnPickerOpen } =
      await import("../src/agent-session/acpmux/catalog");
    const queryClient = createPaneQueryClient();
    const row = { id, name, family: id, models: [{ id: "default", name: "default (agent's choice)" }] };
    queryClient.setQueryData(harnessCatalogKey(3), [row]);
    let reads = 0;
    const client = {
      harnesses: async () => {
        reads++;
        return [{ ...row, models: [{ id: model }] }];
      },
    };
    function Pane() {
      const rows = useHarnessCatalog({ id: 3, client }, []);
      useRefreshOnPickerOpen(true);
      return <span>{rows[0]?.models[0]?.id}</span>;
    }
    root = createRoot(host);
    await act(async () =>
      root!.render(
        <QueryClientProvider client={queryClient}>
          <Pane />
        </QueryClientProvider>,
      ),
    );
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 20));
    });
    expect(host.textContent).toBe(model);
    expect(reads).toBe(1);
  });

test("opening the picker does not re-read for a refused probe or the Chief, which lists no model", async () => {
  const { createRoot } = await import("react-dom/client");
  const { QueryClientProvider } = await import("@tanstack/react-query");
  const { createPaneQueryClient, harnessCatalogKey, useHarnessCatalog, useRefreshOnPickerOpen } =
    await import("../src/agent-session/acpmux/catalog");
  const queryClient = createPaneQueryClient();
  const rows = [
    { id: "chief", name: "Chief", family: "chief", models: [{ id: "default" }] },
    { id: "qwen-code", name: "Qwen Code", models: [{ id: "default" }], unavailable: "Authentication required" },
    { id: "muse-terminal", name: "Muse Code", models: [], pickable: false },
  ];
  queryClient.setQueryData(harnessCatalogKey(4), rows);
  let reads = 0;
  const client = {
    harnesses: async () => {
      reads++;
      return rows;
    },
  };
  function Pane() {
    useHarnessCatalog({ id: 4, client }, []);
    useRefreshOnPickerOpen(true);
    return null;
  }
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <QueryClientProvider client={queryClient}>
        <Pane />
      </QueryClientProvider>,
    ),
  );
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 20));
  });
  expect(reads).toBe(0);
});

// Kiro and OpenRouter sat on "Checking…" with only Refresh (2026-12-13): a catalog read or a
// Refresh models that never answers must end, so the picker shows the harness's own state and
// Refresh can be pressed again.
test("a catalog read that never answers stops reading Checking after its bound", async () => {
  const { createRoot } = await import("react-dom/client");
  const { QueryClientProvider } = await import("@tanstack/react-query");
  const { createPaneQueryClient, harnessCatalogKey, HarnessCatalogCache, useHarnessCatalog } =
    await import("../src/agent-session/acpmux/catalog");
  const stale: HarnessCatalog = [
    { id: "kiro", name: "Kiro", models: [], unavailable: "Authentication required", probeFailed: true },
  ];
  const client = { harnesses: () => new Promise<HarnessCatalog>(() => undefined) };
  const queryClient = createPaneQueryClient();
  queryClient.setQueryData(harnessCatalogKey(1, "/project"), stale, { updatedAt: 0 });
  const cache = new HarnessCatalogCache(() => undefined);
  function Pane() {
    const catalog = useHarnessCatalog({ id: 1, client }, [], cache, "/project", 20);
    return <span>{catalog[0]?.checking ? "checking" : (catalog[0]?.unavailable ?? "ready")}</span>;
  }
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={queryClient}>
        <Pane />
      </QueryClientProvider>,
    );
  });
  expect(host.textContent).toBe("checking");
  await act(async () => new Promise((resolve) => setTimeout(resolve, 60)));
  expect(host.textContent).toBe("Authentication required");
});

test("Refresh models that never answers ends as failed and can be pressed again", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  let asked = 0;
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <ModelPicker
        catalog={[{ id: "openrouter", name: "OpenRouter", models: [] }]}
        harness="openrouter"
        label="OpenRouter"
        efforts={[]}
        recents={[]}
        onLand={() => undefined}
        onEffort={() => undefined}
        catalogRefresh={{
          status: "idle",
          boundMs: 20,
          refresh: () => {
            asked++;
            return new Promise(() => undefined);
          },
        }}
      />,
    );
  });
  await act(async () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!.click());
  const refresh = () => dom.window.document.querySelector<HTMLButtonElement>('button[aria-label="Refresh models"]')!;
  await act(async () => refresh().click());
  expect(refresh().disabled).toBe(true);
  await act(async () => new Promise((resolve) => setTimeout(resolve, 60)));
  expect(refresh().disabled).toBe(false);
  expect(refresh().getAttribute("data-refresh-status")).toBe("error");
  await act(async () => refresh().click());
  expect(asked).toBe(2);
});

// Cursor signed out on the person's Nightly (2026-12-14): its tab read "Refreshing models" and
// never ended. The composer's own refresh state (ComposerChips) waited on a daemon answer with no
// bound, and each catalog update during it cleared the picker's bounded failure, so the host's
// "fetching" stood again. A refresh that outlasts its bound reads failed, whoever started it.
test("a host refresh that never ends reads failed after its bound, through later catalog updates", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  root = createRoot(host);
  const render = (date: string) =>
    root!.render(
      <ModelPicker
        catalog={[{ id: "openrouter", name: "OpenRouter", models: [] }]}
        harness="openrouter"
        label="OpenRouter"
        efforts={[]}
        recents={[]}
        onLand={() => undefined}
        onEffort={() => undefined}
        catalogRefresh={{ status: "fetching", date, boundMs: 20, refresh: () => new Promise(() => undefined) }}
      />,
    );
  await act(async () => render("2026-12-14T10:00:00Z"));
  await act(async () => host.querySelector<HTMLButtonElement>('[data-menu="Model"]')!.click());
  const refresh = () => dom.window.document.querySelector<HTMLButtonElement>('button[aria-label="Refresh models"]')!;
  expect(refresh().getAttribute("data-refresh-status")).toBe("fetching");
  await act(async () => new Promise((resolve) => setTimeout(resolve, 60)));
  expect(refresh().getAttribute("data-refresh-status")).toBe("error");
  expect(refresh().disabled).toBe(false);
  // A catalog update arrives while the host still says fetching: the failure stands.
  await act(async () => render("2026-12-14T10:00:05Z"));
  expect(refresh().getAttribute("data-refresh-status")).toBe("error");
});
