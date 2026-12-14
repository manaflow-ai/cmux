// l10n-allow-file: test fixture asks, chat names and commands, not shipped UI.
// Needs you (Leo 2026-10-20): one list of every open ask from every agent chat and the Chief, so no
// agent has to restate "still waiting on you". These tests hold the list to what acpmux reports:
// each kind of ask reads as its kind with its one-click answers, a chat waiting with no readable ask
// is never missing, held agent pair messages offer Resume, an answer goes out the way the ask's card
// sends it (to the ask's own chat), links name an ask, the Needs your input pill visits this chat's
// ask first and cycles its started chats' (never an unrelated chat's), and the panel draws, answers
// and hides what was answered.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { renderToStaticMarkup } from "react-dom/server";
import { JSDOM } from "jsdom";
import type { AcpmuxPermission, AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { AgentQuestion } from "../src/agent-session/acpmux/question/model";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import type { NeedsYouItem, WatchedAsk } from "../src/agent-session/acpmux/needsYou/model";
import type { TranscriptNeedsYou } from "../src/agent-session/acpmux/needsYou/JumpPill";
import type { NeedsYouActions } from "../src/agent-session/acpmux/needsYou/NeedsYou";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { translate } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));
const { needsYouItems } = await importWithDom(() => import("../src/agent-session/acpmux/needsYou/model"));
const { needsYouLink, needsYouTarget, onOpenNeedsYou, openNeedsYou } = await importWithDom(
  () => import("../src/agent-session/acpmux/needsYou/links"),
);
const { NeedsYouPill } = await importWithDom(() => import("../src/agent-session/acpmux/needsYou/JumpPill"));
const { nextAsk, pillAsks } = await importWithDom(() => import("../src/agent-session/acpmux/needsYou/jumpPillModel"));
const { answerParams, useNeedsYou } = await importWithDom(
  () => import("../src/agent-session/acpmux/needsYou/useNeedsYou"),
);
const { NeedsYouPanel } = await importWithDom(() => import("../src/agent-session/acpmux/needsYou/NeedsYou"));
const { needsYouMode, sideQuestionPrompt } = await importWithDom(
  () => import("../src/agent-session/acpmux/needsYou/needsYouModel"),
);
const { askContext, CONTEXT_TURNS, turnsBefore } = await importWithDom(
  () => import("../src/agent-session/acpmux/needsYou/context"),
);
const { NativeError } = await importWithDom(() => import("../src/agent-session/acpmux/nativeError"));

const options: AcpmuxPermission["options"] = [
  { id: "allow", name: "Allow", kind: "allow_once", allow: true },
  { id: "always", name: "Always allow", kind: "allow_always", allow: true },
  { id: "deny", name: "Deny", kind: "reject_once", allow: false },
];
const permission = (fields: Partial<AcpmuxPermission>): AcpmuxPermission => ({
  permissionId: "p1",
  pending: true,
  options,
  ...fields,
});
const question = (fields: Partial<AgentQuestion> = {}): AgentQuestion => ({
  id: "q-perm",
  source: { harness: "claude", session: "s-q", permission: "q-perm", answerOption: "allow_once" },
  items: [
    {
      id: "q0",
      header: "Auth",
      prompt: "Which login should the app use?",
      options: [
        { id: "OAuth", label: "OAuth" },
        { id: "Passkeys", label: "Passkeys" },
      ],
      multiSelect: false,
      allowsOther: true,
    },
  ],
  state: { kind: "pending" },
  ...fields,
});
const session = (sessionId: string, fields: Partial<AcpmuxSessionEntry> = {}): AcpmuxSessionEntry => ({
  sessionId,
  name: sessionId,
  harness: "claude",
  ...fields,
});
const ask = (sessionId: string, p: AcpmuxPermission, at: number): WatchedAsk => ({ sessionId, permission: p, at });

test("an approval reads its title, offers allow once and deny once, and keys on the Feed's id", () => {
  const items = needsYouItems({
    sessions: [session("s1", { displayTitle: "Fix login" })],
    asks: [ask("s1", permission({ title: "Run npm test", command: "npm test", turnId: "t9" }), 10)],
  });
  expect(items).toHaveLength(1);
  const [item] = items as [NeedsYouItem];
  expect(item.id).toBe("acpmux:p1");
  expect(item.kind).toBe("approval");
  expect(item.ask).toBe("Run npm test");
  expect(item.detail).toBe("npm test");
  expect(item.command).toBe(true);
  expect(item.who.name).toBe("Fix login");
  expect(item.turnId).toBe("t9");
  // Always allow is the card's to give, where its scope is spelled out.
  expect(item.answers.map((answer) => answer.id)).toEqual(["allow", "deny"]);
});

test("a question is a decision with its choices; a Chief question is the Chief's; verify asks read as verify", () => {
  const items = needsYouItems({
    sessions: [session("s-q"), session("s-v"), session("s-c", { harness: "chief", name: "Chief" })],
    asks: [
      ask("s-q", permission({ permissionId: "q-perm", question: question() }), 3),
      ask("s-v", permission({ permissionId: "v-perm", title: "Verify the sidebar dot in dark mode" }), 2),
      ask("s-c", permission({ permissionId: "c-perm", title: "Merge #22410?" }), 1),
    ],
  });
  expect(items.map((item) => item.kind)).toEqual(["decision", "verify", "approval"]);
  expect(items[0]!.ask).toBe("Which login should the app use?");
  expect(items[0]!.answers.map((answer) => answer.label)).toEqual(["OAuth", "Passkeys"]);
  expect(items[2]!.who.chief).toBe(true);
  expect(items[0]!.who.chief).toBe(false);
});

test("a question with several items or many choices gets no one-click answers", () => {
  const big = question();
  big.items[0]!.options = ["a", "b", "c", "d", "e"].map((id) => ({ id, label: id }));
  const multi = question();
  multi.items[0]!.multiSelect = true;
  const items = needsYouItems({
    sessions: [session("s1")],
    asks: [
      ask("s1", permission({ permissionId: "big", question: big }), 2),
      ask("s1", permission({ permissionId: "multi", question: multi }), 1),
    ],
  });
  expect(items.map((item) => item.answers.length)).toEqual([0, 0]);
});

