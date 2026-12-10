"use client";

import { ChatPane } from "../live-demo/chat-pane";
import { MODEL_CATALOG, type ChatMessage } from "../live-demo/interactive-data";
import { Macro3DStage, useScenePlayer, type SceneSpec } from "./scene-player";
import { SceneSidebar } from "./scene-sidebar";

type LinkedRealFrame = {
  leftMessages: ChatMessage[];
  rightMessages: ChatMessage[];
  /** Which chat is sending to the other right now. */
  sending: "left" | "right" | null;
};

const OPUS_MODEL = MODEL_CATALOG.find((m) => m.id === "opus-5.5") ?? MODEL_CATALOG[0];
const GEMINI_MODEL = MODEL_CATALOG.find((m) => m.id === "gemini-4-neon") ?? MODEL_CATALOG[0];

const LEFT = "Draft migration";
const RIGHT = "Schema Audit";

// The back-and-forth, as each chat's transcript shows it: what one agent
// sends the other lands in the other's chat as a row with its name.
const L_USER: ChatMessage = {
  id: "l-u1",
  role: "user",
  mention: { kind: "chat", provider: "gemini", label: RIGHT },
  text: "ask it which index fixes the slow org-members query, then write the migration",
};
const R_USER: ChatMessage = {
  id: "r-u1",
  role: "user",
  text: "Profile the slow org-members query on the dashboard.",
};
const R_FINDING: ChatMessage = {
  id: "r-a1",
  role: "assistant",
  workedLabel: "Worked for 6s",
  text: "Sequential scan on memberships across 1.4M rows; p95 is 240ms.",
};
const R_ASKED: ChatMessage = {
  id: "r-p1",
  role: "assistant",
  peer: { from: LEFT, provider: "claude" },
  text: "Which index fixes the org-members scan?",
};
const R_ANSWERED: ChatMessage = {
  id: "r-a2",
  role: "assistant",
  text: "Sent Draft migration a partial index on memberships(org_id).",
};
const R_VERIFY: ChatMessage = {
  id: "r-p2",
  role: "assistant",
  peer: { from: LEFT, provider: "claude" },
  text: "0041_memberships_idx.sql is written. Can you re-run EXPLAIN on it?",
};
const R_VERIFIED: ChatMessage = {
  id: "r-a3",
  role: "assistant",
  text: "Sent Draft migration the EXPLAIN result: index scan, 4.6ms.",
};
const L_ANSWER: ChatMessage = {
  id: "l-p1",
  role: "assistant",
  peer: { from: RIGHT, provider: "gemini" },
  text: "Partial index on memberships(org_id) where archived_at is null: 240ms to 4.8ms.",
};
const L_VERIFIED: ChatMessage = {
  id: "l-p2",
  role: "assistant",
  peer: { from: RIGHT, provider: "gemini" },
  text: "Verified: index scan, 4.6ms, no table locks.",
};
const L_DONE: ChatMessage = {
  id: "l-a1",
  role: "assistant",
  workedLabel: "Worked for 9s",
  text: "Wrote the migration from Schema Audit's plan, and Schema Audit checked it.",
  codeChip: "migrations/0041_memberships_idx.sql",
  afterChip: "verified at 4.6ms.",
};
const working = (id: string, label: string, activity: string): ChatMessage => ({
  id,
  role: "assistant",
  text: "",
  workingLabel: label,
  workingActivity: activity,
});

