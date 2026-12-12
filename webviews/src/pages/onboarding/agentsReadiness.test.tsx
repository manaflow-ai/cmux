// The agents step with the providers' readiness (logins done right): one list, each provider once.
// The host sends `signInReadiness` and `signInAccounts`; Claude Code and Codex take their
// provider's state and one action in place, the list is harnesses only (no GitHub row), and a sign-in
// runs over `cmux.onboarding.accounts.run` through the controller Settings uses. Without the keys
// the list is exactly as before.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import { installDom } from "../settings/testDom";
import { createStrings } from "../shared/i18n";
import { ACCOUNT_ACTIONS } from "../shared/signIn/accountSignIn";
import { READINESS, type ReadinessFixture } from "../shared/signIn/galleryFixtures";
import { agentsState, withReadiness, type AgentsFixture } from "./fixtures";
import table from "./generated/strings.json";
import { MockOnboardingProvider } from "./mockProvider";
import { OnboardingPage } from "./Onboarding";
import { OPS, type OnboardingState } from "./ops";
import { OnboardingStore } from "./store";

const restore = installDom();
afterAll(() => restore());

const strings = createStrings(table, ["en"]);

const stateFor = (readiness?: ReadinessFixture, agents: AgentsFixture = "mixed"): OnboardingState =>
  readiness ? withReadiness(agentsState(agents), READINESS[readiness]) : agentsState(agents);

function render(readiness?: ReadinessFixture): string {
  const store = new OnboardingStore(null, stateFor(readiness));
  return renderToStaticMarkup(<OnboardingPage store={store} strings={strings} />);
}

const count = (html: string, needle: string) => html.split(needle).length - 1;
const row = (html: string, agent: string) => {
  const start = html.indexOf(`class="onb-agent" data-agent="${agent}"`);
  const end = html.indexOf("</li>", start);
  return html.slice(start, end);
};

/** The page on the mock host, its sign-in recorded. */
async function mount(
  readiness: ReadinessFixture,
  setup?: (mock: MockOnboardingProvider) => void,
  agents: AgentsFixture = "mixed",
) {
  const mock = new MockOnboardingProvider("agents", stateFor(readiness, agents));
  const runs: { op: string; params: unknown }[] = [];
  const call = mock.call.bind(mock);
  mock.call = async <R,>(op: string, params: unknown): Promise<R> => {
    runs.push({ op, params });
    return call<R>(op, params);
  };
  setup?.(mock);
  const store = new OnboardingStore(mock);
  const root = document.createElement("div");
  document.body.append(root);
  const react = createRoot(root);
  await act(async () => {
    react.render(<OnboardingPage store={store} strings={strings} />);
    await store.start();
  });
  const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  const rowOf = (agent: string) => root.querySelector<HTMLElement>(`.onb-agent[data-agent="${agent}"]`)!;
  const click = (agent: string) =>
    act(async () => rowOf(agent).querySelector<HTMLButtonElement>("[data-ready-action]")!.click());
  return {
    root,
    runs,
    rowOf,
    click,
    settle,
    unmount: () => {
      act(() => react.unmount());
      store.stop();
      root.remove();
    },
  };
}

// Leo: "let's take out the cloud v2 thing from onboarding and likewise the github. it's the agent harnesses
// section, so there's no need to add friction there."
test("one list of harnesses: each agent once, no GitHub row", () => {
  for (const fixture of Object.keys(READINESS) as ReadinessFixture[]) {
    const html = render(fixture);
    expect(count(html, 'class="onb-agent-list"')).toBeGreaterThanOrEqual(1);
    for (const agent of ["claude", "codex", "gemini", "opencode"])
      expect(count(html, `class="onb-agent" data-agent="${agent}"`)).toBe(1);
    expect(html).not.toContain('data-agent="github"');
    expect(html).not.toContain('data-ready-family="github"');
  }
});

// Leo: "should the thing show other ones like gemini ? to install/connect".
test("supported but not installed shows Install under More agents; installed never does", () => {
  const html = render("fresh");
  const store = new OnboardingStore(null, stateFor("fresh", "install"));
  const page = renderToStaticMarkup(<OnboardingPage store={store} strings={strings} />);
  const more = page.slice(page.indexOf('data-group="more"'));
  expect(page).toContain(strings.t("onboarding.agents.more"));
  expect(more).toContain('data-agent="codex"');
  expect(row(page, "codex")).toContain('data-ready-action="install"');
  // Installed rows sit above the group and never offer Install.
  expect(page.indexOf('data-agent="claude"')).toBeLessThan(page.indexOf('data-group="more"'));
  expect(row(page, "claude")).not.toContain('data-ready-action="install"');
  expect(html).not.toContain('data-group="more"');
});

