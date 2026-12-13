// l10n-allow-file: test fixtures and assertions, not shipped UI.
import { afterAll, beforeEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { settleReact, teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  DOMRect: dom.window.DOMRect,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (
    /^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|PointerEvent|MouseEvent|FocusEvent)/.test(key) &&
    !(key in scope)
  )
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act, useRef, useState } = await import("react");
const { createRoot } = await import("react-dom/client");
const {
  applyGitHubCloudSetupChoice,
  githubCloudSetupStateFromStatus,
  readCloudGitHubAuthMode,
  readLocalGitHubAccount,
  shouldShowGitHubCloudSetup,
} = await import("../src/agent-session/acpmux/githubCloudSetup");
const { GitHubCloudSetupCard } = await import("../src/agent-session/acpmux/GitHubCloudSetupCard");
const { createGitHubPicker, githubStatusFromReply, useGitHubPicker } =
  await import("../src/agent-session/acpmux/githubRepos");
const { ComposerContext } = await import("../src/agent-session/acpmux/ComposerContext");
const { CloudStartView } = await import("../src/agent-session/acpmux/CloudStartView");
const { CloudRepositoryPicker } = await import("../src/agent-session/acpmux/session-info/CloudRepositoryPicker");
const { GitHubConnectCardView } = await import("../src/agent-session/acpmux/conversation/GitHubConnectCard");
const { forgetAddedRepos, setFolderUseTimes } = await import("../src/agent-session/acpmux/addedRepos");