test("a chat waiting with no readable ask still shows, once; an archived chat never does", () => {
  const items = needsYouItems({
    sessions: [
      session("remote", { indicator: "input", peer: "build-box", updatedAt: 5, preview: "Pick a branch" }),
      session("counted", { pendingPermissions: 2 }),
      session("asked", { pendingPermissions: 1 }),
      session("gone", { indicator: "input", archived: true }),
      session("idle"),
    ],
    asks: [ask("asked", permission({}), 9), ask("gone", permission({ permissionId: "p-gone" }), 8)],
  });
  expect(items.map((item) => item.id)).toEqual(["acpmux:p1", "chat:remote", "chat:counted"]);
  expect(items[1]!.kind).toBe("input");
});

// Leo 2026-10-21: the list said "Waiting 5m" for a chat and showed the agent's last message, not the
// question it waited on. A chat whose ask is not read here shows what acpmux says it waits on: a
// question by its prompt, a permission as a permission, and never the chat's last message.
test("a waiting chat shows the question or permission it waits on, never its last message", () => {
  const items = needsYouItems({
    sessions: [
      session("question", {
        indicator: "input",
        pendingPermissions: 1,
        updatedAt: 9,
        preview: "I compared both branches.",
        waitingOn: { on: "question", prompt: "Which branch should the release start from?" },
      }),
      session("unworded", {
        indicator: "input",
        pendingPermissions: 1,
        updatedAt: 8,
        preview: "Here is the plan.",
        waitingOn: { on: "question" },
      }),
      session("permission", {
        indicator: "input",
        pendingPermissions: 1,
        updatedAt: 7,
        preview: "Running the suite now.",
        waitingOn: { on: "permission" },
      }),
      session("remote", { indicator: "input", peer: "build-box", updatedAt: 6, preview: "Drafted the notes." }),
    ],
    asks: [],
  });
  expect(items.map((item) => [item.id, item.kind, item.ask])).toEqual([
    ["chat:question", "decision", "Which branch should the release start from?"],
    ["chat:unworded", "decision", ""],
    ["chat:permission", "approval", ""],
    ["chat:remote", "input", ""],
  ]);
  const html = renderToStaticMarkup(
    <NeedsYouPanel
      items={items}
      actions={{ answer: async () => undefined, goTo: () => undefined, ask: async () => "" }}
    />,
  );
  expect(html).toContain("Which branch should the release start from?");
  // A question reads as a question, a permission as a permission.
  const labelsDom = new JSDOM(html);
  const askLabels = [...labelsDom.window.document.querySelectorAll(".acpmux-needs-you-ask")].map(
    (node) => node.textContent,
  );
  labelsDom.window.close();
  expect(askLabels.filter((label) => label === translate("needsYou.waiting"))).toHaveLength(2);
  expect(askLabels.filter((label) => label === translate("needsYou.waitingPermission"))).toHaveLength(1);
  expect(html).toContain(translate("needsYou.kind.decision"));
  expect(html).toContain(translate("needsYou.kind.approval"));
  for (const said of ["I compared both branches.", "Here is the plan.", "Running the suite now.", "Drafted the notes."])
    expect(html).not.toContain(said);
});

test("a chat with nothing pending is not listed as waiting", () => {
  // acpmux says the chat is idle: a stale dot claims no wait.
  const items = needsYouItems({
    sessions: [session("done", { status: "idle", indicator: "input", updatedAt: 5, preview: "All set." })],
    asks: [],
  });
  expect(items).toEqual([]);
});

// Review of #23875: acpmux marks a chat `waiting` for a secret request too (hub/secrets.rs), with no
// pending permission and no `waitingOn`. That chat stays listed, with the plain waiting line and
// never its last message.
test("a local chat waiting on a secret stays listed and shows no last message", () => {
  const items = needsYouItems({
    sessions: [
      session("secret", { status: "waiting", indicator: "input", updatedAt: 5, preview: "I need the deploy token." }),
    ],
    asks: [],
  });
  expect(items.map((item) => [item.id, item.kind, item.ask])).toEqual([["chat:secret", "input", ""]]);
  const html = renderToStaticMarkup(
    <NeedsYouPanel
      items={items}
      actions={{ answer: async () => undefined, goTo: () => undefined, ask: async () => "" }}
    />,
  );
  expect(html).toContain(translate("needsYou.waiting"));
  expect(html).not.toContain("I need the deploy token.");
});

// Leo 2026-10-21: a row read "Waiting 5m" over the chat's last reply while a question waited. A chat
// whose ask the page cannot read (another computer's) still names it in its summary (acpmux
// `waitingOn`, `waitingPrompt`): the row shows that question. A row never shows the last reply: a
// chat that names no question text reads as its kind's line (NeedsYou.tsx `askText`).
test("a waiting chat's row shows the question it waits on, not its last reply", () => {
  const items = needsYouItems({
    sessions: [
      session("question", {
        indicator: "input",
        updatedAt: 5,
        preview: "I moved the retry helper into fetch.ts.",
        waitingOn: { on: "question", prompt: "Which branch should the docs target?" },
      }),
      session("permission", {
        indicator: "input",
        updatedAt: 4,
        preview: "The tests pass; pushing next.",
        waitingOn: { on: "permission" },
      }),
      session("unnamed", {
        indicator: "input",
        updatedAt: 3,
        preview: "Which tag should the notes start from?",
        waitingOn: { on: "question" },
      }),
      session("plain", { indicator: "input", updatedAt: 2, preview: "Pick a branch" }),
    ],
    asks: [],
  });
  expect(items.map((item) => [item.id, item.kind, item.ask])).toEqual([
    ["chat:question", "decision", "Which branch should the docs target?"],
    ["chat:permission", "approval", ""],
    ["chat:unnamed", "decision", ""],
    ["chat:plain", "input", ""],
  ]);
  expect(items.every((item) => item.answers.length === 0)).toBe(true);
  const html = renderToStaticMarkup(
    <NeedsYouPanel
      items={items.slice(0, 1)}
      actions={{ answer: async () => undefined, goTo: () => undefined, ask: async () => "" }}
    />,
  );
  expect(html).toContain("Which branch should the docs target?");
  expect(html).not.toContain("I moved the retry helper");
  expect(html).toContain(translate("needsYou.kind.decision"));
});

