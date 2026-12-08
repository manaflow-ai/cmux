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

async function mount(state: AgentsState = agents) {
  const calls: { op: string; params: unknown }[] = [];
  const client = {
    call: async (op: string, params: unknown) => {
      calls.push({ op, params });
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

test("lists each agent once with the card's trailing control", async () => {
  const { root } = await mount();
  const rows = [...root.querySelectorAll<HTMLElement>(".imm-agents .onb-agent")];
  expect(rows.map((row) => row.dataset.agent)).toEqual(["claude", "codex", "gemini"]);
  expect(rows.map((row) => row.dataset.trailing)).toEqual(["signIn", "install", "none"]);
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
  expect(row?.getAttribute("title") ?? "").not.toContain(problem);
  await act(async () => row!.querySelector<HTMLButtonElement>(".onb-slot button")!.click());
  expect(calls).toContainEqual({ op: "cmux.onboarding.agents.signIn", params: { id: "claude" } });
});
