// A new worktree chat's setup line: New Worktree remembers the setup the host started, the line
// follows it with `git.worktree.setup` from the last `output_end`, stops reading at a final state
// or a failed read, and draws each state (a failure with its exit code, its output open).
import { afterEach, expect, test } from "bun:test";
import { settleReact } from "../../../test/support/domTeardown";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { newWorktree } from "../../chat/transcript/startFolderModel";
import { WorktreeSetupLine } from "./worktreeSetup";
import { followWorktreeSetup, setupDuration, type SetupView } from "./worktreeSetupModel";
import { forgetWorktreeSetup, rememberWorktreeSetup } from "../../chat/transcript/worktreeSetupStore";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function mount(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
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
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

const flush = () => act(async () => {});

/** A scheduler the test ticks by hand: the page clock's shape. */
function manualClock() {
  const clock = { tick: () => {}, every: (): number | null => null, stopped: false };
  const repeat = (_name: string, tick: () => void, every: () => number | null) => {
    clock.tick = tick;
    clock.every = every;
    return () => {
      clock.stopped = true;
    };
  };
  return { clock, repeat };
}

const reply = (state: string, output: string, start: number, end: number, extra: Record<string, unknown> = {}) => ({
  root: "/w/fix",
  recipe: { setup: "bun install", run: null, teardown: null, include: [], repository: {}, files: [] },
  run: { state, output, output_start: String(start), output_end: String(end), setup: "bun install", ...extra },
});

test("the line reads from the last output_end, joins the output, and stops at a final state", async () => {
  const answers = [reply("running", "one\n", 0, 4), reply("succeeded", "two\n", 4, 8, { exit_code: 0 })];
  const calls: Record<string, unknown>[] = [];
  const views: SetupView[] = [];
  const { clock, repeat } = manualClock();
  const callNative = async (method: string, params?: Record<string, unknown>) => {
    expect(method).toBe("git.worktree.setup");
    calls.push(params ?? {});
    return answers.shift();
  };
  followWorktreeSetup(callNative, "/w/fix", (view) => views.push(view), repeat);
  await flush();
  expect(calls).toEqual([{ path: "/w/fix", since: "0" }]);
  expect(clock.every()).toBe(1000);
  clock.tick();
  await flush();
  expect(calls[1]).toEqual({ path: "/w/fix", since: "4" });
  expect(views.at(-1)?.output).toBe("one\ntwo\n");
  expect(views.at(-1)?.run.state).toBe("succeeded");
  // Final: no next read is scheduled, and a stray tick reads nothing.
  expect(clock.every()).toBeNull();
  clock.tick();
  await flush();
  expect(calls).toHaveLength(2);
});

test("a host that cannot answer stops the reads after the first", async () => {
  let calls = 0;
  const views: SetupView[] = [];
  const { clock, repeat } = manualClock();
  const stop = followWorktreeSetup(
    async () => {
      calls += 1;
      throw Object.assign(new Error("unknown"), { code: "unsupported" });
    },
    "/w/fix",
    (view) => views.push(view),
    repeat,
  );
  await flush();
  // The line ends instead of spinning on what the create reply said.
  expect(views.map((view) => view.run.state)).toEqual(["interrupted"]);
  expect(clock.every()).toBeNull();
  clock.tick();
  await flush();
  expect(calls).toBe(1);
  stop();
  expect(clock.stopped).toBe(true);
});

test("New Worktree remembers the setup the host started, under the folder the host spells", async () => {
  const used: string[] = [];
  const result = await newWorktree(
    async (method) =>
      method === "git.worktree.create"
        ? { value: { root: "/w/fix", branch: "cmux/fix", setup: { state: "copying", port: 40_010 } } }
        : { status: "ok", cwd: "/private/w/fix" },
    "/src/app",
    (folder) => used.push(folder),
  );
  expect(used).toEqual(["/private/w/fix"]);
  expect(result.setup).toEqual({ state: "copying", port: 40_010 });
  // Nothing to follow when the recipe is empty.
  expect(rememberWorktreeSetup("/w/none", { state: "none", port: 40_020 })).toBeUndefined();
  forgetWorktreeSetup("/w/fix");
  forgetWorktreeSetup("/private/w/fix");
});

test("a failed setup says its exit code and port, opens its output, and offers Dismiss", async () => {
  const element = mount();
  let dismissed = false;
  const view: SetupView = {
    run: {
      state: "failed",
      port: 40_010,
      setup: "bun install",
      exitCode: 1,
      startedMs: 1000,
      finishedMs: 5100,
      output: "error: lockfile is frozen\n",
      outputStart: "0",
      outputEnd: "26",
    },
    output: "error: lockfile is frozen\n",
    read: true,
  };
  await act(async () => {
    root = createRoot(element);
    root.render(<WorktreeSetupLine view={view} onDismiss={() => (dismissed = true)} />);
  });
  const line = element.querySelector<HTMLElement>(".acpmux-worktree-setup")!;
  expect(line.dataset.state).toBe("failed");
  expect(line.textContent).toContain("Setup script failed");
  expect(line.textContent).toContain("exit 1");
  expect(line.textContent).toContain("Port 40010");
  expect(line.textContent).toContain("4.1s");
  expect(line.querySelector(".acpmux-worktree-setup__drawer")!.getAttribute("data-open")).toBe("true");
  expect(line.querySelector(".acpmux-worktree-setup__output")!.textContent).toContain("lockfile is frozen");
  const dismiss = [...line.querySelectorAll("button")].find((button) => button.textContent === "Dismiss")!;
  await act(async () => dismiss.click());
  expect(dismissed).toBe(true);
});

test("Creating worktree… and a running setup draw in the same row, with no Dismiss while it runs", async () => {
  const element = mount();
  await act(async () => {
    root = createRoot(element);
    root.render(<WorktreeSetupLine creating />);
  });
  expect(element.querySelector(".acpmux-worktree-creating")!.textContent).toContain("Creating worktree");
  const running: SetupView = {
    run: {
      state: "running",
      setup: "bun install",
      startedMs: Date.now(),
      output: "",
      outputStart: "0",
      outputEnd: "0",
    },
    output: "",
    read: true,
  };
  await act(async () => root!.render(<WorktreeSetupLine view={running} onDismiss={() => {}} />));
  const line = element.querySelector<HTMLElement>(".acpmux-worktree-setup")!;
  expect(line.textContent).toContain("Running setup script");
  expect(line.querySelector(".acpmux-worktree-setup__drawer")!.getAttribute("data-open")).toBe("false");
  expect([...line.querySelectorAll("button")].some((button) => button.textContent === "Dismiss")).toBe(false);
});

const waitingRecipe = {
  setup: "make setup",
  run: null,
  teardown: "make clean",
  include: [".env", "local.json"],
  repository: { setup: "make setup", teardown: "make clean", include: [".env"] },
  files: [".cmux/worktree.toml"],
  approval: { fingerprint: "ab12", approved: false },
};

test("a repository setup waiting for the person shows what it would run and copy, and Run Setup approves it", async () => {
  const element = mount();
  const runs: (string | undefined)[] = [];
  const view: SetupView = {
    run: { state: "awaiting_approval", port: 40_010, output: "", outputStart: "0", outputEnd: "0" },
    output: "",
    read: true,
    recipe: waitingRecipe,
  };
  await act(async () => {
    root = createRoot(element);
    root.render(<WorktreeSetupLine view={view} onRun={(approve) => runs.push(approve)} onDismiss={() => {}} />);
  });
  const line = element.querySelector<HTMLElement>(".acpmux-worktree-setup")!;
  expect(line.dataset.state).toBe("awaiting_approval");
  expect(line.textContent).toContain("Review setup before it runs");
  expect(line.querySelector(".acpmux-worktree-setup__drawer")!.getAttribute("data-open")).toBe("true");
  const parts = [...line.querySelectorAll<HTMLElement>(".acpmux-worktree-setup__review-part")];
  expect(parts.map((part) => part.dataset.part)).toEqual(["setup", "teardown", "include"]);
  expect(parts[0]!.textContent).toContain("make setup");
  expect(parts[1]!.textContent).toContain("make clean");
  expect(parts[2]!.textContent).toContain("this worktree only");
  expect(parts[2]!.textContent).toContain(".env\nlocal.json");
  const runButton = [...line.querySelectorAll("button")].find((button) => button.textContent === "Run Setup")!;
  await act(async () => runButton.click());
  expect(runs).toEqual(["ab12"]);
});

test("a failed setup offers Retry, which runs it again without a new approval; a pending run waits", async () => {
  const element = mount();
  const runs: (string | undefined)[] = [];
  const view: SetupView = {
    run: { state: "failed", exitCode: 3, output: "broke\n", outputStart: "0", outputEnd: "6" },
    output: "broke\n",
    read: true,
    recipe: { ...waitingRecipe, approval: { fingerprint: "ab12", approved: true } },
  };
  await act(async () => {
    root = createRoot(element);
    root.render(<WorktreeSetupLine view={view} onRun={(approve) => runs.push(approve)} />);
  });
  const line = element.querySelector<HTMLElement>(".acpmux-worktree-setup")!;
  expect([...line.querySelectorAll("button")].some((button) => button.textContent === "Run Setup")).toBe(false);
  const retry = [...line.querySelectorAll("button")].find((button) => button.textContent === "Retry")!;
  await act(async () => retry.click());
  expect(runs).toEqual([undefined]);
  await act(async () =>
    root!.render(<WorktreeSetupLine view={view} onRun={(approve) => runs.push(approve)} runPending />),
  );
  const waiting = [...element.querySelectorAll("button")].find((button) => button.textContent === "Retry")!;
  expect(waiting.disabled).toBe(true);
});

test("a succeeded or running setup offers neither Run Setup nor Retry", async () => {
  const element = mount();
  const view = (state: "succeeded" | "running"): SetupView => ({
    run: { state, output: "", outputStart: "0", outputEnd: "0", startedMs: Date.now() },
    output: "",
    read: true,
    recipe: { ...waitingRecipe, approval: { fingerprint: "ab12", approved: true } },
  });
  for (const state of ["succeeded", "running"] as const) {
    await act(async () => {
      root ??= createRoot(element);
      root.render(<WorktreeSetupLine view={view(state)} onRun={() => {}} />);
    });
    const names = [...element.querySelectorAll("button")].map((button) => button.textContent);
    expect(names).not.toContain("Run Setup");
    expect(names).not.toContain("Retry");
  }
});

test("a setup step under a second reads 0s, never <1s", () => {
  expect(setupDuration(1_000, 1_300, 9_000)).toBe("0s");
  expect(setupDuration(1_000, undefined, 1_999)).toBe("0s");
  expect(setupDuration(1_000, 2_000, 9_000)).toBe("1s");
  expect(setupDuration(1_000, 5_200, 9_000)).toBe("4.2s");
});