test("the open chat's held agent pair messages are one item with Resume; a resumed pair is not", () => {
  const pair = (peer: string, resumed: boolean) =>
    ({
      kind: "agentPair",
      agentPair: {
        peer,
        peerName: `Agent ${peer}`,
        reason: "alternating",
        count: 10,
        held: [{ promptId: `${peer}-1`, text: "LGTM?" }],
        released: 0,
        dropped: 0,
        ...(resumed ? { resumed: true } : {}),
      },
    }) as unknown as AcpmuxRow;
  const items = needsYouItems({
    sessions: [session("s1")],
    asks: [],
    open: { sessionId: "s1", rows: [pair("a", false), pair("b", false), pair("b", true)] },
  });
  expect(items).toHaveLength(1);
  expect(items[0]).toMatchObject({ id: "held:s1:a", kind: "held", peer: "a", held: 1, ask: "Agent a" });
  expect(answerParams(items[0]!, items[0]!.answers[0]!)).toEqual({
    method: "chat.agentPair.resume",
    params: { peer: "a" },
  });
});

test("a chat with held messages and a waiting indicator is one item, not two", () => {
  const row = {
    kind: "agentPair",
    agentPair: {
      peer: "a",
      peerName: "Agent a",
      reason: "alternating",
      count: 10,
      held: [{ promptId: "a-1", text: "LGTM?" }],
      released: 0,
      dropped: 0,
    },
  } as unknown as AcpmuxRow;
  const items = needsYouItems({
    sessions: [session("s1", { indicator: "input" })],
    asks: [],
    open: { sessionId: "s1", rows: [row] },
  });
  expect(items.map((item) => item.id)).toEqual(["held:s1:a"]);
});

test("an answer the question cannot take is refused, not thrown", () => {
  const [decision] = needsYouItems({
    sessions: [session("s-q")],
    asks: [ask("s-q", permission({ permissionId: "q-perm", question: question() }), 1)],
  });
  expect(() => answerParams(decision!, { id: "nope", label: "nope", tone: "choice" })).toThrow();
});

test("a subagent's ask names the chat that started it", () => {
  const [item] = needsYouItems({
    sessions: [session("parent", { displayTitle: "Chief plan" }), session("child", { spawnedBy: "parent" })],
    asks: [ask("child", permission({}), 1)],
  });
  expect(item!.who.via).toBe("Chief plan");
});

test("an answer goes to the ask's own chat: a permission by option, a question in its harness's shape", () => {
  const [approval, decision] = [
    needsYouItems({ sessions: [session("s1")], asks: [ask("s1", permission({}), 1)] })[0]!,
    needsYouItems({
      sessions: [session("s-q")],
      asks: [ask("s-q", permission({ permissionId: "q-perm", question: question() }), 1)],
    })[0]!,
  ];
  expect(answerParams(approval, approval.answers[1]!)).toEqual({
    method: "chat.permission",
    params: { sessionId: "s1", permissionId: "p1", optionId: "deny" },
  });
  expect(answerParams(decision, decision.answers[1]!)).toEqual({
    method: "chat.permission",
    params: {
      sessionId: "s-q",
      permissionId: "q-perm",
      optionId: "allow_once",
      answers: { "Which login should the app use?": "Passkeys" },
    },
  });
  // A waiting chat with no ask read is answered at its source.
  const waiting = needsYouItems({
    sessions: [session("r", { indicator: "input", pendingPermissions: 1 })],
    asks: [],
  })[0]!;
  expect(answerParams(waiting, { id: "x", label: "x", tone: "choice" })).toBeUndefined();
});

test("a needs-you link names its ask in any build's scheme and nothing else", () => {
  expect(needsYouTarget("cmux://needs-you/0f4e-11")).toBe("acpmux:0f4e-11");
  expect(needsYouTarget("cmux-dev-tag://needs-you/abc")).toBe("acpmux:abc");
  expect(needsYouTarget("https://needs-you/abc")).toBeUndefined();
  expect(needsYouTarget("cmux://needs-you/a/b")).toBeUndefined();
  expect(needsYouTarget("cmux://needs-you/a%20b")).toBeUndefined();
  expect(needsYouLink("abc")).toBe("cmux://needs-you/abc");
  expect(needsYouLink("../x/y")).toBeUndefined();
  const opened: (string | undefined)[] = [];
  expect(openNeedsYou("acpmux:abc")).toBe(false);
  const off = onOpenNeedsYou((id) => opened.push(id));
  expect(openNeedsYou("acpmux:abc")).toBe(true);
  off();
  expect(opened).toEqual(["acpmux:abc"]);
});

test("the pill goes to this chat's ask first, then cycles the asks open elsewhere", () => {
  const item = (id: string, sessionId: string) =>
    ({ id, sessionId, kind: "approval", ask: id, who: { name: sessionId, chief: false }, answers: [] }) as NeedsYouItem;
  const items = [item("x1", "other"), item("h1", "here"), item("y1", "third")];
  // Behind: the press jumped to the latest message, where this chat's ask card waits.
  expect(nextAsk(items, "here", true, undefined)).toBeUndefined();
  // At the latest message already: on to the others, in turn, and around again.
  expect(nextAsk(items, "here", false, undefined)?.id).toBe("x1");
  expect(nextAsk(items, "here", false, "x1")?.id).toBe("y1");
  expect(nextAsk(items, "here", false, "y1")?.id).toBe("x1");
  // No ask here: even a press from behind moves on to the others.
  expect(nextAsk([item("x1", "other")], "here", true, undefined)?.id).toBe("x1");
  expect(nextAsk([item("h1", "here")], "here", false, undefined)).toBeUndefined();
});

