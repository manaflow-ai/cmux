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

/// A stand-in for the chat's sign-in card transport (cloudAgentLogin.ts `CloudSignIn`), recording each step.
function fakeSignIn(
  agent: "claude" | "codex" | "antigravity" | "opencode",
  steps: string[],
  start: Record<string, unknown>,
) {
  return {
    agent,
    start: async () => {
      steps.push(`start:${agent}`);
      return { loginId: `login-${agent}`, needsCode: false, expiresAtMs: Date.now() + 60_000, ...start } as never;
    },
    open: (url: string) => steps.push(`open:${url}`),
    openOnMachine: async () => false,
    finish: async (_loginId: string, code?: string) => {
      steps.push(`finish:${code ?? ""}`);
      return code !== undefined;
    },
    apiKey: async () => {
      steps.push("apiKey");
      return true;
    },
    gateway: async () => false,
    cancel: (loginId: string) => steps.push(`cancel:${loginId}`),
    reserve: async () => undefined,
    resend: async () => {},
  };
}

test("Sign In opens the chat's sign-in card under the row, with Copy link, instead of a terminal tab", async () => {
  const calls: Array<{ method: string; params?: Record<string, unknown> }> = [];
  const steps: string[] = [];
  const callNative = async (method: string, params?: Record<string, unknown>) => {
    calls.push({ method, params });
    if (method === "harness.health") return { health: { id: String(params?.id ?? ""), auth: "signedOut" } };
    return {};
  };
  const installed = new Set(["claude", "codex"]);
  const cards = {
    claude: fakeSignIn("claude", steps, { url: "https://claude.ai/oauth/authorize?x=1", needsCode: true }),
  };
  await act(async () => {
    root!.render(
      <PostOnboardingAgents
        catalog={makeCatalog(installed)}
        acpmux={makeAcpmux(installed)}
        callNative={callNative}
        signInFor={(harness) => cards[harness as keyof typeof cards] as never}
        onDismiss={() => {}}
      />,
    );
  });
  await settleReact();

  const button = document.querySelector<HTMLButtonElement>('[data-harness="claude"] .nt-post-agents-btn');
  expect(button?.textContent).toBe("Sign In");
  await act(async () => button?.click());
  // The card opens under the row on its own line; nothing runs in a terminal.
  const card = document.querySelector('.nt-post-agents-signin[data-harness="claude"]');
  expect(card).not.toBeNull();
  expect(calls.some((c) => c.method === "tab.open")).toBe(false);

  // The card leads with the agent's own sign-in, and offers a key beside it.
  const lead = card!.querySelector<HTMLButtonElement>(".cv-turn-error__primary");
  expect(lead?.textContent).toBe("Sign in to Claude");
  expect(card!.textContent).toContain("Use an API key");
  await act(async () => lead?.click());
  await settleReact();
  expect(steps).toEqual(["start:claude", "open:https://claude.ai/oauth/authorize?x=1"]);
  // Claude's page gives a code to paste back; the page can be opened again or its link copied.
  expect(card!.textContent).toContain("Open sign-in page");
  expect(card!.querySelector('[data-sign-in-action="copyLink"]')?.textContent).toBe("Copy link");

  // Codex has no card here: its Sign In keeps the terminal login.
  const codex = document.querySelector<HTMLButtonElement>('[data-harness="codex"] .nt-post-agents-btn');
  expect(codex?.textContent).toBe("Sign In");
  await act(async () => codex?.click());
  expect(calls.some((c) => c.method === "tab.open" && c.params?.text === "codex login")).toBe(true);
  expect(document.querySelector('.nt-post-agents-signin[data-harness="codex"]')).toBeNull();
});

