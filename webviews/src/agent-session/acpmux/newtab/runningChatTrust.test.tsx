import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { TrustSource } from "../folderTrust";
import { useFolderTrustAsk } from "../useFolderTrustAsk";
import { settleReact } from "../../../../test/support/domTeardown";

// Leo, 2026-12-08, viewing a Codex lane on another machine (Full access) that had worked for 1 h 27 min:
// "and it asks for trust". The pane read the folder (the remote home folder), found no answer for Codex and drew
// "Trust <home folder>?" with Not now and Trust folder. acpmux's gate lets a running chat's prompts through
// with no answer (`trust_gate.rs` `pending_passes`), so the question only asked the viewer to decide a
// folder on another machine. A chat that runs (`runs`) draws no question from a read; only acpmux
// refusing one of its prompts asks again.

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "localStorage", "IS_REACT_ACT_ENVIRONMENT"]) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  act(() => root?.unmount());
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
});

type View = {
  ask?: { state?: string; cwd?: string };
  blocked?: unknown;
  refused?: (error: unknown, again?: () => void) => boolean;
};

/// A folder no one answered for, read once per ask; each read settles `read`.
function unanswered() {
  let settle: () => void = () => {};
  const state = { reads: 0, read: new Promise<void>((resolve) => (settle = resolve)) };
  const source: TrustSource = {
    get: async (cwd: string) => {
      state.reads += 1;
      const done = settle;
      state.read = new Promise<void>((resolve) => (settle = resolve));
      queueMicrotask(done);
      return { cwd, level: "unknown", family: "codex" };
    },
    set: async () => ({}),
  };
  return { source, state };
}

function render(source: TrustSource, runs: boolean, view: View, canAnswer = true, local = false) {
  function Probe() {
    const trust = useFolderTrustAsk(
      source,
      {
        sessionId: "01a25235-12e3-74b3-93a1-b8d45e84d13b",
        cwd: "/Users/agent",
        family: "codex",
        prompts: runs ? 24 : 0,
        authority: "machine-b",
        visit: "visit-1",
        runs,
      },
      canAnswer,
      local,
    );
    view.ask = trust.ask as View["ask"];
    view.blocked = trust.blocked;
    view.refused = trust.refused;
    return null;
  }
  return <Probe />;
}

test("viewing a running chat in a folder with no answer asks nothing", async () => {
  const { source, state } = unanswered();
  const view: View = {};
  const firstRead = state.read;
  await act(async () => root!.render(render(source, true, view)));
  await act(async () => firstRead);
  expect(state.reads).toBe(1);
  expect(view.ask).toBeUndefined();
  expect(view.blocked).toBeUndefined();
});

test("a running chat on a peer that cannot answer here shows no remote lock either", async () => {
  const { source, state } = unanswered();
  const view: View = {};
  const firstRead = state.read;
  await act(async () => root!.render(render(source, true, view, false)));
  await act(async () => firstRead);
  expect(view.ask).toBeUndefined();
  expect(view.blocked).toBeUndefined();
});

test("a chat with no turn yet still asks before its first prompt", async () => {
  const { source, state } = unanswered();
  const view: View = {};
  const firstRead = state.read;
  await act(async () => root!.render(render(source, false, view)));
  await act(async () => firstRead);
  expect(view.ask?.state).toBe("ask");
  expect(view.ask?.cwd).toBe("/Users/agent");
  expect(view.blocked).toBeDefined();
});

test("acpmux refusing a running chat's prompt asks again", async () => {
  const { source, state } = unanswered();
  const view: View = {};
  const firstRead = state.read;
  await act(async () => root!.render(render(source, true, view)));
  await act(async () => firstRead);
  expect(view.ask).toBeUndefined();
  const reread = state.read;
  let taken = false;
  await act(async () => {
    taken = view.refused!({ reason: "trust.pending", cwd: "/Users/agent" }, () => {});
  });
  await act(async () => reread);
  expect(taken).toBe(true);
  expect(view.ask?.state).toBe("ask");
  expect(view.ask?.cwd).toBe("/Users/agent");
});
