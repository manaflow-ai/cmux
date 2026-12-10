import {
  GLASS_DIFF_LINES,
  INITIAL_WORKSPACES,
  PRIME_DIFF_LINES,
  TOUR_SWITCH_MODEL,
  type DemoWorkspace,
  type ReasoningLevel,
} from "./interactive-data";
import {
  createChatTabItem,
  createTerminalTabItem,
  createWorkspaceLayout,
  type LayoutNode,
  type PaneLeaf,
  type PaneTab,
} from "./pane-tree";
import { INITIAL_CHIEF_ITEMS, type ChiefItem } from "./chief-pane";

export const SPAWNED_PRS_WS_ID = "recent-merged-prs";
export const TOUR_CUSTOM_WS_ID = "ws-tour-23";
export const TOUR_CHIEF_PROMPT = "send an Astra agent to summarize our last merged PRs";

export function buildInitialLayouts(list: DemoWorkspace[]): Record<string, LayoutNode> {
  const out: Record<string, LayoutNode> = {};
  for (const ws of list) {
    out[ws.id] = createWorkspaceLayout(ws);
  }
  return out;
}

export function firstPaneId(node: LayoutNode): string {
  return node.type === "pane" ? node.id : firstPaneId(node.first);
}

export function findPaneByTabKind(
  node: LayoutNode,
  kind: PaneTab["kind"],
): { pane: PaneLeaf; tab: PaneTab } | null {
  if (node.type === "pane") {
    const tab = node.tabs.find((t) => t.kind === kind);
    return tab ? { pane: node, tab } : null;
  }
  return findPaneByTabKind(node.first, kind) ?? findPaneByTabKind(node.second, kind);
}

export const SPAWNED_PRS_ACTIVITIES = [
  "Running gh pr list --state merged --limit 3",
  "Reading PR #415, #412, #409 diff summaries",
];

export function createSpawnedPrsMessages(workingStartedAt: number | null, workedSec = 5) {
  return [
    {
      id: "lp1",
      role: "user" as const,
      text: "Summarize the most recent merged PRs in manaflow-ai/cmux (read-only).",
    },
    {
      id: "lp2",
      role: "assistant" as const,
      workedLabel: `Worked for ${workedSec}s`,
      text: "Last 3 merged PRs in manaflow-ai/cmux: #415 (idempotent Stripe webhook replay by Maya), #412 (banker's rounding for VAT invoices by Sam), and #409 (partial composite index on memberships by Lucas).",
      steps: [
        { tool: "Bash", detail: "gh pr list --state merged --limit 3", duration: "1.4s" },
        { tool: "Read", detail: "PR #415, #412, #409 diff summaries", duration: "3.6s" },
      ],
      ...(workingStartedAt !== null
        ? {
            working: {
              startedAt: workingStartedAt,
              durationSec: 5,
              activities: SPAWNED_PRS_ACTIVITIES,
            },
          }
        : {}),
    },
  ];
}

export function createSpawnedPrsWorkspace(
  status: "spinner" | "dot" = "spinner",
  workingStartedAt: number | null = null,
): DemoWorkspace {
  return {
    id: SPAWNED_PRS_WS_ID,
    title: "Recent merged PRs",
    status,
    kind: "split",
    chatTabTitle: "Recent merged PRs",
    browserTab: "localhost",
    diffTitle: "gh pr list",
    diffLines: GLASS_DIFF_LINES,
    messages: createSpawnedPrsMessages(workingStartedAt),
  };
}

/** Newly created workspaces start with clean neutral chrome (no purple/amber workspace color). */
export function createTourWorkspaceData(): DemoWorkspace {
  return {
    id: TOUR_CUSTOM_WS_ID,
    title: "workspace-23",
    kind: "newtab",
    chatTabTitle: "New Tab",
    messages: [],
    browserTab: "x-home",
    diffTitle: "git diff",
    diffLines: PRIME_DIFF_LINES,
  };
}

export function createChiefSpawnedItems(prompt: string): ChiefItem[] {
  return [
    ...INITIAL_CHIEF_ITEMS,
    {
      id: "tour-out-prs",
      kind: "outgoing",
      text: prompt,
      repliesLabel: "2 Replies",
      receipt: "Read 5:49 PM",
    },
    {
      id: "tour-in-1",
      kind: "incoming",
      avatar: "CH",
      hideAvatar: true,
      noTail: true,
      text: "Sending an Astra agent to summarize the latest merged PRs.",
    },
    {
      id: "tour-in-2",
      kind: "incoming",
      avatar: "CH",
      text: "GPT-6.3 Astra is on it, read-only: ",
      linkText: "Recent merged PRs",
      linkTargetWs: SPAWNED_PRS_WS_ID,
      afterLink: ".",
    },
  ];
}

