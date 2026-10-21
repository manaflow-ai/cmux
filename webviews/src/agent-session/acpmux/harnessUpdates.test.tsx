// One agent CLI update for every chat (acpmux `_acpmux/harness_updated`): the notification every
// pane hears, the per-chat `harness_updated` receipt row ("Updated to 2.1.305"), and the offer's
// changelog card (hover: the newest few versions; expanded: every pending version and the link).
import { afterEach, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ChangelogCard, itemText } from "./ChangelogCard";
import { HarnessUpdatedNote } from "./conversation/HarnessUpdatedNote";
import { harnessUpdatedReceipt, readChangelog, readHarnessUpdated } from "./harnessUpdates";
import { simulatedHealth } from "./simulateHarnessUpdate";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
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
  if (root) await act(async () => root!.unmount());
  root = undefined;
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

async function draw(container: HTMLElement, node: ReactNode) {
  await act(async () => {
    root ??= createRoot(container);
    root.render(node);
  });
}

const payload = {
  harness: "claude",
  name: "Claude Code",
  from: "2.1.303",
  to: "2.1.305",
  at: 1760000000000,
  restart: { auto: true, now: 2, afterTurn: 1, failed: 0 },
};

test("the notification's payload is read as the contract names it; a malformed one is ignored", () => {
  expect(readHarnessUpdated(payload)).toEqual(payload);
  expect(readHarnessUpdated({ ...payload, name: null, from: null })).toEqual({
    harness: "claude",
    to: "2.1.305",
    at: payload.at,
    restart: payload.restart,
  });
  expect(readHarnessUpdated({ harness: "claude" })).toBeUndefined();
  expect(readHarnessUpdated("nope")).toBeUndefined();
  // An older daemon without restart counts: not automatic.
  expect(readHarnessUpdated({ harness: "codex", to: "0.47.0" })?.restart).toEqual({
    auto: false,
    now: 0,
    afterTurn: 0,
    failed: 0,
  });
});

test("each chat's receipt says when it moves to the new version", async () => {
  const container = installDom();
  for (const [when, words] of [
    ["now", "Updated to 2.1.305"],
    ["after-turn", "when this turn ends"],
    ["failed", "could not restart"],
    ["manual", "Restart the chat"],
  ] as const) {
    const receipt = harnessUpdatedReceipt({ ...payload, when });
    expect(receipt).toEqual({ name: "Claude Code", from: "2.1.303", to: "2.1.305", when });
    await draw(container, <HarnessUpdatedNote update={receipt!} />);
    const row = container.querySelector<HTMLElement>(".cv-harness-updated")!;
    expect(row.dataset.when).toBe(when);
    expect(row.textContent).toContain(words);
    expect(row.title).toBe("Claude Code 2.1.303 → 2.1.305");
  }
  // A record without `when` follows its restart summary.
  expect(harnessUpdatedReceipt({ ...payload, restart: { auto: false } })?.when).toBe("manual");
});

const log = readChangelog({
  source: "https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md",
  entries: [
    { version: "2.1.305", date: "2025-10-16", items: ["Added `/rewind`", "**Fixed** a crash", "c", "d", "e", "f"] },
    { version: "2.1.304", items: ["Improved [hooks](https://example.com)"] },
    { version: "2.1.303", items: [] },
    { version: "2.1.302", items: ["older"] },
  ],
});

test("the hover card shows the newest three versions and four items each, then how many more", async () => {
  const container = installDom();
  await draw(container, <ChangelogCard changelog={log} compact />);
  const versions = [...container.querySelectorAll("h3")].map((h) => h.textContent);
  expect(versions).toEqual(["2.1.3052025-10-16", "2.1.304", "2.1.303"]);
  expect(container.querySelectorAll("section")[0]!.querySelectorAll("li")).toHaveLength(4);
  expect(container.textContent).toContain("and 2 more changes");
  expect(container.textContent).toContain("and 1 more version");
  expect(container.textContent).toContain("No notes for this version.");
  // The compact card has no link: it is a preview.
  expect(container.querySelector(".acpmux-changelog-link")).toBeNull();
});

test("the expanded card lists every pending version and links the full changelog", async () => {
  const container = installDom();
  await draw(container, <ChangelogCard changelog={log} />);
  expect(container.querySelectorAll("section")).toHaveLength(4);
  expect(container.querySelector(".acpmux-changelog-link")?.textContent).toBe("Full Changelog");
  // Code spans stay code; emphasis and link syntax are dropped to their text.
  expect(container.querySelector("code")?.textContent).toBe("/rewind");
  expect(container.textContent).toContain("Fixed a crash");
  expect(container.textContent).toContain("Improved hooks");
  expect(container.textContent).not.toContain("example.com");
  // No entries (a harness acpmux knows no changelog for): nothing at all.
  await draw(container, <ChangelogCard changelog={{ entries: [] }} />);
  expect(container.textContent).toBe("");
  expect(itemText("plain")).toEqual(["plain"]);
});

test("the debug simulation offers the update from the oldest of the newest versions to the newest", () => {
  const health = { id: "claude", version: "2.1.305", latest: "2.1.305", outdated: false, update: null };
  expect(simulatedHealth(health, ["2.1.305", "2.1.304", "2.1.303"])).toMatchObject({
    version: "2.1.303",
    latest: "2.1.305",
    outdated: true,
    update: { elevated: false },
  });
  expect(simulatedHealth(health, ["2.1.305"])).toBeUndefined();
});
