// A pending command asks on one ask card (Unified C2, Lucas 2026-11-29; before it, one quiet row, Leo
// 2026-10-14, "trash"). The chat showed the call as "Ran B=1 bun run lint --help", then a card that
// repeated the command as its bold title, "1 request from this turn", "ACP requests only · Isolation
// unverified" and an "Expand details (⌥⌘4)" button. The card says what the call does in its header, the
// command once in its well, then Deny, Always Allow and Allow. The folder and what Always grants are
// hover titles, not lines.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { PermissionClientState, PermissionGroup } from "../src/agent-session/acpmux/permissions/protocol";
import { settleReact } from "./support/domTeardown";
import { hoverTooltip } from "./support/hoverTooltip";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const globals = globalThis as Record<string, unknown>;
const globalKeys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "customElements",
  "Node",
  "MutationObserver",
  "IntersectionObserver",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = globalKeys.map((key) => [key, key in globals, globals[key]] as const);
Object.assign(globals, {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    constructor(_callback: () => void) {}
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(0), 0) as unknown as number,
  cancelAnimationFrame: (handle: number) => clearTimeout(handle),
  IS_REACT_ACT_ENVIRONMENT: true,
});
const domClasses = Object.getOwnPropertyNames(dom.window).filter(
  (key) => /^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in globals),
);
for (const key of domClasses) globals[key] = (dom.window as unknown as Record<string, unknown>)[key];

afterAll(async () => {
  await settleReact();
  for (const [key, had, value] of saved) {
    if (had) globals[key] = value;
    else delete globals[key];
  }
  for (const key of domClasses) if (!saved.some(([savedKey]) => savedKey === key)) delete globals[key];
  dom.window.close();
});

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");

// What a reader sees: no closed details' contents, nothing hidden.
function visibleText(node: Node): string {
  if (node.nodeType === dom.window.Node.TEXT_NODE) return node.textContent ?? "";
  if (!(node instanceof dom.window.Element)) return "";
  if (node.hasAttribute("hidden") || node.getAttribute("aria-hidden") === "true") return "";
  const parent = node.parentElement;
  if (parent?.tagName === "DETAILS" && !(parent as HTMLDetailsElement).open && node.tagName !== "SUMMARY") return "";
  return [...node.childNodes].map(visibleText).join(" ");
}
const count = (text: string, part: string) => text.split(part).length - 1;
/// A button's name as read aloud: its text without what it hides from assistive tech (a keycap).
const readName = (element: Element) => {
  const copy = element.cloneNode(true) as Element;
  for (const hidden of copy.querySelectorAll('[aria-hidden="true"]')) hidden.remove();
  return copy.textContent;
};

const command = "B=1 bun run lint --help";
const callId = "call-lint";
const group = (state: PermissionGroup["state"]): PermissionGroup => ({
  groupId: "group-1",
  sessionId: "session-1",
  turnId: "turn-1",
  revision: 1,
  state,
  decisions: ["allow_once", "allow_chat", "deny"],
  decision: state === "resolved" ? "allow_once" : null,
  items: [
    {
      permissionId: "permission-1",
      state: state === "resolved" ? "resolved" : "pending",
      // Claude names a Bash call by its command.
      request: {
        toolCall: {
          toolCallId: callId,
          title: command,
          kind: "execute",
          rawInput: { command, cwd: "/Users/you/src/cmux" },
        },
      },
    },
  ],
});
const permissions = (state: PermissionGroup["state"]): PermissionClientState => ({
  supported: true,
  ready: true,
  groups: [group(state)],
  chatAllowance: false,
  loading: false,
  busy: false,
});
// The call as the transcript gets it while it waits for the answer.
const rows: AcpmuxRow[] = [
  { id: "user-1", version: 1, at: 1, kind: "user", text: "lint it" },
  {
    id: "activity-1",
    version: 1,
    at: 2,
    kind: "activity",
    items: [
      {
        kind: "tool",
        text: command,
        tool: { id: callId, title: command, kind: "execute", status: "pending", command },
      },
    ],
  },
];

