// l10n-allow-file: test fixtures.
// Live customize UX on NextStepCard: spinner + verb-specific status while running, error output
// surfacing, keeping Go/Keep/Revert rows stable while reverting/keeping/going, and state sync
// across sibling copies + reload.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { NextStepCard } from "./NextStepCard";
import {
  resetCustomizeRunsForTest,
  setCustomizeRunner,
  type CustomizeRun,
  type RunResult,
  type ShareRun,
} from "./customizeRun";
import type { NextStepAsk } from "./nextStepAsk";
import { resetAnswerClaims } from "./waitingAskStore";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "localStorage",
  "IS_REACT_ACT_ENVIRONMENT",
];

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  resetAnswerClaims();
  resetCustomizeRunsForTest();
});

afterEach(async () => {
  setCustomizeRunner(undefined);
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  resetCustomizeRunsForTest();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const ASK: NextStepAsk = {
  tag: "wrap_up",
  rest: "",
  question: "Try PR #86737 in cmux?",
  options: [
    { label: "Try PR #86737 (15m)", run: { customize: "try", target: "pr:86737", minutes: 15 } },
    { label: "Not now", key: "recap.notNow" },
  ],
};

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((res) => {
    resolve = res;
  });
  return { promise, resolve };
}

test("NextStepCard shows spinner + active button while trying, surfaces errors, and keeps buttons during Revert", async () => {
  const calls: Array<CustomizeRun | ShareRun> = [];
  let pending = deferred<RunResult>();
  setCustomizeRunner({
    available: () => true,
    run: (run) => {
      calls.push(run);
      pending = deferred<RunResult>();
      return pending.promise;
    },
  });

  const mount = document.getElementById("root")!;
  root = createRoot(mount);
  const answerKey = "42\u0000Try PR #86737 in cmux?";
  await act(async () => {
    root!.render(
      <>
        <NextStepCard ask={ASK} answerKey={answerKey} onAnswer={async () => undefined} />
        <NextStepCard ask={ASK} answerKey={answerKey} onAnswer={async () => undefined} />
      </>,
    );
  });

  const cards = () => Array.from(mount.querySelectorAll("fieldset.acpmux-next-step"));
  const buttonsIn = (card: Element) =>
    Array.from(card.querySelectorAll<HTMLButtonElement>(".acpmux-next-step__answer"));

  // Click Try on the first copy: both copies enter running with spinner + data-running on the first row.
  await act(async () => {
    buttonsIn(cards()[0]!)[0]!.click();
  });
  expect(calls).toEqual([{ customize: "try", target: "pr:86737", minutes: 15 }]);
  for (const card of cards()) {
    const status = card.querySelector("output.acpmux-next-step__status");
    expect(status?.getAttribute("aria-busy")).toBe("true");
    expect(status?.textContent).toContain("Trying it on...");
    expect(status?.querySelector(".cv-spinner, .cv-spinner-wait")).not.toBeNull();
    expect(buttonsIn(card)[0]!.hasAttribute("data-running")).toBe(true);
    expect(buttonsIn(card)[0]!.disabled).toBe(true);
    expect(buttonsIn(card)[1]!.hasAttribute("data-running")).toBe(false);
  }

  // First attempt fails: safe product message is shown (no raw URL/CLI details) and buttons re-enable.
  await act(async () => {
    pending.resolve({
      ok: false,
      output: "https://internal.example/manifest.json: pr:86737 has no published layer yet",
    });
    await pending.promise;
  });
  const failText = cards()[0]!.querySelector("output")?.textContent ?? "";
  expect(failText).toContain("This preview is not ready yet.");
  expect(failText).not.toContain("manifest.json");
  expect(buttonsIn(cards()[0]!)[0]!.disabled).toBe(false);

  // Retry succeeds: transitions to Go / Keep / Revert / Share.
  await act(async () => {
    buttonsIn(cards()[0]!)[0]!.click();
  });
  await act(async () => {
    pending.resolve({ ok: true, output: "pr-86737 is on" });
    await pending.promise;
  });
  expect(buttonsIn(cards()[0]!).map((b) => b.textContent)).toEqual(["1Go", "2Keep", "3Revert", "4Share"]);

  // Clicking Revert keeps Go/Keep/Revert visible (no flash back to Try) and shows "Reverting...".
  await act(async () => {
    buttonsIn(cards()[0]!)[2]!.click();
  });
  expect(buttonsIn(cards()[0]!).map((b) => b.textContent)).toEqual(["1Go", "2Keep", "3Revert", "4Share"]);
  expect(buttonsIn(cards()[0]!)[2]!.hasAttribute("data-running")).toBe(true);
  const revertStatus = cards()[0]!.querySelector("output.acpmux-next-step__status");
  expect(revertStatus?.textContent).toContain("Reverting...");
  expect(revertStatus?.textContent).not.toContain("Trying it on...");

  await act(async () => {
    pending.resolve({ ok: true, output: "reverted: pr-86737 is off" });
    await pending.promise;
  });
  expect(cards()[0]!.querySelector("output")?.textContent).toBe("Reverted.");
});
