// l10n-allow-file: test fixtures.
// Verifies suggested tasks inherit the suggesting session's own harness & active model (e.g.
// Gemini Neon on antigravity/gemini, Codex, Claude) instead of falling back to the global default
// harness (Claude Code), while still allowing Options to switch agent or model cleanly.
import { afterEach, describe, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { AcpmuxDirectClient } from "../direct";
import type { AcpmuxSessionOffer, AcpmuxSnapshot } from "../model";
import { OfferOptionRows } from "./OfferOptions";
import { activeOfferModel, initialChoice, offerDefaults, resolveOfferStart, sameAgent, withPick } from "./offerChoice";
import { settleReact } from "../../../../test/support/domTeardown";

const CATALOG: AcpmuxSnapshot["catalog"] = [
  {
    id: "claude",
    name: "Claude Code",
    models: [
      { id: "claude-opus-5-5", name: "Opus 5.5" },
      { id: "claude-sonnet-5-5", name: "Sonnet 5.5" },
    ],
  },
  {
    id: "antigravity",
    name: "Antigravity",
    models: [
      { id: "gemini-4-neon", name: "Gemini 4 Neon" },
      { id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen" },
    ],
  },
  {
    id: "codex",
    name: "Codex",
    models: [{ id: "gpt-5.5", name: "GPT-5.5" }],
  },
  {
    id: "cmux-router",
    name: "Router",
    pickable: false,
    models: [],
  },
];

const GEMINI_NEON_SUMMARY: NonNullable<AcpmuxSnapshot["summary"]> = {
  sessionId: "sess-gemini",
  cwd: "/Users/leoli/Projects/cmux",
  title: "Speed wave",
  harness: "antigravity",
  model: "gemini-4-neon",
  status: "idle",
  modes: {
    availableModes: [{ id: "default", name: "Ask before edits" }],
    currentModeId: "default",
  },
};

const OFFER: AcpmuxSessionOffer = {
  offerId: "offer-1",
  title: "Next speed wave",
  prompt: "Continue optimizing webviews hot paths.",
  cwd: "/Users/leoli/Projects/cmux",
  worktree: false,
};

describe("offerChoice harness and model inheritance", () => {
  test("inherits Gemini Neon harness and model from suggesting session when untouched", () => {
    const defaults = offerDefaults(GEMINI_NEON_SUMMARY, CATALOG);
    expect(defaults.harness).toBe("antigravity");
    expect(defaults.model).toBe("gemini-4-neon");
    expect(defaults.harnesses?.map((h) => h.value)).toEqual(["claude", "antigravity", "codex"]);

    const choice = initialChoice(OFFER, defaults);
    expect(choice).toEqual({
      worktree: false,
      harness: "antigravity",
      model: "gemini-4-neon",
    });

    const resolved = resolveOfferStart(OFFER, {}, GEMINI_NEON_SUMMARY);
    expect(resolved).toEqual({ harness: "antigravity", model: "gemini-4-neon" });
  });

  test("resolves literal 'default' model through session configOptions without sending 'default'", () => {
    const resolvedSummary = {
      harness: "claude",
      model: "default",
      configOptions: [
        {
          id: "model",
          category: "model",
          currentValue: "claude-opus-5-5",
          options: [{ value: "claude-opus-5-5", name: "Opus 5.5" }],
        },
      ],
    };
    expect(activeOfferModel(resolvedSummary)).toBe("claude-opus-5-5");
    expect(resolveOfferStart(OFFER, {}, resolvedSummary)).toEqual({
      harness: "claude",
      model: "claude-opus-5-5",
    });

    const unresolvedSummary = { harness: "claude", model: "default" };
    expect(activeOfferModel(unresolvedSummary)).toBeUndefined();
    expect(resolveOfferStart(OFFER, {}, unresolvedSummary)).toEqual({ harness: "claude" });
  });

  test("preserves explicit cross-harness offer and never leaks suggesting session model", () => {
    const defaults = offerDefaults(GEMINI_NEON_SUMMARY, CATALOG);
    const codexOffer: AcpmuxSessionOffer = { ...OFFER, harness: "codex" };
    expect(initialChoice(codexOffer, defaults)).toEqual({ worktree: false, harness: "codex" });
    expect(resolveOfferStart(codexOffer, {}, GEMINI_NEON_SUMMARY)).toEqual({ harness: "codex" });

    const codexWithModel: AcpmuxSessionOffer = { ...OFFER, harness: "codex", model: "gpt-5.5" };
    expect(initialChoice(codexWithModel, defaults)).toEqual({
      worktree: false,
      harness: "codex",
      model: "gpt-5.5",
    });
    expect(resolveOfferStart(codexWithModel, {}, GEMINI_NEON_SUMMARY)).toEqual({
      harness: "codex",
      model: "gpt-5.5",
    });
  });

  test("switching agent in Options clears incompatible model, effort, and permissions", () => {
    const defaults = offerDefaults(GEMINI_NEON_SUMMARY, CATALOG);
    const initial = {
      ...initialChoice(OFFER, defaults),
      effort: { configId: "effort", value: "high" },
      mode: "default",
    };
    const switched = withPick(initial, OFFER, defaults, { harness: "claude" });
    expect(switched).toEqual({ worktree: false, harness: "claude" });
    expect(sameAgent(OFFER, defaults, switched)).toBe(false);
    expect(resolveOfferStart(OFFER, switched, GEMINI_NEON_SUMMARY)).toEqual({ harness: "claude" });

    const withClaudeModel = withPick(switched, OFFER, defaults, { model: "claude-sonnet-5-5" });
    expect(withClaudeModel).toEqual({
      worktree: false,
      harness: "claude",
      model: "claude-sonnet-5-5",
    });
    expect(resolveOfferStart(OFFER, withClaudeModel, GEMINI_NEON_SUMMARY)).toEqual({
      harness: "claude",
      model: "claude-sonnet-5-5",
    });
  });

  test("AcpmuxDirectClient.startOffer sends suggesting session harness and model when picks are omitted", async () => {
    const seen: Record<string, unknown>[] = [];
    const client = Object.create(AcpmuxDirectClient.prototype) as any;
    client.summary = GEMINI_NEON_SUMMARY;
    client.newSession = async (params: Record<string, unknown>) => {
      seen.push(params);
      return { sessionId: "child-gemini" };
    };
    client.request = async () => ({});
    client.promptUnseen = async () => undefined;
    client.discard = () => undefined;

    await (client as AcpmuxDirectClient).startOffer("sess-gemini", OFFER, OFFER.cwd, {});
    expect((seen[0]?._meta as { acpmux?: Record<string, unknown> })?.acpmux).toEqual({
      harness: "antigravity",
      model: "gemini-4-neon",
    });
  });
});

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "SVGElement",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    SVGElement: dom.window.SVGElement,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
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

async function render(node: ReactNode): Promise<HTMLElement> {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(node);
  });
  return container;
}

test("OfferOptionRows displays the inherited Agent and Model for a Gemini Neon suggesting session", async () => {
  const defaults = offerDefaults(GEMINI_NEON_SUMMARY, CATALOG);
  const choice = initialChoice(OFFER, defaults);
  const container = await render(
    <OfferOptionRows
      offer={OFFER}
      defaults={defaults}
      choice={choice}
      onChoice={() => undefined}
      onPick={() => undefined}
      onDismiss={() => undefined}
    />,
  );
  const values = [...container.querySelectorAll(".ui-select-value")].map((el) => el.textContent);
  expect(values[0]).toBe("Antigravity");
  expect(values[1]).toBe("Gemini 4 Neon");
  expect(values[2]).toBe("Default");
});
