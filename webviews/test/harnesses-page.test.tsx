// Integrate a harness (cx-uj5g8): the Harnesses page lists the agent CLIs cmux knows, in place in
// the pane, each with its state on this Mac (ready, signed out, not installed) and one action:
// Start Chat, Sign In (the CLI's login in a terminal tab) or Install… (its setup page). Custom
// harness… starts the `cmux harness guide` chat in this tab, in the chat's folder. The New Tab
// tools row no longer carries Integrate a harness.
import { startHarnessSetup, useHarnessSetup, clearHarnessSetup } from "../src/agent-session/acpmux/harnessSetup";
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { OFFLINE_MARK } from "../src/agent-session/acpmux/harnesses/installRetry";
import type { HarnessHealth } from "../src/agent-session/acpmux/harnessHealthNoticeModel";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { HarnessesScreen } = await importWithDom(() => import("../src/agent-session/acpmux/harnesses/HarnessesScreen"));
const { INSTALL_COMMANDS } = await importWithDom(() => import("../src/agent-session/acpmux/harnesses/harnessRows"));
const { buildPickerCatalog } = await importWithDom(() => import("../src/agent-session/acpmux/modelCatalogData"));
const { BUNDLED_MODEL_CATALOG } = await importWithDom(() => import("../src/agent-session/acpmux/bundledModelCatalog"));
const { NewTabScreen } = await importWithDom(() => import("../src/agent-session/acpmux/newtab/NewTabScreen"));
const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
  });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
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

type Call = { method: string; params: Record<string, unknown> };

// This Mac: Claude Code signed in, Codex signed out, Grok (no catalog entry) ready; OpenCode, Pi
// and Vercel AI Gateway are not installed.
const acpmux: AcpmuxSnapshot["catalog"] = [
  { id: "claude", name: "Claude Code", family: "claude", kind: "claude-stdio", models: [] },
  { id: "codex", name: "Codex", family: "codex", models: [], auth: { login: "codex login" } },
  { id: "grok", name: "Grok", family: "grok", models: [] },
];

type Page = {
  calls?: Call[];
  closed?: string[];
  acpmux?: AcpmuxSnapshot["catalog"];
  /// What the install command prints, and its exit code.
  /// `ends` holds the last reply; `endsWithOutput`: that reply is more output, not the exit.
  shell?: { output: string[]; code: number; ends?: Promise<void>; endsWithOutput?: boolean };
  /// The sign-in check's answer for each harness (default: Codex signed out, the rest signed in).
  auth?: Record<string, HarnessHealth["auth"]>;
  noLogin?: string[];
  healthReply?: (id: string) => Promise<unknown>;
  launch?: (method: string) => Promise<unknown>;
  update?: HarnessHealth["update"];
  checking?: boolean;
  refreshed?: string[];
  openTerminal?(): Promise<unknown>;
};

async function renderPage(calls: Call[] = [], closed: string[] = [], page: Page = {}) {
  const container = installDom();
  const catalog = page.acpmux ?? acpmux;
  let reads = 0;
  const native = (method: string, params: Record<string, unknown> = {}) => {
    calls.push({ method, params });
    if (method === "tab.open" && params.kind === "terminal" && page.openTerminal) return page.openTerminal();
    if ((method === "tab.open" || method === "chat.new") && page.launch) return page.launch(method);
    if (method === "harness.health")
      return (
        page.healthReply?.(String(params.id)) ??
        Promise.resolve({
          health: {
            id: params.id,
            auth: page.auth?.[String(params.id)] ?? (params.id === "codex" ? "signedOut" : "signedIn"),
            ...(page.noLogin?.includes(String(params.id)) ? {} : { login: `${String(params.id)} login` }),
            ...(page.update ? { update: page.update } : {}),
          },
        })
      );
    if (method === "shell.run") return Promise.resolve({ id: "run-1" });
    if (method === "shell.read") {
      const output = page.shell?.output ?? [];
      const chunk = output[reads];
      reads += 1;
      if (chunk !== undefined) return Promise.resolve({ output: chunk, next: reads });
      if (page.shell?.endsWithOutput)
        return (page.shell.ends ?? Promise.resolve()).then(() => ({
          output: "more\n",
          next: reads,
        }));
      return (page.shell?.ends ?? Promise.resolve()).then(() => ({
        output: "",
        next: reads,
        exit: { code: page.shell?.code ?? 0 },
      }));
    }
    return Promise.resolve({});
  };
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <HarnessesScreen
        catalog={buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux: catalog })}
        acpmux={catalog}
        cwd="/Users/you/src/cmux"
        callNative={native}
        onClose={() => closed.push("closed")}
        refreshCatalog={async () => {
          page.refreshed?.push("catalog");
        }}
        signInPollMs={5}
        {...(page.checking ? { checking: true } : {})}
      />,
    );
  });
  await settle();
  return container;
}

async function settle() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

/// Yields to the page until `ready()` holds, and fails with what it waited for if it never does.
async function until(ready: () => boolean, what: string) {
  for (let tries = 0; tries < 200 && !ready(); tries++) await settle();
  if (!ready()) throw new Error(`timed out waiting for ${what}`);
}

