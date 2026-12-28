import type { Fragment, Node as ProseNode } from "@milkdown/kit/prose/model";
import type { EditorState, Transaction } from "@milkdown/kit/prose/state";
import { ReplaceAroundStep, ReplaceStep } from "@milkdown/kit/prose/transform";
import { INLINE_NODE } from "./inlineNode";

/// Tracks whether a ProseMirror document holds any `inline_attachment` node without scanning the
/// whole document or DOM on plain-text keystrokes. Schemas without `INLINE_NODE` (minimal unit
/// test fixtures that inject synthetic `[data-inline-attachment]` spans) stay `active: false` so
/// callers preserve their DOM-scanning fallback.
export type InlineAttachmentPresence = {
  readonly active: boolean;
  readonly hasInline: boolean;
  readonly dirty: boolean;
};

const INACTIVE: InlineAttachmentPresence = { active: false, hasInline: true, dirty: true };
const CLEAN_EMPTY: InlineAttachmentPresence = { active: true, hasInline: false, dirty: false };

function fragmentHasInline(content: Fragment): boolean {
  let found = false;
  content.descendants((node) => {
    if (found) return false;
    if (node.type.name === INLINE_NODE) {
      found = true;
      return false;
    }
    return !node.isLeaf;
  });
  return found;
}

export function initInlineAttachmentPresence(doc: ProseNode): InlineAttachmentPresence {
  if (!doc.type.schema.nodes[INLINE_NODE]) return INACTIVE;
  const hasInline = fragmentHasInline(doc.content);
  return hasInline ? { active: true, hasInline: true, dirty: true } : CLEAN_EMPTY;
}

export function applyInlineAttachmentPresence(
  tr: Transaction,
  previous: InlineAttachmentPresence,
  nextState: EditorState,
): InlineAttachmentPresence {
  if (!previous.active) return INACTIVE;
  if (!tr.docChanged) {
    return previous.dirty ? { active: true, hasInline: previous.hasInline, dirty: false } : previous;
  }
  if (!previous.hasInline) {
    let mayHaveAdded = false;
    for (const step of tr.steps) {
      if (step instanceof ReplaceStep || step instanceof ReplaceAroundStep) {
        if (fragmentHasInline(step.slice.content)) {
          mayHaveAdded = true;
          break;
        }
      } else {
        mayHaveAdded = true;
        break;
      }
    }
    if (!mayHaveAdded) return previous.dirty ? CLEAN_EMPTY : previous;
  }
  const hasInline = fragmentHasInline(nextState.doc.content);
  return { active: true, hasInline, dirty: true };
}