test("the pill speaks for this chat and the chats it started, never an unrelated chat's ask", () => {
  // Leo 2026-10-22 ("it doesn't work rn"): his chat read "Needs your input" at its latest message
  // with nothing there waiting on him. The one ask open was a Codex audit on Huge Blue that no chat
  // on screen had started: a chat on another computer, which acpmux lists with its `peer`.
  const sessions = [
    session("here"),
    session("audit", { peer: "huge-blue", status: "waiting", indicator: "input", pendingPermissions: 1 }),
    session("tests", { startedBy: "here" }),
    session("deeper", { spawnedBy: "tests" }),
    session("theirs", { spawnedBy: "other" }),
    session("loop-a", { startedBy: "loop-b" }),
    session("loop-b", { startedBy: "loop-a" }),
  ];
  const items = needsYouItems({
    sessions,
    asks: [
      ask("tests", permission({ permissionId: "p-tests" }), 4),
      ask("deeper", permission({ permissionId: "p-deeper" }), 3),
      ask("theirs", permission({ permissionId: "p-theirs" }), 2),
      ask("loop-a", permission({ permissionId: "p-loop" }), 1),
    ],
  });
  // The header's list keeps every ask, the other computer's chat as one waiting item.
  expect(items.map((item) => item.sessionId).sort()).toEqual(["audit", "deeper", "loop-a", "tests", "theirs"]);
  expect(pillAsks(items, sessions, "here").map((item) => item.id)).toEqual(["acpmux:p-tests", "acpmux:p-deeper"]);
  // Leo's screenshot: only the other computer's audit is open, so this chat's button stays Jump to latest.
  const audit = items.filter((item) => item.sessionId === "audit");
  expect(pillAsks(audit, sessions, "here")).toEqual([]);
  // A New Tab page (no chat) has no pill.
  expect(pillAsks(items, sessions, undefined)).toEqual([]);
});

test("the pill's count and its press see only this chat's asks", async () => {
  const host = installDom();
  const calls: string[] = [];
  const callNative = (async (method: string, params?: Record<string, unknown>) => {
    calls.push(`${method}:${String(params?.sessionId ?? "")}`);
    return undefined;
  }) as <T>(method: string, params?: Record<string, unknown>) => Promise<T>;
  let pill: TranscriptNeedsYou | undefined;
  let listed = 0;
  const sessions = [
    session("here"),
    session("audit", { peer: "huge-blue", status: "waiting", indicator: "input", pendingPermissions: 1 }),
    session("other", { pendingPermissions: 1 }),
  ];
  function Probe({ started }: { started: boolean }) {
    const needsYou = useNeedsYou({
      snapshot: {
        sessionId: "here",
        rows: [],
        sessions: started ? [...sessions, session("tests", { startedBy: "here" })] : sessions,
        asks: [
          ask("other", permission({ permissionId: "p-other" }), 1),
          ...(started ? [ask("tests", permission({ permissionId: "p-tests" }), 2)] : []),
        ],
      },
      callNative,
      sideSession: async () => undefined,
    });
    pill = needsYou.pill;
    listed = needsYou.items.length;
    return null;
  }
  root = createRoot(host);
  await act(async () => root!.render(<Probe started={false} />));
  // Two asks in the header's list, none of them this chat's: Jump to latest stays the plain button.
  expect(listed).toBe(2);
  expect(pill).toBeUndefined();
  await act(async () => root!.render(<Probe started />));
  expect(listed).toBe(3);
  expect(pill?.count).toBe(1);
  expect(pill?.elsewhere).toBe(1);
  // A press at the latest message goes to the started chat's ask, and only ever there.
  pill!.next(false);
  pill!.next(false);
  await Promise.resolve();
  expect(calls).toEqual(["chat.asks.open:tests", "chat.asks.open:tests"]);
});

test("the pill reads Needs your input, and how many when several are open", () => {
  const one = renderToStaticMarkup(<NeedsYouPill count={1} shown lift={0} onJump={() => undefined} />);
  expect(one).toContain(translate("needsYou.pill"));
  expect(one).toContain("acpmux-needs-you-mark");
  expect(one).not.toContain("acpmux-needs-you-dot");
  expect(one).toContain("acpmux-jump-latest");
  const three = renderToStaticMarkup(<NeedsYouPill count={3} shown lift={0} onJump={() => undefined} />);
  expect(three).toContain(translate("needsYou.pillCount", { n: 3 }));
});

test("the Debug Settings attributes pick the list's mode", () => {
  const root = (value?: string) => ({ dataset: value ? { needsYou: value } : {} }) as { dataset: DOMStringMap };
  expect(needsYouMode(root())).toBe("pinned");
  expect(needsYouMode(root("compact"))).toBe("compact");
  expect(needsYouMode(root("off"))).toBe("off");
  expect(needsYouMode(root("bogus"))).toBe("pinned");
});

test("the side question carries the ask and its choices", () => {
  const [item] = needsYouItems({
    sessions: [session("s-q")],
    asks: [ask("s-q", permission({ permissionId: "q-perm", question: question() }), 1)],
  });
  const prompt = sideQuestionPrompt(item!, "Which is safer?");
  expect(prompt).toContain("Which login should the app use?");
  expect(prompt).toContain("Choices: OAuth / Passkeys");
  expect(prompt).toContain("My question: Which is safer?");
});

// ---------- The panel ----------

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
  dom.window.HTMLElement.prototype.scrollIntoView = () => undefined;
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

const click = (element: Element) => element.dispatchEvent(new dom!.window.MouseEvent("click", { bubbles: true }));
/// A button's name as read aloud: its text without what it hides from assistive tech (a keycap).
const readName = (element: Element) => {
  const copy = element.cloneNode(true) as Element;
  for (const hidden of copy.querySelectorAll('[aria-hidden="true"]')) hidden.remove();
  return copy.textContent;
};
const buttonNamed = (host: HTMLElement, name: string) =>
  [...host.querySelectorAll("button")].find((button) => readName(button) === name);