beforeEach(() => {
  forgetAddedRepos();
  setFolderUseTimes(() => undefined);
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const doc = () => dom.window.document;
const settle = () => act(async () => void (await new Promise((resolve) => setTimeout(resolve, 0))));

// ---- Pure state helper tests ----

test("shouldShowGitHubCloudSetup is true only for first-time Cloud users with unset mode, no App, and local login off", () => {
  expect(
    shouldShowGitHubCloudSetup({
      githubAuthMode: "unset",
      useMyGitHubLogin: false,
      appConnected: false,
    }),
  ).toBe(true);

  // Returning user: App already connected.
  expect(
    shouldShowGitHubCloudSetup({
      githubAuthMode: "unset",
      useMyGitHubLogin: false,
      appConnected: true,
    }),
  ).toBe(false);

  // Returning user: auth mode already chosen.
  for (const mode of ["app", "local", "none"] as const) {
    expect(
      shouldShowGitHubCloudSetup({
        githubAuthMode: mode,
        useMyGitHubLogin: false,
        appConnected: false,
      }),
    ).toBe(false);
  }

  // Returning user: local login already explicitly opted in.
  expect(
    shouldShowGitHubCloudSetup({
      githubAuthMode: "unset",
      useMyGitHubLogin: true,
      appConnected: false,
    }),
  ).toBe(false);

  // Older host that does not report githubAuthMode still has the first-use default.
  expect(
    shouldShowGitHubCloudSetup({
      githubAuthMode: githubCloudSetupStateFromStatus({ state: "not_connected" }).githubAuthMode,
      useMyGitHubLogin: false,
      appConnected: false,
    }),
  ).toBe(true);
  // Before the status read, keep the setup card hidden to avoid a first-load flash.
  expect(shouldShowGitHubCloudSetup(githubCloudSetupStateFromStatus(undefined))).toBe(false);
});

test("applyGitHubCloudSetupChoice updates githubAuthMode and useMyGitHubLogin and dismisses onboarding", () => {
  const initial = {
    githubAuthMode: "unset" as const,
    useMyGitHubLogin: false,
    appConnected: false,
    localAccount: { user: "octocat", host: "github.com" },
  };

  const choseApp = applyGitHubCloudSetupChoice(initial, "app");
  expect(choseApp.githubAuthMode).toBe("app");
  expect(choseApp.useMyGitHubLogin).toBe(false);
  expect(shouldShowGitHubCloudSetup(choseApp)).toBe(false);

  const choseLocal = applyGitHubCloudSetupChoice(initial, "local");
  expect(choseLocal.githubAuthMode).toBe("local");
  expect(choseLocal.useMyGitHubLogin).toBe(true);
  expect(shouldShowGitHubCloudSetup(choseLocal)).toBe(false);

  const skipped = applyGitHubCloudSetupChoice(initial, "none");
  expect(skipped.githubAuthMode).toBe("none");
  expect(skipped.useMyGitHubLogin).toBe(false);
  expect(shouldShowGitHubCloudSetup(skipped)).toBe(false);
});

test("githubStatusFromReply parses onboarding fields cleanly", () => {
  const parsed = githubStatusFromReply({
    state: "not_connected",
    repos_scope: null,
    github_auth_mode: "unset",
    use_my_github_login: false,
    local_account: { user: "@octocat", host: "github.com" },
  });
  expect(parsed.githubAuthMode).toBe("unset");
  expect(parsed.useMyGitHubLogin).toBe(false);
  expect(parsed.localAccount).toEqual({ user: "octocat", host: "github.com" });
  expect(shouldShowGitHubCloudSetup(githubCloudSetupStateFromStatus(parsed))).toBe(true);
  expect(readCloudGitHubAuthMode("unknown")).toBeUndefined();
  expect(readLocalGitHubAccount("@mona")).toEqual({ user: "mona" });
});

// ---- Standalone GitHubCloudSetupCard tests ----

test("GitHubCloudSetupCard renders headline, three clear choices, Recommended badge, and personalized local login", async () => {
  const picked: string[] = [];
  const container = doc().getElementById("root")!;
  const root = createRoot(container);
  try {
    await act(async () =>
      root.render(
        <GitHubCloudSetupCard
          localAccount={{ user: "octocat", host: "github.com" }}
          onChooseApp={() => picked.push("app")}
          onChooseLocal={() => picked.push("local")}
          onSkip={() => picked.push("none")}
        />,
      ),
    );
    const card = container.querySelector("[data-github-cloud-setup]")!;
    expect(card).not.toBeNull();
    expect(card.textContent).toContain("Choose how Cloud accesses GitHub");
    expect(card.textContent).toContain("Install cmux GitHub App");
    expect(card.textContent).toContain("Recommended");
    expect(card.textContent).toContain(
      "Scoped to only the repos you select. Short-lived tokens never touch the Cloud VM, and work even when your Mac is asleep.",
    );
    expect(card.textContent).toContain("Use my Mac's GitHub login");
    expect(card.textContent).toContain("@octocat on github.com");
    expect(card.textContent).toContain("Skip for now");
    expect(card.textContent).toContain("Public repos only. You can connect GitHub anytime in Settings.");

    await act(async () => card.querySelector<HTMLButtonElement>('[data-choice="app"]')!.click());
    await act(async () => card.querySelector<HTMLButtonElement>('[data-choice="local"]')!.click());
    await act(async () => card.querySelector<HTMLButtonElement>('[data-choice="none"]')!.click());
    expect(picked).toEqual(["app", "local", "none"]);
  } finally {
    await act(async () => root.unmount());
    await settleReact();
  }
});

// ---- SourcePicker integration tests ----

function makeGitHubHost(answers: Record<string, unknown>) {
  const calls: Array<[string, Record<string, unknown>]> = [];
  const call = async (method: string, params: Record<string, unknown>) => {
    calls.push([method, params]);
    const answer = answers[method];
    return typeof answer === "function" ? (answer as (p: Record<string, unknown>) => unknown)(params) : answer;
  };
  const store = createGitHubPicker(
    call,
    () => () => undefined,
    () => true,
    () => () => undefined,
  );
  return { calls, answers, store };
}

async function openSourcePickerGitHub(store: ReturnType<typeof createGitHubPicker>) {
  function Tray() {
    const github = useGitHubPicker(store);
    const [cwd, setCwd] = useState("/Users/me/app");
    return (
      <ComposerContext
        summary={{ sessionId: "", cwd }}
        projectChoices={[{ cwd: "/Users/me/app", label: "app" }]}
        onProject={(next: string) => setCwd(next)}
        onNoProject={() => setCwd("")}
        localName="This Mac"
        runMode={{ mode: "cloud", onMode: () => {} }}
        github={github}
      />
    );
  }
  const root = createRoot(doc().getElementById("root")!);
  await act(async () => root.render(<Tray />));
  await act(async () => doc().querySelector<HTMLButtonElement>(".acpmux-location-button")!.click());
  await settle();
  const addProject = [...doc().querySelectorAll<HTMLElement>("[role=option]")].find((el) =>
    el.textContent?.includes("Add project…"),
  )!;
  await act(async () => addProject.click());
  await settle();
  const githubRow = doc().querySelector<HTMLElement>('.acpmux-add-project-palette [data-source="github"]')!;
  await act(async () => githubRow.click());
  await settle();
  return root;
}

function paletteRow(id: string): HTMLElement | undefined {
  return [...doc().querySelectorAll<HTMLElement>(".acpmux-add-project-palette [data-source]")].find(
    (el) => el.dataset.source === id,
  );
}

test("SourcePicker keeps the palette search UI and choosing Connect triggers github.connect and marks mode app", async () => {
  const gh = makeGitHubHost({
    "github.status": {
      state: "not_connected",
      repos_scope: null,
      github_auth_mode: "unset",
      use_my_github_login: false,
      local_account: { user: "octocat", host: "github.com" },
    },
    "cloud.github.setAuthMode": { ok: true },
    "github.connect": { opened: true },
  });
  const root = await openSourcePickerGitHub(gh.store);
  try {
    // Palette search input stays mounted and no bulky onboarding card replaces it.
    expect(doc().querySelector("[data-github-cloud-setup]")).toBeNull();
    expect(doc().querySelector<HTMLInputElement>(".acpmux-add-project-input")?.placeholder).toBe("Search repositories");
    const connectRow = paletteRow("\0connection")!;
    const localRow = paletteRow("\0localLogin")!;
    expect(connectRow).toBeDefined();
    expect(connectRow.textContent).toContain("Connect to GitHub");
    expect(connectRow.textContent).toContain("Recommended");
    expect(localRow).toBeDefined();
    expect(localRow.textContent).toContain("Use my Mac's GitHub login");
    expect(localRow.textContent).toContain("@octocat");

    await act(async () => connectRow.click());
    await settle();
    expect(gh.calls).toContainEqual(["cloud.github.setAuthMode", { mode: "app" }]);
    expect(gh.calls.some(([method]) => method === "github.connect")).toBe(true);
    expect(gh.store.snapshot().status?.githubAuthMode).toBe("app");
  } finally {
    await act(async () => root.unmount());
    await settleReact();
  }
});

test("SourcePicker choosing Mac GitHub login explicitly opts in, marks mode local, and loads repos", async () => {
  const gh = makeGitHubHost({
    "github.status": {
      state: "not_connected",
      repos_scope: null,
      github_auth_mode: "unset",
      use_my_github_login: false,
    },
    "cloud.github.setAuthMode": { ok: true },
  });
  const root = await openSourcePickerGitHub(gh.store);
  try {
    expect(doc().querySelector("[data-github-cloud-setup]")).toBeNull();
    const localRow = paletteRow("\0localLogin")!;
    expect(localRow).toBeDefined();
    expect(localRow.textContent).toContain("Use my Mac's GitHub login");
    gh.answers["github.status"] = {
      state: "ready",
      repos_scope: "all",
      own_login: true,
      account: "octocat",
      github_auth_mode: "local",
      use_my_github_login: true,
    };
    gh.answers["github.repos.list"] = {
      repos: [{ full_name: "octocat/demo", private: true, default_branch: "main" }],
      truncated: false,
    };
    await act(async () => localRow.click());
    await settle();
    expect(gh.calls).toContainEqual(["cloud.github.setAuthMode", { mode: "local", use_my_github_login: true }]);
    expect(gh.store.snapshot().status?.githubAuthMode).toBe("local");
    expect(gh.store.snapshot().status?.useMyGitHubLogin).toBe(true);
    expect(paletteRow("octocat/demo")).toBeDefined();
  } finally {
    await act(async () => root.unmount());
    await settleReact();
  }
});

test("SourcePicker lists repositories directly when App is connected without showing connect or local login rows", async () => {
  const gh = makeGitHubHost({
    "github.status": { state: "ready", repos_scope: "selected", github_auth_mode: "unset", use_my_github_login: false },
    "github.repos.list": {
      repos: [{ full_name: "acme/web", private: false, default_branch: "main" }],
      truncated: false,
    },
  });
  const root = await openSourcePickerGitHub(gh.store);
  try {
    expect(doc().querySelector("[data-github-cloud-setup]")).toBeNull();
    expect(paletteRow("\0localLogin")).toBeUndefined();
    expect(paletteRow("acme/web")).toBeDefined();
  } finally {
    await act(async () => root.unmount());
    await settleReact();
  }
});

// ---- CloudStartView integration tests ----

test("CloudStartView shows onboarding card on first-time seed.needs_github and handles App, Local, and Skip", async () => {
  const failed = {
    key: "k1",
    task: "fix CI",
    state: "failed" as const,
    retryable: true,
    code: "seed.needs_github",
    repository: "github:acme/web",
    message: "Connect GitHub so Cloud can clone acme/web.",
  };

  // App choice triggers github.connect + records mode "app".
  {
    const gh = makeGitHubHost({
      "cloud.github.setAuthMode": { ok: true },
      "github.connect": { opened: false },
      "github.status": { state: "ready", repos_scope: "selected", github_auth_mode: "app" },
      "github.repos.list": { repos: [], truncated: false },
    });
    const choices: string[] = [];
    let retried = 0;
    const container = doc().getElementById("root")!;
    const root = createRoot(container);
    try {
      await act(async () =>
        root.render(
          <CloudStartView
            start={failed}
            githubStore={gh.store}
            githubSetup={{
              githubAuthMode: "unset",
              useMyGitHubLogin: false,
              appConnected: false,
              localAccount: { user: "alice", host: "github.com" },
            }}
            onGitHubSetupChoice={(c) => choices.push(c)}
            onRetry={() => void (retried += 1)}
          />,
        ),
      );
      const card = container.querySelector("[data-github-cloud-setup]")!;
      expect(card).not.toBeNull();
      expect(card.textContent).toContain("@alice on github.com");
      await act(async () => card.querySelector<HTMLButtonElement>('[data-choice="app"]')!.click());
      await settle();
      expect(choices).toEqual(["app"]);
      expect(gh.calls).toContainEqual(["cloud.github.setAuthMode", { mode: "app" }]);
      expect(gh.calls).toContainEqual(["github.connect", { repo: "acme/web" }]);
      expect(retried).toBe(1);
      expect(container.querySelector("[data-github-cloud-setup]")).toBeNull();
    } finally {
      await act(async () => root.unmount());
      await settleReact();
    }
  }

  // Local choice opts into use_my_github_login and retries.
  {
    const gh = makeGitHubHost({
      "cloud.github.setAuthMode": { ok: true },
      "github.status": {
        state: "ready",
        repos_scope: "all",
        own_login: true,
        github_auth_mode: "local",
        use_my_github_login: true,
      },
      "github.repos.list": { repos: [], truncated: false },
    });
    let retried = 0;
    const container = doc().getElementById("root")!;
    const root = createRoot(container);
    try {
      await act(async () =>
        root.render(
          <CloudStartView
            start={failed}
            githubStore={gh.store}
            githubSetup={{ githubAuthMode: "unset", useMyGitHubLogin: false, appConnected: false }}
            onRetry={() => void (retried += 1)}
          />,
        ),
      );
      const card = container.querySelector("[data-github-cloud-setup]")!;
      await act(async () => card.querySelector<HTMLButtonElement>('[data-choice="local"]')!.click());
      await settle();
      expect(gh.calls).toContainEqual(["cloud.github.setAuthMode", { mode: "local", use_my_github_login: true }]);
      expect(retried).toBe(1);
    } finally {
      await act(async () => root.unmount());
      await settleReact();
    }
  }

  // Returning user sees standard Connect GitHub button, no onboarding card.
  {
    const gh = makeGitHubHost({});
    const container = doc().getElementById("root")!;
    const root = createRoot(container);
    try {
      await act(async () =>
        root.render(
          <CloudStartView
            start={failed}
            githubStore={gh.store}
            githubSetup={{ githubAuthMode: "none", useMyGitHubLogin: false, appConnected: false }}
            onRetry={() => {}}
          />,
        ),
      );
      expect(container.querySelector("[data-github-cloud-setup]")).toBeNull();
      expect(container.querySelector('[data-action="connect-github"]')).not.toBeNull();
    } finally {
      await act(async () => root.unmount());
      await settleReact();
    }
  }
});

// ---- CloudRepositoryPicker integration test ----

test("CloudRepositoryPicker keeps legacy setup hidden until the repository response loads", async () => {
  const calls: Array<[string, Record<string, unknown>]> = [];
  let resolveList: ((reply: unknown) => void) | undefined;
  const request = async <T = unknown,>(method: string, params: Record<string, unknown> = {}): Promise<T> => {
    calls.push([method, params]);
    if (method === "cloud.repo.list") {
      return new Promise<T>((resolve) => {
        resolveList = resolve as (reply: unknown) => void;
      });
    }
    return { ok: true } as T;
  };
  function Harness() {
    const anchor = useRef<HTMLButtonElement>(null);
    return (
      <>
        <button ref={anchor} type="button">
          Add repo
        </button>
        <CloudRepositoryPicker
          session="s1"
          anchor={anchor}
          open
          onOpenChange={() => {}}
          onAttached={() => {}}
          request={request}
        />
      </>
    );
  }
  const container = doc().getElementById("root")!;
  const root = createRoot(container);
  try {
    await act(async () => root.render(<Harness />));
    await settle();
    expect(doc().querySelector("[data-github-cloud-actions]")).toBeNull();
    expect(resolveList).toBeDefined();

    resolveList?.({
      repos: [{ fullName: "public/demo", private: false, source: "recent" }],
      use_my_github_login: false,
    });
    await settle();
    expect(doc().querySelector("[data-github-cloud-setup]")).toBeNull();
    expect(doc().querySelector(".acpmux-cloud-repository-search")).not.toBeNull();
    const actions = doc().querySelector("[data-github-cloud-actions]")!;
    expect(actions).not.toBeNull();
    expect(actions.querySelector('[data-choice="app"]')).not.toBeNull();
    const localBtn = actions.querySelector<HTMLButtonElement>('[data-choice="local"]')!;
    expect(localBtn).not.toBeNull();

    await act(async () => localBtn.click());
    await settle();
    expect(calls).toContainEqual(["cloud.github.setAuthMode", { mode: "local", use_my_github_login: true }]);
    expect(doc().querySelector("[data-github-cloud-actions]")).toBeNull();
  } finally {
    await act(async () => root.unmount());
    await settleReact();
  }
});

// ---- GitHubConnectCard transparent copy test ----

test("GitHubConnectCard keeps GitHub App CTA primary and explains local login is opt-in when repo is not covered", async () => {
  const container = doc().getElementById("root")!;
  const root = createRoot(container);
  try {
    await act(async () =>
      root.render(
        <GitHubConnectCardView
          need={{ reason: "not-covered", repo: "acme/private", callId: "c1" }}
          phase={{ kind: "idle" }}
          offer
          onConnect={() => {}}
          onContinue={() => {}}
        />,
      ),
    );
    const primary = container.querySelector(".cv-turn-error__primary");
    expect(primary?.textContent).toBe("Sign in with GitHub");
    const hint = container.querySelector("[data-local-login-hint]");
    expect(hint?.textContent).toContain("Your Mac's GitHub login isn't shared automatically");
    expect(hint?.textContent).toContain("repo-scoped local proxy");
  } finally {
    await act(async () => root.unmount());
    await settleReact();
  }
});
