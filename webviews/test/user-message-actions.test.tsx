// Sent prompts show age and normal hover actions, without receipt checks or state dots.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { describedText } from "./support/factsCard";

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "IS_REACT_ACT_ENVIRONMENT"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>");
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  host = window.document.getElementById("root")!;
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

const HOUR = 3_600_000;
// Each item of the row by its name: a control's label (Retry's wrapper by its button's), else its text.
const labels = () =>
  // A hidden element is a control's description (aria-describedby), not an item of the row.
  // The buttons sit in the row's end slot (RowSlots.tsx): its items, in order, after the age.
  [
    ...host.querySelectorAll(
      ".cv-user__actions > .cv-message-footer-row > :not([hidden], .cv-row-slots__actions), .cv-user__actions > .cv-message-footer-row > .cv-row-slots__actions > :not([hidden])",
    ),
  ].map(
    (node) =>
      node.getAttribute("aria-label") ??
      node.querySelector("button")?.getAttribute("aria-label") ??
      node.textContent?.trim(),
  );
/// What ui/Button draws on a button of its own look; a bare Button carries none of it (ui/Button.tsx `bare`).
const BUTTON_LOOK = ["data-variant", "data-size", "data-icon", "data-danger"];
/// The tooltip text an item of the row shows on hover (its `title`, which ui/titleTooltips.ts draws).
const tooltip = (selector: string) => host.querySelector(`.cv-user__actions ${selector}`)?.getAttribute("title");

async function draw(row: AcpmuxRow, actions: object, presentation: "transcript" | "messages" = "transcript") {
  const { createRoot } = await import("react-dom/client");
  const { UserBubble } = await import("../src/agent-session/acpmux/conversation/UserBubble");
  const { TurnActionsContext } = await import("../src/agent-session/acpmux/conversation/turnActions");
  const { PresentationContext } = await import("../src/agent-session/acpmux/conversation/presentationContextModel");
  act(() => root?.unmount());
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <PresentationContext.Provider value={presentation}>
        <TurnActionsContext.Provider value={actions}>
          <UserBubble row={row} text={row.text ?? ""} />
        </TurnActionsContext.Provider>
      </PresentationContext.Provider>,
    ),
  );
}

test("a read prompt shows age, Copy, Edit and Fork, without receipt checks or state dots", async () => {
  const forked: number[] = [];
  const sent: [string, string][] = [];
  const row: AcpmuxRow = {
    id: "user-4",
    version: 1,
    at: Date.now() - 3 * 24 * HOUR - 60_000,
    kind: "user",
    seq: 4,
    text: "Cover it",
  };
  await draw(row, {
    edit: { seqs: new Map([["user-4", 3]]), send: async () => true },
    fork: (seq: number) => forked.push(seq),
    forkAny: true,
    retry: (rowId: string, prompt: string) => sent.push([rowId, prompt]),
    // Fork goes through the prompt's own turn, the one its summary closes.
    promptTurns: new Map([["user-4", 5]]),
    route: { name: "Claude Code", harness: "claude" },
  });
  // Leo's row, then the direct prompt actions: Copy, Edit and Fork (Retry is the reply footer's).
  expect(labels()).toEqual(["3 days ago", "Copy", "Edit", "Fork from here"]);
  expect(host.querySelector(".cv-message-pin")).toBeNull();
  expect(host.querySelector(".cv-user__read")).toBeNull();
  expect(host.querySelector("time.cv-user__time")?.getAttribute("dateTime")).toBe(new Date(row.at).toISOString());
  // Each names itself on hover; the time gives its exact date and time.
  expect(host.querySelector(".cv-user__dot")).toBeNull();
  expect(tooltip("time")?.replace(/\s/g, " ")).toBe(
    new Date(row.at)
      .toLocaleString("en-US", {
        year: "numeric",
        month: "short",
        day: "numeric",
        hour: "numeric",
        minute: "2-digit",
      })
      .replace(/\s/g, " "),
  );
  expect(tooltip('button[aria-label="Copy"]')).toBe("Copy");
  expect(tooltip('button[aria-label="Fork from here"]')).toBe("Fork from here");
  const forkButton = host.querySelector<HTMLButtonElement>('button[aria-label="Fork from here"]')!;
  // A tooltip is one line (its name); what Fork does describes the button for screen readers.
  expect(forkButton.hasAttribute("data-tooltip-detail")).toBe(false);
  expect(describedText(forkButton)).toBe("Starts a new session from this point. This one stays as it is.");
  act(() => forkButton.click());
  expect(forked).toEqual([5]);
  expect(host.querySelector('button[aria-label="Retry"]')).toBeNull();
  expect(sent).toEqual([]);
});

