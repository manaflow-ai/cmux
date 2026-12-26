// Switching pull requests on the GitHub page remounts Conversation so an unsaved ReviewBox draft
// and conversation filter from PR #1 never leak into PR #2.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { Strings } from "../src/pages/shared/i18n";
import generated from "../src/pages/github/generated/strings.json";
import { GitHubPage } from "../src/pages/github/GitHubPage";
import { mockDetails, mockPullRequest } from "../src/pages/github/mockProvider";
import type { GitHubSnapshot, GitHubStore } from "../src/pages/github/store";
import { settleReact } from "./support/domTeardown";

const en = (generated as Record<string, Record<string, string>>).en!;
const strings: Strings = { language: "en", t: (key) => en[key] ?? key, format: (key) => en[key] ?? key };

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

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

test("switching target pull requests resets ReviewBox draft text instead of carrying PR #1's review into PR #2", async () => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(globals)) saved.set(key, scope[key]);
  Object.assign(scope, globals);

  const listeners = new Set<() => void>();
  const pr1Url = "https://github.com/example/app/pull/482";
  const pr2Url = "https://github.com/example/app/pull/483";
  let snapshot: GitHubSnapshot = {
    target: { url: pr1Url, repo: "example/app", number: 482 },
    pullRequest: { ...mockPullRequest, url: pr1Url, number: 482, state: "open" },
    details: mockDetails,
    reading: false,
    answered: true,
    patches: {},
    merge: { phase: "idle" },
    rerun: { phase: "idle" },
    write: { phase: "idle" },
  };
  const store = {
    subscribe: (listener: () => void) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    getSnapshot: () => snapshot,
    openOnGitHub: () => {},
    shown: () => {},
  } as unknown as GitHubStore;

  root = createRoot(dom.window.document.getElementById("root")!);
  await act(async () => root!.render(<GitHubPage store={store} strings={strings} />));

  const reviewInput = dom.window.document.querySelector<HTMLTextAreaElement>(".gh-review-box-text")!;
  expect(reviewInput).not.toBeNull();
  act(() => {
    const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLTextAreaElement.prototype, "value")!.set!;
    setter.call(reviewInput, "Needs rebase on PR #482");
    reviewInput.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  expect(dom.window.document.querySelector<HTMLTextAreaElement>(".gh-review-box-text")?.value).toBe(
    "Needs rebase on PR #482",
  );

  // Switch directly to PR #483 in one state transition (as happens with cached PRs or batched updates).
  act(() => {
    snapshot = {
      ...snapshot,
      target: { url: pr2Url, repo: "example/app", number: 483 },
      pullRequest: { ...mockPullRequest, url: pr2Url, number: 483, state: "open" },
    };
    for (const listener of listeners) listener();
  });

  expect(dom.window.document.querySelector<HTMLTextAreaElement>(".gh-review-box-text")?.value).toBe("");
});
