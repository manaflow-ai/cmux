import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import type { AcpmuxSnapshot } from "../model";
import type { PickerCatalog } from "../modelCatalogData";
import { PostOnboardingAgents } from "./PostOnboardingAgents";
import { selectPostOnboardingRows } from "./postOnboardingAgentsModel";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "localStorage", "HTMLElement", "Node", "IS_REACT_ACT_ENVIRONMENT"]) {
    saved.set(key, scope[key]);
  }
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    localStorage: dom.window.localStorage,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  act(() => root?.unmount());
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
});

function makeCatalog(installed: ReadonlySet<string>): PickerCatalog {
  return {
    provisional: false,
    harnesses: [
      {
        id: "claude",
        name: "Claude Code",
        brand: "claude",
        installed: installed.has("claude"),
        pickable: true,
        acpmuxHarness: "claude",
        models: [],
      },
      {
        id: "codex",
        name: "Codex",
        brand: "codex",
        installed: installed.has("codex"),
        pickable: true,
        acpmuxHarness: "codex",
        models: [],
      },
      {
        id: "gemini",
        name: "Gemini CLI",
        brand: "gemini",
        installed: installed.has("gemini"),
        pickable: true,
        acpmuxHarness: "gemini",
        models: [],
      },
      {
        id: "chief",
        name: "Chief",
        brand: "chief",
        installed: true,
        pickable: true,
        acpmuxHarness: "chief",
        models: [],
      },
    ],
  };
}

function makeAcpmux(installed: ReadonlySet<string>): AcpmuxSnapshot["catalog"] {
  return [
    { id: "claude", family: "claude", available: installed.has("claude"), auth: { login: "claude /login" } },
    { id: "codex", family: "codex", available: installed.has("codex"), auth: { login: "codex login" } },
    { id: "gemini", family: "gemini", available: installed.has("gemini"), auth: { login: "gemini" } },
  ] as unknown as AcpmuxSnapshot["catalog"];
}

test("shows 'Connect an agent to start' when 0 agents are ready, wires Sign In and X dismiss", async () => {
  const calls: Array<{ method: string; params?: Record<string, unknown> }> = [];
  let dismissed = 0;
  const callNative = async (method: string, params?: Record<string, unknown>) => {
    calls.push({ method, params });
    if (method === "harness.health") {
      return { health: { id: String(params?.id ?? ""), auth: "signedOut" } };
    }
    return {};
  };

  const installed = new Set(["claude"]);
  await act(async () => {
    root!.render(
      <PostOnboardingAgents
        catalog={makeCatalog(installed)}
        acpmux={makeAcpmux(installed)}
        callNative={callNative}
        onDismiss={() => {
          dismissed += 1;
        }}
      />,
    );
  });
  await settleReact();

  const heading = document.querySelector(".nt-post-agents-title")?.textContent;
  expect(heading).toBe("Connect an agent to start");

  // Internal harnesses like Chief are excluded
  expect(document.querySelector('[data-harness="chief"]')).toBeNull();

  // Claude is installed but signed out -> Sign In opens terminal login command
  const claudeBtn = document.querySelector<HTMLButtonElement>('[data-harness="claude"] .nt-post-agents-btn');
  expect(claudeBtn?.textContent).toBe("Sign In");
  await act(async () => {
    claudeBtn?.click();
  });
  expect(
    calls.some(
      (c) =>
        c.method === "tab.open" &&
        c.params?.kind === "terminal" &&
        c.params?.text === "claude /login" &&
        c.params?.run === true &&
        c.params?.keep === true,
    ),
  ).toBe(true);

  // Codex is not installed -> Install… button
  const codexBtn = document.querySelector<HTMLButtonElement>('[data-harness="codex"] .nt-post-agents-btn');
  expect(codexBtn?.textContent).toContain("Install");

  // Clicking X dismiss button calls onDismiss
  const closeBtn = document.querySelector<HTMLButtonElement>(".nt-post-agents-close");
  expect(closeBtn?.getAttribute("aria-label")).toBe("Close");
  await act(async () => {
    closeBtn?.click();
  });
  expect(dismissed).toBe(1);
});

