import { INLINE_ATTACHMENT_MARK, type ComposerAttachment } from "./attachments";
import { WorktreeSetupLine } from "./worktreeSetup";

/// A prompt sent on a GitHub repository picked with This Mac (cmux#76281): it leaves the composer at once and the chat
/// shows it, with getting the repository ready (clone if none, then the chat's worktree) as its first step. It goes
/// to the agent, any harness, once that folder is the chat's (App.tsx `checkOutGitHubOnSend`).
export type HeldCloneDraft = { text: string; attachments: ComposerAttachment[]; repo: string };

/// The chat while its repository gets ready: the person's prompt as sent, then the step under way. A failure gives the
/// prompt back to the composer (the composer's Retry notice says why), so this never shows a failed state.
export function LocalCloneStart({ draft }: { draft: HeldCloneDraft }) {
  // The composer's inline chips stand in its text as marks: the bubble names them instead.
  const words = draft.text.split(INLINE_ATTACHMENT_MARK).join("").trim();
  const names = draft.attachments.map((item) => item.name).join(", ");
  return (
    <section className="acpmux-cloud-start acpmux-local-clone-start" data-state="starting" data-local-clone="">
      <div className="cv-user">
        <div className="ui-glass cv-user__bubble selectable">
          {words || names}
        </div>
      </div>
      <WorktreeSetupLine creating cloning={draft.repo} />
    </section>
  );
}