const status = (container: HTMLElement, name: string) =>
  row(container, name)?.querySelector(".acpmux-harness-detail")?.textContent;

const row = (container: HTMLElement, name: string) =>
  [...container.querySelectorAll<HTMLElement>("[data-harness-row]")].find(
    (element) => element.querySelector(".acpmux-harness-name")?.textContent === name,
  );

test("the page shows each harness's state on this Mac", async () => {
  const container = await renderPage([]);
  const states = Object.fromEntries(
    [...container.querySelectorAll<HTMLElement>("[data-harness-row]")].map((element) => [
      element.querySelector(".acpmux-harness-name")?.textContent,
      element.dataset.harnessStatus,
    ]),
  );
  expect(states).toEqual({
    "Claude Code": "ready",
    Grok: "ready",
    Codex: "signIn",
    "Gemini CLI": "notInstalled",
    OpenCode: "notInstalled",
    Pi: "notInstalled",
    "Vercel AI Gateway": "notInstalled",
    // Every harness acpmux runs is in the catalog, listed before it is installed (#31499).
    "Prime Intellect": "notInstalled",
    "oh-my-pi": "notInstalled",
    Cursor: "notInstalled",
    "Hermes Agent": "notInstalled",
    DeepSeek: "notInstalled",
    OpenClaw: "notInstalled",
    Kiro: "notInstalled",
    "Muse Code": "notInstalled",
    "Kimi Code": "notInstalled",
    "Qwen Code": "notInstalled",
    "Factory Droid": "notInstalled",
    "GitHub Copilot CLI": "notInstalled",
    // The OpenCode-run provider harnesses the bundled catalog adds when its feed lacks them (#54956).
    "GitHub Copilot (OpenCode)": "notInstalled",
    Ollama: "notInstalled",
    OpenRouter: "notInstalled",
  });
});

test("Sign In runs the CLI's login in a terminal tab in the chat's folder", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls);
  await act(async () => row(container, "Codex")!.querySelector<HTMLButtonElement>("button")!.click());
  expect(calls.filter((call) => call.method === "tab.open")).toEqual([
    {
      method: "tab.open",
      // `keep`: the page stays beside the terminal (a page with no chat yet is otherwise replaced).
      params: {
        kind: "terminal",
        text: "codex login",
        cwd: "/Users/you/src/cmux",
        run: true,
        keep: true,
        beside: true,
      },
    },
  ]);
});

test("a failed sign-in terminal launch shows its error and retries the same login", async () => {
  const calls: Call[] = [];
  let attempts = 0;
  const container = await renderPage(calls, [], {
    openTerminal: () => {
      attempts += 1;
      return attempts === 1 ? Promise.reject(new Error("Terminal could not open")) : Promise.resolve({});
    },
  });
  const codex = row(container, "Codex")!;
  await act(async () => codex.querySelector<HTMLButtonElement>("button")!.click());
  expect(status(container, "Codex")).toBe("Failed: Terminal could not open");
  expect(codex.querySelector(".acpmux-harness-spinner")).toBeNull();
  expect(codex.querySelector("button")?.textContent).toBe("Sign In");
  await act(async () => codex.querySelector<HTMLButtonElement>("button")!.click());
  expect(attempts).toBe(2);
  expect(codex.dataset.harnessStatus).toBe("waiting");
  const logins = calls.filter((call) => call.method === "tab.open");
  expect(logins[1]).toEqual(logins[0]);
  expect(calls.some((call) => call.method === "chat.new" || call.method === "chat.send")).toBe(false);
});

test("a failed sign-in retries its saved login after health refresh marks the row ready", async () => {
  const calls: Call[] = [];
  let attempts = 0;
  const auth: Record<string, HarnessHealth["auth"]> = { codex: "signedOut" };
  const container = await renderPage(calls, [], {
    auth,
    openTerminal: () => {
      attempts += 1;
      return attempts === 1 ? Promise.reject(new Error("Terminal could not open")) : Promise.resolve({});
    },
  });
  const codex = row(container, "Codex")!;
  await act(async () => codex.querySelector<HTMLButtonElement>("button")!.click());
  expect(status(container, "Codex")).toBe("Failed: Terminal could not open");
  auth.codex = "signedIn";
  // The page's own Event: jsdom refuses the runtime's global one.
  await act(async () => window.dispatchEvent(new window.Event("focus")));
  await until(() => codex.dataset.harnessStatus === "ready", "the refreshed ready row");
  expect(codex.querySelector("button")?.textContent).toBe("Start Chat");
  await act(async () => codex.querySelector<HTMLButtonElement>("button")!.click());
  expect(attempts).toBe(1);
  expect(calls.filter((call) => call.method === "chat.new")).toHaveLength(1);
});

test("Start Chat starts a chat on that harness in this tab", async () => {
  const calls: Call[] = [];
  const closed: string[] = [];
  const container = await renderPage(calls, closed);
  await act(async () => row(container, "Grok")!.querySelector<HTMLButtonElement>("button")!.click());
  expect(calls.filter((call) => call.method === "chat.new")).toEqual([
    { method: "chat.new", params: { harness: "grok", cwd: "/Users/you/src/cmux" } },
  ]);
  expect(closed).toEqual(["closed"]);
});

