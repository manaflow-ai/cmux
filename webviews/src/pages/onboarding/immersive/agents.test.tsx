// The immersive Agents stage draws the card's own Agents list (ImmersiveAgents.tsx): a missing agent
// offers Install, a signed-out one Sign In, each the card's op, and a vendor's setup guide goes to the
// host (which steps the stage aside for it), never a navigation of the page.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";
import type { AgentsState } from "../ops";
import { ImmersiveOnboardingRoot, type ImmersivePayload } from "./ImmersiveOnboarding";
import { basePayload } from "./testPayload";

const restore = installDom();
const mounted: Array<{ root: Root; el: HTMLElement }> = [];
afterEach(async () => {
  while (mounted.length > 0) {
    const item = mounted.pop()!;
    await act(async () => item.root.unmount());
    item.el.remove();
  }
  document.documentElement.classList.remove("cmux-immersive");
});
afterAll(restore);

const agents: AgentsState = {
  rows: [
    { id: "claude", name: "Claude Code", auth: "signedOut", offersSignIn: true, icon: null },
    {
      id: "codex",
      name: "Codex",
      auth: "unknown",
      offersSignIn: false,
      icon: null,
      install: { state: "idle", message: null, vendorURL: "https://developers.openai.com/codex/cli" },
    },
    { id: "gemini", name: "Gemini CLI", auth: "signedIn", offersSignIn: false, icon: null },
  ],
  loaded: true,
  signingIn: null,
  signInFailed: false,
};

async function mount(state: AgentsState = agents, refuse: string[] = []) {
  const calls: { op: string; params: unknown }[] = [];
  const client = {
    call: async (op: string, params: unknown) => {
      calls.push({ op, params });
      if (refuse.includes(op)) throw new Error(`${op} refused`);
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const payload: ImmersivePayload = { ...basePayload(null), stage: "Agents", stageIndex: 2, agents: state };
  const el = document.createElement("div");
  document.body.append(el);
  const reactRoot = createRoot(el);
  mounted.push({ root: reactRoot, el });
  await act(async () =>
    reactRoot.render(
      <ImmersiveOnboardingRoot client={client} initial={payload} strings={createStrings(table, ["en"])} />,
    ),
  );
  return { root: el, calls };
}

test("lists each agent once with the card's trailing control: installed on top, More agents below", async () => {
  const { root } = await mount();
  const rows = [...root.querySelectorAll<HTMLElement>(".imm-agents .onb-agent")];
  expect(rows.map((row) => row.dataset.agent)).toEqual(["claude", "gemini", "codex"]);
  expect(rows.map((row) => row.dataset.trailing)).toEqual(["signIn", "none", "install"]);
  const more = root.querySelector<HTMLElement>('.imm-agents ul[data-group="more"]')!;
  expect([...more.querySelectorAll<HTMLElement>(".onb-agent")].map((row) => row.dataset.agent)).toEqual(["codex"]);
});

// Review of manaflow-ai/cmux#77041: two labelled lists and a heading a screen reader can reach, and each row's
// state in words (the list look shows it only as its button or glyph).
test("both lists are labelled, More agents is a heading, and each row says its state", async () => {
  const { root } = await mount();
  const [found, more] = [...root.querySelectorAll<HTMLUListElement>(".imm-agents ul.onb-agent-list")];
  expect(found!.getAttribute("aria-label")).toBe("Agents");
  const heading = root.querySelector<HTMLElement>(".imm-agents h3.onb-agents-more")!;
  expect(heading.textContent).toBe("More agents");
  expect(more!.getAttribute("aria-labelledby")).toBe(heading.id);
  const status = (id: string) => root.querySelector(`.onb-agent[data-agent="${id}"] .ui-sr-only`)?.textContent;
  expect(status("claude")).toBe("Not signed in");
  expect(status("gemini")).toBe("Signed in");
  expect(status("codex")).toBe("Not installed");
});

test("Claude Code and Codex lead the installed agents whatever order they come in", async () => {
  const installed = (id: string, name: string) => ({
    id,
    name,
    auth: "signedIn" as const,
    offersSignIn: false,
    icon: null,
  });
  const { root } = await mount({
    ...agents,
    rows: [
      installed("gemini", "Gemini CLI"),
      installed("codex", "Codex"),
      installed("opencode", "OpenCode"),
      installed("claude", "Claude Code"),
    ],
  });
  const rows = [...root.querySelectorAll<HTMLElement>(".imm-agents .onb-agent")].map((row) => row.dataset.agent);
  expect(rows).toEqual(["claude", "codex", "gemini", "opencode"]);
});

test("Sign In and Install send the card's ops", async () => {
  const { root, calls } = await mount();
  const button = (id: string) =>
    root.querySelector<HTMLButtonElement>(`.onb-agent[data-agent="${id}"] .onb-slot button`)!;
  await act(async () => button("claude").click());
  await act(async () => button("codex").click());
  expect(calls.filter((c) => c.op.startsWith("cmux.onboarding.agents."))).toEqual([
    { op: "cmux.onboarding.agents.signIn", params: { id: "claude" } },
    { op: "cmux.onboarding.agents.install", params: { id: "codex" } },
  ]);
});

test("a vendor's setup guide goes to the host", async () => {
  const { root, calls } = await mount();
  const link = root.querySelector<HTMLAnchorElement>('.onb-agent[data-agent="codex"] a.onb-link');
  expect(link).not.toBeNull();
  await act(async () => link!.click());
  expect(calls).toContainEqual({
    op: "cmux.onboarding.agents.openPage",
    params: { url: "https://developers.openai.com/codex/cli" },
  });
});

// Review of manaflow-ai/cmux#77041: a link the host refuses still opens (as the card's does) and says why in the log.
test("a link the host refuses is never dropped", async () => {
  const opened: unknown[][] = [];
  const warned: unknown[][] = [];
  const open = window.open;
  const warn = console.warn;
  window.open = ((...args: unknown[]) => (opened.push(args), null)) as typeof window.open;
  console.warn = (...args: unknown[]) => void warned.push(args);
  try {
    const { root } = await mount(agents, ["cmux.onboarding.agents.openPage"]);
    const link = root.querySelector<HTMLAnchorElement>('.onb-agent[data-agent="codex"] a.onb-link')!;
    await act(async () => link.click());
    await act(async () => {});
    expect(opened).toEqual([["https://developers.openai.com/codex/cli", "_blank", "noopener,noreferrer"]]);
    expect(warned.length).toBe(1);
  } finally {
    window.open = open;
    console.warn = warn;
  }
});

// Leo, of a row with red acpmux text under its name: "this is weird". The row stays, with no raw error.
test("an installed agent whose version check failed stays, with its Sign In and no raw error or subtitle", async () => {
  const problem = "`claude-wrapper --version` failed: exec: --: invalid option";
  const { root, calls } = await mount({
    ...agents,
    rows: [{ id: "claude", name: "Claude Code", auth: "signedIn", offersSignIn: true, problem, icon: null }],
  });
  const row = root.querySelector<HTMLElement>('.onb-agent[data-agent="claude"]');
  expect(row?.dataset.trailing).toBe("signIn");
  expect(row?.querySelector(".onb-agent-detail")).toBeNull();
  expect(row?.textContent).not.toContain(problem);
  expect(row?.querySelector(".ui-sr-only")?.textContent).toBe("Couldn’t check");
  expect(row?.getAttribute("title") ?? "").not.toContain(problem);
  await act(async () => row!.querySelector<HTMLButtonElement>(".onb-slot button")!.click());
  expect(calls).toContainEqual({ op: "cmux.onboarding.agents.signIn", params: { id: "claude" } });
});
