import { afterEach, beforeEach, expect, test } from "bun:test";
import { act, useLayoutEffect } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { TrustSource } from "../../chat/transcript/folderTrust";
import { importWithDom } from "../../../test/support/importWithDom";
const { keptTrustFrom, keptTrustText, relaunchKeptTrust, useFolderTrustAsk } = await importWithDom(
  () => import("../../chat/transcript/useFolderTrustAsk"),
);
import { settleReact } from "../../../test/support/domTeardown";

// Leo, 2026-11-11: the loading after restarting is really bad. relaunch-shift round 3: the relaunch
// copy drew the folder's trust question (the old page's kept answer said the next launch would draw
// it too), and the live page drew it only when the folder's read came, 428 ms after the swap: the chat
// jumped 91 px. acpmux answers for the folder's resolved path (/var is /private/var), the answer was
// kept under that path, and the relaunch looked the chat's own spelling up and found nothing.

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
  relaunchKeptTrust();
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  act(() => root?.unmount());
  await settleReact();
  relaunchKeptTrust();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
});

const SPELLED = "/var/folders/ab/T/chat-folder/";
const RESOLVED = "/private/var/folders/ab/T/chat-folder";

type Frame = { ask?: { state: string }; drawnAtLaunch: boolean };

async function page(source: TrustSource) {
  const frames: Frame[] = [];
  function Probe() {
    const trust = useFolderTrustAsk(
      source,
      { sessionId: "s1", cwd: SPELLED, family: "claude", prompts: 0, authority: "local", visit: "visit-1" },
      true,
      true,
    );
    useLayoutEffect(() => {
      frames.push({ ask: trust.ask as Frame["ask"], drawnAtLaunch: trust.drawnAtLaunch });
    });
    return null;
  }
  await act(async () => root!.render(<Probe />));
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  return frames;
}

test("a folder acpmux answers under its resolved path is asked about from the relaunch's first frame", async () => {
  const before = await page({
    get: async () => ({ cwd: RESOLVED, level: "unknown", decided: false }),
    set: async () => ({}),
  });
  const read = before.at(-1)!;
  expect(read.ask?.state).toBe("ask");
  // The copy keeps the question: the next launch says it draws it.
  expect(read.drawnAtLaunch).toBe(true);

  act(() => root!.unmount());
  relaunchKeptTrust();
  root = createRoot(dom!.window.document.getElementById("root")!);

  // The relaunch's read never answers in time: its first frame draws from the kept answer alone.
  const after = await page({ get: () => new Promise(() => {}), set: async () => ({}) });
  expect(after.length).toBeGreaterThan(0);
  for (const frame of after) expect(frame.ask?.state).toBe("ask");
});

test("the kept list is the one an older page reads, and an older page's list reads under its cwd", () => {
  const kept = new Map([
    [SPELLED, { cwd: RESOLVED, level: "unknown" as const, decided: false }],
    ["/Users/me/repo", { cwd: "/Users/me/repo", level: "trusted" as const, decided: true }],
  ]);
  const text = keptTrustText(kept);
  const back = keptTrustFrom(text);
  expect([...back.keys()]).toEqual([SPELLED, "/Users/me/repo"]);
  expect(back.get(SPELLED)).toEqual({ cwd: RESOLVED, level: "unknown", decided: false });
  // An answer whose spelling is its cwd is written as before, with no `key`.
  expect(JSON.parse(text)[1]).toEqual({ cwd: "/Users/me/repo", level: "trusted", decided: true });

  const older = JSON.stringify([{ cwd: RESOLVED, level: "untrusted", decided: true }]);
  expect([...keptTrustFrom(older).keys()]).toEqual([RESOLVED]);
  expect(keptTrustFrom(null).size).toBe(0);
  expect(keptTrustFrom('{"not":"a list"}').size).toBe(0);
});