test("shows 'Your agents are ready', orders ready agents first, uses Connect instead of Setup guide, and shows Antigravity", async () => {
  const callNative = async (method: string, params?: Record<string, unknown>) => {
    if (method === "harness.health") {
      const id = String(params?.id ?? "");
      if (id === "codex") return { health: { id, auth: "signedIn" } };
      return { health: { id, auth: "unknown" } };
    }
    return {};
  };

  const installed = new Set(["claude", "codex"]);
  await act(async () => {
    root!.render(
      <PostOnboardingAgents
        catalog={makeCatalog(installed)}
        acpmux={makeAcpmux(installed)}
        callNative={callNative}
        onDismiss={() => {}}
      />,
    );
  });
  await settleReact();

  expect(document.querySelector(".nt-post-agents-title")?.textContent).toBe("Your agents are ready");

  // Ready agent (Codex) is ordered first above Claude Code
  const rowIds = [...document.querySelectorAll<HTMLLIElement>(".nt-post-agents-row")].map((el) => el.dataset.harness);
  expect(rowIds[0]).toBe("codex");
  expect(rowIds).toContain("antigravity");
  expect(rowIds).not.toContain("gemini");

  // Ready shows Ready; unavailable shows Connect (never Setup guide)
  expect(document.querySelector('[data-harness="codex"] .nt-post-agents-ready')?.textContent).toContain("Ready");
  expect(document.querySelector('[data-harness="claude"] .nt-post-agents-btn')?.textContent).toBe("Connect");
});

test("Show more exposes Install for agents beyond the four suggested ones", async () => {
  const catalog = makeCatalog(new Set());
  for (const id of ["opencode", "kiro", "pi", "deepseek", "openclaw"]) {
    catalog.harnesses.push({
      id,
      name: id,
      brand: id,
      acpmuxHarness: null,
      installed: false,
      pickable: true,
      models: [],
    });
  }
  await act(async () => {
    root!.render(
      <PostOnboardingAgents catalog={catalog} acpmux={[]} callNative={async () => ({})} onDismiss={() => {}} />,
    );
  });
  const more = document.querySelector<HTMLButtonElement>(".nt-post-agents-more")!;
  expect(document.querySelectorAll(".nt-post-agents-row")).toHaveLength(4);
  await act(async () => more.click());
  for (const id of ["kiro", "pi", "deepseek", "openclaw"]) {
    expect(document.querySelector(`[data-harness="${id}"] .nt-post-agents-btn`)?.textContent).toContain("Install");
  }
  await act(async () => more.click());
  expect(document.querySelectorAll(".nt-post-agents-row")).toHaveLength(4);
});

test("selectPostOnboardingRows filters hidden harnesses and gemini, prioritizes ready, and includes Antigravity", () => {
  const picked = selectPostOnboardingRows([
    { harness: "chief", name: "Chief", mark: "chief", status: "ready" },
    { harness: "unii", name: "Unii", mark: "unii", status: "ready" },
    { harness: "cloud-v2", name: "Cloud", mark: "cloud", status: "ready" },
    { harness: "claude", name: "Claude Code", mark: "claude", status: "unavailable" },
    { harness: "codex", name: "Codex", mark: "codex", status: "ready" },
    { harness: "gemini", name: "Gemini CLI", mark: "gemini", status: "unavailable" },
    { harness: "opencode", name: "OpenCode", mark: "opencode", status: "unavailable" },
    { harness: "kiro", name: "Kiro", mark: "kiro", status: "notInstalled" },
  ]);
  expect(picked.map((r) => r.harness)).toEqual(["codex", "claude", "opencode", "antigravity"]);
});

test("renders immediately from preloaded initialHealthRows with zero mount harness.health calls and refreshes on focus", async () => {
  const calls: Array<{ method: string; params?: Record<string, unknown> }> = [];
  const callNative = async (method: string, params?: Record<string, unknown>) => {
    calls.push({ method, params });
    if (method === "harness.health") {
      const id = String(params?.id ?? "");
      if (id === "claude") return { health: { id, auth: "signedIn", verdict: "ready" } };
      if (id === "codex") return { health: { id, auth: "signedIn", verdict: "ready" } };
    }
    return {};
  };

  const installed = new Set(["claude", "codex"]);
  const preloaded = [
    { id: "claude", auth: "signedIn", verdict: "ready" },
    { id: "codex", auth: "signedOut", verdict: "installed-signed-out", login: "codex login" },
  ];

  await act(async () => {
    root!.render(
      <PostOnboardingAgents
        catalog={makeCatalog(installed)}
        acpmux={makeAcpmux(installed)}
        callNative={callNative}
        initialHealthRows={preloaded}
        onDismiss={() => {}}
      />,
    );
  });

  // Immediately rendered in final sorted order with zero mount RPC calls.
  expect(calls.filter((c) => c.method === "harness.health")).toEqual([]);
  expect(document.querySelector(".nt-post-agents-title")?.textContent).toBe("Your agents are ready");
  const rowIds = [...document.querySelectorAll<HTMLLIElement>(".nt-post-agents-row")].map((el) => el.dataset.harness);
  expect(rowIds[0]).toBe("claude");
  expect(rowIds[1]).toBe("codex");
  expect(document.querySelector('[data-harness="claude"] .nt-post-agents-ready')?.textContent).toContain("Ready");
  expect(document.querySelector('[data-harness="codex"] .nt-post-agents-btn')?.textContent).toBe("Sign In");
  expect(document.querySelector('[data-status="checking"]')).toBeNull();

  // Returning focus still refreshes all installed harnesses with refresh: true.
  await act(async () => {
    window.dispatchEvent(new window.Event("focus"));
  });
  await settleReact();
  expect(calls.filter((c) => c.method === "harness.health")).toEqual([
    { method: "harness.health", params: { id: "claude", refresh: true } },
    { method: "harness.health", params: { id: "codex", refresh: true } },
  ]);
  expect(document.querySelector('[data-harness="codex"] .nt-post-agents-ready')?.textContent).toContain("Ready");
});

