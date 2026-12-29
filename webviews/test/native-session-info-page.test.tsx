// l10n-allow-file: deterministic native panel fixture labels.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { NativeSessionInfoProps } from "../src/agent-session/acpmux/session-info/native/NativeSessionInfo";
import type { NativeSessionInfo as Model } from "../src/agent-session/acpmux/session-info/native/model";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { setNativeHost } = await importWithDom(() => import("../src/agent-session/acpmux/native"));
const { nativeSessionInfoDrawn, runNativeSessionInfoAction, setNativeSessionInfoHost } = await importWithDom(
  () => import("../src/agent-session/acpmux/session-info/native/host"),
);
const { NativeSessionInfo } = await importWithDom(
  () => import("../src/agent-session/acpmux/session-info/native/NativeSessionInfo"),
);
const { resetSessionInfoState, sessionInfoState, SESSION_INFO_WIDTH } = await importWithDom(
  () => import("../src/agent-session/acpmux/session-info/sessionInfoState"),
);
const { resetSectionOrderForTests } = await importWithDom(
  () => import("../src/agent-session/acpmux/session-info/sectionOrder"),
);

const global = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const frames = new Map<number, FrameRequestCallback>();
const sent: (Model | null)[] = [];
let frameId = 0;
let dom: JSDOM;
let root: Root;

