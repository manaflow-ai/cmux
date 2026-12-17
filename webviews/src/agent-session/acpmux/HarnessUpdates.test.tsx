// Harness updates available (Leo 2026-11-12, ask-3fdf0982ec): the model menus list every outdated
// agent CLI on this Mac, not only the chat's own. The chat's own keeps its offer (Skip This Version,
// Restart Chat after); any other updates in place through `harness.update {id}`; Update all starts
// every row; a sudo update, a skipped version or a current CLI is not listed.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { HarnessUpdatesSection } from "./HarnessUpdates";
import { type HarnessHealth, SKIPPED, type UpdateOffer } from "./harnessHealthNoticeModel";
import { outdatedHarnesses, useHarnessUpdateList } from "./harnessUpdateList";
import { agentDisplayName } from "./agents";
import { settleReact } from "../../../test/support/domTeardown";

const outdated = (id: string, version: string, latest: string, elevated = false): HarnessHealth => ({
  id,
  version,
  latest,
  outdated: true,
  update: { command: `npm install -g ${id}@latest`, elevated },
});
const codex = outdated("codex", "0.164.0", "0.167.2");
const opencode = outdated("opencode", "1.19.0", "1.19.5");

test("lists every outdated agent CLI but the chat's own, a sudo update and a skipped version", () => {
  const rows: unknown[] = [
    codex,
    opencode,
    outdated("claude", "2.1.30", "2.1.34"),
    outdated("gemini", "0.9.0", "0.10.0", true),
    outdated("amp", "1.0.0", "1.1.0"),
    { id: "pi", version: "1.0.0", latest: "1.0.0", outdated: false, update: { command: "x", elevated: false } },
    { id: "goose", version: null, latest: "2.0.0", outdated: true, update: { command: "x", elevated: false } },
    null,
  ];
  expect(outdatedHarnesses(rows, { amp: "1.1.0" }, "claude").map((row) => row.id)).toEqual(["codex", "opencode"]);
  // A skipped version holds only for that version.
  expect(outdatedHarnesses(rows, { amp: "1.0.5" }, "claude").map((row) => row.id)).toContain("amp");
});

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "localStorage",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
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

/// One `harness.update` call: `{id}` (one row's Update) or `{ids}` (Update all, one call for every row).
type Call = { id: unknown; ids?: unknown; resolve: (value: unknown) => void };

function List(props: {
  rows: unknown[];
  offer?: UpdateOffer;
  native(method: string, params: Record<string, unknown>): Promise<unknown>;
  onUpdated(): void;
  closed(): void;
  offered?: (id: string) => boolean;
  ownOnly?: boolean;
}) {
  const updates = useHarnessUpdateList({
    rows: props.rows,
    offer: props.offer,
    own: props.offer?.harness,
    nameFor: agentDisplayName,
    ...(props.offered ? { offered: props.offered } : {}),
    native: props.native,
    onUpdated: props.onUpdated,
    ...(props.ownOnly ? { ownOnly: true } : {}),
  });
  return updates ? <HarnessUpdatesSection updates={updates} onOwnUpdate={props.closed} /> : null;
}

async function mount(rows: unknown[], offer?: UpdateOffer, offered?: (id: string) => boolean, ownOnly = false) {
  const container = installDom();
  const calls: Call[] = [];
  const log = { updated: 0, closed: 0 };
  const native = (method: string, params: Record<string, unknown>) =>
    new Promise<unknown>((resolve) => {
      expect(method).toBe("harness.update");
      calls.push({ id: params.id, ids: params.ids, resolve });
    });
  const draw = async (next: unknown[]) =>
    act(async () => {
      root ??= createRoot(container);
      root.render(
        <List
          rows={next}
          offer={offer}
          native={native}
          onUpdated={() => log.updated++}
          closed={() => log.closed++}
          {...(offered ? { offered } : {})}
          ownOnly={ownOnly}
        />,
      );
    });
  await draw(rows);
  const names = () =>
    [...container.querySelectorAll("[data-harness-update]")].map((row) => row.getAttribute("data-harness-update"));
  const rowOf = (id: string) => container.querySelector<HTMLElement>(`[data-harness-update="${id}"]`);
  const click = (element: Element | null) => act(async () => (element as HTMLElement).click());
  const expand = async () => {
    const toggle = container.querySelector<HTMLButtonElement>(".acpmux-harness-updates-toggle");
    if (toggle && toggle.getAttribute("aria-expanded") !== "true") await click(toggle);
  };
  return { container, calls, log, draw, names, rowOf, click, expand };
}