export const LINKED_CHATS_SCENE_SPEC: SceneSpec<LinkedRealFrame> = {
  id: "linked-chats",
  title: "Chats that talk to each other",
  width: 1360,
  height: 480,
  staticStepIndex: 5,
  steps: [
    {
      id: "ask",
      durationMs: 1800,
      state: {
        sending: "left",
        leftMessages: [L_USER, working("l-w1", "Working for 1s", `Message ${RIGHT}`)],
        rightMessages: [R_USER, R_FINDING, R_ASKED],
      },
    },
    {
      id: "answer",
      durationMs: 2000,
      state: {
        sending: "right",
        leftMessages: [L_USER, working("l-w2", "Working for 3s", `Waiting on ${RIGHT}`)],
        rightMessages: [R_USER, R_FINDING, R_ASKED, working("r-w1", "Working for 2s", `Message ${LEFT}`)],
      },
    },
    {
      id: "write",
      durationMs: 1900,
      state: {
        sending: null,
        leftMessages: [L_USER, L_ANSWER, working("l-w3", "Working for 5s", "Edit migrations/0041_memberships_idx.sql")],
        rightMessages: [R_FINDING, R_ASKED, R_ANSWERED],
      },
    },
    {
      id: "verify",
      durationMs: 1900,
      state: {
        sending: "left",
        leftMessages: [L_USER, L_ANSWER, working("l-w4", "Working for 7s", `Message ${RIGHT}`)],
        rightMessages: [R_ASKED, R_ANSWERED, R_VERIFY, working("r-w2", "Working for 3s", "EXPLAIN ANALYZE")],
      },
    },
    {
      id: "verified",
      durationMs: 1700,
      state: {
        sending: "right",
        leftMessages: [L_USER, L_ANSWER, L_VERIFIED, working("l-w5", "Working for 8s", "Read Schema Audit's reply")],
        rightMessages: [R_ASKED, R_ANSWERED, R_VERIFY, R_VERIFIED],
      },
    },
    {
      id: "done",
      durationMs: 4200,
      state: {
        sending: null,
        leftMessages: [L_USER, L_ANSWER, L_VERIFIED, L_DONE],
        rightMessages: [R_ASKED, R_ANSWERED, R_VERIFY, R_VERIFIED],
      },
    },
  ],
};

const noop = () => {};

/**
 * Wide 3D macro snippet showing two real cmux NEXT ChatPane splits side by side:
 * a Claude chat and a Gemini chat messaging each other; each message lands in
 * the other's transcript the way cmux NEXT shows a message from a session.
 */
export function LinkedChatsScene({ label }: { label: string }) {
  const player = useScenePlayer(LINKED_CHATS_SCENE_SPEC);
  const frame = player.step.state;

  return (
    <Macro3DStage
      stageRef={player.stageRef}
      width={LINKED_CHATS_SCENE_SPEC.width}
      height={LINKED_CHATS_SCENE_SPEC.height}
      label={label}
      tone="dark"
      focalPoint="50% 48%"
      camera={{
        perspective: 1240,
        rotateX: 13,
        rotateY: 6,
        rotateZ: 2.2,
        scale: 1.03,
        translateX: 0,
        translateY: 6,
      }}
      paused={player.paused}
      onTogglePause={player.togglePause}
    >
      <div className="cmux-demo mc-real-host mc-linked-real-host" data-ready="1" inert>
        <div className="cm-window mc-real-win has-sidebar mc-linked-real-win">
          <SceneSidebar id="lc-migration" title="Draft migration" />
          <div className={`mc-real-half${frame.sending === "right" ? " is-linked-peer" : ""}`}>
            <ChatPane
              tabTitle={LEFT}
              messages={frame.leftMessages}
              selectedModel={OPUS_MODEL}
              reasoning="Medium"
              fastMode={false}
              permissionMode="bypass"
              modelPickerOpen={false}
              showRightSplit
              onToggleModelPicker={noop}
              onCloseModelPicker={noop}
              onSelectModel={noop}
              onSelectReasoning={noop}
              onToggleFast={noop}
              onSelectPermission={noop}
              onSendMessage={noop}
              onResolvePermission={noop}
              onOpenNewTab={noop}
            />
          </div>
          <div className={`cm-vdivider mc-linked-divider${frame.sending ? " is-lit" : ""}`} />
          <div className={`mc-real-half${frame.sending === "left" ? " is-linked-peer" : ""}`}>
            <ChatPane
              tabTitle={RIGHT}
              messages={frame.rightMessages}
              selectedModel={GEMINI_MODEL}
              reasoning="High"
              fastMode={false}
              permissionMode="auto"
              modelPickerOpen={false}
              showRightSplit={false}
              onToggleModelPicker={noop}
              onCloseModelPicker={noop}
              onSelectModel={noop}
              onSelectReasoning={noop}
              onToggleFast={noop}
              onSelectPermission={noop}
              onSendMessage={noop}
              onResolvePermission={noop}
              onOpenNewTab={noop}
            />
          </div>
        </div>
      </div>
    </Macro3DStage>
  );
}
