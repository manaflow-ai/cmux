// l10n-allow-file: test fixtures.
// Child helper/subagent ids (8-char prefixes, full UUIDs, inline code, and `conversation://<id>`)
// link to the chat's own helpers instead of turning into GitHub commit links.
import { afterEach, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxSessionEntry } from "../sessionList";
import type { Subagent } from "../subagents/subagent";
import { SubsessionContext, SubsessionStore } from "../subagents/subsessions";
import { AgentNamesContext, AgentOpenContext, agentViews } from "./agentNames";
import { GuestActionsBoundary } from "./GuestActionsBoundary";
import {
  buildHelperLinks,
  descendantSessions,
  findSessionByConversationId,
  helperDisplayTitle,
  HelperLinksContext,
  isHelperIdText,
} from "./helperLinks";
import { Markdown } from "./Markdown";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

async function render(node: ReactNode): Promise<HTMLElement> {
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
  const container = dom.window.document.getElementById("root")!;
  await act(async () => {
    root = createRoot(container);
    root.render(node);
  });
  return container;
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

const makeAgent = (fields: Partial<Subagent> & { id: string; name: string }): Subagent => ({
  parent: null,
  state: "running",
  startedAt: 1000,
  ...fields,
});

const makeSession = (fields: Partial<AcpmuxSessionEntry> & { sessionId: string }): AcpmuxSessionEntry =>
  ({
    displayTitle: fields.title ?? fields.name ?? fields.sessionId,
    pendingPermissions: 0,
    ...fields,
  }) as AcpmuxSessionEntry;

test("8-char helper conversationId prefixes link to child subagents instead of GitHub commits", async () => {
  const openedSubagents: string[] = [];
  const agents: Subagent[] = [
    makeAgent({
      id: "call_1",
      agentId: "af37618c-1111-4222-8333-444444444444",
      name: "Codebase Researcher",
      task: "Inspect markdown auto-linker",
      harness: "antigravity",
    }),
    makeAgent({
      id: "call_2",
      agentId: "2b09c4c9-2222-4333-8444-555555555555",
      name: "Test Runner",
      harness: "antigravity",
    }),
    makeAgent({
      id: "call_3",
      agentId: "201cce8a-3333-4444-8555-666666666666",
      name: "PR Reviewer",
      harness: "antigravity",
    }),
    makeAgent({
      id: "call_4",
      agentId: "f8219bfa-4444-4555-8666-777777777777",
      name: "Docs Auditor",
      harness: "antigravity",
    }),
  ];
  const helpers = buildHelperLinks({
    agents,
    childSessions: [],
    openSubagent: (id) => openedSubagents.push(id),
  });

  const container = await render(
    <HelperLinksContext.Provider value={helpers}>
      <Markdown githubRepository="manaflow-ai/cmux">
        {"Running helpers: af37618c, 2b09c4c9, 201cce8a, f8219bfa. Base commit 9a8b7c6d."}
      </Markdown>
    </HelperLinksContext.Provider>,
  );

  const helperButtons = [...container.querySelectorAll<HTMLButtonElement>("button[data-helper-link]")];
  expect(helperButtons.map((btn) => btn.textContent)).toEqual([
    "Codebase Researcher",
    "Test Runner",
    "PR Reviewer",
    "Docs Auditor",
  ]);
  expect(helperButtons[0]!.getAttribute("aria-label")).toBe("Codebase Researcher — Inspect markdown auto-linker");
  expect(helperButtons[1]!.getAttribute("aria-label")).toBe("Test Runner");

  // Helper chips must never render the GitHub octocat mark.
  for (const btn of helperButtons) {
    expect(btn.querySelector(".cv-link__icon--gh, .cv-chip__icon--gh")).toBeNull();
  }

  // Only the real non-helper commit SHA links to GitHub.
  const anchors = [...container.querySelectorAll<HTMLAnchorElement>("a[href]")];
  expect(anchors.map((a) => a.getAttribute("href"))).toEqual(["https://github.com/manaflow-ai/cmux/commit/9a8b7c6d"]);
  expect(anchors[0]!.textContent).toBe("9a8b7c6d");

  // Clicking helper chips opens the corresponding subagents in cmux.
  await act(async () => helperButtons[0]!.click());
  await act(async () => helperButtons[3]!.click());
  expect(openedSubagents).toEqual(["call_1", "call_4"]);
});

test("full UUIDs, inline code helper ids, and conversation:// links open matching helpers", async () => {
  const openedSubagents: string[] = [];
  const agents: Subagent[] = [
    makeAgent({
      id: "call_alpha",
      agentId: "af37618c-1111-4222-8333-444444444444",
      name: "Codebase Researcher",
    }),
  ];
  const helpers = buildHelperLinks({
    agents,
    childSessions: [],
    openSubagent: (id) => openedSubagents.push(id),
  });

  const md = [
    "Full UUID af37618c-1111-4222-8333-444444444444 and code `af37618c`.",
    "Explicit [Codebase Researcher](conversation://af37618c-1111-4222-8333-444444444444) and [Short](conversation://af37618c).",
    "Unknown [Missing](conversation://00000000-0000-0000-0000-000000000000).",
  ].join("\n\n");

  const container = await render(
    <HelperLinksContext.Provider value={helpers}>
      <Markdown githubRepository="manaflow-ai/cmux">{md}</Markdown>
    </HelperLinksContext.Provider>,
  );

  const buttons = [...container.querySelectorAll<HTMLButtonElement>("button[data-helper-link]")];
  expect(buttons.map((btn) => btn.textContent)).toEqual([
    "Codebase Researcher",
    "Codebase Researcher",
    "Codebase Researcher",
    "Short",
  ]);
  expect(container.querySelectorAll("a[href]")).toHaveLength(0);
  expect(container.textContent).toContain("Unknown Missing.");

  for (const btn of buttons) {
    await act(async () => btn.click());
  }
  expect(openedSubagents).toEqual(["call_alpha", "call_alpha", "call_alpha", "call_alpha"]);
});

test("child subsessions match by sessionId or agentSessionId (full or prefix) and open via openSession", async () => {
  const openedSessions: string[] = [];
  const sessions: AcpmuxSessionEntry[] = [
    makeSession({ sessionId: "parent-chat", name: "Coordinator" }),
    makeSession({
      sessionId: "sess-c0ffee12-9999",
      agentSessionId: "b7e4d1a0-5555-4666-8777-888888888888",
      startedBy: "parent-chat",
      displayName: "Build Verifier",
      harness: "claude",
    }),
    makeSession({
      sessionId: "unrelated-sess",
      agentSessionId: "112233aa-aaaa-4bbb-8ccc-dddddddddddd",
      displayName: "Unrelated Chat",
    }),
  ];
  const children = descendantSessions(sessions, "parent-chat");
  const helpers = buildHelperLinks({
    agents: [],
    childSessions: children,
    openSession: (id) => openedSessions.push(id),
    resolveListedSession: (id) => findSessionByConversationId(sessions, id),
  });

  const container = await render(
    <HelperLinksContext.Provider value={helpers}>
      <Markdown githubRepository="manaflow-ai/cmux">
        {
          "Helper b7e4d1a0 (`sess-c0ffee12-9999`), unrelated sha 112233aa, explicit [Other](conversation://112233aa-aaaa-4bbb-8ccc-dddddddddddd)."
        }
      </Markdown>
    </HelperLinksContext.Provider>,
  );

  const buttons = [...container.querySelectorAll<HTMLButtonElement>("button[data-helper-link]")];
  expect(buttons.map((btn) => btn.textContent)).toEqual(["Build Verifier", "Build Verifier", "Other"]);
  expect(buttons[0]!.getAttribute("data-helper-kind")).toBe("subsession");
  expect(buttons[0]!.getAttribute("aria-label")).toBe("Build Verifier");

  // Unrelated session's prefix in bare prose is NOT hijacked; it stays a GitHub commit link.
  const anchors = [...container.querySelectorAll<HTMLAnchorElement>("a[href]")];
  expect(anchors.map((a) => a.getAttribute("href"))).toEqual(["https://github.com/manaflow-ai/cmux/commit/112233aa"]);

  await act(async () => buttons[0]!.click());
  await act(async () => buttons[1]!.click());
  await act(async () => buttons[2]!.click());
  expect(openedSessions).toEqual(["sess-c0ffee12-9999", "sess-c0ffee12-9999", "unrelated-sess"]);
});

test("explicit owner/repo@sha, URLs, paths, and fenced code stay untouched; ambiguous prefixes do not guess", async () => {
  const opened: string[] = [];
  const agents: Subagent[] = [
    makeAgent({
      id: "call_a",
      agentId: "dead1234-1111-4000-8000-000000000001",
      name: "Helper One",
    }),
    makeAgent({
      id: "call_b",
      agentId: "dead1234-2222-4000-8000-000000000002",
      name: "Helper Two",
    }),
    makeAgent({
      id: "call_unique",
      agentId: "af37618c-1111-4222-8333-444444444444",
      name: "Unique Helper",
    }),
  ];
  const helpers = buildHelperLinks({
    agents,
    childSessions: [],
    openSubagent: (id) => opened.push(id),
  });

  // Ambiguous prefix returns undefined, while full UUIDs resolve uniquely.
  expect(helpers.resolve("dead1234")).toBeUndefined();
  expect(helpers.resolve("dead1234-1111-4000-8000-000000000001")?.id).toBe("call_a");
  expect(helpers.resolve("dead1234-2222-4000-8000-000000000002")?.id).toBe("call_b");

  const container = await render(
    <HelperLinksContext.Provider value={helpers}>
      <Markdown githubRepository="manaflow-ai/cmux" plainCode>
        {"Repo commit manaflow-ai/cmux@af37618c and URL https://example.com/af37618c.\n\n```\naf37618c\n```"}
      </Markdown>
    </HelperLinksContext.Provider>,
  );

  expect(container.querySelectorAll("button[data-helper-link]")).toHaveLength(0);
  const anchors = [...container.querySelectorAll<HTMLAnchorElement>("a[href]")];
  expect(anchors.map((a) => a.getAttribute("href"))).toEqual([
    "https://github.com/manaflow-ai/cmux/commit/af37618c",
    "https://example.com/af37618c",
  ]);
  expect(opened).toEqual([]);
});

test("merged subagent+child session deduplicates cleanly without prefix ambiguity", async () => {
  const openedSessions: string[] = [];
  const child = makeSession({
    sessionId: "child-session-1",
    agentSessionId: "af37618c-9999-4000-8000-000000000001",
    startedBy: "parent",
    displayName: "Worker Lane",
  });
  const agent = makeAgent({
    id: "call_worker",
    child: "child-session-1",
    agentId: "af37618c-9999-4000-8000-000000000001",
    name: "Worker Lane",
  });
  const helpers = buildHelperLinks({
    agents: [agent],
    childSessions: [child],
    openSubagent: () => undefined,
    openSession: (id) => openedSessions.push(id),
  });

  expect(helpers.targets).toHaveLength(1);
  expect(helpers.resolve("af37618c")?.id).toBe("child-session-1");
  helpers.resolve("af37618c")?.open();
  expect(openedSessions).toEqual(["child-session-1"]);
});

test("standalone AgentOpenContext and SubsessionContext resolve helpers and GuestActionsBoundary disables them", async () => {
  const openedAgents: string[] = [];
  const openedSessions: string[] = [];
  const agents = [makeAgent({ id: "toolu_sub", agentId: "af37618c-1111-4222-8333-444444444444", name: "Explorer" })];
  const store = new SubsessionStore();
  store.set([
    makeSession({
      sessionId: "sess-1",
      agentSessionId: "2b09c4c9-2222-4333-8444-555555555555",
      displayName: "Helper Session",
    }),
  ]);

  const container = await render(
    <AgentNamesContext.Provider value={new Map([["af37618c-1111-4222-8333-444444444444", "Explorer"]])}>
      <AgentOpenContext.Provider value={{ views: agentViews(agents), open: (id) => openedAgents.push(id) }}>
        <SubsessionContext.Provider value={{ store, open: (id) => openedSessions.push(id) }}>
          <Markdown githubRepository="manaflow-ai/cmux">{"Helpers af37618c and 2b09c4c9."}</Markdown>
          <div data-guest="">
            <GuestActionsBoundary>
              <Markdown githubRepository="manaflow-ai/cmux">{"Read-only af37618c."}</Markdown>
            </GuestActionsBoundary>
          </div>
        </SubsessionContext.Provider>
      </AgentOpenContext.Provider>
    </AgentNamesContext.Provider>,
  );

  const guest = container.querySelector("[data-guest]")!;
  expect(guest.querySelectorAll("button[data-helper-link]")).toHaveLength(0);

  const liveButtons = [...container.querySelectorAll<HTMLButtonElement>("button[data-helper-link]")];
  expect(liveButtons.map((btn) => btn.textContent)).toEqual(["Explorer", "Helper Session"]);
  await act(async () => liveButtons[0]!.click());
  await act(async () => liveButtons[1]!.click());
  expect(openedAgents).toEqual(["toolu_sub"]);
  expect(openedSessions).toEqual(["sess-1"]);
});

test("raw helper id links upgrade to helper titles while custom labels and untitled helpers stay intact", async () => {
  const opened: string[] = [];
  const agents: Subagent[] = [
    makeAgent({
      id: "call_reviewer",
      agentId: "47826000-1111-4222-8333-444444444444",
      name: "Independent PR Reviewer & Lander",
      harness: "antigravity",
    }),
    makeAgent({
      id: "call_untitled_uuid",
      agentId: "8dfcadcf-2222-4333-8444-555555555555",
      name: "8dfcadcf-2222-4333-8444-555555555555",
      harness: "antigravity",
    }),
    makeAgent({
      id: "call_generic_name",
      agentId: "7e6d5c4b-3333-4444-8555-666666666666",
      name: "Subagent",
      harness: "antigravity",
    }),
    makeAgent({
      id: "call_generic_with_task",
      agentId: "6d5c4b3a-4444-4555-8666-777777777777",
      name: "Helper",
      task: "Audit egress allowlist",
      harness: "antigravity",
    }),
  ];
  const childSessions: AcpmuxSessionEntry[] = [
    makeSession({
      sessionId: "sess-untitled-1",
      agentSessionId: "5c4b3a29-5555-4666-8777-888888888888",
      startedBy: "parent-chat",
      displayTitle: "sess-untitled-1",
    }),
  ];
  const helpers = buildHelperLinks({
    agents,
    childSessions,
    openSubagent: (id) => opened.push(id),
    openSession: (id) => opened.push(id),
  });

  const md = [
    "Bare 47826000, code `47826000`, link [47826000](conversation://47826000-1111-4222-8333-444444444444),",
    "code link [`47826000`](conversation://47826000-1111-4222-8333-444444444444),",
    "href link [conversation://47826000-1111-4222-8333-444444444444](conversation://47826000-1111-4222-8333-444444444444),",
    "custom [Wave 49 reviewer](conversation://47826000-1111-4222-8333-444444444444).",
    "Untitled: 8dfcadcf, 7e6d5c4b, 5c4b3a29. Task promoted: 6d5c4b3a.",
  ].join(" ");

  const container = await render(
    <HelperLinksContext.Provider value={helpers}>
      <Markdown githubRepository="manaflow-ai/cmux">{md}</Markdown>
    </HelperLinksContext.Provider>,
  );

  const buttons = [...container.querySelectorAll<HTMLButtonElement>("button[data-helper-link]")];
  expect(buttons.map((btn) => btn.textContent)).toEqual([
    "Independent PR Reviewer & Lander",
    "Independent PR Reviewer & Lander",
    "Independent PR Reviewer & Lander",
    "Independent PR Reviewer & Lander",
    "Independent PR Reviewer & Lander",
    "Wave 49 reviewer",
    "8dfcadcf",
    "7e6d5c4b",
    "5c4b3a29",
    "Audit egress allowlist",
  ]);

  await act(async () => buttons[0]!.click());
  await act(async () => buttons[6]!.click());
  await act(async () => buttons[8]!.click());
  expect(opened).toEqual(["call_reviewer", "call_untitled_uuid", "sess-untitled-1"]);
});

test("isHelperIdText and helperDisplayTitle distinguish real titles from raw ids and generic fallbacks", () => {
  const target = {
    id: "call_47826000",
    label: "Independent PR Reviewer & Lander",
    ids: ["call_47826000", "47826000-1111-4222-8333-444444444444"],
  };
  expect(isHelperIdText("47826000", target)).toBe(true);
  expect(isHelperIdText("`47826000`", target)).toBe(true);
  expect(isHelperIdText("47826000-1111-4222-8333-444444444444", target)).toBe(true);
  expect(isHelperIdText("conversation://47826000-1111-4222-8333-444444444444", target)).toBe(true);
  expect(isHelperIdText("call_47826000", target)).toBe(true);
  expect(isHelperIdText("Wave 49 reviewer", target)).toBe(false);
  expect(isHelperIdText("47826000 (reviewer)", target)).toBe(false);

  expect(helperDisplayTitle(target)).toBe("Independent PR Reviewer & Lander");
  expect(helperDisplayTitle({ ...target, label: "Subagent" })).toBeUndefined();
  expect(helperDisplayTitle({ ...target, label: "Helper" })).toBeUndefined();
  expect(helperDisplayTitle({ ...target, label: "Sub-session" })).toBeUndefined();
  expect(helperDisplayTitle({ ...target, label: "Agent" })).toBeUndefined();
  expect(helperDisplayTitle({ ...target, label: "47826000" })).toBeUndefined();
  expect(helperDisplayTitle({ ...target, label: "call_47826000" })).toBeUndefined();
  expect(helperDisplayTitle({ ...target, label: "claude/optchat-a1b2c3d4" })).toBeUndefined();
  expect(helperDisplayTitle({ ...target, label: "Helper One" })).toBe("Helper One");
});