/// Presses or releases Option, as WebKit reports it: a keydown or keyup of "Alt" with `altKey` set.
const holdOption = (down: boolean) =>
  act(async () => {
    window.dispatchEvent(new window.KeyboardEvent(down ? "keydown" : "keyup", { key: "Alt", altKey: down }));
  });

// David Beyer (Nov 20 call): the updates menu is messy. A row is the agent's mark, its name and
// Update; the versions and Skip This Version show only when the person asks, by holding Option (the
// Mac menus' way to show more), and go again when Option is let go.
test("versions and Skip This Version show only while Option is held", async () => {
  const offer: UpdateOffer = {
    harness: "claude",
    agent: "Claude Code",
    version: "2.1.30",
    latest: "2.1.34",
    update: () => undefined,
    updateWith: () => undefined,
    skip: () => undefined,
  };
  const view = await mount([codex, opencode], offer);
  const text = () => view.container.textContent ?? "";
  expect(text()).not.toContain("0.164.0");
  expect(text()).not.toContain("0.167.2");
  expect(text()).not.toContain("2.1.34");
  expect(text()).not.toContain("→");
  expect(text()).not.toContain("Skip This Version");
  expect(view.container.querySelector(".acpmux-harness-update-versions")).toBeNull();
  // Collapsed at rest for 2+ updates; expanding shows each row as its name and Update, nothing else.
  expect(view.container.querySelector(".acpmux-harness-updates-list")).toBeNull();
  await view.expand();
  expect(view.rowOf("codex")!.textContent).toBe("CodexUpdate");

  await holdOption(true);
  expect(view.rowOf("codex")!.textContent).toContain("0.164.0 → 0.167.2");
  expect(view.rowOf("claude")!.textContent).toContain("2.1.30 → 2.1.34");
  expect(view.rowOf("claude")!.querySelector(".acpmux-harness-update-skip")?.textContent).toBe("Skip This Version");

  await holdOption(false);
  expect(text()).not.toContain("0.164.0");
  expect(text()).not.toContain("Skip This Version");

  // Option held as the pointer moves in (Option-click to open the menu) shows them too.
  await act(async () => {
    window.dispatchEvent(new window.MouseEvent("pointermove", { altKey: true }));
  });
  expect(view.rowOf("codex")!.textContent).toContain("0.164.0 → 0.167.2");
  // Leaving the window lets go of it.
  await act(async () => {
    window.dispatchEvent(new window.Event("blur"));
  });
  expect(text()).not.toContain("0.164.0");
});

// Lawrence 2026-11-21: "maybe update all should be more prominent since that's the action most
// people will take". Update all is the footer's one default button, drawn in the accent; each row's
// Update is a quiet secondary. With one row, that row's Update is the default.
test("Update all is the one default button; with one row, its Update is", async () => {
  const view = await mount([codex, opencode]);
  const defaults = () => [...view.container.querySelectorAll("[data-default]")];
  expect(defaults()).toHaveLength(1);
  expect(defaults()[0]!.textContent).toBe("Update all");
  expect(defaults()[0]!.classList.contains("acpmux-harness-updates-all")).toBe(true);
  await view.expand();
  for (const id of ["codex", "opencode"])
    expect(view.rowOf(id)!.querySelector(".acpmux-harness-update-run")!.hasAttribute("data-default")).toBe(false);

  await view.draw([codex]);
  expect(defaults()).toHaveLength(1);
  expect(defaults()[0]!.closest("[data-harness-update]")?.getAttribute("data-harness-update")).toBe("codex");
  expect(defaults()[0]!.textContent).toBe("Update");
});

