// l10n-allow-file: gallery fixtures (sample tool requests and paths), not shipped UI.
import { useState, type ComponentProps } from "react";
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { PermissionPanel } from "./Panel";
import type { PermissionClientState, PermissionGroup } from "./protocol";

type Props = ComponentProps<typeof PermissionPanel>;

const request = (title: string, command: string | string[], path: string) => ({
  toolCall: {
    title,
    kind: "execute",
    locations: [{ path }],
    rawInput: { command, cwd: "/Users/you/src/cmux" },
  },
});

const pendingGroup: PermissionGroup = {
  groupId: "group-gallery-build",
  sessionId: "session-gallery",
  turnId: "turn-gallery-1",
  revision: 3,
  state: "pending",
  decisions: ["allow_once", "allow_chat", "deny"],
  decision: null,
  items: [
    {
      permissionId: "permission-gallery-build",
      state: "pending",
      request: request("Run the web test suite", "bun test webviews/test/gallery-coverage.test.ts", "webviews/test"),
    },
    {
      permissionId: "permission-gallery-format",
      state: "pending",
      request: request("Format changed files", "bun run fmt", "webviews/src/agent-session/acpmux"),
    },
  ],
};

const baseState: PermissionClientState = {
  supported: true,
  ready: true,
  groups: [pendingGroup],
  chatAllowance: false,
  loading: false,
  busy: false,
};

// A subagent's shell ask as acpmux sends it: the command carries acpmux's caller line, and the item
// carries the call's description (`summary`) and the command without that line (`command`).
const subagentBare = "cmux agent last desktop-helper --json";
const subagentState = (summary?: string): PermissionClientState => ({
  ...baseState,
  groups: [
    {
      ...pendingGroup,
      items: [
        {
          permissionId: "permission-gallery-subagent",
          state: "pending",
          ...(summary ? { summary } : {}),
          command: subagentBare,
          request: {
            toolCall: {
              title: subagentBare,
              kind: "execute",
              rawInput: {
                command: `export ACPMUX_CALLER_SUBAGENT=general-purpose:a1b2c3\n${subagentBare}`,
                ...(summary ? { description: summary } : {}),
                cwd: "/Users/you/src/cmux",
              },
            },
          },
        },
      ],
    },
  ],
});

const collectingState: PermissionClientState = {
  ...baseState,
  groups: [{ ...pendingGroup, state: "collecting" }],
};

const allowanceState: PermissionClientState = {
  ...baseState,
  groups: [],
  chatAllowance: true,
};

// retry-prompt-ok: an answer that failed while the chat's requests read fine keeps Refresh: the
// person looks again before answering again.
const refreshErrorState: PermissionClientState = {
  ...baseState,
  groups: [],
  error: "Permission service is temporarily unavailable.",
};

// The chat's requests could not be read: they are read again on their own (autoRetry.ts), with
// one quiet line past the deadline and no button (Leo, 2026-11-22: "vacuous decisions like that
// should be just done"). The stage shows the line at once.
const readFailedState: PermissionClientState = {
  ...baseState,
  ready: false,
  groups: [],
  error: "Permission service is temporarily unavailable.",
};

// A chat on another machine whose acpmux allows only from its own app (Leo 2026-10-21: "this
// literally doesn't work"): only Deny, which counts, and where to approve.
const allowRefusedState: PermissionClientState = {
  ...baseState,
  groups: [{ ...pendingGroup, items: pendingGroup.items.slice(0, 1) }],
  allowRefused: "permission.person_required",
};

const uncertainState: PermissionClientState = {
  ...baseState,
  groups: [],
  error: "The last permission response may not have reached the host.",
  uncertain: true,
};

function GalleryPermissionPanel({ state, onRespond, onRetry, onRevoke, onRefresh }: Props) {
  const [action, setAction] = useState<string>();
  return (
    // Inside the shell and the pane's asks stack, as in the pane: the shell defines the card's edge
    // color (styles.css), and the stack's column sets its width. Straight in the shell's row, the
    // panel took its command's whole width and ran past a narrow frame (cx-ncc.111).
    <div className="acpmux-shell" data-permission-gallery>
      <div className="acpmux-main">
        <div className="acpmux-permission acpmux-asks-stack">
          <PermissionPanel
            state={state}
            onRespond={(groupId, revision, decision) => {
              setAction(decision);
              onRespond(groupId, revision, decision);
            }}
            onRetry={() => {
              setAction("retry");
              onRetry();
            }}
            onRevoke={() => {
              setAction("revoke");
              onRevoke();
            }}
            onRefresh={() => {
              setAction("refresh");
              onRefresh();
            }}
          />
        </div>
        <output aria-live="polite" data-permission-action={action}>
          {action ?? ""}
        </output>
      </div>
    </div>
  );
}

// Unified C2: every request already sits whole in the card's well; there is no row to open. The
// play checks that the well holds one row per request, or the whole command for a single ask.
const showsWell: Play = async (ctx) => {
  await ctx.waitFor(() => Boolean(ctx.document.querySelector(".acpmux-ask-well .acpmux-ask-well-content")));
  if (ctx.document.querySelector(".acpmux-ask-toggle, .acpmux-ask-details"))
    throw new Error("The ask drew a row toggle; the well shows every request whole");
};

const allowOnce: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Allow" });
  await ctx.waitFor(() => ctx.document.querySelector('[data-permission-action="allow_once"]'));
};