// https://github.com/manaflow-ai/cmux/issues/74115: while a prompt's turn runs, Edit and Fork are not
// usable yet. Their places were invisible boxes at the row's end, so the age and Copy stopped two
// buttons short of the bubble's edge. They are drawn dimmed instead, say why, do nothing on a click,
// and become the working buttons in the same places when the turn ends.
test("a prompt of a running turn draws Edit and Fork dimmed in their places, none invisible", async () => {
  const forked: number[] = [];
  const row: AcpmuxRow = { id: "user-run", version: 1, at: Date.now(), kind: "user", seq: 6, text: "Ship it" };
  const actions = (ended: boolean) => ({
    edit: {
      seqs: new Map([["earlier", 1], ...(ended ? [["user-run", 5] as [string, number]] : [])]),
      send: async () => true,
    },
    fork: (seq: number) => forked.push(seq),
    forkAny: true,
    promptTurns: new Map([["earlier", 2], ...(ended ? [["user-run", 7] as [string, number]] : [])]),
  });
  await draw(row, actions(false));
  const why = "Available when this turn ends";
  expect(labels()).toEqual(["just now", "Copy", `Edit: ${why}`, `Fork from here: ${why}`]);
  expect(host.querySelector(".cv-iconbtn--reserved, .cv-user__actions [aria-hidden='true'].cv-iconbtn")).toBeNull();
  const edit = host.querySelector<HTMLButtonElement>(".cv-message-edit")!;
  const fork = host.querySelector<HTMLButtonElement>(".cv-fork-button")!;
  for (const button of [edit, fork]) {
    expect(button.getAttribute("aria-disabled")).toBe("true");
    expect(button.querySelector("svg")).not.toBeNull();
    act(() => button.click());
  }
  // Fork says why in its title (ui/titleTooltips.ts draws it); Edit in its ui/Tooltip (the next test hovers it).
  expect(fork.getAttribute("title")).toBe(why);
  expect(edit.hasAttribute("title")).toBe(false);
  // Edit keeps the row's icon-button look on ui/Button: its classes alone, enabled to the browser, said disabled.
  expect(edit.tagName).toBe("BUTTON");
  expect(edit.type).toBe("button");
  expect(edit.className).toBe("cv-iconbtn cv-iconbtn--compact cv-message-edit");
  for (const look of BUTTON_LOOK) expect(edit.hasAttribute(look), look).toBe(false);
  expect(edit.disabled).toBe(false);
  expect(edit.dataset.editState).toBe("unavailable");
  expect(forked).toEqual([]);
  expect(host.querySelector(".cv-user__edit")).toBeNull();
  // The turn ends: the same four places, now the working buttons.
  await draw(row, actions(true));
  expect(labels()).toEqual(["just now", "Copy", "Edit", "Fork from here"]);
});

