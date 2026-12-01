// A background command's body: the chat's own Shell block (conversation/ShellBlock.tsx: the `$` prompt
// and the command's words in their colours, an eight-line output box that follows a running command,
// Wrap and Copy on hover). A command that has printed nothing shows its command alone, with no filler
// line. The composer hat's expanded row draws it (subagents/BackgroundTaskTail.tsx); the Background
// tasks panel sets the same Shell block on its list's grid (BackgroundTasksPanel.tsx CommandItem).
// The output comes from the reader the hat already polls (conversation/backgroundTaskOutput.ts
// `useLiveBackgroundTaskOutput`): it reads only while the body is open and the page shows, and stops
// when the row closes or unmounts.
import type { ReactNode } from "react";
import { useLiveBackgroundTaskOutput } from "../../../chat/transcript/conversation/backgroundTaskOutput";
import { ShellBlock } from "../../../chat/transcript/conversation/ShellBlock";
import "./backgroundTaskCard.css";

/// The command and its latest output as the chat's Shell block, with `foot` (the surface's own last
/// line) under it. Reads only while `open`; with `readOutput` false (a host that cannot read it) it
/// shows the command alone.
export function BackgroundTaskBody({
  command,
  toolCallId,
  processId,
  open,
  readOutput = true,
  foot,
}: {
  command: string;
  toolCallId?: string;
  processId?: string;
  open: boolean;
  readOutput?: boolean;
  foot?: ReactNode;
}) {
  const read = useLiveBackgroundTaskOutput(toolCallId, processId, open && readOutput);
  return (
    <div className="acpmux-bg-card__body-inner" data-running={read.running || undefined}>
      <ShellBlock
        command={command}
        output={readOutput ? read.output : undefined}
        cut={read.cut}
        exitCode={read.exitCode}
        live={read.running}
        whole
        footer={foot}
      />
    </div>
  );
}