test("a pending command asks on one card: its words in the header, the command once, then Deny, Allow for this chat, Allow", async () => {
  const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
  const { PermissionPanel } = await import("../src/agent-session/acpmux/permissions/Panel");
  const { groupAskedCalls, withoutAskedCalls } = await import("../src/agent-session/acpmux/permissions/askRows");
  const state = permissions("pending");
  const asked = groupAskedCalls(state);
  const root = createRoot(dom.window.document.getElementById("root")!);
  const responses: string[] = [];
  await act(async () =>
    root.render(
      <>
        <VirtualTranscript
          rows={withoutAskedCalls(rows, asked)}
          sessionId="session-1"
          onToggleActivity={() => {}}
          expanded={new Set<string>()}
        />
        <PermissionPanel
          state={state}
          onRespond={(_group, _revision, decision) => responses.push(decision)}
          onRetry={() => {}}
          onRevoke={() => {}}
          onRefresh={() => {}}
        />
      </>,
    ),
  );
  const document = dom.window.document;
  const panel = document.querySelector<HTMLElement>(".acpmux-permission-panel")!;
  const seen = visibleText(document.getElementById("root")!).replace(/\s+/g, " ");
  // The command once in the whole pane, in the card's well; the header says what the call does.
  expect(count(seen, command)).toBe(1);
  expect(panel.querySelector(".acpmux-ask-well .acpmux-ask-code")?.textContent).toBe(command);
  expect(panel.querySelector(".ui-surface-title")?.textContent).toContain("Run command");
  for (const jargon of ["ACP", "Isolation", "from this turn", "Expand details", "Tool permissions"])
    expect(seen).not.toContain(jargon);
  // No folder line and no scope line: the folder is the title's hover, what Always grants its button's.
  expect(seen).not.toContain("Always covers the rest of this chat.");
  expect(seen).not.toContain("/Users/you/src/cmux");
  expect(await hoverTooltip(panel.querySelector(".acpmux-ask-title-text")!)).toBe("/Users/you/src/cmux");
  const answers = () =>
    [...panel.querySelectorAll<HTMLButtonElement>("button")]
      .filter((button) => !button.hasAttribute("aria-expanded"))
      .map((button) => readName(button)?.trim());
  // Deny at the leading edge, Always Allow and Allow at the trailing edge.
  expect(answers()).toEqual(["Deny", "Allow for this chat", "Allow"]);
  const always = panel.querySelector<HTMLButtonElement>('button[data-decision="allow_chat"]')!;
  expect(always.getAttribute("title")).toBe("Always covers the rest of this chat.");
  // The keyed group draws Esc on Deny and ⌘↩ on Allow; no letter keycaps.
  expect(panel.querySelector('button[data-decision="deny"]')?.getAttribute("aria-keyshortcuts")).toContain("Escape");
  expect(panel.querySelector('button[data-decision="allow_once"]')?.getAttribute("aria-keyshortcuts")).toContain(
    "Meta+Enter",
  );
  for (const button of panel.querySelectorAll("button[data-decision]"))
    expect(button.getAttribute("aria-keyshortcuts") ?? "").not.toMatch(/(^|\s)[yan](\s|$)/);

  await act(async () => always.click());
  expect(responses).toEqual(["allow_chat"]);

  // Answered: the row stays in the transcript, the panel offers nothing to press.
  await act(async () =>
    root.render(
      <PermissionPanel
        state={permissions("resolved")}
        onRespond={() => {}}
        onRetry={() => {}}
        onRevoke={() => {}}
        onRefresh={() => {}}
      />,
    ),
  );
  const answered = document.querySelector<HTMLElement>(".acpmux-permission-panel");
  expect([...(answered?.querySelectorAll("button") ?? [])].map((button) => readName(button)?.trim())).not.toContain(
    "Allow",
  );
  await act(async () => root.unmount());
});

// Leo 2026-11-23 ("i also dont know why you asked me this"): a subagent's ask read
// "Run export ACPMUX_CALLER_SUBAGENT=gen…", acpmux's caller line, cut off in the code face. The card
// says what the call does in the agent's words (acpmux's `summary`) and shows the command as the
// agent wrote it (acpmux's `command`, the caller line dropped).
test("a subagent's ask reads as what it does and shows its command without acpmux's line", async () => {
  const { PermissionPanel } = await import("../src/agent-session/acpmux/permissions/Panel");
  const bare = "cmux agent last desktop-helper";
  const marked = `export ACPMUX_CALLER_SUBAGENT=general-purpose:a1b2\n${bare}`;
  const summary = "Read the newest desktop-helper message";
  const state = permissions("pending");
  state.groups[0]!.items[0] = {
    permissionId: "permission-1",
    state: "pending",
    summary,
    command: bare,
    request: {
      toolCall: {
        toolCallId: callId,
        title: bare,
        kind: "execute",
        rawInput: { command: marked, description: summary, cwd: "/Users/you/src/cmux" },
      },
    },
  };
  const root = createRoot(dom.window.document.getElementById("root")!);
  await act(async () =>
    root.render(
      <PermissionPanel
        state={state}
        onRespond={() => {}}
        onRetry={() => {}}
        onRevoke={() => {}}
        onRefresh={() => {}}
      />,
    ),
  );
  const panel = dom.window.document.querySelector<HTMLElement>(".acpmux-permission-panel")!;
  const title = panel.querySelector(".ui-surface-title")!;
  expect(title.textContent).toContain(summary);
  expect(title.textContent).not.toContain("Run");
  expect(title.querySelector(".acpmux-ask-title-code")).toBeNull();
  expect(visibleText(panel)).not.toContain("ACPMUX_CALLER_SUBAGENT");
  expect(panel.querySelector(".acpmux-ask-code")?.textContent).toBe(bare);
  await act(async () => root.unmount());
});

