// First-time Welcome to cmux NEXT Cloud decision model and hook (cloudWelcome.ts).
import { afterEach, expect, test } from "bun:test";
import { act, createElement, useEffect } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { memoryTipHost, type TipHost } from "../../ui/featureTips/store";
import {
  CLOUD_WELCOME_ID,
  cloudWelcomeRecord,
  isGitHubAlreadySetUp,
  openCloudWelcomeSettings,
  shouldShowCloudWelcome,
  useCloudWelcome,
  type CloudWelcomeController,
  type CloudWelcomeDeps,
} from "./cloudWelcome";
import { readGitHubStatus, type GitHubStatus } from "./githubRepos";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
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

const UNCONFIGURED: GitHubStatus = {
  state: "not_connected",
  reposScope: null,
  githubAuthMode: "unset",
  useMyGitHubLogin: false,
};

test("cloudWelcomeRecord: open only when absent, done when recorded or host keeps no records", () => {
  expect(cloudWelcomeRecord({})).toBe("open");
  expect(cloudWelcomeRecord({ "cloud-chat": "closed" })).toBe("open");
  expect(cloudWelcomeRecord({ [CLOUD_WELCOME_ID]: "closed" })).toBe("done");
  expect(cloudWelcomeRecord({ [CLOUD_WELCOME_ID]: "used" })).toBe("done");
  expect(cloudWelcomeRecord({ [CLOUD_WELCOME_ID]: "shown" })).toBe("done");
  expect(cloudWelcomeRecord(undefined)).toBe("done");
});

test("shouldShowCloudWelcome: shows strictly when open, key page, Cloud selected, and GitHub not set up", () => {
  const base = {
    record: "open" as const,
    pageKey: true,
    cloudSelected: true,
    githubStatus: UNCONFIGURED,
  };
  expect(shouldShowCloudWelcome(base)).toBe(true);
  // Undefined githubAuthMode on not_connected also counts as not set up yet.
  expect(shouldShowCloudWelcome({ ...base, githubStatus: { state: "not_connected", reposScope: null } })).toBe(true);

  // Suppressed by tip record, page key state, or selection state.
  expect(shouldShowCloudWelcome({ ...base, record: "unknown" })).toBe(false);
  expect(shouldShowCloudWelcome({ ...base, record: "done" })).toBe(false);
  expect(shouldShowCloudWelcome({ ...base, pageKey: false })).toBe(false);
  expect(shouldShowCloudWelcome({ ...base, cloudSelected: false })).toBe(false);
  expect(shouldShowCloudWelcome({ ...base, githubStatus: undefined })).toBe(false);

  // Suppressed when GitHub App is connected or local login proxy is ready.
  expect(shouldShowCloudWelcome({ ...base, githubStatus: { state: "ready", reposScope: "all" } })).toBe(false);
  expect(shouldShowCloudWelcome({ ...base, githubStatus: { state: "ready", reposScope: "all", ownLogin: true } })).toBe(
    false,
  );

  // Suppressed when useMyGitHubLogin is enabled or githubAuthMode is explicitly configured.
  expect(
    shouldShowCloudWelcome({
      ...base,
      githubStatus: { state: "not_connected", reposScope: null, useMyGitHubLogin: true },
    }),
  ).toBe(false);
  for (const mode of ["app", "local", "none"] as const) {
    expect(
      shouldShowCloudWelcome({
        ...base,
        githubStatus: { state: "not_connected", reposScope: null, githubAuthMode: mode },
      }),
    ).toBe(false);
  }

  // Suppressed when unavailable (e.g. signed out before Cloud sign-in, not configured, unreachable).
  for (const reason of ["signed_out", "not_configured", "not_allowed", "unreachable"] as const) {
    expect(
      shouldShowCloudWelcome({
        ...base,
        githubStatus: { state: "unavailable", reposScope: null, reason },
      }),
    ).toBe(false);
  }
});

test("isGitHubAlreadySetUp distinguishes configured states from unavailable/unset", () => {
  expect(isGitHubAlreadySetUp(undefined)).toBe(false);
  expect(isGitHubAlreadySetUp(UNCONFIGURED)).toBe(false);
  expect(isGitHubAlreadySetUp({ state: "unavailable", reposScope: null, reason: "signed_out" })).toBe(false);
  expect(isGitHubAlreadySetUp({ state: "ready", reposScope: "selected" })).toBe(true);
  expect(isGitHubAlreadySetUp({ state: "ready", reposScope: "all", ownLogin: true })).toBe(true);
  expect(isGitHubAlreadySetUp({ state: "not_connected", reposScope: null, useMyGitHubLogin: true })).toBe(true);
  expect(isGitHubAlreadySetUp({ state: "not_connected", reposScope: null, githubAuthMode: "app" })).toBe(true);
  expect(isGitHubAlreadySetUp({ state: "not_connected", reposScope: null, githubAuthMode: "local" })).toBe(true);
  expect(isGitHubAlreadySetUp({ state: "not_connected", reposScope: null, githubAuthMode: "none" })).toBe(true);
});

test("openCloudWelcomeSettings calls action.run openSettings and falls back to cmux://settings/<section>", async () => {
  const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
  const links: string[] = [];
  await openCloudWelcomeSettings(
    "cloud",
    async (method, params) => {
      calls.push({ method, params });
      return {};
    },
    (href) => links.push(href),
  );
  expect(calls).toEqual([{ method: "action.run", params: { id: "openSettings", section: "cloud" } }]);
  expect(links).toEqual([]);

  await openCloudWelcomeSettings(
    "projects",
    async () => {
      throw new Error("no host");
    },
    (href) => links.push(href),
  );
  expect(links).toEqual(["cmux://settings/projects"]);
});

