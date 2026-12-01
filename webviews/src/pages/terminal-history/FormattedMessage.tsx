import { AgentMessageBody } from "../../shared-pane/acpmux/conversation/AgentMessageBody";
import { GuestActionsBoundary } from "../../shared-pane/acpmux/conversation/GuestActionsBoundary";

/** The chat's own Markdown renderer and read-only action contexts, loaded on a formatted turn. */
export default function FormattedMessage({ text, at }: { text: string; at?: number }) {
  return (
    <GuestActionsBoundary>
      <AgentMessageBody text={text} messageAt={at} plainCode />
    </GuestActionsBoundary>
  );
}
