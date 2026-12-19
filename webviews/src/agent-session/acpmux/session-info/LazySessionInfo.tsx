// The web Session Info panel and sections, drawn from code loaded on demand (sessionInfoLoader.ts).
import type { ComponentProps } from "react";
import { loadedSessionInfo, type SessionInfoModule } from "./sessionInfoLoader";

// Drawn only once `useSessionInfoLoaded` is true (SessionInfoPresence), so the code is here.
export function LazySessionInfoPanel(props: ComponentProps<SessionInfoModule["MemoSessionInfoPanel"]>) {
  const { MemoSessionInfoPanel } = loadedSessionInfo()!;
  return <MemoSessionInfoPanel {...props} />;
}

export function LazySessionInfoSections(props: ComponentProps<SessionInfoModule["MemoSessionInfoSections"]>) {
  const { MemoSessionInfoSections } = loadedSessionInfo()!;
  return <MemoSessionInfoSections {...props} />;
}
