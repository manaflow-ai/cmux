"use client";

import { ChatPane } from "../live-demo/chat-pane";
import { MODEL_CATALOG, type ChatMessage } from "../live-demo/interactive-data";
import { Macro3DStage, useScenePlayer, type SceneSpec } from "./scene-player";

type LinkedRealFrame = {
  leftMessages: ChatMessage[];
  linkedGlow: boolean;
};

const OPUS_MODEL = MODEL_CATALOG.find((m) => m.id === "opus-5.5") ?? MODEL_CATALOG[0];
const GEMINI_MODEL = MODEL_CATALOG.find((m) => m.id === "gemini-4-neon") ?? MODEL_CATALOG[0];

const LEFT_USER: ChatMessage = {
  id: "lk-u1",
  role: "user",
  mention: { kind: "chat", provider: "gemini", label: "Schema Audit" },
  text: "write the migration from those EXPLAIN findings",
};

const RIGHT_MESSAGES: ChatMessage[] = [
  {
    id: "rk-u1",
    role: "user",
    text: "Profile the slow org-members query on the dashboard.",
  },
  {
    id: "rk-a1",
    role: "assistant",
    workedLabel: "Worked for 6s",
    text: "EXPLAIN ANALYZE shows a sequential scan on memberships(org_id, archived_at) across 1.4M rows. A partial composite index drops p95 latency from 240ms to 4.8ms with zero table locks.",
  },
];

export const LINKED_CHATS_SCENE_SPEC: SceneSpec<LinkedRealFrame> = {
  id: "linked-chats",
  title: "Chats that talk to each other",
  width: 1160,
  height: 480,
  staticStepIndex: 2,
  steps: [
    {
      id: "reading",
      durationMs: 1700,
      state: {
        linkedGlow: true,
        leftMessages: [
          LEFT_USER,
          {
            id: "lk-w1",
            role: "assistant",
            text: "",
            workingLabel: "Working for 2s",
            workingActivity: "Read Schema Audit (2 messages)",
          },
        ],
      },
    },
    {
      id: "writing",
      durationMs: 1500,
      state: {
        linkedGlow: true,
        leftMessages: [
          LEFT_USER,
          {
            id: "lk-w2",
            role: "assistant",
            text: "",
            workingLabel: "Working for 4s",
            workingActivity: "Edit migrations/0041_memberships_idx.sql",
          },
        ],
      },
    },
    {
      id: "done",
      durationMs: 3800,
      state: {
        linkedGlow: false,
        leftMessages: [
          LEFT_USER,
          {
            id: "lk-a1",
            role: "assistant",
            workedLabel: "Worked for 4s",
            text: "Created the partial composite index migration using the plan Gemini measured in Schema Audit.",
            codeChip: "migrations/0041_memberships_idx.sql",
            afterChip: "verified with zero locks.",
          },
        ],
      },
    },
  ],
};

const noop = () => {};

/**
 * Wide 3D macro snippet showing two real cmux NEXT ChatPane splits side by side:
 * Claude Opus 5.5 mentioning and reading a live Gemini 4 Neon session.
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
        <div className="cm-window mc-real-win mc-linked-real-win">
          <div className="mc-real-half">
            <ChatPane
              tabTitle="Draft migration"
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
          <div className={`cm-vdivider mc-linked-divider${frame.linkedGlow ? " is-lit" : ""}`} />
          <div className={`mc-real-half${frame.linkedGlow ? " is-linked-peer" : ""}`}>
            <ChatPane
              tabTitle="Schema Audit"
              messages={RIGHT_MESSAGES}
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