// Lucas 2026-12-15 (Lab Studio compact-strip): one outdated agent is one row, no summary bar;
// two or more collapse to a 36 px summary strip with Update all, expanding rows on click or Option.
test("one outdated agent is one row, no bar; two or more collapse to a compact strip", async () => {
  const view = await mount([codex]);
  expect(view.container.querySelector(".acpmux-harness-updates-head")).toBeNull();
  expect(view.container.textContent).toBe("CodexUpdate");
  // The section still says what it is to assistive tech; no tooltip covers the row on hover.
  const section = view.container.querySelector("section")!;
  expect(section.getAttribute("aria-label")).toBe("Harness updates available");
  expect(section.hasAttribute("title")).toBe(false);
  // Dismiss X sits after the row's Update button.
  const actions = view.rowOf("codex")!.querySelector(".acpmux-harness-update-actions")!;
  expect(actions.children[0]!.classList.contains("acpmux-harness-update-run")).toBe(true);
  expect(actions.children[1]!.classList.contains("acpmux-harness-update-dismiss")).toBe(true);

  await view.draw([codex, opencode]);
  expect(view.container.querySelector(".acpmux-harness-updates-head")?.textContent).toBe("2 harness updatesUpdate all");
  expect(view.container.querySelector(".acpmux-harness-updates-toggle")?.getAttribute("aria-expanded")).toBe("false");
  expect(view.container.querySelector(".acpmux-harness-updates-list")).toBeNull();

  await view.expand();
  expect(view.container.querySelector(".acpmux-harness-updates-toggle")?.getAttribute("aria-expanded")).toBe("true");
  for (const id of ["codex", "opencode"]) {
    const run = view.rowOf(id)!.querySelector(".acpmux-harness-update-run")!;
    expect(run.hasAttribute("data-reveal")).toBe(false);
  }

  // Clicking the toggle a second time collapses the strip again.
  await view.click(view.container.querySelector(".acpmux-harness-updates-toggle"));
  expect(view.container.querySelector(".acpmux-harness-updates-toggle")?.getAttribute("aria-expanded")).toBe("false");
  expect(view.container.querySelector(".acpmux-harness-updates-list")).toBeNull();

  // Holding Option expands a collapsed strip temporarily and re-collapses on release.
  await holdOption(true);
  expect(view.container.querySelector(".acpmux-harness-updates-list")).not.toBeNull();
  expect(view.rowOf("codex")!.textContent).toContain("0.164.0 → 0.167.2");
  await holdOption(false);
  expect(view.container.querySelector(".acpmux-harness-updates-list")).toBeNull();

  // Clicking Update all re-expands even after an explicit collapse so updating progress shows.
  await view.click(view.container.querySelector(".acpmux-harness-updates-all"));
  expect(view.container.querySelector(".acpmux-harness-updates-list")).not.toBeNull();
  expect(view.rowOf("codex")!.getAttribute("data-phase")).toBe("updating");
});

test("a failed row is one red line: no mark, updates the summary, and keeps the drawer open", async () => {
  const view = await mount([codex, opencode]);
  await view.expand();
  await view.click(view.rowOf("codex")!.querySelector(".acpmux-harness-update-run"));
  await act(async () => view.calls[0]!.resolve({ ok: false, error: "npm error code EACCES" }));
  const failed = view.rowOf("codex")!;
  expect(failed.getAttribute("data-phase")).toBe("failed");
  expect(failed.querySelector(".agent-mark-empty")).not.toBeNull();
  expect(failed.querySelector(".acpmux-harness-update-dismiss svg")).not.toBeNull();
  expect(failed.querySelectorAll("svg")).toHaveLength(1);
  expect(failed.textContent).toBe("Couldn't update Codex.Try Again");
  expect(view.container.querySelector(".acpmux-harness-updates-title")?.textContent).toBe("1 update failed");
});

