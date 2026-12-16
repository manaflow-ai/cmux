// l10n-allow-file: test fixtures.
// Official agent icons (Settings > Appearance, appearance.officialAgentIcons; officialAgentIcons.ts):
// off by default, Claude Code draws the Claude spark and Codex the OpenAI logo, as before the Codex
// and Claude Code marks (Austin, 2026-12-15); on, they draw their own app marks. A model's maker keeps
// its mark either way, and a mounted mark follows the host's attribute without a reload.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { AgentMark } from "./AgentMark";
import { AGENT_BRAND_OFFICIAL_RESOLUTION_CASES, AGENT_BRAND_RESOLUTION_CASES, agentBrand } from "./agentBrand";
import { agentMaskUrl } from "./agentBrandMask";
import { OFFICIAL_AGENT_ICONS_ATTRIBUTE, OFFICIAL_AGENT_ICONS_VALUE, officialAgentIcons } from "./officialAgentIcons";
import { providerMark } from "../acpmux/chipFace";
import { modelMark } from "../acpmux/conversation/incomingMessageCardModel";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function install() {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "Node", "HTMLElement", "Element", "MutationObserver", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    MutationObserver: dom.window.MutationObserver,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document;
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

const setOfficial = (document: Document, on: boolean) =>
  on
    ? document.documentElement.setAttribute(OFFICIAL_AGENT_ICONS_ATTRIBUTE, OFFICIAL_AGENT_ICONS_VALUE)
    : document.documentElement.removeAttribute(OFFICIAL_AGENT_ICONS_ATTRIBUTE);

test("the catalog resolves the default marks, and the official ones only when asked", () => {
  for (const [input, brand] of AGENT_BRAND_RESOLUTION_CASES) expect(agentBrand(input) ?? null).toBe(brand);
  for (const [input, brand] of AGENT_BRAND_OFFICIAL_RESOLUTION_CASES) expect(agentBrand(input, true) ?? null).toBe(brand);
  expect(agentBrand("claude")).toBe("claude");
  expect(agentBrand("codex")).toBe("openai");
  expect(agentBrand("claude", true)).toBe("claudecode");
  expect(agentBrand("codex", true)).toBe("codex");
});

test("a mounted mark draws the old marks by default and the official ones while the host says so, live", async () => {
  const document = install();
  const container = document.getElementById("root")!;
  await act(async () => {
    root = createRoot(container);
    root.render(
      <>
        <span id="claude">
          <AgentMark agent="claude" size={16} />
        </span>
        <span id="codex">
          <AgentMark agent="codex" size={16} />
        </span>
        <span id="model">
          <AgentMark agent="claude-model" size={16} />
        </span>
        <span id="provider">
          <AgentMark agent="openai" size={16} />
        </span>
      </>,
    );
  });
  const drawn = (id: string) => container.querySelector(`#${id} svg.agent-mark`)?.getAttribute("data-agent");
  expect(officialAgentIcons()).toBe(false);
  expect([drawn("claude"), drawn("codex"), drawn("model"), drawn("provider")]).toEqual([
    "claude",
    "openai",
    "claude",
    "openai",
  ]);

  await act(async () => setOfficial(document, true));
  await act(async () => {});
  expect(officialAgentIcons()).toBe(true);
  // The agents switch; a Claude model's spark and the OpenAI provider stay.
  expect([drawn("claude"), drawn("codex"), drawn("model"), drawn("provider")]).toEqual([
    "claudecode",
    "codex",
    "claude",
    "openai",
  ]);

  // In their own colours: the Codex mark's gradient over its blue, Claude Code's clay.
  const codex = container.querySelector("#codex svg.agent-mark")!;
  expect(codex.getAttribute("fill")?.toUpperCase()).toBe("#7A9DFF");
  expect(codex.querySelector("linearGradient")).not.toBeNull();
  expect(container.querySelector("#claude svg.agent-mark")?.getAttribute("fill")?.toUpperCase()).toBe("#D97757");

  await act(async () => setOfficial(document, false));
  await act(async () => {});
  expect([drawn("claude"), drawn("codex")]).toEqual(["claude", "openai"]);
});

test("a model's maker keeps the spark with official agent icons on", () => {
  const document = install();
  setOfficial(document, true);
  // The composer chip's and the sender line's model marks are the maker's, never the agent's.
  for (const mark of [providerMark("claude-opus-5-5"), providerMark("opus[1m]"), modelMark("claude-opus-5-5")])
    expect(agentBrand(mark, officialAgentIcons())).toBe("claude");
  expect(agentBrand(providerMark("gpt-6.1-sol"), true)).toBe("openai");
});

test("a link chip's mask follows the setting, cached per setting", () => {
  const document = install();
  const off = agentMaskUrl("claude");
  setOfficial(document, true);
  const on = agentMaskUrl("claude");
  expect(off).toBeDefined();
  expect(on).toBeDefined();
  expect(on).not.toBe(off);
  setOfficial(document, false);
  expect(agentMaskUrl("claude")).toBe(off);
});