test("the panel lists each ask with who asked, answers it, and hides it once sent", async () => {
  const host = installDom();
  const items = needsYouItems({
    sessions: [session("s1", { displayTitle: "Fix login" }), session("c", { harness: "chief", name: "Chief" })],
    asks: [
      ask("s1", permission({ title: "Run npm test" }), Date.now()),
      ask("c", permission({ permissionId: "p2", title: "Merge?" }), 1),
    ],
  });
  const answered: string[] = [];
  const went: string[] = [];
  const actions: NeedsYouActions = {
    answer: async (item, choice) => void answered.push(`${item.id}:${choice.id}`),
    goTo: (item) => void went.push(item.id),
    ask: async () => "",
  };
  root = createRoot(host);
  await act(async () => root!.render(<NeedsYouPanel items={items} actions={actions} />));
  expect(host.querySelectorAll(".acpmux-needs-you-item")).toHaveLength(2);
  expect(host.textContent).toContain("Fix login");
  expect(host.textContent).toContain(translate("needsYou.chief"));
  expect(host.querySelector(".acpmux-needs-you-total")!.textContent).toBe("2");
  await act(async () => click(host.querySelector(".acpmux-needs-you-go")!));
  expect(went).toEqual(["acpmux:p1"]);
  await act(async () => click(buttonNamed(host, "Allow")!));
  expect(answered).toEqual(["acpmux:p1:allow"]);
  expect(host.querySelectorAll(".acpmux-needs-you-item")).toHaveLength(1);
});

test("a refused answer stays in the list and says so; the empty list says nothing waits", async () => {
  const host = installDom();
  const items = needsYouItems({ sessions: [session("s1")], asks: [ask("s1", permission({ title: "Run it" }), 1)] });
  const actions: NeedsYouActions = {
    answer: async () => Promise.reject(new Error("gone")),
    goTo: () => undefined,
    ask: async () => "",
  };
  root = createRoot(host);
  await act(async () => root!.render(<NeedsYouPanel items={items} actions={actions} />));
  await act(async () => click(buttonNamed(host, "Deny")!));
  expect(host.querySelectorAll(".acpmux-needs-you-item")).toHaveLength(1);
  expect(host.textContent).toContain(translate("needsYou.answerFailed"));
  await act(async () => root!.render(<NeedsYouPanel items={[]} actions={actions} />));
  expect(host.textContent).toContain(translate("needsYou.empty"));
});

test("Ask about this opens a side session seeded with the ask, then closes; a refusal says so", async () => {
  const host = installDom();
  const items = needsYouItems({ sessions: [session("s1")], asks: [ask("s1", permission({ title: "Run it" }), 1)] });
  const asked: string[] = [];
  let refuse = true;
  const actions: NeedsYouActions = {
    answer: async () => undefined,
    goTo: () => undefined,
    ask: async (item, question) => {
      asked.push(`${item.sessionId}:${question.includes("Run it")}`);
      if (refuse) throw new Error("no read-only mode");
    },
  };
  root = createRoot(host);
  await act(async () => root!.render(<NeedsYouPanel items={items} actions={actions} />));
  const open = () => click(host.querySelector(".acpmux-needs-you-ask-about")!);
  const submit = () =>
    host
      .querySelector(".acpmux-needs-you-side-form")!
      .dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  await act(async () => open());
  expect((host.querySelector(".acpmux-needs-you-side-field") as HTMLInputElement).value).toBe(
    translate("needsYou.askSeed"),
  );
  await act(async () => submit());
  expect(asked).toEqual(["s1:true"]);
  expect(host.textContent).toContain(translate("needsYou.askFailedReason", { reason: "no read-only mode" }));
  refuse = false;
  await act(async () => submit());
  expect(asked).toHaveLength(2);
  expect(host.querySelector(".acpmux-needs-you-side")).toBeNull();
});

test("compact mode lists asks without answers", () => {
  const items = needsYouItems({ sessions: [session("s1")], asks: [ask("s1", permission({ title: "Run it" }), 1)] });
  const html = renderToStaticMarkup(
    <NeedsYouPanel
      items={items}
      mode="compact"
      actions={{ answer: async () => undefined, goTo: () => undefined, ask: async () => "" }}
    />,
  );
  expect(html).toContain("Run it");
  expect(html).not.toContain("acpmux-needs-you-answer");
});