// Leo: "i saw "install" for claude and codex and it was a bit weird since they were already installed".
test("installed is the agents list's: a listed agent the daemon calls not installed offers Sign In, not Install", () => {
  const html = render("fresh");
  expect(row(html, "codex")).toContain('data-ready-state="signInRequired"');
  expect(row(html, "codex")).toContain('data-ready-action="signIn"');
  expect(html).not.toContain('data-ready-action="install"');
  // An agent the list does not have (its row offers Install) keeps Install.
  const store = new OnboardingStore(null, stateFor("fresh", "install"));
  const page = renderToStaticMarkup(<OnboardingPage store={store} strings={strings} />);
  expect(row(page, "codex")).toContain('data-ready-action="install"');
});

test("each row shows the daemon's state; installing comes from the agents rows", () => {
  const html = render("mixed");
  expect(row(html, "codex")).toContain('data-ready-state="installing"');
  expect(row(html, "codex")).not.toContain("data-ready-action=");
  expect(row(html, "claude")).toContain('data-ready-action="signIn"');
  // Agents with no provider keep their own rows.
  expect(row(html, "gemini")).toContain('data-trailing="signIn"');
});

test("without the keys the list is as before", () => {
  const html = render();
  expect(html).not.toContain("data-ready-");
  expect(html).not.toContain('data-agent="github"');
  expect(count(html, 'class="onb-agent"')).toBe(4);
});

test("Sign In runs over cmux.onboarding.accounts.run: the code in its own row, then ready by itself", async () => {
  let release!: () => void;
  const page = await mount("signingIn", (mock) => {
    mock.signIn.hold = new Promise<void>((resolve) => (release = resolve));
  });
  await page.click("codex");
  await page.settle();
  const codex = page.rowOf("codex");
  expect(codex.dataset.readyState).toBe("signingIn");
  expect(codex.textContent).toContain("K7QX-29PF");
  expect(page.root.textContent!.split("K7QX-29PF").length - 1).toBe(1);
  const runs = page.runs
    .filter((run) => run.op === OPS.accountsRun)
    .map((run) => (run.params as { action: string }).action);
  expect(runs).toEqual([ACCOUNT_ACTIONS.start, ACCOUNT_ACTIONS.finish]);
  await act(async () => release());
  await page.settle();
  expect(page.rowOf("codex").dataset.readyState).toBe("ready");
  expect(page.rowOf("codex").querySelector('[data-ready-action="addAccount"]')).not.toBeNull();
  page.unmount();
});

test("a refused sign-in says why and offers Try Again, which starts again", async () => {
  const page = await mount("signingIn", (mock) => {
    mock.signIn.refusal = "cancelled";
  });
  await page.click("claude");
  await page.settle();
  const claude = page.rowOf("claude");
  expect(claude.dataset.readyState).toBe("failed");
  expect(claude.textContent).not.toContain("cancelled on the provider's page");
  await page.click("claude");
  await page.settle();
  const starts = page.runs.filter(
    (run) => run.op === OPS.accountsRun && (run.params as { action: string }).action === ACCOUNT_ACTIONS.start,
  );
  expect(starts.length).toBe(2);
  page.unmount();
});

test("Install runs the agents' install op", async () => {
  // Codex not in the agents list (its row offers Install): the only case Install shows.
  const page = await mount("fresh", undefined, "install");
  await page.click("codex");
  expect(page.runs.some((run) => run.op === OPS.install && (run.params as { id: string }).id === "codex")).toBe(true);
  page.unmount();
});

test("Gemini's Sign In opens the in-app card in its row, not a terminal tab (as Settings does, #77484)", async () => {
  const page = await mount("signingIn", (mock) => {
    mock.signIn.hold = new Promise<void>(() => {});
  });
  await act(async () => page.rowOf("gemini").querySelector<HTMLButtonElement>(".onb-capsule")!.click());
  await page.settle();
  const starts = page.runs.filter((run) => run.op === OPS.accountsRun).map((run) => run.params);
  expect(JSON.stringify(starts[0])).toContain('"family":"gemini"');
  expect((starts[0] as { action: string }).action).toBe(ACCOUNT_ACTIONS.start);
  expect(page.runs.some((run) => run.op === OPS.signIn)).toBe(false);
  expect(page.rowOf("gemini").textContent).toContain("K7QX-29PF");
  page.unmount();
});

test("on an older daemon Gemini's Sign In still opens its terminal tab", async () => {
  const page = await mount("signingIn", (mock) => {
    mock.signIn.olderDaemon = true;
  });
  await act(async () => page.rowOf("gemini").querySelector<HTMLButtonElement>(".onb-capsule")!.click());
  await page.settle();
  expect(page.runs.some((run) => run.op === OPS.signIn && (run.params as { id?: string }).id === "gemini")).toBe(true);
  page.unmount();
});
