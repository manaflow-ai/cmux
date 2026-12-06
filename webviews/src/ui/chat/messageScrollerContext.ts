import { createContext, useContext } from "react";
import type { ChatVirtualizerHandle, ScrollToIndexOptions } from "./useChatVirtualizer";

export type MessageScrollerContextValue = Readonly<{
  virtualizer: ChatVirtualizerHandle;
  scrollToMessage: (messageId: string, options?: ScrollToIndexOptions) => boolean;
  scrollToEnd: (options?: { behavior?: ScrollBehavior }) => void;
  isAtEnd: boolean;
  distanceFromEnd: number;
}>;

export const MessageScrollerContext = createContext<MessageScrollerContextValue | null>(null);

export function useMessageScroller(): MessageScrollerContextValue {
  const ctx = useContext(MessageScrollerContext);
  if (!ctx) {
    throw new Error("useMessageScroller must be used inside <MessageScrollerProvider>");
  }
  return ctx;
}