test("another chat's ask opens that chat on the right; the chat on screen is never replaced", async () => {
  // Leo 2026-10-21: a Needs you jump switched the coordinator's pane to another chat in place
  // (`chat.select`), so the coordinator's chat was gone from its own tab. A jump, an answer or a
  // side question for another chat asks the app to show that chat's tab or open it on the right,
  // in this chat's side pane (`chat.asks.open`, AgentPaneAskOpen); only this chat's asks are
  // answered here.
  const host = installDom();
  const calls: string[] = [];
  let unsupportedAnswer = false;
  const callNative = (async (method: string, params?: Record<string, unknown>) => {
    calls.push(`${method}:${String(params?.sessionId ?? "")}`);
    if (method === "chat.asks.answer" && unsupportedAnswer) throw new NativeError({ code: "unsupported" });
    return undefined;
  }) as <T>(method: string, params?: Record<string, unknown>) => Promise<T>;
  let actions: NeedsYouActions | undefined;
  let items: NeedsYouItem[] = [];
  function Probe() {
    const needsYou = useNeedsYou({
      snapshot: {
        sessionId: "here",
        rows: [],
        sessions: [session("here"), session("other")],
        asks: [
          ask("here", permission({ permissionId: "p-here" }), 2),
          ask("other", permission({ permissionId: "p-other", turnId: "target-turn" }), 1),
        ],
      },
      callNative,
      sideSession: async (sessionId, question) => void calls.push(`btw:${sessionId}:${question}`),
    });
    actions = needsYou.actions;
    items = needsYou.items;
    return null;
  }
  root = createRoot(host);
  await act(async () => root!.render(<Probe />));
  const here = items.find((item) => item.sessionId === "here")!;
  const other = items.find((item) => item.sessionId === "other")!;
  await actions!.answer(here, here.answers[0]!);
  expect(calls).toEqual(["chat.permission:here"]);
  calls.length = 0;
  // The relay answers only the chat this pane shows, so another chat's tool permission is answered
  // by the host in place, on this click, as the home's inbox answers it (`chat.asks.answer`).
  await actions!.answer(other, other.answers[0]!);
  expect(calls).toEqual(["chat.asks.answer:other"]);
  calls.length = 0;
  // A host that can't answer it here opens the ask's chat on the right, and the row stays (a
  // rejection) for the person to answer there.
  unsupportedAnswer = true;
  await expect(actions!.answer(other, other.answers[0]!)).rejects.toThrow();
  expect(calls).toEqual(["chat.asks.answer:other", "chat.asks.open:other"]);
  calls.length = 0;
  actions!.goTo(other);
  await Promise.resolve();
  expect(calls).toEqual(["chat.asks.open:other"]);
  // Ask about this starts a side session (`_acpmux/btw`), which the relay also scopes to a chat the
  // pane shows: this chat's goes out at once; another chat's opens that chat's tab instead.
  calls.length = 0;
  await actions!.ask(here, "Why?");
  expect(calls).toEqual(["btw:here:Why?"]);
  calls.length = 0;
  await expect(actions!.ask(other, "Why?")).rejects.toThrow();
  expect(calls).toEqual(["chat.asks.open:other"]);
  // A host that opens no tab (another machine's chat) leaves the chat on screen as it is.
  const refusing = (async (method: string, params?: Record<string, unknown>) => {
    calls.push(`${method}:${String(params?.sessionId ?? "")}`);
    throw new Error("unsupported");
  }) as <T>(method: string, params?: Record<string, unknown>) => Promise<T>;
  let refused: NeedsYouActions | undefined;
  function Refused() {
    refused = useNeedsYou({
      snapshot: { sessionId: "here", rows: [], sessions: [session("here"), session("other")], asks: [] },
      callNative: refusing,
      sideSession: async () => undefined,
    }).actions;
    return null;
  }
  await act(async () => root!.render(<Refused />));
  const sourceRow = document.createElement("div");
  sourceRow.dataset.turnId = "target-turn";
  let sourceReveals = 0;
  sourceRow.scrollIntoView = () => {
    sourceReveals += 1;
  };
  host.append(sourceRow);
  calls.length = 0;
  refused!.goTo(other);
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(calls).toEqual(["chat.asks.open:other"]);
  expect(calls.some((call) => call.startsWith("chat.select"))).toBe(false);
  expect(sourceReveals).toBe(0);
});

test("another chat's Go to source lands on its asking turn, and Ask about this starts the side chat there", async () => {
  // Leo 2026-10-20: "being able to link to the actual context potentially of like where the
  // original ask was would be useful ... or like have an option to maybe even make a side chat to
  // just ask like, okay, but what is going on here?" The relay scopes `_acpmux/btw` to the chat a
  // pane shows, so this pane never asks about another chat itself: `chat.asks.open` names the
  // asking turn and the question, and the pane that shows that chat reveals the turn and asks.
  const host = installDom();
  const calls: Array<{ method: string; params?: Record<string, unknown> }> = [];
  let hostAsks = true;
  const callNative = (async (method: string, params?: Record<string, unknown>) => {
    calls.push({ method, ...(params ? { params } : {}) });
    return method === "chat.asks.open" && hostAsks ? { asked: true } : undefined;
  }) as <T>(method: string, params?: Record<string, unknown>) => Promise<T>;
  let actions: NeedsYouActions | undefined;
  let items: NeedsYouItem[] = [];
  function Probe() {
    const needsYou = useNeedsYou({
      snapshot: {
        sessionId: "here",
        rows: [],
        sessions: [session("here"), session("other")],
        asks: [ask("other", permission({ permissionId: "p-other", turnId: "target-turn" }), 1)],
      },
      callNative,
      sideSession: async () => void calls.push({ method: "btw-here" }),
    });
    actions = needsYou.actions;
    items = needsYou.items;
    return null;
  }
  root = createRoot(host);
  await act(async () => root!.render(<Probe />));
  const other = items.find((item) => item.sessionId === "other")!;
  actions!.goTo(other);
  await Promise.resolve();
  expect(calls).toEqual([{ method: "chat.asks.open", params: { sessionId: "other", turnId: "target-turn" } }]);
  calls.length = 0;
  // The host handed the question to the pane that shows that chat: the row's ask is done.
  await actions!.ask(other, "What is going on here?");
  expect(calls).toEqual([
    {
      method: "chat.asks.open",
      params: { sessionId: "other", turnId: "target-turn", ask: "What is going on here?" },
    },
  ]);
  // An older host opens the chat and asks nothing: the row says so, as before.
  calls.length = 0;
  hostAsks = false;
  await expect(actions!.ask(other, "Why?")).rejects.toThrow();
  expect(calls.map((call) => call.method)).toEqual(["chat.asks.open"]);
});

test("the opt-in pill excludes peer and unknown target sessions", async () => {
  const host = installDom();
  let pillCount: number | undefined;
  function Probe() {
    const needsYou = useNeedsYou({
      snapshot: {
        sessionId: "here",
        rows: [],
        sessions: [session("here"), session("peer", { peer: "build-box" })],
        asks: [
          ask("here", permission({ permissionId: "p-here" }), 2),
          ask("peer", permission({ permissionId: "p-peer" }), 1),
          ask("unknown", permission({ permissionId: "p-unknown" }), 0),
        ],
      },
      callNative: (async () => undefined) as <T>(method: string, params?: Record<string, unknown>) => Promise<T>,
      sideSession: async () => undefined,
    });
    pillCount = needsYou.pill?.count;
    return null;
  }
  root = createRoot(host);
  await act(async () => root!.render(<Probe />));
  expect(pillCount).toBe(1);
});