test("a prompt of a running turn: hovering the dimmed Edit shows why in its tooltip", async () => {
  const row: AcpmuxRow = { id: "user-run", version: 1, at: Date.now(), kind: "user", seq: 6, text: "Ship it" };
  const view = host.ownerDocument.defaultView!;
  // ui/Tooltip positions and fades its popup with the page's styles and frame clock.
  const extra: Record<string, unknown> = {
    Element: view.Element,
    Node: view.Node,
    getComputedStyle: view.getComputedStyle.bind(view),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(Date.now()), 0),
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
  };
  const before = Object.keys(extra).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, extra);
  try {
    await draw(row, {
      edit: { seqs: new Map([["earlier", 1]]), send: async () => true },
      fork: () => undefined,
      forkAny: true,
      promptTurns: new Map([["earlier", 2]]),
    });
    const edit = host.querySelector<HTMLButtonElement>(".cv-message-edit")!;
    expect(host.ownerDocument.querySelector('[role="tooltip"]')).toBeNull();
    await act(async () => {
      for (const type of ["pointerover", "pointerenter", "pointermove"])
        edit.dispatchEvent(new view.PointerEvent(type, { bubbles: true, pointerType: "mouse" }));
      for (const type of ["mouseover", "mouseenter", "mousemove"])
        edit.dispatchEvent(new view.MouseEvent(type, { bubbles: true }));
      // timeout: a test's wait for the tooltip's open delay; past it the assertion below fails.
      const deadline = Date.now() + 5000;
      while (!host.ownerDocument.querySelector('[role="tooltip"]') && Date.now() < deadline)
        await new Promise((resolve) => setTimeout(resolve, 0));
    });
    const tip = host.ownerDocument.querySelector('[role="tooltip"]');
    expect(tip?.textContent).toBe("Available when this turn ends");
    // The one tooltip look: the glass label, as a title tooltip draws.
    expect(tip?.classList.contains("ui-tooltip")).toBe(true);
    expect(tip?.classList.contains("ui-glass")).toBe(true);
  } finally {
    act(() => root?.unmount());
    root = undefined;
    for (const [key, had, value] of before) {
      if (had) scope[key] = value;
      else delete scope[key];
    }
  }
});

test("Fork gives same-frame pending feedback and suppresses duplicate activation", async () => {
  let calls = 0;
  let resolve!: () => void;
  const pending = new Promise<void>((done) => {
    resolve = done;
  });
  const row: AcpmuxRow = {
    id: "user-fork-pending",
    version: 1,
    at: Date.now(),
    kind: "user",
    seq: 4,
    text: "Fork this",
  };
  await draw(row, {
    fork: () => {
      calls += 1;
      return pending;
    },
    forkAny: true,
    promptTurns: new Map([[row.id, 5]]),
  });
  const button = host.querySelector<HTMLButtonElement>('button[aria-label="Fork from here"]')!;
  act(() => button.click());
  act(() => button.click());
  expect(calls).toBe(1);
  expect(button.disabled).toBe(true);
  expect(button.getAttribute("aria-busy")).toBe("true");
  resolve();
  await act(async () => {
    await pending;
  });
  expect(button.disabled).toBe(false);
  expect(button.dataset.forkState).toBe("done");
  expect(button.getAttribute("aria-label")).toBe("Fork from here ✓");
});

test("Fork shows a terminal error state when the host refuses it", async () => {
  let reject!: (error: Error) => void;
  const refused = new Promise<void>((_, fail) => {
    reject = fail;
  });
  const row: AcpmuxRow = {
    id: "user-fork-failed",
    version: 1,
    at: Date.now(),
    kind: "user",
    seq: 4,
    text: "Fork this",
  };
  await draw(row, {
    fork: () => refused,
    forkAny: true,
    promptTurns: new Map([[row.id, 5]]),
  });
  const button = host.querySelector<HTMLButtonElement>('button[aria-label="Fork from here"]')!;
  act(() => button.click());
  reject(new Error("refused"));
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(button.disabled).toBe(false);
  expect(button.dataset.forkState).toBe("failed");
  expect(button.getAttribute("aria-label")).toBe("Couldn't fork this chat");
});