test("the chat's own offer leads, then the others; each Update runs its own update", async () => {
  const ran: string[] = [];
  const offer: UpdateOffer = {
    harness: "claude",
    agent: "Claude Code",
    version: "2.1.30",
    latest: "2.1.34",
    update: () => ran.push("offer"),
    updateWith: () => ran.push("offer.with"),
    skip: () => ran.push("skip"),
  };
  // acpmux's rows include the chat's own; it is listed once, as the offer.
  const view = await mount([outdated("claude", "2.1.30", "2.1.34"), codex, opencode], offer);
  expect(view.container.textContent).toContain("3 harness updates");
  // The reason is the summary toggle's tooltip, not a line of its own (Lawrence 2026-11-21: simpler).
  expect(view.container.textContent).not.toContain("New models often need the latest version.");
  expect(view.container.querySelector(".acpmux-harness-updates-toggle")?.getAttribute("title")).toBe(
    "New models often need the latest version.",
  );
  await view.expand();
  expect(view.names()).toEqual(["claude", "codex", "opencode"]);
  expect(view.rowOf("codex")!.textContent).toContain("Codex");
  // Skip This Version shows for every row when Option is held, and every row has a dismiss control at rest.
  await holdOption(true);
  expect(view.rowOf("claude")!.querySelector(".acpmux-harness-update-skip")).not.toBeNull();
  expect(view.rowOf("codex")!.querySelector(".acpmux-harness-update-skip")).not.toBeNull();
  await holdOption(false);

  await view.click(view.rowOf("claude")!.querySelector(".acpmux-harness-update-run"));
  expect(ran).toEqual(["offer"]);
  expect(view.log.closed).toBe(1);

  await view.click(view.rowOf("opencode")!.querySelector(".acpmux-harness-update-run"));
  expect(view.calls.map((call) => call.id)).toEqual(["opencode"]);
  expect(view.rowOf("opencode")!.getAttribute("data-phase")).toBe("updating");
  // Another agent's update keeps the menu open: its progress shows on its row.
  expect(view.log.closed).toBe(1);
  await act(async () => view.calls[0]!.resolve({ ok: true, version: "1.19.5" }));
  expect(view.log.updated).toBe(1);
  expect(view.names()).toEqual(["claude", "codex"]);
});

test("Update all is one host call for every row, the chat's own too; each row takes its own answer", async () => {
  // The host spends the person's click on its first `harness.update` (AgentPaneHarnessCard), so
  // one call per row would update only the first agent.
  const own: Promise<unknown>[] = [];
  const offer: UpdateOffer = {
    harness: "claude",
    agent: "Claude Code",
    version: "2.1.30",
    latest: "2.1.34",
    update: () => {
      throw new Error("Update all must not ask the host again for the chat's own agent");
    },
    updateWith: (reply) => own.push(reply),
    skip: () => undefined,
  };
  const view = await mount([codex, opencode], offer);
  await view.click(view.container.querySelector(".acpmux-harness-updates-all"));
  expect(view.calls.map((call) => call.ids)).toEqual([["claude", "codex", "opencode"]]);
  expect(view.log.closed).toBe(1);
  expect(own).toHaveLength(1);
  await act(async () =>
    view.calls[0]!.resolve({
      results: [
        { id: "claude", ok: true, version: "2.1.34" },
        { id: "codex", ok: false, error: "npm error code EACCES" },
        { id: "opencode", ok: true, version: "1.19.5" },
      ],
    }),
  );
  // The chat's own answer goes to its offer (the composer's notice then offers Restart Chat).
  expect(await own[0]).toEqual({ id: "claude", ok: true, version: "2.1.34" });
  expect(view.names()).toEqual(["claude", "codex"]);
  const failed = view.rowOf("codex")!;
  expect(failed.getAttribute("data-phase")).toBe("failed");
  // The failure takes the name's place, so the row never says "Codex" twice.
  expect(failed.textContent).toBe("Couldn't update Codex.Try Again");
  // The row says it plainly; the updater's words go to the log, not a hover title.
  expect(failed.outerHTML).not.toContain("EACCES");
  expect(view.log.updated).toBe(1);
  await view.click(failed.querySelector(".acpmux-harness-update-run"));
  expect(view.calls.map((call) => call.id)).toEqual([undefined, "codex"]);
});

