// l10n-allow-file: test fixtures and assertions, not shipped UI.
// Verifies that daemon-confirmed model activity (`turn_alive` with `progress: "modelAnswered"` and
// `turn_heard`) and foreground subagents extracted to the running tray keep the live line out of a
// false "Waiting on the model's first reply" state (for example when acpmux drops `plan` or
// checklist tool calls like `update_steps`, or when a turn's only row so far is a tray subagent).
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import { Thinking } from "./Thinking";
import { liveWait, turnView } from "./turns";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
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
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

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

const T = 1_800_000_000_000;
const P = (id: string, at: number, text: string): AcpmuxRow => ({ id, version: 1, at, kind: "user", text });

function renderLine(line: AcpmuxRow, nowMs: number): string {
  act(() =>
    root!.render(
      <Thinking
        since={line.untimed ? undefined : line.at}
        untimed={line.untimed}
        turnTotal={line.turnTotal}
        heardAt={line.heardAt}
        heardKey={line.heardKey}
        phaseAt={line.phaseAt}
        liveWait={line.liveWait}
        liveState={line.liveState}
        liveAgents={line.liveAgents}
        liveAgentNames={line.liveAgentNames}
        waitAt={line.waitAt}
        now={() => nowMs}
      />,
    ),
  );
  return container.querySelector(".cv-worked")?.textContent ?? "";
}

test("turnModelHeardAtMs advances heardAt, clears first-reply wait, and stays calm Thinking", () => {
  const rows = [P("p1", T, "Investigate the failure")];
  // Model answered via a dropped update (`plan` / `update_steps`) at T + 8s: at T + 14s only 6s
  // have passed since heard, so the line stays Thinking rather than Waiting on first reply.
  const line = turnView(rows, new Set(), {
    now: T + 14_000,
    working: true,
    turnStartedAtMs: T,
    turnModelHeardAtMs: T + 8_000,
  }).at(-1)!;
  expect(line.kind).toBe("thinking");
  expect(line.heardAt).toBe(T + 8_000);
  expect(line.heardKey).toContain(`:h${T + 8_000}`);
  expect(line.liveWait).toEqual({ kind: "next" });
  expect(renderLine(line, T + 14_000)).toContain("Thinking");

  // Past SILENT_MS after the dropped update, the line says "next step", never "first reply".
  const text = renderLine(line, T + 24_000);
  expect(text).not.toContain("first reply");
  expect(text).toContain("Waiting on the model");
});

test("liveWait keeps { kind: 'prompt' } for a newer steer sent after turnModelHeardAtMs", () => {
  const p1 = P("p1", T, "Start");
  const steer = P("p2", T + 15_000, "Also check logs");
  expect(liveWait([p1], p1, T + 8_000)).toEqual({ kind: "next" });
  expect(liveWait([p1, steer], steer, T + 8_000)).toEqual({ kind: "prompt" });
  expect(liveWait([p1, steer], steer, T + 16_000)).toEqual({ kind: "next" });
});

test("trayAgents > 0 with no drawn rows yet waits on subagents instead of model's first reply", () => {
  const rows = [P("p1", T, "Delegate this check")];
  const line = turnView(rows, new Set(), {
    now: T + 24_000,
    working: true,
    turnStartedAtMs: T,
    trayAgents: 1,
  }).at(-1)!;
  expect(line.kind).toBe("thinking");
  expect(line.liveState).toBe("subagents");
  expect(line.liveAgents).toBe(1);
  const text = renderLine(line, T + 24_000);
  expect(text).toContain("Waiting on 1 subagent");
  expect(text).not.toContain("first reply");
});

test("AcpmuxDirectClient tracks turnModelHeardAtMs from turn_alive(modelAnswered) and turn_heard", async () => {
  const { AcpmuxDirectClient } = await import("../direct");
  const { MockAcpmuxSocket, mockHost } = await import("../mock");
  type Daemon = {
    record: (target: string, step: unknown, at?: number) => unknown;
    emit: (target: string, step: unknown, at?: number) => void;
  };
  const socket = new MockAcpmuxSocket(() => Promise.resolve());
  const daemon = socket as unknown as Daemon;
  const base = Date.now() - 60_000;
  daemon.record(mockHost.sessionId!, { mux: "user_message", msg: { text: "Check status" } }, base);
  daemon.record(mockHost.sessionId!, { mux: "turn_started", msg: { turnId: "t1" } }, base + 100);
  // Non-model progress must not mark the model heard.
  daemon.record(
    mockHost.sessionId!,
    { mux: "turn_alive", msg: { turnId: "t1", progress: "requestStarted" } },
    base + 2_000,
  );

  let latest: AcpmuxSnapshot | undefined;
  const wakes: Array<() => void> = [];
  const waitFor = async (predicate: () => boolean) => {
    while (!predicate()) await new Promise<void>((resolve) => wakes.push(resolve));
  };
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      latest = snapshot;
      for (const wake of wakes.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  try {
    await waitFor(() => latest?.isWorking === true && latest.turnStartedAtMs === base + 100);
    expect(latest?.turnModelHeardAtMs).toBeUndefined();

    // Model-answered heartbeat (e.g. from a dropped `plan` or `update_steps`) marks heard live.
    daemon.emit(
      mockHost.sessionId!,
      { mux: "turn_alive", msg: { turnId: "t1", progress: "modelAnswered" } },
      base + 8_000,
    );
    await waitFor(() => latest?.turnModelHeardAtMs === base + 8_000);
    expect(latest?.turnModelHeardAtMs).toBe(base + 8_000);

    // `turn_heard` advances the timestamp further.
    daemon.emit(mockHost.sessionId!, { mux: "turn_heard", msg: { turnId: "t1" } }, base + 12_000);
    await waitFor(() => latest?.turnModelHeardAtMs === base + 12_000);
    expect(latest?.turnModelHeardAtMs).toBe(base + 12_000);

    // Turn end clears turnModelHeardAtMs.
    daemon.emit(mockHost.sessionId!, { mux: "turn_result", msg: { turnId: "t1", status: "completed" } }, base + 15_000);
    await waitFor(() => latest?.isWorking === false);
    expect(latest?.turnModelHeardAtMs).toBeUndefined();
  } finally {
    client.close?.();
  }
});