test("Fork treats the host's empty session result as a refusal", async () => {
  const previous = window.cmuxAcpmuxActions;
  window.cmuxAcpmuxActions = { "chat.fork": async () => undefined };
  try {
    const row: AcpmuxRow = {
      id: "user-fork-empty",
      version: 1,
      at: Date.now(),
      kind: "user",
      seq: 4,
      text: "Fork this",
    };
    await draw(row, {
      fork: () => "fallback",
      forkAny: true,
      promptTurns: new Map([[row.id, 5]]),
    });
    const button = host.querySelector<HTMLButtonElement>('button[aria-label="Fork from here"]')!;
    act(() => button.click());
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(button.dataset.forkState).toBe("failed");
    expect(button.getAttribute("aria-label")).toBe("Couldn't fork this chat");
  } finally {
    window.cmuxAcpmuxActions = previous;
  }
});

test("Fork shows success when the live host returns a new session id", async () => {
  const previous = window.cmuxAcpmuxActions;
  const calls: Record<string, unknown>[] = [];
  window.cmuxAcpmuxActions = {
    "chat.fork": async (params) => {
      calls.push(params);
      return "forked-session";
    },
  };
  try {
    const row: AcpmuxRow = {
      id: "user-fork-live-success",
      version: 1,
      at: Date.now(),
      kind: "user",
      seq: 4,
      text: "Fork this",
    };
    await draw(row, {
      fork: () => "fallback",
      forkAny: true,
      promptTurns: new Map([[row.id, 5]]),
    });
    const button = host.querySelector<HTMLButtonElement>('button[aria-label="Fork from here"]')!;
    act(() => button.click());
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(calls).toEqual([{ throughSeq: 5 }]);
    expect(button.dataset.forkState).toBe("done");
    expect(button.getAttribute("aria-label")).toBe("Fork from here ✓");
  } finally {
    window.cmuxAcpmuxActions = previous;
  }
});

// An answered prompt of an agent that forks only from its latest reply keeps Fork, dimmed, and says
// why, rather than the control vanishing from some messages only (Leo, 2026-11-11: "why are only
// some chats forkable").
test("a chat that cannot fork at an earlier prompt shows Fork there dimmed, saying why", async () => {
  await draw(
    { id: "user-2", version: 1, at: Date.now(), kind: "user", seq: 2, text: "First" },
    { fork: () => {}, forkSeq: 9, promptTurns: new Map([["user-2", 3]]), retry: () => {} },
  );
  expect(labels()).toEqual(["just now", "Copy", "Fork from here: This agent can fork only from its latest reply"]);
  const fork = host.querySelector<HTMLButtonElement>(".cv-fork-button")!;
  expect(fork.dataset.forkState).toBe("unavailable");
  expect(fork.getAttribute("aria-disabled")).toBe("true");
  expect(fork.title).toBe("This agent can fork only from its latest reply");
});

test("a prompt still being sent has no receipt, and one that cannot fork offers no Fork", async () => {
  await draw({ id: "user-9", version: 1, at: Date.now(), kind: "user", pending: true, text: "Next" }, {});
  expect(labels()).toEqual(["just now", "Copy"]);
});

test("the normal hover actions never add an unread receipt", async () => {
  await draw({ id: "user-9", version: 1, at: Date.now(), kind: "user", steer: "waiting", text: "Also this" }, {});
  expect(labels()).toEqual(["just now", "Copy"]);
  expect(host.querySelector(".cv-user__read")).toBeNull();
  // No "Steering" / "Steered" line under the bubble any more.
  expect(host.textContent).not.toContain("Steer");
});

test("a read steer shows only normal hover actions", async () => {
  await draw({ id: "user-9", version: 1, at: Date.now(), kind: "user", steer: "landed", text: "Also this" }, {});
  expect(labels()).toEqual(["just now", "Copy"]);
  // No receipt check or Steered state label.
  expect(host.querySelector(".cv-user__read")).toBeNull();
  expect(host.textContent).not.toContain("Steer");
});

