// The folder trust question as the chat's bottom stack draws it (App.tsx `trustFold`): open, or
// folding out once answered.
import { useState } from "react";
import { useFold, type Fold } from "./conversation/fold";
import type { FolderTrustAsk } from "./useFolderTrustAsk";

/// The question stands: asked, failed, another machine's to answer, or answered Don't trust (that
/// card stays, with its Undo).
function trustAskOpen(ask: FolderTrustAsk | undefined): boolean {
  return ask !== undefined && (ask.state !== "decided" || ask.level === "untrusted");
}

/// The trust question the bottom stack draws. An answered one folds out on the fold's clock
/// (conversation/fold.ts): while its ink leaves, `shown` is the last question, drawn inert.
///
/// It folds out only where it stood open. `chat` is `useFolderTrustAsk().chat`; when the question
/// closes in the render `chat` changes in (a chat adopts the New Tab page that asked, the page
/// switches chats), it was another chat's and goes in that render, with no fold. Before, a spare
/// New Tab page that asked about the folder of the chat then on screen, adopted by the next chat,
/// drew that question once more above the adopted chat's composer for the length of the fade.
///
/// `open` is whether the page draws the question now (App.tsx: `trustQuestionDrawn`, which also waits
/// for a prompt sent under an open question); by default, whether the question stands.
export function useTrustFold(
  ask: FolderTrustAsk | undefined,
  chat: string,
  open: boolean = trustAskOpen(ask),
): { open: boolean; shown: FolderTrustAsk | undefined; fold: Fold } {
  // The last open question and the chat it stood on. State, set while a question is open, so a
  // page with none never renders again for it; a ref would be read during render.
  const [last, setLast] = useState({ ask: open ? ask : undefined, chat });
  let was = last;
  if (open && (last.ask !== ask || last.chat !== chat)) {
    was = { ask, chat };
    setLast(was);
  }
  const here = was.chat === chat;
  const fold = useFold(open, () => !open && here, false);
  const shown = open ? ask : here ? was.ask : undefined;
  // `present` follows what is drawn: a fold the hook began before the chat changed draws nothing here.
  return { open, shown, fold: { present: fold.present && shown !== undefined, ref: fold.ref } };
}