beforeEach(() => {
  dom = new JSDOM("<!doctype html><main id=root></main>", { url: "http://localhost/" });
  const replacements = {
    window: dom.window,
    document: dom.window.document,
    localStorage: dom.window.localStorage,
    requestAnimationFrame: (callback: FrameRequestCallback) => {
      frames.set(++frameId, callback);
      return frameId;
    },
    cancelAnimationFrame: (id: number) => frames.delete(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, global[key]);
  Object.assign(global, replacements);
  sent.length = 0;
  resetSessionInfoState();
  resetSectionOrderForTests();
  setNativeHost(async (method, params) => {
    if (method === "pane.sessionInfo") sent.push(params.info as Model | null);
    return {};
  });
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  await act(async () => root.unmount());
  setNativeHost(undefined);
  setNativeSessionInfoHost(false);
  resetSessionInfoState();
  resetSectionOrderForTests();
  frames.clear();
  await settleReact();
  dom.window.close();
  for (const [key, value] of saved) {
    if (value === undefined) delete global[key];
    else global[key] = value;
  }
  saved.clear();
});

const props = (): NativeSessionInfoProps => ({
  shown: true,
  width: 300,
  top: 28,
  side: 0,
  label: "Session Info",
  summary: { sessionId: "fixture", cwd: "/tmp/project", usage: { used: 100, size: 1000 } },
  links: [],
  artifacts: 0,
  documents: [],
  rows: [],
  agents: [],
  waiting: new Set(),
  statuses: {},
  processes: [],
  listed: true,
  transcriptTasks: [],
  sessions: [],
  workflows: [],
});

async function render(input: NativeSessionInfoProps) {
  await act(async () => root.render(<NativeSessionInfo {...input} />));
}

async function flushFrame() {
  await act(async () => {
    const pending = [...frames.values()];
    frames.clear();
    for (const callback of pending) callback(0);
  });
}

const model = () => sent.at(-1)!;

test("a panel over the chat says so, a popover with no foot too, so the App gives it its glass", async () => {
  const input = props();
  await render({ ...input, overChat: true });
  await flushFrame();
  expect(model()).toMatchObject({ open: true, overChat: true });
  expect(model()!.foot).toBeUndefined();
  await render({ ...input, overChat: false });
  await flushFrame();
  expect(model()!.overChat).toBeUndefined();
});

test("the page posts the latest geometry once per frame and withdraws it when hidden", async () => {
  const input = props();
  await render(input);
  await render({ ...input, width: 340, foot: 120 });
  await flushFrame();
  expect(sent).toHaveLength(1);
  expect(model()).toMatchObject({ open: true, width: 340, top: 28, foot: 120 });
  expect(model()!.title).toBeUndefined();
  expect(dom.window.document.querySelector(".acpmux-session-info")).toBeNull();
  await render({ ...input, shown: false });
  await flushFrame();
  expect(model()).toMatchObject({ open: false, sections: [] });
});

test("native folds and drags use the current section model and saved page state", async () => {
  // A running subagent, so a third section (Subagents, above the Show more line) is always drawn.
  await render({ ...props(), agents: [{ id: "a1", parent: null, name: "Research", state: "running", startedAt: 1 }] });
  await flushFrame();
  // Context starts folded to its line (Lucas, 2026-11-06); a fold action opens it.
  expect(model()!.sections.find((section) => section.id === "context")!.open).toBe(false);
  await act(async () => runNativeSessionInfoAction("fold:context:1"));
  await flushFrame();
  expect(model()!.sections.find((section) => section.id === "context")!.open).toBe(true);
  // A move above the pinned Environment lands right under it (sectionOrder.ts PINNED_TOP).
  await act(async () => runNativeSessionInfoAction("move:context:environment"));
  await flushFrame();
  expect(model()!.sections[0]!.id).toBe("environment");
  expect(model()!.sections[1]!.id).toBe("context");
  const third = model()!.sections[2]!.id;
  await act(async () => runNativeSessionInfoAction(`move:${third}:context`));
  await flushFrame();
  expect(
    model()!
      .sections.slice(0, 3)
      .map((section) => section.id),
  ).toEqual(["environment", third, "context"]);
});

test("the scoped breadcrumb uses the current page handler", async () => {
  let returned = 0;
  await render({ ...props(), title: "Subagent · Research", backLabel: "Back to parent", onBack: () => returned++ });
  await flushFrame();
  expect(model()).toMatchObject({ title: "Subagent · Research", backLabel: "Back to parent" });
  await act(async () => runNativeSessionInfoAction(model()!.back));
  expect(returned).toBe(1);
});

test("child agents retain the parent harness when they do not name their own", async () => {
  const input = props();
  await render({
    ...input,
    summary: { ...input.summary, sessionId: "fixture", harness: "claude" },
    agents: [{ id: "child", parent: null, name: "Research", state: "running", startedAt: 1 }],
  });
  await flushFrame();
  expect(model()!.sections.find((section) => section.id === "subagents")!.rows[0]!.harness).toBe("claude");
});

test("a stale post cannot acknowledge a newer reveal, while equivalent requests retain acknowledgment", async () => {
  const answers: (() => void)[] = [];
  let acknowledged = 0;
  setNativeHost((method, params) => {
    if (method !== "pane.sessionInfo" || !params.info) return Promise.resolve({});
    sent.push(params.info as Model);
    return new Promise((resolve) => answers.push(() => resolve({})));
  });
  const input = props();
  await render({ ...input, revealed: { section: "context", at: 1 }, onRevealed: () => acknowledged++ });
  await flushFrame();
  const revealed = { section: "context" as const, at: 2 };
  await render({ ...input, revealed, onRevealed: () => acknowledged++ });
  await act(async () => answers[0]!());
  expect(acknowledged).toBe(0);
  await flushFrame();
  await render({ ...input, width: 340, revealed, onRevealed: () => acknowledged++ });
  await act(async () => answers[1]!());
  expect(acknowledged).toBe(1);
});

test("Stop gives pending and retry feedback without submitting a double click twice", async () => {
  let attempts = 0;
  let refuse: (error: Error) => void = () => {};
  const input = {
    ...props(),
    processes: [{ id: "fixture/build", command: "bun build", startedAt: 1, state: "running" }],
    onStopProcess: () => {
      attempts++;
      return new Promise((_resolve, reject) => {
        refuse = reject;
      });
    },
  };
  const stop = () =>
    model()!
      .sections.find((section) => section.id === "tasks")!
      .rows.flatMap((row) => row.buttons ?? [])
      .find((button) => button.action === "tasks.stop:fixture/build")!;
  await render(input);
  await flushFrame();
  const action = stop().action;
  await act(async () => {
    runNativeSessionInfoAction(action);
    runNativeSessionInfoAction(action);
  });
  await flushFrame();
  expect(attempts).toBe(1);
  expect(stop().disabled).toBe(true);
  const pendingLabel = stop().label;
  await act(async () => refuse(new Error("Stop refused")));
  await flushFrame();
  expect(stop().disabled).not.toBe(true);
  expect(stop().label).not.toBe(pendingLabel);
  await act(async () => runNativeSessionInfoAction(stop().action));
  expect(attempts).toBe(2);
});

test("a refused source open is visible in the next native model", async () => {
  await render({
    ...props(),
    made: { outputs: [], pullRequests: [], scheduled: [], sources: [{ kind: "file", label: "src/main.ts" }] },
    onOpenSourceFile: () => Promise.reject(new Error("Could not open file")),
  });
  await flushFrame();
  const source = () => model()!.sections.find((section) => section.id === "sources")!.rows[0]!;
  await act(async () => runNativeSessionInfoAction(source().action));
  await flushFrame();
  expect(source()).toMatchObject({ tone: "failed", subtitle: "Could not open file" });
});

test("native Sources dispatch one open per pending path and allow another click after success", async () => {
  const calls: string[] = [];
  let finish!: () => void;
  const draw = async () => {
    await render({
      ...props(),
      made: {
        outputs: [],
        pullRequests: [],
        scheduled: [],
        sources: [
          { kind: "file", label: "a.ts" },
          { kind: "file", label: "b.ts" },
        ],
      },
      onOpenSourceFile: async (path) => {
        calls.push(path);
        if (calls.length === 1)
          await new Promise<void>((resolve) => {
            finish = resolve;
          });
      },
    });
    await flushFrame();
  };
  const rows = () => model()!.sections.find((section) => section.id === "sources")!.rows;
  await draw();
  await act(async () => {
    runNativeSessionInfoAction(rows()[0]!.action);
    runNativeSessionInfoAction(rows()[0]!.action);
    runNativeSessionInfoAction(rows()[1]!.action);
  });
  await draw();
  await act(async () => runNativeSessionInfoAction(rows()[0]!.action));
  expect(calls).toEqual(["/tmp/project/a.ts", "/tmp/project/b.ts"]);
  await act(async () => finish());
  await act(async () => runNativeSessionInfoAction(rows()[0]!.action));
  expect(calls).toEqual(["/tmp/project/a.ts", "/tmp/project/b.ts", "/tmp/project/a.ts"]);
});

for (const when of ["before move", "while away", "during retry", "after return"]) {
  test(`native Sources: a local refusal ${when} belongs only to the original location`, async () => {
    const { chatOnThisMac } = await import("../src/agent-session/acpmux/chatMachine");
    const calls: string[] = [];
    let refuse!: (error: Error) => void;
    let finishRetry!: () => void;
    const draw = async (peer?: string) => {
      const summary = { sessionId: "chat", cwd: "/project", hostKind: "local" as const, ...(peer ? { peer } : {}) };
      const peerKinds = { home: "cloud" as const };
      await render({
        ...props(),
        summary,
        peerKinds,
        made: { outputs: [], pullRequests: [], scheduled: [], sources: [{ kind: "file", label: "src/main.ts" }] },
        onOpenSourceFile: chatOnThisMac(summary, peerKinds)
          ? async (path) => {
              calls.push(path);
              if (calls.length === 1)
                await new Promise<void>((_, reject) => {
                  refuse = reject;
                });
              if (calls.length === 2 && when === "during retry")
                await new Promise<void>((resolve) => {
                  finishRetry = resolve;
                });
            }
          : undefined,
      });
      await flushFrame();
    };
    const fail = async () => {
      await act(async () => refuse(new Error("Old local failure")));
      await flushFrame();
    };
    const source = () => model()!.sections.find((section) => section.id === "sources")!.rows[0]!;
    await draw();
    await act(async () => runNativeSessionInfoAction(source().action));
    if (when === "before move") {
      await fail();
      expect(source().subtitle).toBe("Old local failure");
    }
    await draw("home");
    if (when === "while away") await fail();
    expect(source().title).toBe("src/main.ts");
    expect(source().action).toBeUndefined();
    expect(source().tone).not.toBe("failed");
    expect(calls).toHaveLength(1);
    await draw();
    await act(async () => runNativeSessionInfoAction(source().action));
    if (when === "during retry") {
      // The old refusal must not unlock a second click on the returned file.
      await fail();
      await act(async () => runNativeSessionInfoAction(source().action));
      await act(async () => finishRetry());
    }
    if (when === "after return") await fail();
    expect(calls).toEqual(["/project/src/main.ts", "/project/src/main.ts"]);
    expect(source().tone).not.toBe("failed");
    expect(source().action).toBeDefined();
  });
}

test("native edge reset uses the same saved default width as the web edge", async () => {
  await render(props());
  await flushFrame();
  await act(async () => runNativeSessionInfoAction("width:500"));
  expect(sessionInfoState().width).toBe(500);
  await act(async () => runNativeSessionInfoAction("width:reset"));
  expect(sessionInfoState().width).toBe(SESSION_INFO_WIDTH.fallback);
});

test("a failed latest post restores web fallback even after an equivalent render", async () => {
  let rejectPost: (error: Error) => void = () => {};
  setNativeSessionInfoHost(true);
  setNativeHost((method, params) => {
    if (method !== "pane.sessionInfo" || !params.info) return Promise.resolve({});
    return new Promise((_resolve, reject) => {
      rejectPost = reject;
    });
  });
  const input = props();
  await render(input);
  await flushFrame();
  await render({ ...input });
  await flushFrame();
  await act(async () => rejectPost(new Error("Host unavailable")));
  expect(nativeSessionInfoDrawn()).toBe(false);
});

test("an older failed post cannot withdraw a newer native model", async () => {
  const rejects: ((error: Error) => void)[] = [];
  setNativeSessionInfoHost(true);
  setNativeHost((method, params) => {
    if (method !== "pane.sessionInfo" || !params.info) return Promise.resolve({});
    return new Promise((_resolve, reject) => rejects.push(reject));
  });
  const input = props();
  await render(input);
  await flushFrame();
  await render({ ...input, width: 360 });
  await flushFrame();
  await act(async () => rejects[0]!(new Error("Old request failed")));
  expect(nativeSessionInfoDrawn()).toBe(true);
  await act(async () => rejects[1]!(new Error("Latest request failed")));
  expect(nativeSessionInfoDrawn()).toBe(false);
});

// A wakeup in a chat on this Mac with no background command (Leo, 2026-11-06: the "fallback heartbeat
// ... doesn't get highlighted in the same way that the other ones do"): the panel reads the loaded
// calls for it all the same, so its row takes an action (the App lights it) that shows the call.
test("a local chat's lone wakeup takes the action that shows its call", async () => {
  const shown: string[] = [];
  const input: NativeSessionInfoProps = {
    ...props(),
    rows: [
      {
        id: "tools-1",
        version: 1,
        at: 1,
        kind: "activity",
        items: [
          {
            kind: "tool",
            text: "ScheduleWakeup",
            tool: { id: "toolu_heartbeat", title: "ScheduleWakeup", kind: "other", status: "completed" },
          },
        ],
      },
    ],
    made: {
      outputs: [],
      pullRequests: [],
      scheduled: [{ id: "toolu_heartbeat", kind: "wakeup", text: "Fallback heartbeat", startedAt: 1 }],
    },
    onShowCall: (id) => {
      shown.push(id);
      return true;
    },
  };
  await render(input);
  await flushFrame();
  const row = model()!
    .sections.find((section) => section.id === "tasks")!
    .rows.find((entry) => entry.id === "scheduled:toolu_heartbeat")!;
  expect(row.action).toBeDefined();
  await act(async () => {
    runNativeSessionInfoAction(row.action!);
  });
  expect(shown).toEqual(["toolu_heartbeat"]);
});

test("bringing the same chat back replaces the Cloud machine, its tooltip and its status", async () => {
  const input = { ...props(), machineName: "Studio Mac" };
  const show = async (place: "cloud" | "local", origin: "local" | "remote" = "local") => {
    await render({
      ...input,
      place: { origin },
      summary: {
        ...input.summary!,
        machine: "build-box",
        harness: "cloud-v2",
        hostKind: "cloud",
        host: "Cloud",
        cloudV2: { machineId: "m1", status: "idle", moved: { place, policy: "auto" } },
      },
    });
    await flushFrame();
    return model().sections.find((section) => section.id === "environment")!.rows;
  };
  const away = await show("cloud");
  expect(away.find((row) => row.id === "machine")?.help).toBe("m1");
  expect(away.some((row) => row.id === "machine-card")).toBe(true);
  const home = await show("local");
  const machine = home.find((row) => row.id === "machine");
  expect(machine?.title).toBe("Studio Mac");
  expect(machine?.help).toBeUndefined();
  expect(home.some((row) => row.id === "machine-card")).toBe(false);

  const remote = await show("local", "remote");
  expect(remote.find((row) => row.id === "machine")?.title).toBe("build-box");
});
