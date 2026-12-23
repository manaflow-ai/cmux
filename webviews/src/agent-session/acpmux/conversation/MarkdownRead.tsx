import { useContext, useLayoutEffect, useRef } from "react";
import { useMessageScope } from "../chips/messageScope";
import { ReferenceScopeContext } from "./bareReferences";
import type { DrawnMarkdown, TakeMarkdown } from "./markdownReads";

/// Hands the `Markdown` it stands in to `take`, before its row is read (metalRows/CapturedRow.tsx).
export function MarkdownRead({ take, drawn }: { take: TakeMarkdown; drawn: Omit<DrawnMarkdown, "place"> }) {
  const scope = useContext(ReferenceScopeContext);
  const message = useMessageScope();
  const mark = useRef<HTMLSpanElement>(null);
  useLayoutEffect(() => {
    const markdown = mark.current?.parentElement;
    if (markdown) take(markdown, { ...drawn, place: { scope, ...(message && { message: true, host: message.host }) } });
  });
  return <span ref={mark} hidden />;
}