test("one outdated agent has no Update all; a version skipped in this profile is not listed", async () => {
  const view = await mount([codex]);
  expect(view.container.querySelector(".acpmux-harness-updates-all")).toBeNull();
  localStorage.setItem(SKIPPED, JSON.stringify({ codex: "0.167.2" }));
  await view.draw([codex, opencode]);
  expect(view.names()).toEqual(["opencode"]);
});

// Lawrence 2026-11-19 (clip "CleanShot 2026-11-19 at 3.37.01 PM"): "OpenCode" twice. `opencode` and
// `opencode-v2` are two installs of one brand: the second is named as the rail names it, "OpenCode (v2)".
test("a harness the menus do not offer is not listed, and two rows never share a name", async () => {
  const view = await mount(
    [outdated("acme", "1.0.0", "1.1.0"), opencode, outdated("opencode-v2", "1.18.0", "1.19.6"), codex],
    undefined,
    (id) => id !== "acme",
  );
  await view.expand();
  expect(view.names()).toEqual(["opencode", "opencode-v2", "codex"]);
  const label = (id: string) => view.rowOf(id)!.querySelector(".acpmux-harness-update-name")?.textContent;
  expect(label("opencode")).toBe("OpenCode");
  expect(label("opencode-v2")).toBe("OpenCode (v2)");
  expect(label("codex")).toBe("Codex");
});

// Lawrence 2026-11-19 (msg 42278, "there are duplicates sometimes"): "Claude Code 2.1.325 → 2.1.329"
// and "Cmux 2.1.325 → 2.1.329" with Claude's mark. acpmux reports health per harness profile, and its
// `cmux` profile (the router fallback) runs the same ~/.local/bin/claude as `claude`. "Sometimes":
// the menus hid `cmux` only once the catalog said it is not pickable, so a menu opened before the
// catalog arrived (or a catalog without the row) listed it. The list is one row per installed
// binary, whatever the catalog says, named for the agent the binary is.
const claudeAt = (id: string, version = "2.1.325"): HarnessHealth => ({
  ...outdated(id, version, "2.1.329"),
  path: "/Users/me/.local/bin/claude",
  package: "@anthropic-ai/claude-code",
  update: { command: "/Users/me/.local/bin/claude update", elevated: false },
});

test("two profiles that run one binary are one row, named for that binary, before the catalog says either", async () => {
  const view = await mount([claudeAt("cmux"), claudeAt("claude"), codex]);
  await view.expand();
  expect(view.names()).toEqual(["claude", "codex"]);
  expect(view.rowOf("claude")!.querySelector(".acpmux-harness-update-name")?.textContent).toBe("Claude Code");
  await view.draw([claudeAt("claude"), claudeAt("cmux"), codex]);
  expect(view.names()).toEqual(["claude", "codex"]);
  // Update all updates that binary once.
  await view.click(view.container.querySelector(".acpmux-harness-updates-all"));
  expect(view.calls.map((call) => call.ids)).toEqual([["claude", "codex"]]);
});