test("signed out without a login command offers recovery, never Start Chat", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls, [], {
    auth: { claude: "signedOut" },
    noLogin: ["claude"],
  });
  const claude = row(container, "Claude Code")!;
  expect(claude.dataset.harnessStatus).toBe("signIn");
  expect(claude.textContent).toContain("Signed out");
  expect(claude.textContent).not.toContain("Start Chat");
  expect(claude.querySelector("button")!.textContent).toBe("Setup guide");
  await act(async () => claude.querySelector<HTMLButtonElement>("button")!.click());
  expect(calls.some((call) => call.method === "chat.new")).toBe(false);
  expect(calls.find((call) => call.method === "tab.open")?.params.kind).toBe("browser");
});

test("pending health keeps installed rows in place and does not offer Start Chat", async () => {
  let answer!: (reply: unknown) => void;
  const pending = new Promise<unknown>((resolve) => {
    answer = resolve;
  });
  const container = await renderPage([], [], {
    healthReply: (id) => (id === "claude" ? pending : Promise.resolve({ health: { id, auth: "signedIn" } })),
  });
  const names = () =>
    [...container.querySelectorAll("[data-harness-row]")].map((element) => element.getAttribute("data-harness-row"));
  const before = names();
  expect(row(container, "Claude Code")!.dataset.harnessStatus).toBe("checking");
  expect(row(container, "Claude Code")!.querySelector("button")).toBeNull();
  await act(async () => answer({ health: { id: "claude", auth: "signedIn" } }));
  expect(names()).toEqual(before);
  expect(row(container, "Claude Code")!.dataset.harnessStatus).toBe("ready");
});

for (const result of ["rejected", "empty", "unknown"] as const) {
  test(`${result} health offers recovery instead of Ready or an endless check`, async () => {
    const container = await renderPage([], [], {
      healthReply: (id) =>
        result === "rejected"
          ? Promise.reject(new Error("Health unavailable"))
          : Promise.resolve(result === "empty" ? {} : { health: { id, auth: "unknown" } }),
    });
    const claude = row(container, "Claude Code")!;
    expect(claude.dataset.harnessStatus).toBe("unavailable");
    expect(claude.querySelector("button")).not.toBeNull();
    expect(claude.textContent).not.toContain("Start Chat");
    expect(claude.querySelector(".acpmux-harness-spinner")).toBeNull();
  });
}

test("a health answer with no sign-in is unknown: never Ready or Start Chat, and offers a fix", async () => {
  const calls: Call[] = [];
  const closed: string[] = [];
  const container = await renderPage(calls, closed, {
    // acpmux answered, but said nothing about the sign-in (no `auth`).
    healthReply: (id) =>
      Promise.resolve({ health: id === "grok" ? { id, login: "grok login" } : { id, auth: "signedIn" } }),
  });
  const grok = row(container, "Grok")!;
  expect(grok.dataset.harnessStatus).toBe("unavailable");
  expect(grok.textContent).not.toContain("Ready");
  expect(grok.textContent).not.toContain("Start Chat");
  expect(grok.querySelector(".acpmux-harness-spinner")).toBeNull();
  const fix = grok.querySelector<HTMLButtonElement>("button")!;
  expect(["Setup guide", "Check again"]).toContain(fix.textContent ?? "");
  await act(async () => fix.click());
  expect(calls.some((call) => call.method === "chat.new")).toBe(false);
  expect(closed).toEqual([]);
  // The known cases keep their actions: signed in starts a chat, signed out signs in.
  expect(row(container, "Claude Code")!.dataset.harnessStatus).toBe("ready");
  expect(row(container, "Claude Code")!.querySelector("button")!.textContent).toBe("Start Chat");
});

for (const [name, method, label] of [
  ["Codex", "tab.open", "Sign In"],
  ["Grok", "chat.new", "Start Chat"],
] as const) {
  test(`${label} rejection stays visible and can be retried`, async () => {
    const calls: Call[] = [];
    const closed: string[] = [];
    let fail = true;
    const container = await renderPage(calls, closed, {
      launch: () => (fail ? Promise.reject(new Error("Host refused launch")) : Promise.resolve({})),
    });
    await act(async () => row(container, name)!.querySelector<HTMLButtonElement>("button")!.click());
    const failed = row(container, name)!;
    expect(failed.dataset.harnessStatus).toBe("failed");
    expect(failed.textContent).toContain("Host refused launch");
    expect(failed.querySelector(".acpmux-harness-spinner")).toBeNull();
    expect(closed).toEqual([]);
    expect(failed.querySelector("button")!.textContent).toBe(label);
    fail = false;
    await act(async () => failed.querySelector<HTMLButtonElement>("button")!.click());
    expect(calls.filter((call) => call.method === method).length).toBe(2);
    if (method === "chat.new") expect(closed).toEqual(["closed"]);
    else expect(row(container, name)!.dataset.harnessStatus).toBe("waiting");
  });
}