// Leo 2026-10-21: "NOT JUST NEW TAB... OR NEW PANE... THERE'S MULTIPLE STATES WHERE YOU CAN MAYBE
// EXPAND, ANSWER INLINE AND MAYBE EXPAND FURTHER FOR THE CONTEXT AND MAYBE JUMP TO THAT
// WORKSPACE... OR OPEN NEW WORKSPACE... OR OPEN ON RIGHT".

const turn = (id: string, kind: string, text: string, turnId?: string): AcpmuxRow => ({
  id,
  version: 1,
  at: 0,
  kind,
  text,
  ...(turnId ? { turnId } : {}),
});

test("the context is this chat's last turns up to the ask's turn; another chat's is its latest message only", () => {
  const rows = [
    turn("u1", "user", "Old ask", "t1"),
    turn("a1", "assistant", "Old reply", "t1"),
    turn("u2", "user", "Make retries back off", "t2"),
    turn("tool", "activity", "Edit src/fetch.ts", "t2"),
    turn("a2", "assistant", "Done. Run the checks?", "t2"),
    turn("u3", "user", "Later prompt", "t3"),
    turn("a3", "assistant", "Later reply", "t3"),
  ];
  // The ask's turn ends the context: what came after it is not why it asks.
  expect(turnsBefore(rows, "t2").map((each) => each.text)).toEqual([
    "Old ask",
    "Old reply",
    "Make retries back off",
    "Done. Run the checks?",
  ]);
  expect(turnsBefore(rows).map((each) => each.id)).toEqual(["u2", "a2", "u3", "a3"]);
  expect(turnsBefore(rows)).toHaveLength(CONTEXT_TURNS);
  expect(turnsBefore(rows, "t2").map((each) => each.who)).toEqual(["person", "agent", "person", "agent"]);
  const [item] = needsYouItems({
    sessions: [session("other", { lastMessage: "I drafted the notes." })],
    asks: [ask("other", permission({ title: "Publish?" }), 1)],
  });
  expect(
    askContext(item!, { sessionId: "here", rows }, [session("other", { lastMessage: "I drafted the notes." })]),
  ).toEqual({
    turns: [{ id: "latest:other", who: "agent", text: "I drafted the notes." }],
    partial: true,
  });
  expect(askContext(item!, { sessionId: "here", rows }, [session("other")])).toEqual({ turns: [], partial: true });
});

test("a row expands to the whole ask, shows its context, and opens another chat where the person picks", async () => {
  const host = installDom();
  const long = "Run the full release checks, then publish the notes and tag the build for the nightly feed";
  const items = needsYouItems({
    sessions: [session("other", { displayTitle: "Release notes" })],
    asks: [ask("other", permission({ title: long, command: "bun run release --tag nightly" }), 1)],
  });
  const opened: string[] = [];
  const actions: NeedsYouActions = {
    answer: async () => undefined,
    goTo: () => undefined,
    ask: async () => "",
    context: () => ({ turns: [{ id: "a", who: "agent", text: "Notes drafted from the merged PRs." }], partial: true }),
    open: (item, place) => void opened.push(`${item.sessionId}:${place}`),
    opensElsewhere: () => true,
  };
  root = createRoot(host);
  await act(async () => root!.render(<NeedsYouPanel items={items} actions={actions} />));
  const row = host.querySelector(".acpmux-needs-you-item")!;
  expect(row.getAttribute("data-stage")).toBeNull();
  expect(host.querySelector(".acpmux-needs-you-more")).toBeNull();
  // The ask's own text expands the row, as the chevron does.
  await act(async () => click(host.querySelector(".acpmux-needs-you-ask-toggle")!));
  expect(row.getAttribute("data-stage")).toBe("expanded");
  expect(host.querySelector(".acpmux-needs-you-expand")!.getAttribute("aria-expanded")).toBe("true");
  expect(host.textContent).toContain(long);
  // Open on right (the default), Jump to workspace, Open in new workspace.
  for (const label of ["needsYou.openRight", "needsYou.jumpToWorkspace", "needsYou.openNewWorkspace"] as const)
    await act(async () => click(buttonNamed(host, translate(label))!));
  expect(opened).toEqual(["other:right", "other:workspace", "other:newWorkspace"]);
  await act(async () => click(buttonNamed(host, translate("needsYou.context"))!));
  expect(row.getAttribute("data-stage")).toBe("context");
  expect(host.querySelector(".acpmux-needs-you-context")!.textContent).toContain("Notes drafted from the merged PRs.");
  expect(host.textContent).toContain(translate("needsYou.contextPartial"));
  await act(async () => click(host.querySelector(".acpmux-needs-you-expand")!));
  expect(row.getAttribute("data-stage")).toBeNull();
  expect(host.querySelector(".acpmux-needs-you-context")).toBeNull();
});

test("this chat's expanded ask offers no other place to open it", async () => {
  const host = installDom();
  const items = needsYouItems({ sessions: [session("here")], asks: [ask("here", permission({ title: "Run it" }), 1)] });
  const actions: NeedsYouActions = {
    answer: async () => undefined,
    goTo: () => undefined,
    ask: async () => "",
    context: () => ({ turns: [], partial: false }),
    open: () => undefined,
    opensElsewhere: () => false,
  };
  root = createRoot(host);
  await act(async () => root!.render(<NeedsYouPanel items={items} actions={actions} />));
  await act(async () => click(host.querySelector(".acpmux-needs-you-expand")!));
  expect(buttonNamed(host, translate("needsYou.openRight"))).toBeUndefined();
  await act(async () => click(buttonNamed(host, translate("needsYou.context"))!));
  expect(host.textContent).toContain(translate("needsYou.contextEmpty"));
});