test("Antigravity and OpenCode, which name no login command, sign in from their row with the card", async () => {
  const steps: string[] = [];
  const callNative = async (method: string, params?: Record<string, unknown>) =>
    method === "harness.health" ? { health: { id: String(params?.id ?? ""), auth: "unknown" } } : {};
  const installed = new Set<string>();
  const catalog = makeCatalog(installed);
  catalog.harnesses.push(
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
      id: "antigravity",
      name: "Antigravity",
      brand: "gemini",
      installed: true,
      pickable: true,
      acpmuxHarness: "antigravity",
      models: [],
    },
  );
  const acpmux = [
    ...(makeAcpmux(installed) as unknown[]),
    { id: "opencode", family: "opencode", available: false, unavailableReason: "signed out" },
    { id: "antigravity", family: "antigravity", available: false, unavailableReason: "signed out" },
  ] as unknown as AcpmuxSnapshot["catalog"];
  const cards = {
    opencode: fakeSignIn("opencode", steps, {}),
    antigravity: fakeSignIn("antigravity", steps, {
      url: "https://accounts.google.com/o/oauth2/auth?x=1",
      needsCode: true,
    }),
  };
  await act(async () => {
    root!.render(
      <PostOnboardingAgents
        catalog={catalog}
        acpmux={acpmux}
        callNative={callNative}
        signInFor={(harness) => cards[harness as keyof typeof cards] as never}
        onDismiss={() => {}}
      />,
    );
  });
  await settleReact();

  for (const harness of ["opencode", "antigravity"]) {
    const button = document.querySelector<HTMLButtonElement>(`[data-harness="${harness}"] .nt-post-agents-btn`);
    expect(button?.textContent).toBe("Sign In");
  }
  // OpenCode signs in with a key only: its card is Use an API key, with the page that makes one.
  await act(async () =>
    document.querySelector<HTMLButtonElement>('[data-harness="opencode"] .nt-post-agents-btn')?.click(),
  );
  const opencode = document.querySelector('.nt-post-agents-signin[data-harness="opencode"]');
  expect(opencode?.querySelector(".cv-turn-error__primary")?.textContent).toBe("Use an API key");
  // One card open at a time: Antigravity's replaces it.
  await act(async () =>
    document.querySelector<HTMLButtonElement>('[data-harness="antigravity"] .nt-post-agents-btn')?.click(),
  );
  expect(document.querySelector('.nt-post-agents-signin[data-harness="opencode"]')).toBeNull();
  const antigravity = document.querySelector('.nt-post-agents-signin[data-harness="antigravity"]');
  expect(antigravity?.textContent).toContain("Use an API key");
});

test("a sign-in that finishes closes the card and reads the agent's health again", async () => {
  const calls: Array<{ method: string; params?: Record<string, unknown> }> = [];
  const steps: string[] = [];
  let signedIn = false;
  const callNative = async (method: string, params?: Record<string, unknown>) => {
    calls.push({ method, params });
    if (method === "harness.health")
      return {
        health: {
          id: String(params?.id ?? ""),
          auth: signedIn ? "signedIn" : "signedOut",
          verdict: signedIn ? "ready" : undefined,
        },
      };
    return {};
  };
  const installed = new Set(["claude"]);
  const card = fakeSignIn("claude", steps, { url: "https://claude.ai/oauth/authorize?x=1", needsCode: true });
  await act(async () => {
    root!.render(
      <PostOnboardingAgents
        catalog={makeCatalog(installed)}
        acpmux={makeAcpmux(installed)}
        callNative={callNative}
        signInFor={(harness) => (harness === "claude" ? (card as never) : undefined)}
        onDismiss={() => {}}
      />,
    );
  });
  await settleReact();
  await act(async () =>
    document.querySelector<HTMLButtonElement>('[data-harness="claude"] .nt-post-agents-btn')?.click(),
  );
  await act(async () =>
    document.querySelector<HTMLButtonElement>(".nt-post-agents-signin .cv-turn-error__primary")?.click(),
  );
  await settleReact();
  const field = document.querySelector<HTMLInputElement>(".nt-post-agents-signin input");
  expect(field).not.toBeNull();
  signedIn = true;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(field, "pasted-code");
    field!.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
  await act(async () => field!.form?.requestSubmit());
  await settleReact();
  expect(steps).toContain("finish:pasted-code");
  expect(document.querySelector(".nt-post-agents-signin")).toBeNull();
  expect(
    calls.some((c) => c.method === "harness.health" && c.params?.id === "claude" && c.params?.rescan === true),
  ).toBe(true);
  expect(document.querySelector('[data-harness="claude"] .nt-post-agents-ready')?.textContent).toContain("Ready");
});