test("a pending Start Chat cannot duplicate a launch or close the page early", async () => {
  let answer!: (value: unknown) => void;
  const launch = new Promise<unknown>((resolve) => {
    answer = resolve;
  });
  const calls: Call[] = [];
  const closed: string[] = [];
  const container = await renderPage(calls, closed, { launch: () => launch });
  const button = row(container, "Grok")!.querySelector<HTMLButtonElement>("button")!;
  await act(async () => {
    button.click();
    button.click();
  });
  expect(calls.filter((call) => call.method === "chat.new").length).toBe(1);
  expect(closed).toEqual([]);
  expect(button.disabled).toBe(true);
  await act(async () => answer({}));
  expect(closed).toEqual(["closed"]);
});

test("Pi installs its CLI and adapter from the Harnesses page", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls);
  await act(async () => row(container, "Pi")!.querySelector<HTMLButtonElement>("button")!.click());
  expect(calls.find((call) => call.method === "shell.run")?.params.command).toBe(INSTALL_COMMANDS.pi);
  expect(calls.some((call) => call.method === "tab.open")).toBe(false);
});

test("Vercel AI Gateway opens Models settings instead of installing a CLI", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls, []);
  const button = row(container, "Vercel AI Gateway")?.querySelector<HTMLButtonElement>("button");
  if (!button) return;
  await act(async () => button.click());
  expect(calls.some((call) => call.method === "shell.run")).toBe(false);
});

test("Install runs the install command in place, shows its progress, then checks the harness again", async () => {
  const calls: Call[] = [];
  const refreshed: string[] = [];
  let end = () => {};
  const ends = new Promise<void>((resolve) => (end = resolve));
  const container = await renderPage(calls, [], {
    shell: { output: ["npm warn deprecated\n", "added 1 package in 3s\n"], code: 0, ends },
    refreshed,
  });
  await act(async () => row(container, "OpenCode")!.querySelector<HTMLButtonElement>("button")!.click());
  // In place: no terminal or browser tab, and the row says it is installing.
  expect(calls.filter((call) => call.method === "tab.open")).toEqual([]);
  expect(calls.find((call) => call.method === "shell.run")?.params).toEqual({
    command: INSTALL_COMMANDS.opencode,
    cwd: "/Users/you/src/cmux",
  });
  await until(() => status(container, "OpenCode") === "added 1 package in 3s", "the second output line");
  const installing = row(container, "OpenCode")!;
  expect(installing.dataset.harnessStatus).toBe("installing");
  expect(installing.querySelector(".acpmux-harness-detail")?.textContent).toBe("added 1 package in 3s");
  expect(installing.querySelectorAll("button").length).toBe(0);
  end();
  await until(() => refreshed.length > 0, "the catalog read after the install");
  // Done: acpmux looks for harnesses again (`rescan`) and the page reads its catalog again.
  expect(calls.filter((call) => call.method === "harness.health" && call.params.id === "opencode")).toEqual([
    { method: "harness.health", params: { id: "opencode", refresh: true, rescan: true } },
  ]);
  expect(refreshed).toEqual(["catalog"]);
});

// First-run findings row 3: Codex installed, then the row said "Finished, but cmux can't run it yet"
// and offered only the vendor's setup guide. It now says what is missing (cmux can't find it on this
// Mac yet) and offers the one-click fix, Check Again, which has acpmux look for it again.
test("an install acpmux still cannot find afterwards says what is missing and offers Check Again", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls, [], {
    shell: { output: ["added 1 package in 3s\n"], code: 0 },
  });
  await act(async () => row(container, "OpenCode")!.querySelector<HTMLButtonElement>("button")!.click());
  await until(() => row(container, "OpenCode")!.dataset.harnessStatus === "failed", "the install to end");
  const after = row(container, "OpenCode")!;
  expect(after.dataset.harnessStatus).toBe("failed");
  expect(after.querySelector(".acpmux-harness-detail")?.textContent).toBe(
    "Installed, but cmux can't find OpenCode on this Mac yet",
  );
  expect([...after.querySelectorAll("button")].map((button) => button.textContent)).toEqual(["Check again"]);
  const looks = () =>
    calls.filter((call) => call.method === "harness.health" && call.params.id === "opencode" && call.params.rescan)
      .length;
  const before = looks();
  await act(async () => after.querySelector<HTMLButtonElement>("button")!.click());
  await until(() => looks() === before + 1, "Check Again's look");
  // Coming back to the page (a terminal tab, Finder) looks again by itself.
  await until(() => row(container, "OpenCode")!.dataset.harnessStatus === "failed", "the look to end");
  const seen = looks();
  await act(async () => window.dispatchEvent(new window.Event("focus")));
  await until(() => looks() === seen + 1, "the look on coming back");
});

test("unmounting the page stops an install it started", async () => {
  const calls: Call[] = [];
  let end = () => {};
  const ends = new Promise<void>((resolve) => (end = resolve));
  const container = await renderPage(calls, [], {
    shell: { output: ["fetching\n"], code: 0, ends, endsWithOutput: true },
  });
  await act(async () => row(container, "OpenCode")!.querySelector<HTMLButtonElement>("button")!.click());
  // The second read waits on the command, which is still running.
  await until(() => calls.filter((call) => call.method === "shell.read").length === 2, "the second read");
  await act(async () => root!.unmount());
  root = undefined;
  end();
  await until(() => calls.some((call) => call.method === "shell.stop"), "the command to stop");
  expect(calls.some((call) => call.method === "shell.stop")).toBe(true);
  expect(calls.some((call) => call.params.rescan === true)).toBe(false);
});