// Leo, 2026-11-04: "Today Retry is on your prompt bubble, and appears on the reply only after a
// failure. Put it, with the model switch, in the last turn's footer." (TurnRows.tsx TurnFooter).
test("a sent prompt draws no Retry: the last turn's reply footer has it", async () => {
  await draw(
    { id: "user-4", version: 1, at: Date.now(), kind: "user", seq: 4, text: "Cover it" },
    { retry: () => undefined },
  );
  expect(host.querySelector('button[aria-label="Retry"]')).toBeNull();
  expect(host.querySelector(".cv-turn-retry-menu")).toBeNull();
});

// Both presentations keep resend in the message menu, without a prompt fallback.
test("in the Messages view a sent prompt has no inline Retry", async () => {
  const sent: [string, string][] = [];
  await draw(
    { id: "user-4", version: 1, at: Date.now(), kind: "user", seq: 4, text: "Cover it" },
    { retry: (rowId: string, prompt: string) => sent.push([rowId, prompt]) },
    "messages",
  );
  expect(host.querySelector('.cv-message-retry button[aria-label="Retry"]')).toBeNull();
  expect(sent).toEqual([]);
});

test("a recorded steer has no receipt checks in its normal hover actions", async () => {
  const delivery = { state: "read", promptId: "p-1", sessionId: "s-1", sentAt: Date.now() } as const;
  const steer: AcpmuxRow = { id: "user-7", version: 1, at: Date.now(), kind: "user", seq: 7, text: "Rebase first" };
  await draw({ ...steer, steer: "waiting", delivery }, {});
  expect(labels()).toEqual(["just now", "Copy"]);
  await draw({ ...steer, steer: "landed", delivery }, {});
  expect(labels()).toEqual(["just now", "Copy"]);
});

test("normal hover actions stay free of receipt checks across sending, delivered and read", async () => {
  const sent = { promptId: "p-2", sessionId: "s-1", sentAt: Date.now() };
  const prompt: AcpmuxRow = { id: "user-8", version: 1, at: Date.now(), kind: "user", seq: 8, text: "Ship it" };
  await draw({ ...prompt, delivery: { ...sent, state: "sending" } }, {});
  expect(labels()).toEqual(["just now", "Copy"]);
  await draw({ ...prompt, delivery: { ...sent, state: "delivered" } }, {});
  expect(labels()).toEqual(["just now", "Copy"]);
  await draw({ ...prompt, delivery: { ...sent, state: "read" } }, { route: { name: "Codex" } });
  expect(labels()).toEqual(["just now", "Copy"]);
});

test("the relative time words a message's age as Claude's hover row does, in the pane's language", async () => {
  const { relativeTime } = await import("../src/agent-session/acpmux/conversation/relativeTime");
  const now = Date.UTC(2026, 9, 21, 13, 16);
  const MINUTE = 60_000;
  const DAY = 24 * HOUR;
  expect(relativeTime(now, now, "en-US")).toBe("just now");
  expect(relativeTime(now - 59_000, now, "en-US")).toBe("just now");
  expect(relativeTime(now - MINUTE, now, "en-US")).toBe("1 minute ago");
  expect(relativeTime(now - 5 * MINUTE, now, "en-US")).toBe("5 minutes ago");
  // Each unit starts at its full length and rounds within it, as Claude's (Math.round of the
  // negative count rounds a half toward now).
  expect(relativeTime(now - 59 * MINUTE, now, "en-US")).toBe("59 minutes ago");
  expect(relativeTime(now - HOUR, now, "en-US")).toBe("1 hour ago");
  expect(relativeTime(now - 90 * MINUTE, now, "en-US")).toBe("1 hour ago");
  expect(relativeTime(now - 15 * HOUR, now, "en-US")).toBe("15 hours ago");
  expect(relativeTime(now - 23.6 * HOUR, now, "en-US")).toBe("24 hours ago");
  expect(relativeTime(now - DAY, now, "en-US")).toBe("yesterday");
  expect(relativeTime(now - 36 * HOUR, now, "en-US")).toBe("yesterday");
  expect(relativeTime(now - 3 * DAY, now, "en-US")).toBe("3 days ago");
  // Past a week it keeps counting; it never switches to a date.
  expect(relativeTime(now - 7 * DAY, now, "en-US")).toBe("last week");
  expect(relativeTime(now - 15 * DAY, now, "en-US")).toBe("2 weeks ago");
  expect(relativeTime(now - 30 * DAY, now, "en-US")).toBe("last month");
  expect(relativeTime(now - 100 * DAY, now, "en-US")).toBe("3 months ago");
  expect(relativeTime(now - 400 * DAY, now, "en-US")).toBe("last year");
  // Ahead of the minute clock: still just now, never "in 1 minute".
  expect(relativeTime(now + 30_000, now, "en-US")).toBe("just now");
  expect(relativeTime(now + 5 * MINUTE, now, "en-US")).toBe("just now");
  // Other languages: Intl's words, and their own word for now.
  expect(relativeTime(now - 3 * HOUR, now, "de")).toBe("vor 3 Stunden");
  expect(relativeTime(now - DAY, now, "de")).toBe("gestern");
  expect(relativeTime(now - 10_000, now, "de")).toBe("jetzt");
});

