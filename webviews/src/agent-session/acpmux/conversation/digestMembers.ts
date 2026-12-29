import type { AcpmuxRow } from "../model";
import { inboxThreadKey } from "./inboxNotice";

/// The ids a digest's lines open by: each message's row, and an inbox thread's line by its own key
/// (InboxNoticeCard.tsx `inboxThreadKey`), so a preview-only thread opens and reads its messages. A
/// batch inside it ("Received N messages", reports) keeps its own fold: it reveals its lines, then
/// each opens (Leo, 2026-11-02).
export function digestMembers(rows: readonly AcpmuxRow[]): string[] {
  const out: string[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const member = rows[i]!;
    if (member.laneNoticeBatch) continue;
    if (member.inboxThread) {
      out.push(inboxThreadKey(member.id, member.inboxThread.threadId));
      continue;
    }
    out.push(member.id);
    if (member.incoming?.kind === "inbox") {
      const threads = member.incoming.notice.threads;
      for (let j = 0; j < threads.length; j += 1) {
        out.push(inboxThreadKey(member.id, threads[j]!.threadId));
      }
    }
  }
  return out;
}