test("a profile that wraps another agent's binary is never named by its profile id", async () => {
  const view = await mount([claudeAt("cmux"), codex]);
  await view.expand();
  expect(view.rowOf("cmux")!.querySelector(".acpmux-harness-update-name")?.textContent).toBe("Claude Code");
  expect(view.container.textContent).not.toContain("Cmux");
});

test("the chat's own offer covers every profile of its binary", async () => {
  const offer: UpdateOffer = {
    harness: "claude",
    agent: "Claude Code",
    version: "2.1.325",
    latest: "2.1.329",
    update: () => undefined,
    updateWith: () => undefined,
    skip: () => undefined,
  };
  const view = await mount([claudeAt("claude"), claudeAt("cmux"), codex], offer);
  await view.expand();
  expect(view.names()).toEqual(["claude", "codex"]);
});

test("a version skipped for one profile of a binary holds for all of them", async () => {
  const view = await mount([claudeAt("claude"), claudeAt("cmux"), codex]);
  localStorage.setItem(SKIPPED, JSON.stringify({ claude: "2.1.329" }));
  await view.draw([claudeAt("cmux"), claudeAt("claude"), codex]);
  expect(view.names()).toEqual(["codex"]);
});

// customize-app-profiles (Leo: "make customization for codex, t3code, claude code app (everything)"):
// the Claude Code app profile's r27 capture showed a "Codex / Update" row in a Claude chat's model
// picker; the Claude Code app offers only its own update. Only This Chat's Agent Updates (a look's
// pick, off by default) keeps the chat's own offer and lists no other agent.
const claudeOffer: UpdateOffer = {
  harness: "claude",
  agent: "Claude Code",
  version: "2.1.30",
  latest: "2.1.34",
  update: () => undefined,
  skip: () => undefined,
};
const claudeChatRows = () => [outdated("claude", "2.1.30", "2.1.34"), codex, opencode];

test("own-only: the chat's own offer alone, no other outdated agent", async () => {
  const view = await mount(claudeChatRows(), claudeOffer, undefined, true);
  expect(view.names()).toEqual(["claude"]);
  expect(view.container.textContent).not.toContain("Codex");
});

test("own-only with the chat's own agent current: no footer at all, not a Codex row", async () => {
  const view = await mount(claudeChatRows(), undefined, undefined, true);
  expect(view.names()).toEqual([]);
  expect(view.container.querySelector("[data-harness-updates]")).toBeNull();
});

test("own-only off (the default): every outdated agent, as before", async () => {
  const view = await mount(claudeChatRows(), claudeOffer);
  await view.expand();
  expect(view.names()).toEqual(["claude", "codex", "opencode"]);
});

for (const version of [undefined, " ", "1.19.0"]) {
  test(`Update keeps a retry when the host reports success with version ${JSON.stringify(version)}`, async () => {
    const view = await mount([opencode]);
    await view.click(view.rowOf("opencode")!.querySelector(".acpmux-harness-update-run"));
    await act(async () => view.calls[0]!.resolve({ ok: true, version }));
    expect(view.log.updated).toBe(0);
    expect(view.rowOf("opencode")?.getAttribute("data-phase")).toBe("failed");
  });
}

// Issue #84120: every update row (including non-own harnesses such as OpenClaw) has a visible
// dismiss control at rest that persists per harness+version and returns only for a newer version.
const openclaw = outdated("openclaw", "1.2.0", "1.2.3");

