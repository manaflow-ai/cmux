// Immersive onboarding coverage for the shared harness list and its account and setup gestures.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { setAppLanguage } from "../../shared/appLanguage";
import { createStrings } from "../../shared/i18n";
import { ACCOUNT_ACTIONS } from "../../shared/signIn/accountSignIn";
import table from "../generated/strings.json";
import { OPS, type OnboardingState } from "../ops";
import type { ImmersiveAgentItem } from "./ImmersiveAgents";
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
  await setAppLanguage(null);
  document.documentElement.classList.remove("cmux-immersive");
});
afterAll(restore);

const sampleAgents: ImmersiveAgentItem[] = [
  { id: "chief", name: "Chief", installed: true, signedIn: false },
  { id: "unii", name: "Unii", installed: true, signedIn: false },
  { id: "cloud-v2", name: "Cloud v2", installed: true, signedIn: true },
  { id: "claude-blank", name: "Claude (blank)", installed: true, signedIn: false },
  { id: "codex", name: "Codex", installed: false, signedIn: false },
  { id: "gemini", name: "Gemini", installed: true, signedIn: true },
  { id: "claude", name: "Claude", installed: true, signedIn: false },
  { id: "codex-acp", name: "Codex ACP", installed: true, signedIn: false },
];

async function mount(
  overrides: Partial<ImmersivePayload> = {},
  onCall?: (op: string, params: unknown) => Promise<unknown> | unknown,
  languages: readonly string[] = ["en"],
) {
  const calls: { op: string; params: unknown }[] = [];
  const client = {
    call: async (op: string, params: unknown) => {
      calls.push({ op, params });
      if (onCall) return (await onCall(op, params)) as never;
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const payload: ImmersivePayload = {
    ...basePayload(),
    stage: "Agents",
    stageIndex: 2,
    agentsLoaded: true,
    agents: sampleAgents,
    ...overrides,
  };
  const el = document.createElement("div");
  document.body.append(el);
  const reactRoot = createRoot(el);
  mounted.push({ root: reactRoot, el });
  await act(async () =>
    reactRoot.render(
      <ImmersiveOnboardingRoot client={client} initial={payload} strings={createStrings(table, languages)} />,
    ),
  );
  const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  return { root: el, calls, settle };
}

test("adapts the legacy payload and keeps ready harnesses first", async () => {
  const { root } = await mount();
  const rows = [...root.querySelectorAll<HTMLElement>(".onb-agent[data-agent]")];
  expect(rows.map((row) => row.dataset.agent)).toEqual(["gemini", "claude", "codex"]);

  const gemini = rows[0]!;
  expect(gemini.querySelector(".onb-agent-name")?.textContent).toBe("Gemini CLI");
  expect(gemini.querySelector(".onb-agent-pill")?.textContent).toBe("Signed in");
  expect(gemini.querySelector(".onb-agent-pill")?.getAttribute("data-state")).toBe("done");

  const claude = rows[1]!;
  expect(claude.querySelector(".onb-agent-name")?.textContent).toBe("Claude Code");
  expect(claude.querySelector(".onb-agent-pill")?.textContent).toBe("Not signed in");
  expect(claude.querySelector("button")?.textContent?.trim()).toBe("Sign In");

  const codex = rows[2]!;
  expect(codex.querySelector(".onb-agent-name")?.textContent).toBe("Codex");
  expect(codex.querySelector(".onb-agent-pill")?.textContent).toBe("Not installed");
  expect(codex.querySelector("button")?.textContent?.trim()).toBe("Install");
});

test("the shared controls send terminal Sign In and Install when readiness is absent", async () => {
  const { root, calls } = await mount();
  const button = (id: string) => root.querySelector<HTMLButtonElement>(`.onb-agent[data-agent="${id}"] button`)!;
  for (const id of ["claude", "codex"]) {
    const control = button(id);
    expect(control.type).toBe("button");
    expect(control.tabIndex).toBe(0);
    await act(async () => control.click());
  }
  expect(calls.filter((c) => c.op === OPS.signIn || c.op === OPS.install)).toEqual([
    { op: OPS.signIn, params: { id: "claude" } },
    { op: OPS.install, params: { id: "codex" } },
  ]);
});

test("a failed install keeps its retry and routes its setup guide through the host", async () => {
  const guide = "https://developers.openai.com/codex/cli";
  const { root, calls } = await mount({
    agents: {
      loaded: true,
      signingIn: null,
      signInFailed: false,
      rows: [
        {
          id: "codex",
          name: "Codex",
          auth: "signedOut",
          offersSignIn: false,
          icon: null,
          install: { state: "failed", message: "Installer exited", vendorURL: guide },
        },
      ],
    },
  });
  const row = root.querySelector<HTMLElement>('.onb-agent[data-agent="codex"]')!;
  expect(row.querySelector(".onb-agent-pill")?.textContent).toBe("Install failed");
  expect(row.querySelector(".onb-agent-pill")?.getAttribute("title")).toBe("Installer exited");
  expect(row.dataset.trailing).toBe("retry");
  await act(async () => row.querySelector<HTMLAnchorElement>("a")!.click());
  await act(async () => row.querySelector<HTMLButtonElement>("button")!.click());
  expect(calls).toContainEqual({ op: "cmux.onboarding.agents.openPage", params: { url: guide } });
  expect(calls).toContainEqual({ op: OPS.install, params: { id: "codex" } });
});

test("in-place account Sign In runs over cmux.onboarding.accounts.run and shows DeviceSignInCard", async () => {
  let releaseFinish!: () => void;
  const finishHold = new Promise<void>((resolve) => {
    releaseFinish = resolve;
  });
  const readiness: NonNullable<OnboardingState["signInReadiness"]> = {
    providers: [{ family: "codex", state: "signInRequired", account: "codex-login" }],
  };
  const { root, calls, settle } = await mount(
    {
      agents: {
        loaded: true,
        signingIn: null,
        signInFailed: false,
        rows: [{ id: "codex", name: "Codex", auth: "signedOut", offersSignIn: true, icon: null }],
      },
      signInAccounts: [
        { id: "codex-login", family: "codex", name: "ChatGPT", signedIn: false, default: true, builtin: true },
      ],
      signInReadiness: readiness,
    },
    async (op, params) => {
      if (op !== OPS.accountsRun) return {};
      const action = (params as { action?: string }).action;
      if (action === ACCOUNT_ACTIONS.start) {
        return {
          signIn: {
            account: "codex-login",
            loginId: "login-1",
            url: "https://auth.openai.com/codex/device",
            userCode: "K7QX-29PF",
            needsCode: false,
            expiresAtMs: Date.now() + 60_000,
            added: false,
          },
        };
      }
      if (action === ACCOUNT_ACTIONS.finish) {
        await finishHold;
        return { finished: { signedIn: true, account: "lucas@cmux.com" } };
      }
      return {};
    },
  );

  const btn = root.querySelector<HTMLButtonElement>('.onb-agent[data-agent="codex"] button')!;
  await act(async () => btn.click());
  await settle();

  const row = root.querySelector<HTMLElement>('.onb-agent[data-agent="codex"]')!;
  expect(row.hasAttribute("data-signing")).toBe(true);
  expect(row.textContent).toContain("K7QX-29PF");
  expect(calls).toContainEqual({
    op: "cmux.onboarding.immersive",
    params: { action: "setInlineSignInActive", active: true },
  });

  await act(async () => releaseFinish());
  await settle();
  expect(row.dataset.readyState).toBe("ready");
  expect(row.hasAttribute("data-signing")).toBe(false);
  const manage = row.querySelector<HTMLAnchorElement>('a[data-sign-in-action="manage"]')!;
  await act(async () => manage.click());
  expect(calls).toContainEqual({
    op: "cmux.onboarding.agents.openPage",
    params: { url: "https://chatgpt.com/settings/usage" },
  });
});

test("Make cmux yours renders Window style choices and sends setChromeStyle", async () => {
  const { root, calls } = await mount({
    stage: "Make Yours",
    stageIndex: 5,
    chromeStyle: "flat",
    chromeStyles: [
      { id: "flat", name: "Flat" },
      { id: "shell", name: "Shell" },
      { id: "connected-tab-sheet", name: "Tab sheet" },
    ],
  });
  const group = root.querySelector<HTMLElement>('[role="radiogroup"][aria-label="Window style"]');
  expect(group).not.toBeNull();
  const buttons = [...group!.querySelectorAll<HTMLButtonElement>("button")];
  expect(buttons.map((b) => b.textContent?.trim())).toEqual(["Flat", "Shell", "Tab sheet"]);
  expect(buttons.every((b) => b.querySelector("svg.imm-chrome-icon") !== null)).toBe(true);
  expect(buttons[0]?.getAttribute("aria-checked")).toBe("true");

  await act(async () => buttons[1]!.click());
  expect(calls).toContainEqual({
    op: "cmux.onboarding.immersive",
    params: { action: "setChromeStyle", value: "shell" },
  });
});

test("Language button renders in bottom-right on overlay and TourBottomHUD and sends openLanguageMenu", async () => {
  const { root, calls } = await mount({
    stage: "Agents",
    stageIndex: 2,
    language: "ja",
    languageLabel: "日本語",
  });
  const btn = root.querySelector<HTMLButtonElement>("button.imm-lang-btn");
  expect(btn).not.toBeNull();
  expect(btn!.textContent?.trim()).toBe("日本語");
  await act(async () => btn!.click());
  expect(
    calls.some(
      (c) =>
        c.op === "cmux.onboarding.immersive" &&
        typeof c.params === "object" &&
        c.params !== null &&
        (c.params as { action?: unknown }).action === "openLanguageMenu",
    ),
  ).toBe(true);

  const tour = await mount({
    surface: "tourBottom",
    stage: "Live Tour",
    stageIndex: 1,
    beat: 2,
    language: "en",
    languageLabel: "English",
  });
  const tourBtn = tour.root.querySelector<HTMLButtonElement>("button.imm-lang-btn.imm-lang-btn-tour");
  expect(tourBtn).not.toBeNull();
  expect(tourBtn!.textContent?.trim()).toBe("English");
  await act(async () => tourBtn!.click());
  expect(
    tour.calls.some(
      (c) =>
        c.op === "cmux.onboarding.immersive" &&
        typeof c.params === "object" &&
        c.params !== null &&
        (c.params as { action?: unknown }).action === "openLanguageMenu",
    ),
  ).toBe(true);
});

test("The outro hides the cursor and has no setup navigation", async () => {
  const originalMatchMedia = window.matchMedia;
  window.matchMedia = (() =>
    ({
      matches: true,
      media: "(prefers-reduced-motion: reduce)",
      onchange: null,
      addListener: () => {},
      removeListener: () => {},
      addEventListener: () => {},
      removeEventListener: () => {},
      dispatchEvent: () => false,
    }) as MediaQueryList) as typeof window.matchMedia;
  try {
    const { root } = await mount({
      stage: "Card",
      stageIndex: 6,
    });
    const caret = root.querySelector<HTMLElement>(".imm-prompt-caret");
    expect(caret).not.toBeNull();
    expect(caret!.dataset.phase).toBe("hidden");
    expect(root.querySelector(".imm-back-btn, .imm-dot-btn")).toBeNull();
    expect(root.textContent).not.toContain("You're all set");
  } finally {
    window.matchMedia = originalMatchMedia;
  }
});

test("Immersive onboarding renders localized Japanese copy across stages", async () => {
  const originalMatchMedia = window.matchMedia;
  window.matchMedia = (() =>
    ({
      matches: true,
      media: "(prefers-reduced-motion: reduce)",
      onchange: null,
      addListener: () => {},
      removeListener: () => {},
      addEventListener: () => {},
      removeEventListener: () => {},
      dispatchEvent: () => false,
    }) as MediaQueryList) as typeof window.matchMedia;
  try {
    const agents = await mount({ stage: "Agents", stageIndex: 2, language: "ja", languageLabel: "日本語" }, undefined, [
      "ja",
    ]);
    expect(agents.root.querySelector(".imm-card-title")?.textContent).toBe("エージェントを設定");
    expect(agents.root.querySelector(".imm-primary-full")?.textContent).toContain("次へ");

    const splash = await mount({ stage: "Splash", stageIndex: 0, language: "ja", languageLabel: "日本語" }, undefined, [
      "ja",
    ]);
    expect(splash.root.querySelector(".imm-bb-hero-cta")?.textContent).toContain("はじめる");

    const tourTop = await mount(
      { surface: "tourTop", stage: "Live Tour", stageIndex: 1, beat: 2, language: "ja", languageLabel: "日本語" },
      undefined,
      ["ja"],
    );
    expect(tourTop.root.querySelector(".imm-tour-title")?.textContent).toBe(
      "ショートカットでワークスペースを組み立てる。",
    );

    const yours = await mount(
      {
        stage: "Make Yours",
        stageIndex: 5,
        chromeStyle: "flat",
        chromeStyles: [
          { id: "flat", name: "Flat" },
          { id: "shell", name: "Shell" },
          { id: "connected-tab-sheet", name: "Tab sheet" },
        ],
        language: "ja",
        languageLabel: "日本語",
      },
      undefined,
      ["ja"],
    );
    expect(yours.root.querySelector(".imm-yours-title")?.textContent).toBe("cmuxを自分好みに");
    expect(yours.root.querySelector('[role="radiogroup"]')?.getAttribute("aria-label")).toBe("ウィンドウスタイル");

    const finale = await mount({ stage: "Card", stageIndex: 6, language: "ja", languageLabel: "日本語" }, undefined, [
      "ja",
    ]);
    expect(finale.root.querySelector(".imm-finale-title")?.textContent).toBe("cmuxへようこそ");
  } finally {
    window.matchMedia = originalMatchMedia;
    await setAppLanguage(null);
  }
});