test("an expanded question shows every option and takes a typed answer, sent in its harness's shape", async () => {
  const host = installDom();
  const many: AgentQuestion = question({
    items: [
      {
        id: "q0",
        prompt: "Which login should the app use?",
        options: ["OAuth", "Passkeys", "SAML", "Magic link", "Password"].map((label) => ({ id: label, label })),
        multiSelect: false,
        allowsOther: true,
      },
    ],
  });
  const items = needsYouItems({
    sessions: [session("s-q")],
    asks: [ask("s-q", permission({ permissionId: "q-perm", question: many }), 1)],
  });
  // Five choices: no one-click answers on the card, so the expanded form is how it is answered here.
  expect(items[0]!.answers).toEqual([]);
  const sent: unknown[] = [];
  let refuse = true;
  const actions: NeedsYouActions = {
    answer: async () => undefined,
    goTo: () => undefined,
    ask: async () => "",
    reply: async (_item, reply) => {
      sent.push(reply.answers);
      if (refuse) throw new Error("refused");
    },
  };
  root = createRoot(host);
  await act(async () => root!.render(<NeedsYouPanel items={items} actions={actions} />));
  await act(async () => click(host.querySelector(".acpmux-needs-you-expand")!));
  expect(host.querySelectorAll(".acpmux-needs-you-form-option")).toHaveLength(5);
  const submit = host.querySelector<HTMLButtonElement>(".acpmux-needs-you-form button[type=submit]")!;
  expect(submit.disabled).toBe(true);
  // Typing the answer (Other) readies Submit; the reply carries the typed text, keyed as Claude keys it.
  const field = host.querySelector<HTMLInputElement>(".acpmux-needs-you-form-other")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(field, "GitHub sign-in");
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  expect(submit.disabled).toBe(false);
  const send = () =>
    host
      .querySelector(".acpmux-needs-you-form")!
      .dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  await act(async () => send());
  expect(sent).toEqual([{ "Which login should the app use?": "GitHub sign-in" }]);
  // A refusal keeps the row and says so; the next Submit goes out and the row hides.
  expect(host.textContent).toContain(translate("needsYou.answerFailed"));
  refuse = false;
  await act(async () => click(host.querySelectorAll<HTMLInputElement>(".acpmux-needs-you-form-option input")[1]!));
  await act(async () => send());
  expect(sent[1]).toEqual({ "Which login should the app use?": "Passkeys" });
  expect(host.querySelectorAll(".acpmux-needs-you-item")).toHaveLength(0);
});

// Leo, 2026-11-10: "this is unusable to respond to i necessarily have to open... this is bad ui".
test("an expanded answer for another chat's question goes to the host, else opens that chat; this chat's goes out as its card's", async () => {
  const host = installDom();
  const calls: string[] = [];
  let unsupportedAnswer = false;
  const callNative = (async (method: string, params?: Record<string, unknown>) => {
    calls.push(`${method}:${String(params?.sessionId ?? "")}:${String(params?.where ?? "")}`);
    if (method === "chat.asks.answer" && unsupportedAnswer) throw new NativeError({ code: "unsupported" });
    return undefined;
  }) as <T>(method: string, params?: Record<string, unknown>) => Promise<T>;
  let actions: NeedsYouActions | undefined;
  function Probe() {
    actions = useNeedsYou({
      snapshot: {
        sessionId: "here",
        rows: [turn("u", "user", "Pick a login", "t"), turn("a", "assistant", "Which one?", "t")],
        sessions: [
          session("here"),
          session("other", { preview: "Settings page ported." }),
          session("peer", { peer: "box" }),
        ],
        asks: [],
      },
      callNative,
      sideSession: async () => undefined,
    }).actions;
    return null;
  }
  root = createRoot(host);
  await act(async () => root!.render(<Probe />));
  const hereQ = question({
    source: { harness: "claude", session: "here", permission: "q-here", answerOption: "allow_once" },
  });
  const [here] = needsYouItems({
    sessions: [session("here")],
    asks: [ask("here", permission({ permissionId: "q-here", question: hereQ }), 1)],
  });
  const [other] = needsYouItems({
    sessions: [session("other")],
    asks: [ask("other", permission({ permissionId: "q-other", question: question() }), 1)],
  });
  const reply = { session: "here", permissionId: "q-here", optionId: "allow_once", answers: { x: "OAuth" } };
  await actions!.reply!(here!, reply);
  expect(calls).toEqual(["chat.permission:here:"]);
  calls.length = 0;
  // Another chat's on this Mac: the host answers it in place, with the card's reply.
  await actions!.reply!(other!, { ...reply, session: "other" });
  expect(calls).toEqual(["chat.asks.answer:other:"]);
  // A host that can't opens that chat on the right, and the row stays.
  calls.length = 0;
  unsupportedAnswer = true;
  await expect(actions!.reply!(other!, { ...reply, session: "other" })).rejects.toThrow();
  expect(calls).toEqual(["chat.asks.answer:other:", "chat.asks.open:other:"]);
  // The places: the right is sent with no `where`, so an older host reads it the same.
  calls.length = 0;
  actions!.open!(other!, "right");
  actions!.open!(other!, "workspace");
  actions!.open!(other!, "newWorkspace");
  await Promise.resolve();
  expect(calls).toEqual([
    "chat.asks.open:other:",
    "chat.asks.open:other:workspace",
    "chat.asks.open:other:newWorkspace",
  ]);
  expect(actions!.opensElsewhere!(other!)).toBe(true);
  expect(actions!.opensElsewhere!(here!)).toBe(false);
  expect(actions!.opensElsewhere!({ ...other!, sessionId: "peer" })).toBe(false);
  // Context: this chat's turns; another chat's latest message.
  expect(actions!.context!(here!).turns.map((each) => each.text)).toEqual(["Pick a login", "Which one?"]);
  expect(actions!.context!(other!)).toEqual({
    turns: [{ id: "latest:other", who: "agent", text: "Settings page ported." }],
    partial: true,
  });
});