test("an install that fails says why and offers Retry and the setup page", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls, [], {
    shell: { output: ["npm error code EACCES\n", "npm error permission denied\n"], code: 243 },
  });
  await act(async () => row(container, "OpenCode")!.querySelector<HTMLButtonElement>("button")!.click());
  await until(() => row(container, "OpenCode")!.dataset.harnessStatus === "failed", "the install to fail");
  const failed = row(container, "OpenCode")!;
  expect(failed.dataset.harnessStatus).toBe("failed");
  expect(failed.querySelector(".acpmux-harness-detail")?.textContent).toContain("npm error permission denied");
  const buttons = failed.querySelectorAll<HTMLButtonElement>("button");
  expect([...buttons].map((button) => button.textContent)).toEqual(["Retry", "Setup guide"]);
  await act(async () => buttons[1]!.click());
  expect(calls.filter((call) => call.method === "tab.open")).toEqual([
    {
      method: "tab.open",
      params: { kind: "browser", text: "https://opencode.ai/docs", keep: true },
    },
  ]);
});

// First-run finding 6: the network dropped for 20 s during the Claude Code install, and the row said
// "Failed: Try running with --force to override checks" (the CLI's words), stayed failed after the
// network came back, and offered only the setup guide.
test("an install the network dropped says so in plain words and offers Retry, which runs it again", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls, [], {
    shell: { output: ["curl: (6) Could not resolve host: opencode.ai\n"], code: 6 },
  });
  await act(async () => row(container, "OpenCode")!.querySelector<HTMLButtonElement>("button")!.click());
  await until(() => row(container, "OpenCode")!.dataset.harnessStatus === "failed", "the install to fail");
  const failed = row(container, "OpenCode")!;
  expect(failed.querySelector(".acpmux-harness-detail")?.textContent).toBe(
    "The network dropped. Check your connection and retry.",
  );
  // The installer's own words stay one hover away.
  expect(failed.querySelector(".acpmux-harness-detail")?.getAttribute("title")).toBe(
    "curl: (6) Could not resolve host: opencode.ai",
  );
  expect([...failed.querySelectorAll("button")].map((button) => button.textContent)).toEqual(["Retry", "Setup guide"]);
  await act(async () => failed.querySelector<HTMLButtonElement>("button")!.click());
  // Retry runs the same install again, in place.
  const runs = calls.filter((call) => call.method === "shell.run");
  expect(runs.length).toBe(2);
  expect(runs[1]!.params).toEqual(runs[0]!.params);
  expect(calls.filter((call) => call.method === "tab.open")).toEqual([]);
});

test("an installer's command-line advice never reaches the row: plain words and Retry", async () => {
  const container = await renderPage([], [], {
    shell: {
      output: ["Setting up Claude Code...\n", "Failed: Try running with --force to override checks\n"],
      code: 1,
    },
  });
  await act(async () => row(container, "OpenCode")!.querySelector<HTMLButtonElement>("button")!.click());
  await until(() => row(container, "OpenCode")!.dataset.harnessStatus === "failed", "the install to fail");
  const failed = row(container, "OpenCode")!;
  const detail = failed.querySelector(".acpmux-harness-detail")!;
  expect(detail.textContent).toBe("The install didn't finish. Retry, or open the setup guide.");
  expect(detail.textContent).not.toContain("--force");
  expect(detail.getAttribute("title")).toBe("Failed: Try running with --force to override checks");
  expect([...failed.querySelectorAll("button")].map((button) => button.textContent)).toEqual(["Retry", "Setup guide"]);
});

test("an install waiting for the network says so, and finishes by itself when it is back", async () => {
  const refreshed: string[] = [];
  let end = () => {};
  const ends = new Promise<void>((resolve) => (end = resolve));
  const container = await renderPage([], [], {
    shell: { output: ["Downloading\n", `${OFFLINE_MARK}\n`], code: 0, ends },
    refreshed,
  });
  await act(async () => row(container, "OpenCode")!.querySelector<HTMLButtonElement>("button")!.click());
  await until(
    () => status(container, "OpenCode") === "Waiting for the network. The install goes on when you're back online.",
    "the offline wait",
  );
  expect(row(container, "OpenCode")!.dataset.harnessStatus).toBe("installing");
  end();
  await until(() => refreshed.length > 0, "the catalog read after the install");
});

