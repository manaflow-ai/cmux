import { memo } from "react";
import { RenderInlineToolCall } from "../conversation/RenderInline";
import { canRender } from "../conversation/renderCardModel";
import { type RowProps } from "./rowProps";

/// An ended turn's render call, live in the reply (conversation/RenderInline.tsx).
export const RenderRow = memo(
  function RenderRow({ row }: RowProps) {
    const tool = row.items?.[0]?.tool;
    return tool && canRender() ? <RenderInlineToolCall tool={tool} /> : null;
  },
  (a, b) => a.row.id === b.row.id && a.row.version === b.row.version,
);