async function mountController(deps: CloudWelcomeDeps) {
  const container = installDom();
  let latest: CloudWelcomeController | undefined;
  function Probe({ adoption }: { adoption: number }) {
    const controller = useCloudWelcome({ ...deps, adoption });
    useEffect(() => {
      latest = controller;
    });
    return null;
  }
  root = createRoot(container);
  await act(async () => root!.render(createElement(Probe, { adoption: deps.adoption ?? 0 })));
  return {
    current: () => latest!,
    adopt: async (adoption: number) => {
      await act(async () => root!.render(createElement(Probe, { adoption })));
    },
  };
}

test("useCloudWelcome opens once on first Cloud selection, ignores claim cooldown, and persists closed/used", async () => {
  const host = memoryTipHost();
  let claims = 0;
  const spyHost: TipHost = {
    ...host,
    claim: async () => {
      claims += 1;
      return false;
    },
  };
  const actions: Array<{ method: string; params: Record<string, unknown> }> = [];
  const mounted = await mountController({
    host: spyHost,
    readStatus: async () => UNCONFIGURED,
    isKey: () => true,
    call: async (method, params) => {
      actions.push({ method, params });
      return {};
    },
    openLink: () => undefined,
  });

  expect(mounted.current().open).toBe(false);
  await act(async () => {
    mounted.current().onCloudSelected();
  });
  await settleReact();
  expect(mounted.current().open).toBe(true);
  expect(claims).toBe(0);

  await act(async () => {
    mounted.current().openSettings("cloud");
  });
  await settleReact();
  expect(mounted.current().open).toBe(false);
  expect(host.records[CLOUD_WELCOME_ID]).toBe("used");
  expect(actions).toEqual([{ method: "action.run", params: { id: "openSettings", section: "cloud" } }]);

  // Selecting Cloud again never reopens once persisted.
  await act(async () => {
    mounted.current().onCloudSelected();
  });
  await settleReact();
  expect(mounted.current().open).toBe(false);
});

test("useCloudWelcome does not open on background/spare tabs or when already recorded", async () => {
  const host = memoryTipHost();
  let statusReads = 0;
  const bg = await mountController({
    host,
    readStatus: async () => {
      statusReads += 1;
      return UNCONFIGURED;
    },
    isKey: () => false,
  });
  await act(async () => {
    bg.current().onCloudSelected();
  });
  await settleReact();
  expect(bg.current().open).toBe(false);
  expect(statusReads).toBe(0);

  // Already recorded in tips.state -> never reads GitHub status or opens.
  await act(async () => root!.unmount());
  root = undefined;
  const seenHost = memoryTipHost({ [CLOUD_WELCOME_ID]: "closed" });
  const seen = await mountController({
    host: seenHost,
    readStatus: async () => {
      statusReads += 1;
      return UNCONFIGURED;
    },
    isKey: () => true,
  });
  await act(async () => {
    seen.current().onCloudSelected();
  });
  await settleReact();
  expect(seen.current().open).toBe(false);
  expect(statusReads).toBe(0);
});

test("useCloudWelcome quietly marks used when GitHub is already set up, but leaves signed_out unrecorded", async () => {
  const readyHost = memoryTipHost();
  const ready = await mountController({
    host: readyHost,
    readStatus: async () => ({ state: "ready", reposScope: "all" }),
    isKey: () => true,
  });
  await act(async () => {
    ready.current().onCloudSelected();
  });
  await settleReact();
  expect(ready.current().open).toBe(false);
  expect(readyHost.records[CLOUD_WELCOME_ID]).toBe("used");

  await act(async () => root!.unmount());
  root = undefined;

  let signedIn = false;
  const signedOutHost = memoryTipHost();
  const signedOut = await mountController({
    host: signedOutHost,
    readStatus: async () =>
      signedIn ? UNCONFIGURED : { state: "unavailable", reposScope: null, reason: "signed_out" },
    isKey: () => true,
  });
  await act(async () => {
    signedOut.current().onCloudSelected();
  });
  await settleReact();
  expect(signedOut.current().open).toBe(false);
  expect(signedOutHost.records[CLOUD_WELCOME_ID]).toBeUndefined();

  // After signing in, selecting Cloud shows the welcome modal.
  signedIn = true;
  await act(async () => {
    signedOut.current().onCloudSelected();
  });
  await settleReact();
  expect(signedOut.current().open).toBe(true);

  // Dismiss persists "closed".
  await act(async () => {
    signedOut.current().dismiss();
  });
  await settleReact();
  expect(signedOut.current().open).toBe(false);
  expect(signedOutHost.records[CLOUD_WELCOME_ID]).toBe("closed");
});

test("readGitHubStatus parses host reply and degrades cleanly to unreachable on error", async () => {
  const unset = await readGitHubStatus(async () => ({
    state: "not_connected",
    repos_scope: null,
    github_auth_mode: "unset",
    use_my_github_login: false,
  }));
  expect(unset).toEqual({
    state: "not_connected",
    reposScope: null,
    githubAuthMode: "unset",
    useMyGitHubLogin: false,
  });

  const failed = await readGitHubStatus(async () => {
    throw new Error("boom");
  });
  expect(failed).toEqual({
    state: "unavailable",
    reposScope: null,
    reason: "unreachable",
  });
});

test("useCloudWelcome closes if the spare page is adopted by a new tab", async () => {
  const host = memoryTipHost();
  const mounted = await mountController({
    host,
    readStatus: async () => UNCONFIGURED,
    isKey: () => true,
    adoption: 0,
  });
  await act(async () => {
    mounted.current().onCloudSelected();
  });
  await settleReact();
  expect(mounted.current().open).toBe(true);
  await mounted.adopt(1);
  expect(mounted.current().open).toBe(false);
});