test("dedupes opencode-v2 and ignores provider aliases so OpenCode never duplicates and Antigravity appears", () => {
  const picked = selectPostOnboardingRows([
    { harness: "claude", name: "Claude Code", mark: "claude", status: "ready" },
    { harness: "opencode", name: "OpenCode", mark: "opencode", status: "ready" },
    { harness: "opencode-v2", name: "OpenCode", mark: "opencode", status: "ready" },
    { harness: "github-copilot", name: "GitHub Copilot", mark: "opencode", status: "ready" },
    { harness: "openrouter", name: "OpenRouter", mark: "opencode", status: "ready" },
    { harness: "codex-app-server", name: "Codex", mark: "openai", status: "signIn", login: "codex login" },
    { harness: "antigravity", name: "Antigravity", mark: "gemini", status: "ready" },
  ]);
  expect(picked.map((r) => [r.harness, r.name, r.status])).toEqual([
    ["claude", "Claude Code", "ready"],
    ["opencode", "OpenCode", "ready"],
    ["antigravity", "Antigravity", "ready"],
    ["codex-app-server", "Codex", "signIn"],
  ]);
});

test("keeps Antigravity ready when model probe failed or when health arrives ahead of catalog", async () => {
  const callNative = async () => ({});
  const catalogWithProbeFailure: PickerCatalog = {
    provisional: false,
    harnesses: [
      {
        id: "claude",
        name: "Claude Code",
        brand: "claude",
        installed: true,
        pickable: true,
        acpmuxHarness: "claude",
        models: [],
      },
      {
        id: "opencode",
        name: "OpenCode",
        brand: "opencode",
        installed: true,
        pickable: true,
        acpmuxHarness: "opencode",
        models: [],
      },
      {
        id: "opencode-v2",
        name: "OpenCode",
        brand: "opencode",
        installed: true,
        pickable: true,
        acpmuxHarness: "opencode-v2",
        models: [],
      },
      {
        id: "codex",
        name: "Codex",
        brand: "openai",
        installed: true,
        pickable: true,
        acpmuxHarness: "codex",
        models: [],
      },
      {
        id: "antigravity",
        name: "Antigravity",
        brand: "gemini",
        installed: true,
        pickable: true,
        acpmuxHarness: "antigravity",
        unavailable: "model probe timed out",
        probeFailed: true,
        models: [],
      },
    ],
  };
  const preloaded = [
    { id: "claude", auth: "unknown", verdict: "ready" },
    { id: "opencode", auth: "unknown", verdict: "ready" },
    { id: "opencode-v2", auth: "unknown", verdict: "ready" },
    { id: "codex", auth: "signedOut", verdict: "installed-signed-out", login: "codex login" },
    { id: "antigravity", auth: "signedIn", verdict: "ready" },
  ];

  await act(async () => {
    root!.render(
      <PostOnboardingAgents
        catalog={catalogWithProbeFailure}
        acpmux={makeAcpmux(new Set(["claude", "codex"]))}
        callNative={callNative}
        initialHealthRows={preloaded}
        onDismiss={() => {}}
      />,
    );
  });

  const rows = [...document.querySelectorAll<HTMLLIElement>(".nt-post-agents-row")].map((el) => [
    el.dataset.harness,
    el.dataset.status,
  ]);
  expect(rows).toEqual([
    ["claude", "ready"],
    ["opencode", "ready"],
    ["antigravity", "ready"],
    ["codex", "signIn"],
  ]);

  // Also works when antigravity is not yet in catalog.harnesses (bundled catalog fallback).
  const fallbackPicked = selectPostOnboardingRows(
    [
      { harness: "claude", name: "Claude Code", mark: "claude", status: "ready" },
      { harness: "opencode", name: "OpenCode", mark: "opencode", status: "ready" },
      { harness: "codex", name: "Codex", mark: "openai", status: "signIn" },
    ],
    false,
    { antigravity: { id: "antigravity", auth: "signedIn", verdict: "ready" } },
  );
  expect(fallbackPicked.map((r) => [r.harness, r.status])).toEqual([
    ["claude", "ready"],
    ["opencode", "ready"],
    ["antigravity", "ready"],
    ["codex", "signIn"],
  ]);
});