test("the hover tooltip writes the exact time as Claude's: Oct 20, 2026, 10:16 PM", async () => {
  const { exactTime: exact } = await import("../src/agent-session/acpmux/conversation/relativeTime");
  // ICU puts a narrow no-break space before AM/PM; it reads as a space.
  const exactTime = (at: number, locale?: string) => exact(at, locale).replace(/\s/g, " ");
  // Built in local time, so the fields read back the same in any time zone.
  const evening = new Date(2026, 9, 20, 22, 16).getTime();
  expect(exactTime(evening, "en-US")).toBe("Oct 20, 2026, 10:16 PM");
  expect(exactTime(new Date(2026, 0, 5, 9, 3).getTime(), "en-US")).toBe("Jan 5, 2026, 9:03 AM");
  // The same fields in the pane's language.
  expect(exactTime(evening, "de")).toBe("20. Okt. 2026, 22:16");
  // A tag Intl refuses falls back to the system's language, never a throw.
  expect(() => exactTime(evening, "not a language")).not.toThrow();
});

test("the time under a prompt names its exact time, shown above it", async () => {
  const at = new Date(2026, 9, 20, 22, 16).getTime();
  await draw({ id: "user-3", version: 1, at, kind: "user", seq: 3, text: "Ship it" }, {});
  const time = host.querySelector("time.cv-user__time")!;
  expect(time.getAttribute("title")?.replace(/\s/g, " ")).toBe("Oct 20, 2026, 10:16 PM");
  expect(time.getAttribute("data-tooltip-side")).toBe("top");
});

test("Option-click Fork offers destinations without starting a fork", async () => {
  const { installMessageMenuReporter } = await import("../src/agent-session/acpmux/conversation/messageMenu");
  const reports: unknown[] = [];
  const remove = installMessageMenuReporter(document, () => ({ postMessage: (report) => reports.push(report) }));
  const forked: number[] = [];
  try {
    const row: AcpmuxRow = { id: "option-fork", version: 1, at: Date.now(), kind: "user", seq: 4, text: "Fork this" };
    await draw(row, { fork: (seq: number) => forked.push(seq), forkAny: true, promptTurns: new Map([[row.id, 5]]) });
    const button = host.querySelector<HTMLButtonElement>('button[aria-label="Fork from here"]')!;
    act(() => {
      button.dispatchEvent(new window.MouseEvent("click", { bubbles: true, altKey: true }));
    });
    expect(reports).toEqual([expect.objectContaining({ forkDestinations: 5 })]);
    expect(forked).toEqual([]);
    expect(button.dataset.forkState).toBe("idle");
    act(() => button.click());
    expect(forked).toEqual([5]);
  } finally {
    remove();
  }
});
