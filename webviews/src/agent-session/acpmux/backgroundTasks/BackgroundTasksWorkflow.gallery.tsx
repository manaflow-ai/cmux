// l10n-allow-file: gallery fixture (a sample workflow run and one agent's transcript), not shipped UI.
// The Background tasks panel with a Claude workflow in it (BackgroundTasksPanel.tsx): the workflow's
// agents that started are its tasks, and one opens its transcript in the panel, read through acpmux
// as the app's workflow pane reads it (summary/useWorkflowTranscript.ts), never a blank pane (Leo,
// 2026-10-29: "i also like the way it just loads in the subagent stuff instantly :(").
import { componentEntry } from "../../../gallery/format";
import type { AcpmuxRow } from "../model";
import { SUBAGENTS } from "../subagents/subagentFold";
import { backgroundCommands } from "../session-info/processes";
import { parallelWorkflowProcesses, workflowFixture } from "../summary/workflowFixture";
import { workflowPaneId, type TranscriptRead } from "../summary/workflowTranscript";
import { backgroundGroups } from "./backgroundTasks";
import { BackgroundTasksPanel } from "./BackgroundTasksPanel";

type Props = { drill: boolean; loads: boolean; parallel?: boolean; fails?: boolean };

const SESSION = "gallery";
const text = (sessionUpdate: string, value: string) => ({ sessionUpdate, content: { type: "text", text: value } });
const PAGE = {
  start: 0,
  end: 6,
  lines: 6,
  truncated: false,
  updates: [
    text("user_message_chunk", "Critique the punchy names against the brief and keep the strongest three."),
    text("agent_thought_chunk", "The brief wants names that read at a glance; I'll score each against it."),
    { sessionUpdate: "tool_call", toolCallId: "read", title: "Read brief.md", kind: "read", status: "in_progress" },
    {
      sessionUpdate: "tool_call_update",
      toolCallId: "read",
      status: "completed",
      content: [{ type: "content", content: { type: "text", text: "Short, concrete, no puns." } }],
    },
    text("agent_message_chunk", "Kept **Relay**, **Dock** and **Lane**: each reads in one glance and none is a pun."),
  ],
};

function GalleryWorkflowPanel({ drill, loads, parallel, fails }: Props) {
  const nodes = workflowFixture(parallel ? "parallel" : "running");
  const rows: AcpmuxRow[] = [{ id: "wf", version: 1, at: 0, kind: SUBAGENTS, subagents: nodes }];
  const commands = parallel ? backgroundCommands(parallelWorkflowProcesses(), [], true) : [];
  const groups = backgroundGroups({ rows, commands, sessions: [], chatName: "This chat", sessionId: SESSION });
  const read: TranscriptRead = () =>
    fails
      ? Promise.reject(new Error("acpmux did not answer"))
      : loads
        ? Promise.resolve(PAGE)
        : new Promise<never>(() => undefined);
  const pane = workflowPaneId({ sessionId: SESSION, runId: "wf_7c2e91", agentId: "a4" });
  return (
    <div className="acpmux-shell" style={{ height: "100%" }}>
      <BackgroundTasksPanel
        groups={groups}
        initialDrill={drill ? { agentId: pane, workflow: true } : undefined}
        workflow={{ sessionId: SESSION, chat: "This chat", connection: "connected", read }}
        onClearFinished={() => undefined}
        onExpand={() => undefined}
        onClose={() => undefined}
      />
    </div>
  );
}

export default componentEntry<Props>({
  id: "agent-pane.background-tasks-workflow",
  title: "Background tasks panel: a workflow",
  area: "Agent pane",
  pane: true,
  height: 560,
  widths: { narrow: 420, normal: 760 },
  covers: [
    "agent-session/acpmux/backgroundTasks/BackgroundTasksPanel.tsx",
    "agent-session/acpmux/backgroundTasks/backgroundTasks.ts",
  ],
  load: async () => GalleryWorkflowPanel,
  variants: {
    list: {
      note: "A running workflow's block: its agents that started are its tasks, the running one first, then the finished ones.",
      props: { drill: false, loads: true },
    },
    "parallel-commands": {
      note: "Two phases running at once, with the shell tasks the workflow's agents started: each sits under the agent that started it (Leo, 2026-11-05), and only the chat's own command is in the chat's group.",
      props: { drill: false, loads: true, parallel: true },
    },
    loading: {
      note: "A workflow agent opened before acpmux answered: its transcript mounts at once and says nothing while the first page is read (#62227, Leo 2026-11-27: \"unnecesssary message\").",
      props: { drill: true, loads: false },
    },
    transcript: {
      note: "The workflow agent's transcript once its first page lands: its prompt, thought, tool call and reply.",
      props: { drill: true, loads: true },
    },
    "transcript-still-loading": {
      note: "The transcript's reads keep failing: the pane asks again on its own, and past the deadline one quiet line says it is still loading, with no button.",
      props: { drill: true, loads: false, fails: true },
    },
  },
});