test("dismissing a non-own update row (e.g. OpenClaw) persists per harness+version and returns for a newer version", async () => {
  const view = await mount([openclaw, codex]);
  await view.expand();
  const dismissOpenClaw = view.rowOf("openclaw")!.querySelector<HTMLButtonElement>("[data-harness-update-dismiss]");
  expect(dismissOpenClaw).not.toBeNull();
  expect(view.rowOf("codex")!.querySelector("[data-harness-update-dismiss]")).not.toBeNull();

  await view.click(dismissOpenClaw);
  expect(view.names()).toEqual(["codex"]);
  expect(JSON.parse(localStorage.getItem(SKIPPED) ?? "{}")).toEqual({ openclaw: "1.2.3" });

  // Same version stays dismissed on re-render.
  await view.draw([openclaw, codex]);
  expect(view.names()).toEqual(["codex"]);

  // A newer version brings the row back.
  await view.draw([outdated("openclaw", "1.2.0", "1.2.4"), codex]);
  await view.expand();
  expect(view.names()).toEqual(["openclaw", "codex"]);
});

test("dismissing the last update row removes the footer; dismissing a shared binary hides all its profiles", async () => {
  const view = await mount([openclaw]);
  await view.click(view.rowOf("openclaw")!.querySelector("[data-harness-update-dismiss]"));
  expect(view.container.querySelector("[data-harness-updates]")).toBeNull();

  // Shared binary (claude + cmux): dismissing once hides both profiles for that version.
  await view.draw([claudeAt("claude"), claudeAt("cmux"), codex]);
  await view.expand();
  expect(view.names()).toEqual(["claude", "codex"]);
  await view.click(view.rowOf("claude")!.querySelector("[data-harness-update-dismiss]"));
  expect(view.names()).toEqual(["codex"]);
  await view.draw([claudeAt("cmux"), claudeAt("claude"), codex]);
  expect(view.names()).toEqual(["codex"]);
});

test("dismiss is disabled while updating, works on failed rows, and calls offer.skip for the chat's own row", async () => {
  let ownSkipped = 0;
  const offer: UpdateOffer = {
    harness: "claude",
    agent: "Claude Code",
    version: "2.1.30",
    latest: "2.1.34",
    update: () => undefined,
    updateWith: () => undefined,
    skip: () => {
      ownSkipped++;
    },
  };
  const view = await mount([openclaw], offer);
  await view.expand();

  // Own offer row has a visible dismiss control at rest.
  const dismissOwn = view.rowOf("claude")!.querySelector<HTMLButtonElement>("[data-harness-update-dismiss]");
  expect(dismissOwn).not.toBeNull();
  await view.click(dismissOwn);
  expect(ownSkipped).toBe(1);

  // While updating, dismiss is disabled; once failed, dismiss hides the row and persists the skip.
  await view.click(view.rowOf("openclaw")!.querySelector(".acpmux-harness-update-run"));
  const dismissBusy = view.rowOf("openclaw")!.querySelector<HTMLButtonElement>("[data-harness-update-dismiss]");
  expect(dismissBusy?.disabled).toBe(true);
  await act(async () => view.calls[0]!.resolve({ ok: false, error: "npm error" }));
  const dismissFailed = view.rowOf("openclaw")!.querySelector<HTMLButtonElement>("[data-harness-update-dismiss]");
  expect(dismissFailed?.disabled).toBe(false);
  await view.click(dismissFailed);
  expect(view.names()).toEqual(["claude"]);
  expect(JSON.parse(localStorage.getItem(SKIPPED) ?? "{}")).toEqual({ openclaw: "1.2.3" });
});

test("dismissing still hides a row when localStorage.setItem throws over an older skipped version", async () => {
  const view = await mount([openclaw, codex]);
  await view.expand();
  localStorage.setItem(SKIPPED, JSON.stringify({ openclaw: "1.2.2" }));
  await view.draw([openclaw, codex]);
  expect(view.names()).toEqual(["openclaw", "codex"]);

  const originalSetItem = localStorage.setItem.bind(localStorage);
  localStorage.setItem = () => {
    throw new Error("QuotaExceededError");
  };
  try {
    await view.click(view.rowOf("openclaw")!.querySelector("[data-harness-update-dismiss]"));
    expect(view.names()).toEqual(["codex"]);
  } finally {
    localStorage.setItem = originalSetItem;
  }
});