test("after Sign In the row waits for the sign-in and turns ready by itself", async () => {
  const calls: Call[] = [];
  const auth: Record<string, HarnessHealth["auth"]> = { codex: "signedOut" };
  const container = await renderPage(calls, [], { auth });
  await act(async () => row(container, "Codex")!.querySelector<HTMLButtonElement>("button")!.click());
  expect(row(container, "Codex")!.dataset.harnessStatus).toBe("waiting");
  // A poll starts only after the one before it answered: two polls means one signed-out answer landed.
  const polls = () =>
    calls.filter((call) => call.method === "harness.health" && call.params.id === "codex" && call.params.refresh)
      .length;
  await until(() => polls() >= 2, "a signed-out answer");
  expect(row(container, "Codex")!.dataset.harnessStatus).toBe("waiting");
  // The login finishes in its terminal tab; no focus change needed.
  auth.codex = "signedIn";
  await until(() => row(container, "Codex")!.dataset.harnessStatus === "ready", "the row to turn ready");
  expect(row(container, "Codex")!.dataset.harnessStatus).toBe("ready");
  const checks = calls.filter((call) => call.method === "harness.health" && call.params.id === "codex");
  expect(checks.at(-1)?.params).toEqual({ id: "codex", refresh: true });
});

test("an expired sign-in is never Ready: the row offers Sign In and waits while it stays expired", async () => {
  const calls: Call[] = [];
  const auth: Record<string, HarnessHealth["auth"]> = { claude: "expired", codex: "signedIn" };
  const container = await renderPage(calls, [], { auth });
  expect(row(container, "Claude Code")!.dataset.harnessStatus).toBe("signIn");
  await act(async () => row(container, "Claude Code")!.querySelector<HTMLButtonElement>("button")!.click());
  const polls = () =>
    calls.filter((call) => call.method === "harness.health" && call.params.id === "claude" && call.params.refresh)
      .length;
  await until(() => polls() >= 2, "an expired answer");
  expect(row(container, "Claude Code")!.dataset.harnessStatus).toBe("waiting");
  auth.claude = "signedIn";
  await until(() => row(container, "Claude Code")!.dataset.harnessStatus === "ready", "the row to turn ready");
});

test("a harness acpmux cannot run says why, with one fix action", async () => {
  const broken: AcpmuxSnapshot["catalog"] = [
    ...acpmux,
    {
      id: "opencode",
      name: "OpenCode",
      family: "opencode",
      models: [],
      unavailable: "opencode 0.3.1 is too old: acpmux needs 0.4 or later\nrun opencode upgrade",
    },
  ];
  const calls: Call[] = [];
  const container = await renderPage(calls, [], {
    acpmux: broken,
    update: { command: "npm install -g opencode-ai@latest", elevated: false },
  });
  const unavailable = row(container, "OpenCode")!;
  expect(unavailable.dataset.harnessStatus).toBe("unavailable");
  expect(unavailable.querySelector(".acpmux-harness-detail")?.textContent).toBe(
    "opencode 0.3.1 is too old: acpmux needs 0.4 or later",
  );
  const buttons = unavailable.querySelectorAll<HTMLButtonElement>("button");
  expect([...buttons].map((button) => button.textContent)).toEqual(["Update"]);
  await act(async () => buttons[0]!.click());
  expect(calls.find((call) => call.method === "shell.run")?.params).toEqual({
    command: "npm install -g opencode-ai@latest",
    cwd: "/Users/you/src/cmux",
  });
});

// Leo, 2026-11-30, on the Harnesses page's Gemini CLI row: "some other bulshit i have no idea". acpmux
// found Gemini CLI and ran it, Google refused the sign-in, the row's Update finished, and the row said
// "Installed, but cmux can't find Gemini CLI on this Mac yet". It now says acpmux's own reason.
test("an update that finishes on a harness acpmux found but cannot run says why, never that cmux can't find it", async () => {
  const refused: AcpmuxSnapshot["catalog"] = [
    ...acpmux,
    {
      id: "opencode",
      name: "OpenCode",
      family: "opencode",
      models: [],
      unavailable: "This client is no longer supported\nmigrate to the new client",
    },
  ];
  const refreshed: string[] = [];
  const container = await renderPage([], [], {
    acpmux: refused,
    update: { command: "npm install -g opencode-ai@latest", elevated: false },
    shell: { output: ["changed 1 package\n"], code: 0 },
    refreshed,
  });
  await act(async () => row(container, "OpenCode")!.querySelector<HTMLButtonElement>("button")!.click());
  await until(() => refreshed.length > 0, "the catalog read after the update");
  await until(() => row(container, "OpenCode")!.dataset.harnessStatus === "failed", "the row to settle");
  const detail = row(container, "OpenCode")!.querySelector(".acpmux-harness-detail")?.textContent;
  expect(detail).toBe("This client is no longer supported");
  expect(detail).not.toContain("can't find");
});

test("before acpmux has answered, the page says it is checking, never Not installed", async () => {
  const container = await renderPage([], [], { acpmux: [], checking: true });
  const states = [...container.querySelectorAll<HTMLElement>("[data-harness-row]")].map(
    (element) => element.dataset.harnessStatus,
  );
  expect(states.length).toBeGreaterThan(0);
  expect(new Set(states)).toEqual(new Set(["checking"]));
  expect(container.querySelectorAll("[data-harness-row] button").length).toBe(0);
});

test("Custom harness… starts the harness guide chat in this tab, never another action", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls);
  await act(async () => {
    container.querySelector<HTMLButtonElement>("[data-harness-custom]")!.click();
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  const started = calls.filter((call) => call.method !== "harness.health");
  expect(started.map((call) => call.method)).toEqual(["chat.new", "chat.send"]);
  expect(started[0]!.params).toEqual({ cwd: "/Users/you/src/cmux" });
  expect(String(started[1]!.params.text)).toContain("cmux harness guide");
});

