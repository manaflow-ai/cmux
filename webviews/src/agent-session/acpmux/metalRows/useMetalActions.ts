// What the buttons under the app's prompts and in its footers are drawn from (actions.ts), as the page's rows read it.
import { useContext, useMemo, useSyncExternalStore } from "react";
import { subscribeChatDisplay } from "../chatDisplay";
import { knownChiefFace, subscribeChiefFaces } from "../chiefFace";
import type { ActionTurns } from "../conversation/promptActions";
import { useReadAloud } from "../conversation/readAloud";
import { useTranscriptReadOnly } from "../conversation/readOnly";
import { useTranscriptChief } from "../conversation/sentFrom";
import { TurnActionsContext } from "../conversation/turnActions";
import { useBookmarks } from "../threadMinimap/bookmarks";
import { markedSession } from "../threadMinimap/promptMarks";
import type { MetalActions } from "./actions";
import type { EditBox } from "./useEditing";

/// The transcript's look can hide every message's time.
const showsTimes = () => document.documentElement.dataset.transcriptTimestamps !== "off";

export function useMetalActions(
  sessionId: string | undefined,
  forks: ActionTurns["forks"],
  editing: EditBox | undefined,
): MetalActions {
  const { edit, promptTurns } = useContext(TurnActionsContext);
  const readOnly = useTranscriptReadOnly();
  const session = readOnly ? undefined : markedSession(sessionId);
  const { marks: on } = useBookmarks(session);
  const reading = useReadAloud();
  const times = useSyncExternalStore(subscribeChatDisplay, showsTimes, () => true);
  const edits = edit?.seqs;
  const turns = useMemo(() => ({ edits, turns: promptTurns, forks }), [edits, promptTurns, forks]);
  const marks = useMemo(() => (session ? { session, on } : undefined), [session, on]);
  const chiefId = useTranscriptChief();
  const face = useSyncExternalStore(subscribeChiefFaces, () => (readOnly ? undefined : knownChiefFace(chiefId)));
  const chief = useMemo(() => ({ id: chiefId, face }), [chiefId, face]);
  return useMemo(
    () => ({ turns, marks, reading, times, editing, chief }),
    [turns, marks, reading, times, editing, chief],
  );
}
