// Out of ComposerChips.tsx so that component file exports only components (check:refresh-exports).
import { type AcpmuxSnapshot } from "../../../chat/transcript/model";
import { type NewChatModeBucket } from "../newChatMode";

/// The bucket a mode pick on this chat is remembered in (newChatMode.ts): Cloud's for Auto and a chat on a
/// Cloud machine, This Mac's for a chat this Mac runs, none for another machine's (its own daemon keeps it).
export function modeBucket(snapshot: AcpmuxSnapshot): NewChatModeBucket | undefined {
  const summary = snapshot.summary;
  if (snapshot.startsOnCloud === true || snapshot.cloudPicker === true || summary?.hostKind === "cloud") return "cloud";
  if (snapshot.origin === "remote" || snapshot.origin === "peer" || summary?.peer || summary?.host) return undefined;
  return "local";
}