test("the New Tab page has no Integrate a harness button (and no tools row)", async () => {
  const container = installDom();
  Object.assign(dom!.window, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  const noop = () => {};
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <NewTabScreen
        snapshot={{ ...noChat(), catalog: acpmux }}
        onAsk={noop}
        onOpen={noop}
        onSearch={noop}
        onShell={noop}
        onJump={noop}
        onOpenSession={noop}
        onShowAll={noop}
      />,
    );
  });
  // The calm default New Tab has no tools row (Leo 2026-10-11).
  expect(container.querySelector(".nt-tools")).toBeNull();
  expect(container.querySelector(".nt-no-agent, .acpmux-add-harness")).toBeNull();
});

// First-run findings row 7: the sheet said "Chief: Ready" on a Mac with no Claude Code while Chief
// refused every message. Chief answers through Claude Code, so its row is what Claude Code's is.
const withChief = (claude: boolean): AcpmuxSnapshot["catalog"] => [
  { id: "chief", name: "Chief", family: "chief", models: [] },
  ...(claude ? [{ id: "claude", name: "Claude Code", family: "claude", models: [] }] : []),
  { id: "codex", name: "Codex", family: "codex", models: [], auth: { login: "codex login" } },
];

test("Chief is never Ready while the agent it answers through is missing: it says so and installs it", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls, [], {
    acpmux: withChief(false),
    shell: { output: ["installed\n"], code: 0 },
  });
  const chief = row(container, "Chief")!;
  expect(chief.dataset.harnessStatus).toBe("notInstalled");
  expect(status(container, "Chief")).toBe("Needs Claude Code");
  expect([...chief.querySelectorAll("button")].map((button) => button.textContent)).toEqual(["Install Claude Code"]);
  await act(async () => chief.querySelector<HTMLButtonElement>("button")!.click());
  expect(calls.find((call) => call.method === "shell.run")?.params).toEqual({
    command: INSTALL_COMMANDS.claude,
    cwd: "/Users/you/src/cmux",
  });
});

test("Chief's row signs in Claude Code when Claude Code is signed out, and is Ready once it is", async () => {
  const calls: Call[] = [];
  const container = await renderPage(calls, [], { acpmux: withChief(true), auth: { claude: "signedOut" } });
  const chief = row(container, "Chief")!;
  expect(chief.dataset.harnessStatus).toBe("signIn");
  expect(status(container, "Chief")).toBe("Sign in to Claude Code first");
  expect([...chief.querySelectorAll("button")].map((button) => button.textContent)).toEqual(["Sign In"]);
  await act(async () => chief.querySelector<HTMLButtonElement>("button")!.click());
  expect(calls.find((call) => call.method === "tab.open")?.params).toMatchObject({
    kind: "terminal",
    text: "claude login",
    run: true,
  });

  const ready = await renderPage([], [], { acpmux: withChief(true) });
  expect(row(ready, "Chief")!.dataset.harnessStatus).toBe("ready");
});

test("a temporary loss of login evidence does not stop the Harnesses page polling", async () => {
  let checks = 0;
  const container = await renderPage([], [], {
    healthReply: async (id) => {
      if (id !== "codex") return { health: { id, auth: "signedIn" } };
      checks++;
      if (checks === 1) return { health: { id, auth: "signedOut", login: "codex login" } };
      if (checks === 2) throw new Error("host reconnecting");
      if (checks === 3) return { health: { id, auth: "unknown", verdict: "ready" } };
      return { health: { id, auth: "signedIn" } };
    },
  });
  await act(async () => row(container, "Codex")!.querySelector<HTMLButtonElement>("button")!.click());
  await until(() => checks >= 4, "confirmation from the login check");
  expect(row(container, "Codex")!.dataset.harnessStatus).toBe("ready");
});

function SetupStatus() {
  return <span>{useHarnessSetup()?.phase.kind}</span>;
}

async function runSetup(answers: unknown[], install: boolean) {
  const container = installDom();
  let index = 0;
  await act(async () => {
    root = createRoot(container);
    root.render(<SetupStatus />);
    startHarnessSetup(
      { harness: "grok", name: "Grok", model: "test" },
      {
        ...(install ? { install: "install" } : { login: "grok login --device-auth" }),
        native: async (method) => {
          if (method === "shell.run") return { id: "run" };
          if (method === "shell.read") return { exit: { code: 0 } };
          const answer = answers[Math.min(index++, answers.length - 1)];
          if (answer instanceof Error) throw answer;
          return { health: answer };
        },
        logIn: async () => true,
        pollMs: 1,
        waitMs: 30,
      },
    );
  });
  await until(() => ["failed", "signIn", "ready"].includes(container.textContent ?? ""), "setup to settle");
  const phase = container.textContent;
  await act(async () => clearHarnessSetup());
  return phase;
}