export function buildChatExchange(text: string, modelName: string, reasoning: ReasoningLevel) {
  const replyText =
    text === "/prime"
      ? "Loaded repo context and checked 3 open PRs. Ready when you are."
      : `Running with ${modelName} (${reasoning}). Updated the retry backoff schedule and verified all 19 webhook tests pass.`;
  return {
    userMsg: { id: `u-${Date.now()}`, role: "user" as const, text },
    assistantMsg: {
      id: `a-${Date.now() + 1}`,
      role: "assistant" as const,
      workedLabel: "Worked for 2s",
      text: replyText,
      steps: [
        { tool: "Read", detail: "src/billing/webhooks.ts", duration: "0.4s" },
        { tool: "Run", detail: `${modelName} · ${reasoning}`, duration: "1.6s" },
      ],
    },
  };
}

export function classifyNewTabText(text: string): "url" | "cmd" | "chat" {
  if (/^(https?:\/\/|localhost[:/]|[a-z0-9-]+\.[a-z]{2,})/i.test(text)) return "url";
  if (/^(git |bun |ls|cargo |npm |\$)/i.test(text)) return "cmd";
  return "chat";
}

export function resolveBrowserTarget(text: string): "github-pr" | "x-home" | "localhost" {
  if (text.includes("x.com")) return "x-home";
  if (text.includes("github.com") && text.includes("/pull/")) return "github-pr";
  if (text.includes("github.com")) return "localhost";
  return "github-pr";
}

export const AUDIT_ACTIVITIES = [
  "Reading src/billing/webhooks.ts",
  "Checking exponential backoff caps and jitter bounds",
  "Running bun test tests/webhook-retry.test.ts",
];

export const AUDIT_DURATION_SEC = 12;

export function createAuditMessages(
  workingStartedAt: number | null,
  workedSec = AUDIT_DURATION_SEC,
) {
  return [
    { id: "ts-u1", role: "user" as const, text: "Audit webhook retries and verify backoff caps" },
    {
      id: "ts-a1",
      role: "assistant" as const,
      workedLabel: `Worked for ${workedSec}s`,
      text: "Audited the retry scheduler. Capped exponential backoff at 12h with decorrelated jitter and verified all 19 webhook tests pass.",
      steps: [
        { tool: "Read", detail: "src/billing/webhooks.ts", duration: "2.1s" },
        { tool: "Edit", detail: "src/billing/webhooks.ts (+14 -5)", duration: "4.6s" },
        { tool: "Bash", detail: "bun test tests/webhook-retry.test.ts · 19 pass", duration: "5.3s" },
      ],
      ...(workingStartedAt !== null
        ? {
            working: {
              startedAt: workingStartedAt,
              durationSec: AUDIT_DURATION_SEC,
              activities: AUDIT_ACTIVITIES,
            },
          }
        : {}),
    },
  ];
}

export function buildTourSplitLayout(
  draggedToTopRight: boolean,
  workingStartedAt: number | null = null,
): LayoutNode {
  const chatTab = createChatTabItem(
    "Audit webhook retries",
    createAuditMessages(workingStartedAt),
    undefined,
    TOUR_SWITCH_MODEL.provider,
  );
  const browserTab: PaneTab = {
    id: "ts-browser",
    kind: "browser",
    title: "Home / X",
    browserTab: "x-home",
  };
  const termTab = createTerminalTabItem("zsh", GLASS_DIFF_LINES);

  if (draggedToTopRight) {
    const chatPane: PaneLeaf = {
      id: "pane-tour-chat",
      type: "pane",
      tabs: [chatTab],
      activeTabId: chatTab.id,
    };
    const browserPane: PaneLeaf = {
      id: "pane-tour-browser",
      type: "pane",
      tabs: [browserTab],
      activeTabId: browserTab.id,
    };
    const termPane: PaneLeaf = {
      id: "pane-tour-term",
      type: "pane",
      tabs: [termTab],
      activeTabId: termTab.id,
    };
    return {
      id: "split-tour-root",
      type: "split",
      axis: "horizontal",
      ratio: 0.44,
      first: chatPane,
      second: {
        id: "split-tour-right",
        type: "split",
        axis: "vertical",
        ratio: 0.58,
        first: browserPane,
        second: termPane,
      },
    };
  }

  const chatBrowserPane: PaneLeaf = {
    id: "pane-tour-main",
    type: "pane",
    tabs: [chatTab, browserTab],
    activeTabId: browserTab.id,
  };
  const termPane: PaneLeaf = {
    id: "pane-tour-term",
    type: "pane",
    tabs: [termTab],
    activeTabId: termTab.id,
  };

  return {
    id: "split-tour-root",
    type: "split",
    axis: "horizontal",
    ratio: 0.5,
    first: chatBrowserPane,
    second: termPane,
  };
}

export function buildWorkspacesWithSpawn(
  spawnedStatus: "spinner" | "dot" | null,
  includeCustomWs: boolean,
): DemoWorkspace[] {
  const list = [...INITIAL_WORKSPACES];
  if (spawnedStatus) {
    list.splice(1, 0, createSpawnedPrsWorkspace(spawnedStatus));
  }
  if (includeCustomWs) {
    list.splice(1, 0, createTourWorkspaceData());
  }
  return list;
}
