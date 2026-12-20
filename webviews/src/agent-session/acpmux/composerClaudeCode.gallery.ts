// l10n-allow-file: gallery fixtures (sample chats and prompts), not shipped UI.
// The Claude Code app's composer look (composerLook.ts `claude-code`, Settings' agentPane.composerLook
// "claude-code", which the claude-code-app profile sets): the prompt alone in the box over one row,
// + then the access chip and the model chip (model and effort) on the left, the ring, the mic and a
// round accent Send on the right (composerLook.css). `standard-beside` is the default composer on the
// same chat, to set beside.
import { agentPaneEntry } from "../../gallery/format";
import type { PlayContext } from "../../gallery/play";
import { assistant, chat, CWD, manySessions, noChat, user } from "../../gallery/fixtures/acpmux";
import { setPreviewComposerLook, type ComposerLook } from "./composerLook";
import { setComposerSettings } from "./composerSettings";
import type { AcpmuxSnapshot } from "./model";

const effort = {
  id: "effort",
  name: "Reasoning",
  category: "thought_level",
  currentValue: "medium",
  options: [
    { value: "low", name: "Low" },
    { value: "medium", name: "Medium" },
    { value: "high", name: "High" },
    { value: "xhigh", name: "Extra High" },
  ],
};

const modes = {
  currentModeId: "default",
  availableModes: [
    { id: "default", name: "Supervised", description: "Ask before changing files or running commands" },
    { id: "acceptEdits", name: "Edit automatically", description: "Make edits without asking" },
    { id: "bypassPermissions", name: "Full access", description: "Run without asking" },
  ],
};

/// A started chat with its modes and effort reported, as a running session reports them.
const startedChat = (harness: "claude" | "codex" = "claude"): AcpmuxSnapshot => {
  const snapshot = chat(
    [
      user("Add a DELETE /todos/:id endpoint and one focused test using the existing test setup.", 12),
      assistant("Added `DELETE /todos/:id` and a test that deletes an item and checks the list.", 11),
    ],
    harness === "codex" ? { harness, model: "gpt-6-astra" } : {},
  );
  snapshot.summary = { ...snapshot.summary!, modes, configOptions: [effort] };
  return snapshot;
};

const runningChat = (): AcpmuxSnapshot => {
  const snapshot = startedChat();
  return { ...snapshot, isWorking: true, summary: { ...snapshot.summary!, steering: true } };
};

/// A new chat before its first send, centred as the reference's empty thread is.
const newChat = (): AcpmuxSnapshot =>
  noChat(manySessions(3), {
    sessionId: "prewarmed",
    summary: {
      sessionId: "prewarmed",
      cwd: CWD,
      harness: "claude",
      model: "claude-opus-5-5",
      turnCount: 0,
      modes: { ...modes, currentModeId: "bypassPermissions" },
      configOptions: [{ ...effort, currentValue: "xhigh" }],
    },
  });

const DRAFT = {
  draft:
    "Work only in the todo-app folder. Add a DELETE /todos/:id endpoint and one focused test using the existing test setup. Keep the change tiny.",
};

async function look(ctx: PlayContext, which: ComposerLook) {
  setPreviewComposerLook(which);
  await ctx.waitFor(() =>
    which === "claude-code"
      ? ctx.document.querySelector('[data-composer-variant="claude-code"]')
      : ctx.document.querySelector(".acpmux-composer:not([data-composer-look]):not([data-composer-variant])"),
  );
}

export default agentPaneEntry({
  id: "agent-pane.composer-claude-code",
  title: "Composer look: Claude Code app",
  area: "Agent pane",
  height: 360,
  widths: { narrow: 420, normal: 760, wide: 1100 },
  anchors: [{ selector: ".acpmux-composer-box" }],
  covers: ["agent-session/acpmux/composerLook.ts", "agent-session/acpmux/composerLook.css"],
  variants: {
    "claude-code": {
      composerLook: "claude-code",
      note: "The Claude Code app's composer in a started chat: the prompt alone in the box, then +, the access chip and the model chip on the left, the ring, the mic and the round accent Send on the right.",
      snapshot: startedChat(),
      play: (ctx) => look(ctx, "claude-code"),
    },
    "claude-code-typed": {
      composerLook: "claude-code",
      note: "A prompt ready to send: Send is the full accent disc.",
      snapshot: startedChat(),
      ready: DRAFT,
      play: (ctx) => look(ctx, "claude-code"),
    },
    "claude-code-running": {
      composerLook: "claude-code",
      note: "A turn running with an empty prompt: Stop's square on a red disc.",
      snapshot: runningChat(),
      play: (ctx) => look(ctx, "claude-code"),
    },
    "claude-code-new-chat": {
      composerLook: "claude-code",
      note: "A new chat before its first send, on Opus with Bypass permissions.",
      height: 560,
      ready: { newSession: true, cwd: CWD },
      snapshot: newChat(),
      play: (ctx) => look(ctx, "claude-code"),
    },
    "standard-beside": {
      composerLook: "claude",
      note: "Before: the default composer on the same chat; unchanged.",
      snapshot: startedChat(),
      play: (ctx) => {
        setComposerSettings({});
        return look(ctx, "claude");
      },
    },
  },
});