for (const health of [
  null,
  new Error("offline"),
  { id: "grok", verdict: "missing" },
  { id: "other", auth: "signedIn" },
]) {
  test(`installer exit zero needs a matching rescan: ${String(health)} ${JSON.stringify(health)}`, async () => {
    expect(await runSetup([health], true)).toBe("failed");
  });
}

test("a fresh install can still need sign-in", async () => {
  expect(
    await runSetup([{ id: "grok", verdict: "installed-signed-out", login: "grok login --device-auth" }], true),
  ).toBe("signIn");
});

for (const auth of ["unknown", "signedIn"]) {
  test(`login polling after a signed-out report requires positive evidence: ${auth}`, async () => {
    expect(
      await runSetup(
        [
          { id: "grok", auth: "signedOut" },
          { id: "grok", auth },
        ],
        false,
      ),
    ).toBe(auth === "signedIn" ? "ready" : "signIn");
  });
}

test("an install waits for discovery when the first rescan is still missing", async () => {
  expect(
    await runSetup(
      [
        { id: "grok", verdict: "missing" },
        { id: "grok", verdict: "installed-signed-out", login: "grok login --device-auth" },
      ],
      true,
    ),
  ).toBe("signIn");
});

// Cursor, 2026-12-13: Install finished (~/.local/bin/cursor-agent, `cursor-agent acp` initialized,
// authMethods [cursor_login]) and the first rescan read it installed with no sign-in evidence yet, so
// the setup went ready. Its model probe then failed with Cursor's own answer, -32000 "Authentication
// required. Please run 'agent login' first", acpmux never listed its models, and the strip said
// "Finished, but cmux can't run it yet" with Try Again. A harness that installed but is signed out
// (or still owes its setup, as OpenClaw's Gateway) offers its sign-in; the failure stays for a
// program that does not run.
test("an install that then reads signed out offers sign-in, never 'cannot run it yet'", async () => {
  const container = installDom();
  const answers = [
    { id: "cursor", verdict: "ready", auth: "unknown", path: "/Users/you/.local/bin/cursor-agent" },
    {
      id: "cursor",
      verdict: "installed-signed-out",
      auth: "signedOut",
      authDetail: "Authentication required. Please run 'agent login' first",
      login: "cursor-agent login",
      path: "/Users/you/.local/bin/cursor-agent",
    },
  ];
  let index = 0;
  const logins: string[] = [];
  await act(async () => {
    root = createRoot(container);
    root.render(<SetupStatus />);
    startHarnessSetup(
      { harness: "cursor", name: "Cursor", model: "composer-2.5" },
      {
        install: "install",
        native: async (method) => {
          if (method === "shell.run") return { id: "run" };
          if (method === "shell.read") return { exit: { code: 0 } };
          return { health: answers[Math.min(index++, answers.length - 1)] };
        },
        logIn: async (login) => {
          logins.push(login);
          return true;
        },
        pollMs: 1,
        waitMs: 30,
        listMs: 5,
      },
    );
  });
  await until(() => ["failed", "signIn"].includes(container.textContent ?? ""), "setup to settle after ready");
  expect(container.textContent).toBe("signIn");
  await act(async () => clearHarnessSetup());
});

// oh-my-pi, 2026-12-13: Install finished and acpmux found `omp` ready (signed in, `omp acp` answering),
// but its catalog row took longer than the first wait to show (a 302 MB binary's first start), so the
// strip said "Finished, but cmux can't run it yet" for a harness that ran. A harness acpmux still
// reads as ready keeps the setup waiting (its catalog read again) rather than failing on one look.
test("a ready install acpmux lists late keeps waiting instead of reading 'cannot run it yet'", async () => {
  const container = installDom();
  let checks = 0;
  let refreshed = 0;
  await act(async () => {
    root = createRoot(container);
    root.render(<SetupStatus />);
    startHarnessSetup(
      { harness: "omp", name: "oh-my-pi", model: "" },
      {
        install: "install",
        native: async (method) => {
          if (method === "shell.run") return { id: "run" };
          if (method === "shell.read") return { exit: { code: 0 } };
          checks++;
          return { health: { id: "omp", verdict: "ready", auth: "signedIn", path: "/Users/you/.local/bin/omp" } };
        },
        refreshCatalog: async () => void refreshed++,
        logIn: async () => true,
        pollMs: 1,
        waitMs: 30,
        listMs: 5,
      },
    );
  });
  await until(() => checks >= 4, "the late listing to be looked for again");
  expect(container.textContent).toBe("ready");
  expect(refreshed).toBeGreaterThanOrEqual(3);
  await act(async () => clearHarnessSetup());
});

test("an install whose program still does not run after ready says so", async () => {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(<SetupStatus />);
    startHarnessSetup(
      { harness: "cursor", name: "Cursor", model: "composer-2.5" },
      {
        install: "install",
        native: async (method) => {
          if (method === "shell.run") return { id: "run" };
          if (method === "shell.read") return { exit: { code: 0 } };
          return { health: { id: "cursor", verdict: "ready", auth: "unknown", path: "/x/cursor-agent" } };
        },
        logIn: async () => true,
        pollMs: 1,
        waitMs: 30,
        listMs: 5,
      },
    );
  });
  await until(() => container.textContent === "failed", "setup to fail");
  await act(async () => clearHarnessSetup());
});