test("a grouped ACP subject command shows its command, its folder as the title's hover", async () => {
  const { PermissionPanel } = await import("../src/agent-session/acpmux/permissions/Panel");
  const state = permissions("pending");
  state.groups[0]!.items[0]!.request = {
    title: "Run the check",
    subject: { type: "command", command: "bun test", cwd: "/workspace/project" },
  };
  const root = createRoot(dom.window.document.getElementById("root")!);
  await act(async () =>
    root.render(
      <PermissionPanel
        state={state}
        onRespond={() => {}}
        onRetry={() => {}}
        onRevoke={() => {}}
        onRefresh={() => {}}
      />,
    ),
  );
  const panel = document.querySelector<HTMLElement>(".acpmux-permission-panel")!;
  expect(panel.querySelector(".acpmux-ask-code")?.textContent).toBe("bun test");
  expect(visibleText(panel)).not.toContain("In /workspace/project");
  expect(await hoverTooltip(panel.querySelector(".acpmux-ask-title-text")!)).toBe("/workspace/project");
  await act(async () => root.unmount());
});

test("a minimal ACP tool subject uses the request title in the grouped row", async () => {
  const { PermissionPanel } = await import("../src/agent-session/acpmux/permissions/Panel");
  const state = permissions("pending");
  state.groups[0]!.items[0]!.request = {
    title: "Allow Calculator control",
    subject: { type: "tool_call", toolCall: { toolCallId: callId } },
  };
  const root = createRoot(dom.window.document.getElementById("root")!);
  await act(async () =>
    root.render(
      <PermissionPanel
        state={state}
        onRespond={() => {}}
        onRetry={() => {}}
        onRevoke={() => {}}
        onRefresh={() => {}}
      />,
    ),
  );
  expect(visibleText(document.querySelector<HTMLElement>(".acpmux-permission-panel")!)).toContain(
    "Allow Calculator control",
  );
  await act(async () => root.unmount());
});

// Leo, 2026-10-21 ("this literally doesn't work"): a chat on another machine drew Allow, Always and
// Deny, and every answer came back refused. That machine's acpmux allows only from its own app, and
// the read says so (`allowRefused`): the row offers Deny, which counts, and says where to approve.
test("an ask whose allows the daemon refuses offers only Deny and says where to approve", async () => {
  const { PermissionPanel } = await import("../src/agent-session/acpmux/permissions/Panel");
  const root = createRoot(dom.window.document.getElementById("root")!);
  const responses: string[] = [];
  const state = { ...permissions("pending"), allowRefused: "permission.person_required" };
  await act(async () =>
    root.render(
      <PermissionPanel
        state={state}
        onRespond={(_group, _revision, decision) => responses.push(decision)}
        onRetry={() => {}}
        onRevoke={() => {}}
        onRefresh={() => {}}
      />,
    ),
  );
  const panel = dom.window.document.querySelector<HTMLElement>(".acpmux-permission-panel")!;
  const buttons = [...panel.querySelectorAll<HTMLButtonElement>("button")].filter(
    (button) => !button.hasAttribute("aria-expanded"),
  );
  expect(buttons.map((button) => readName(button)?.trim())).toEqual(["Deny"]);
  const seen = visibleText(panel).replace(/\s+/g, " ");
  expect(seen).toContain("Approve this on the Mac that runs this chat.");
  expect(seen).not.toContain("Always covers");
  // The allow shortcuts do nothing; Deny's still answers.
  await act(async () => {
    dom.window.dispatchEvent(new dom.window.Event("cmux-acpmux-permissionAllowOnce"));
    dom.window.dispatchEvent(new dom.window.Event("cmux-acpmux-permissionAllowChat"));
  });
  expect(responses).toEqual([]);
  await act(async () => buttons[0]!.click());
  expect(responses).toEqual(["deny"]);
  await act(async () => root.unmount());
});

for (const envelope of ["toolCall", "subjectTool", "subjectCommand"] as const) {
  test(`a grouped argv ${envelope} shows as a shell command with argument boundaries intact`, async () => {
    const { PermissionPanel } = await import("../src/agent-session/acpmux/permissions/Panel");
    const state = permissions("pending");
    const rawInput = {
      command: ["printf", "%s", "two words", "it's literal", "", "$HOME"],
      cwd: "/workspace/project",
    };
    const toolCall = { title: "Print arguments", kind: "execute", rawInput };
    state.groups[0]!.items[0]!.request =
      envelope === "toolCall"
        ? { toolCall }
        : envelope === "subjectTool"
          ? { subject: { type: "tool_call", toolCall } }
          : { subject: { type: "command", ...rawInput } };
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      await act(async () =>
        root.render(
          <PermissionPanel
            state={state}
            onRespond={() => {}}
            onRetry={() => {}}
            onRevoke={() => {}}
            onRefresh={() => {}}
          />,
        ),
      );
      const panel = document.querySelector<HTMLElement>(".acpmux-permission-panel")!;
      const expected = String.raw`printf %s 'two words' 'it'\''s literal' '' '$HOME'`;
      expect(panel.querySelector(".acpmux-ask-well .acpmux-ask-code")?.textContent).toBe(expected);
    } finally {
      await act(async () => root.unmount());
    }
  });
}