/// A chat-wide allowance alone draws no card: its Revoke lives in Session Info's Environment
/// (inspector/EnvironmentSection.tsx). The panel still answers the Revoke menu action, which
/// the app relays as `cmux-acpmux-permissionRevoke`.
const revokeAllowance: Play = async (ctx) => {
  if (ctx.document.querySelector(".acpmux-permission-panel")) throw new Error("An allowance alone drew a card");
  window.dispatchEvent(new CustomEvent("cmux-acpmux-permissionRevoke"));
  await ctx.waitFor(() => ctx.document.querySelector('[data-permission-action="revoke"]'));
};

const refreshError: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Refresh" });
  await ctx.waitFor(() => ctx.document.querySelector('[data-permission-action="refresh"]'));
};

const readFailed: Play = async (ctx) => {
  await ctx.waitFor(() => ctx.document.querySelector("[data-still-trying]"));
  if (ctx.document.querySelector(".acpmux-permission-error button")) throw new Error("A failed read drew a button");
};

// retry-prompt-ok: Check and retry sends the person's permission decision again.
const retryUncertain: Play = async (ctx) => {
  await ctx.click({ role: "button", name: "Check and retry" });
  await ctx.waitFor(() => ctx.document.querySelector('[data-permission-action="retry"]'));
};

const callbacks: Pick<Props, "onRespond" | "onRetry" | "onRevoke" | "onRefresh"> = {
  onRespond: () => undefined,
  onRetry: () => undefined,
  onRevoke: () => undefined,
  onRefresh: () => undefined,
};

export default componentEntry<Props>({
  id: "agent-pane.permission-panel",
  title: "Permission panel",
  area: "Agent pane",
  pane: true,
  covers: ["agent-session/acpmux/permissions/Panel.tsx#PermissionPanel"],
  load: async () => GalleryPermissionPanel,
  // The app loads these together (dev.tsx); the card's edge and fill live in composerLocation.css, the
  // ask row in conversation.css.
  styles: () =>
    Promise.all([
      import("../styles.css"),
      import("../composerStates.css"),
      import("../composerLocation.css"),
      import("../conversation/conversation.css"),
    ]),
  widths: { narrow: 360, normal: 540, wide: 760 },
  height: 420,
  checks: {
    layoutShiftMax: {
      value: 0.05,
      reason: "Expand grows the well to 300 px and moves the answers below it down.",
    },
    longFrameFailMs: {
      value: 33,
      reason: "Permission expansion and decisions should remain responsive on the gallery host.",
    },
    settleMaxMs: {
      value: 300,
      reason: "Permission actions should settle within 300 ms after the person chooses a path.",
    },
  },
  variants: {
    "buttons-current": {
      note: "Unified C2: one ask on one card, the command whole in its well, Deny / Always Allow / Allow under it.",
      props: {
        state: { ...baseState, groups: [{ ...pendingGroup, items: pendingGroup.items.slice(0, 1) }] },
        ...callbacks,
      },
    },
    pending: {
      note: "Two grouped commands wait on one card: one row each in the well, Deny / Always Allow / Allow under it.",
      props: { state: baseState, ...callbacks },
    },
    expanded: {
      note: "Unified C2: no row opens; the well already lists every request, and the folder is the title's tooltip.",
      props: { state: baseState, ...callbacks },
      play: showsWell,
    },
    "argv-command": {
      note: "A Codex argv command shows in the well as one shell line, quoting arguments with spaces and apostrophes.",
      props: {
        state: {
          ...baseState,
          groups: [
            {
              ...pendingGroup,
              items: [
                {
                  permissionId: "permission-gallery-argv",
                  state: "pending",
                  request: request(
                    "Read the release notes",
                    ["cat", "docs/release notes.md", "docs/what's next.md"],
                    "docs",
                  ),
                },
              ],
            },
          ],
        },
        ...callbacks,
      },
      play: showsWell,
    },
    "subagent-described": {
      note: "Leo 2026-11-23: a subagent's ask says what the call does, in plain text, not acpmux's caller line in code.",
      props: { state: subagentState("Read the newest desktop-helper message"), ...callbacks },
    },
    "subagent-described-expanded": {
      note: "The well shows the command as the agent wrote it, without the export line acpmux put before it.",
      props: { state: subagentState("Read the newest desktop-helper message"), ...callbacks },
      play: showsWell,
    },
    "subagent-undescribed": {
      note: "A subagent's ask with no description: the verb and the command, without acpmux's caller line.",
      props: { state: subagentState(), ...callbacks },
    },
    "allow-once": {
      note: "Allow records the selected decision while the host owns the eventual state update.",
      props: { state: baseState, ...callbacks },
      play: allowOnce,
    },
    "allow-refused": {
      note: "A chat on another machine that allows only from its own app: no Allow or Always that could not count, only Deny, and where to approve instead.",
      props: { state: allowRefusedState, ...callbacks },
    },
    collecting: {
      note: "A batching group announces that requests are still being collected.",
      props: { state: collectingState, ...callbacks },
    },
    allowance: {
      note: "A chat-wide allowance draws no card (its remove is in the composer's access menu); the Revoke menu action still revokes it.",
      props: { state: allowanceState, ...callbacks },
      play: revokeAllowance,
    },
    error: {
      note: "A failed answer (the chat's requests read fine) keeps Refresh beside its message (retry-prompt-ok: the person looks again before answering again).",
      props: { state: refreshErrorState, ...callbacks },
      play: refreshError,
    },
    "read-still-trying": {
      note: "Requests that could not be read are read again on their own: nothing at first, then one quiet line, no button.",
      props: { state: readFailedState, ...callbacks },
      play: readFailed,
    },
    uncertain: {
      note: "An indeterminate response uses Check and retry (retry-prompt-ok: it sends the decision again) so the host can reconcile before another action.",
      props: { state: uncertainState, ...callbacks },
      play: retryUncertain,
    },
  },
});
