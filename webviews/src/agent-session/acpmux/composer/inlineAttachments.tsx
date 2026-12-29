// Prompt attachments are ID-bound editor atoms: paste/drop inserts pending IDs at the caret and
// resolution fills the same node. Delete removes the payload, undo restores it, moves keep text
// order. Settings can draw them in the strip without rewriting the draft or sent order.
import { type ReactNode, type RefObject, useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal, flushSync } from "react-dom";
import {
  type ComposerAttachment,
  type DroppedKind,
  inlineTokenIds,
  inlineCopyParent,
  orderedByMarks,
} from "../attachments";
import type { MarkdownFieldHandle } from "../MarkdownField";
import type { PendingAttachment } from "./attachmentIntakeModel";
import { reordered } from "./stripReorder";
import { TILE_SHAPE_EVENT } from "./fieldGrowthEvent";
import { InlineChip } from "./InlineChip";

type Options = {
  field: RefObject<MarkdownFieldHandle | null>;
  scope?: string;
  /// The prompt's markdown as the composer holds it.
  text: string;
  attachments: readonly ComposerAttachment[];
  attachmentsRef: RefObject<ComposerAttachment[]>;
  setAttachments(update: (current: ComposerAttachment[]) => ComposerAttachment[]): void;
  pending: readonly PendingAttachment[];
  /// A pending chip's cancel (attachmentIntake.tsx).
  cancel(id: string): void;
  /// Re-reads a cancelled loading chip's file under its id (attachmentIntake.tsx `revive`).
  revive(id: string): boolean;
  expand(id: string): void;
  /// Sends a pasted chip as a .txt file (composer/pastedChips.ts `keepAsFile`); unset, the chip
  /// offers only Expand.
  keepFile?(id: string): void;
  /// Whether a paste or drop now places its content in the text (not in shell mode).
  placing(): boolean;
  /// Codex chat: a PDF's chip says it goes as a file (attachmentIntake.tsx PdfAttachmentChip).
  codex?: boolean;
  /// Per id, why a staged image's original failed to upload; it is retried, and the chip says so
  /// once it persists, like the strip's (attachmentIntake.tsx `originalFailures`).
  originalFailures?: Readonly<Record<string, string>>;
};

function hasSetEntries(set: ReadonlySet<string>): boolean {
  return set.size > 0;
}

export function useInlineAttachments(options: Options) {
  const live = useRef(options);
  useLayoutEffect(() => {
    live.current = options;
  });
  /// The markdown last seen, from an edit or from outside: what the next edit changed.
  const seen = useRef(options.text);
  /// Attachments removed from the text or strip, by id, for undo or pasting their node back.
  const removed = useRef(new Map<string, ComposerAttachment>());
  /// Placeholders this composer placed, until each becomes a chip or is gone.
  const placed = useRef(new Set<string>());
  /// Placed placeholders a committed render has drawn as loading. Only these can have ended: a
  /// fresh one is in no render's `pending`, so a late effect of an earlier render never removes its
  /// node (composer-attach-no-jump: a second quick paste lost its caret place).
  const drawnLoading = useRef(new Set<string>());
  const markPlaced = (id: string) => {
    placed.current.add(id);
    drawnLoading.current.delete(id);
  };
  /// Placeholders whose node an edit removed while loading; undo brings each back loading.
  const cancelled = useRef(new Set<string>());
  /// Attachments sent with a prompt: undoing the send's clear restores nodes with nothing to draw,
  /// so they leave again. One the host puts back (refusal, Edit on a failed prompt) is ours again.
  const sentIds = useRef(new Set<string>());
  /// From a send until its clear finishes (same task): the clear removes the text's nodes, and a
  /// still-uploading file holds the send (useSendWhenAttached) and is never cancelled by it. Only
  /// the person's own edit cancels one (review of #26667).
  const clearing = useRef(false);
  /// Placeholders brought while the text could not take them (shell mode, editor not made); each
  /// enters the text, still loading, as soon as it can, so its read result fills that place (`ready`).
  const deferred = useRef(new Set<string>());
  /// Placeholders the last commit drew, by id; one now an attachment finished loading.
  const loading = useRef<ReadonlySet<string>>(new Set());
  useLayoutEffect(() => {
    removed.current.clear();
    placed.current.clear();
    cancelled.current.clear();
    sentIds.current.clear();
    deferred.current.clear();
  }, [options.scope]);
  const [views, setViews] = useState<ReadonlyMap<string, HTMLElement>>(() => new Map());

  const keep = (attachment: ComposerAttachment) => {
    removed.current.delete(attachment.id);
    removed.current.set(attachment.id, attachment);
  };

  const sourceFor = (id: string): ComposerAttachment | undefined => {
    let parent: string | undefined = id;
    while (parent !== undefined) {
      const found =
        live.current.attachmentsRef.current.find((item) => item.id === parent) ?? removed.current.get(parent);
      if (found) return found;
      parent = inlineCopyParent(parent);
    }
    return undefined;
  };
  const known = (id: string) =>
    placed.current.has(id) ||
    cancelled.current.has(id) ||
    live.current.pending.some((chip) => chip.id === id) ||
    sourceFor(id) !== undefined;
  /// Attachments placed in the text: the editor's own nodes, never typed or pasted token-shaped
  /// text (review of #26667); read from `markdown` before the editor exists. `all` includes nodes
  /// of unknown ids.
  const placedIn = (markdown: string, all = false) => {
    const ids = live.current.field.current?.inlineIds();
    if (!ids) return inlineTokenIds(markdown, all ? undefined : known);
    return all ? ids : ids.filter(known);
  };
  /// By id, the nodes in the text after the last edit or outside value.
  const placedNow = useRef<string[]>([]);

  // An outside value (chat draft, send's clear) is not an edit: nothing is removed, attachments
  // come with it (keptAttachments.ts).
  useLayoutEffect(() => {
    seen.current = options.text;
    placedNow.current = placedIn(options.text, true);
  }, [options.text]);

  // A placeholder that ended with no chip of its id (image sent as a file link) leaves the text;
  // one that became its chip belongs to the chip.
  useEffect(() => {
    if (placed.current.size === 0) return;
    const { field } = live.current;
    // This render's own lists: the effect may run after a later paste placed a new placeholder.
    const { pending, attachments } = options;
    let pendingIds: Set<string> | undefined;
    let attachmentIds: Set<string> | undefined;
    if (placed.current.size > 1) {
      pendingIds = new Set<string>();
      for (let i = 0; i < pending.length; i += 1) pendingIds.add(pending[i]!.id);
      attachmentIds = new Set<string>();
      for (let i = 0; i < attachments.length; i += 1) attachmentIds.add(attachments[i]!.id);
    }
    for (const id of placed.current) {
      const isPending = pendingIds ? pendingIds.has(id) : pending.some((chip) => chip.id === id);
      if (isPending) {
        drawnLoading.current.add(id);
        continue;
      }
      const chip = attachmentIds ? attachmentIds.has(id) : attachments.some((attachment) => attachment.id === id);
      if (!chip && !drawnLoading.current.has(id)) continue;
      placed.current.delete(id);
      drawnLoading.current.delete(id);
      if (!chip) field.current?.removeInline(id);
    }
  }, [options.pending, options.attachments]);
  /// Whether `id` went with a prompt and was not put back.
  const isSent = (id: string) =>
    sentIds.current.has(id) && !live.current.attachmentsRef.current.some((attachment) => attachment.id === id);

  const [api] = useState(() => ({
    /// A paste or drop of `chips` inserts each at the caret, any kind, so the prompt reads as written
    /// (attachmentIntake.tsx `place`). One rule for all kinds (test/composer-attachment-placement-one-rule.test.tsx).
    /// Where the caret cannot take them (code block), or `start` (a chip with no caret, e.g. a Pasted
    /// text chip kept as a file), they go at the prompt start, never the strip.
    place(chips: readonly PendingAttachment[], kind: DroppedKind | undefined, start = false) {
      const { placing, field } = live.current;
      const ids = chips.map((chip) => chip.id);
      if (!ids.length) return;
      if (!placing() || !field.current?.inlineIds()) {
        for (const id of ids) deferred.current.add(id);
        return;
      }
      for (const id of ids) markPlaced(id);
      // A paste replaces the selection like pasted text; a drop or pick replaces nothing.
      const went =
        (!start && field.current?.insertInline(ids, kind === "paste")) ||
        field.current?.insertInline(ids, false, "start");
      if (!went) for (const id of ids) placed.current.delete(id);
    },
    ready() {
      const { attachments, pending, field, placing } = live.current;
      if (!placing()) return;
      const hasDeferred = hasSetEntries(deferred.current);
      if (attachments.length === 0 && !hasDeferred) return;
      const marks = new Set(placedIn(field.current?.value() ?? seen.current));
      const orphans: string[] = [];
      const ids: string[] = [];
      // A read ending after its placeholder lost its node (outside value, e.g. chat draft or carried
      // prompt during a slow read like video) goes at the prompt start: not at the caret among words
      // typed meanwhile (Leo, 2026-11-09: "when it actually loads, it gets smashed in between text that you
      // were typing"), nor the strip (Leo, 2026-11-09: "This one went above the whole thing. It's in, like, the special attachment
      // zone. But we didn't say to do that.").
      for (let i = 0; i < attachments.length; i += 1) {
        const id = attachments[i]!.id;
        if (marks.has(id) || removed.current.has(id)) continue;
        if (loading.current.has(id) && !deferred.current.has(id)) orphans.push(id);
        else ids.push(id);
      }
      // Placeholders that waited for the text now enter it, still loading.
      const waiting: string[] = [];
      if (hasDeferred) {
        const hasInlineIds = Boolean(field.current?.inlineIds());
        let pendingIds: Set<string> | undefined;
        let waitingSet: Set<string> | undefined;
        if (pending.length > 0) {
          pendingIds = new Set<string>();
          for (let i = 0; i < pending.length; i += 1) {
            const id = pending[i]!.id;
            pendingIds.add(id);
            if (hasInlineIds && deferred.current.has(id) && !marks.has(id)) {
              waiting.push(id);
              ids.push(id);
              if (!waitingSet) waitingSet = new Set<string>();
              waitingSet.add(id);
            }
          }
        }
        for (const id of deferred.current) {
          if (waitingSet?.has(id) || !pendingIds?.has(id)) deferred.current.delete(id);
        }
      }
      if (orphans.length) field.current?.insertInline(orphans, false, "start");
      if (!ids.length) return;
      for (let i = 0; i < waiting.length; i += 1) markPlaced(waiting[i]!);
      // At the caret, else (code block) the prompt start.
      if (!field.current?.insertInline(ids) && !field.current?.insertInline(ids, false, "start")) {
        for (let i = 0; i < waiting.length; i += 1) placed.current.delete(waiting[i]!);
      }
    },
    /// An edit changed the prompt (MarkdownField `onChange`) to `markdown`.
    edited(markdown: string) {
      seen.current = markdown;
      const nodes = placedIn(markdown, true);
      if (sentIds.current.size > 0 && nodes.length > 0) {
        let stale: string[] | undefined;
        for (let i = 0; i < nodes.length; i += 1) {
          const id = nodes[i]!;
          if (isSent(id)) {
            if (!stale) stale = [];
            stale.push(id);
          }
        }
        // After the edit's render: the field is still dispatching it.
        if (stale) {
          const staleIds = stale;
          queueMicrotask(() => {
            for (let i = 0; i < staleIds.length; i += 1) {
              const id = staleIds[i]!;
              if (isSent(id)) live.current.field.current?.removeInline(id);
            }
          });
        }
      }
      const prevNodes = placedNow.current;
      placedNow.current = nodes;
      if (prevNodes.length === 0 && nodes.length === 0) return;
      const was: string[] = [];
      for (let i = 0; i < prevNodes.length; i += 1) {
        const id = prevNodes[i]!;
        if (known(id)) was.push(id);
      }
      const now: string[] = [];
      for (let i = 0; i < nodes.length; i += 1) {
        const id = nodes[i]!;
        if (known(id)) now.push(id);
      }
      if (!was.length && !now.length) return;
      const kept = new Set(now);
      const had = new Set(was);
      const gone = new Set<string>();
      for (let i = 0; i < was.length; i += 1) {
        const id = was[i]!;
        if (!kept.has(id)) gone.add(id);
      }
      const came: string[] = [];
      for (let i = 0; i < now.length; i += 1) {
        const id = now[i]!;
        if (!had.has(id)) came.push(id);
      }
      const { setAttachments, attachmentsRef, pending, cancel } = live.current;
      if (!clearing.current && gone.size > 0) {
        let pendingIds: Set<string> | undefined;
        if (pending.length > 0) {
          pendingIds = new Set<string>();
          for (let i = 0; i < pending.length; i += 1) pendingIds.add(pending[i]!.id);
        }
        for (const id of gone) {
          if (placed.current.delete(id) || pendingIds?.has(id)) {
            cancelled.current.add(id);
            cancel(id);
          }
        }
      }
      // Undoing a loading chip's deletion re-reads it under its id; one whose file is not kept leaves
      // the text, never an empty atom.
      for (let i = 0; i < came.length; i += 1) {
        const id = came[i]!;
        if (!cancelled.current.delete(id) || sourceFor(id)) continue;
        if (live.current.revive(id)) markPlaced(id);
        else queueMicrotask(() => live.current.field.current?.removeInline(id));
      }
      if (gone.size > 0) {
        const currentAttachments = attachmentsRef.current;
        for (let i = 0; i < currentAttachments.length; i += 1) {
          const attachment = currentAttachments[i]!;
          if (gone.has(attachment.id)) keep(attachment);
        }
      }
      const update = (current: ComposerAttachment[]) => {
        let next = gone.size ? current.filter((attachment) => !gone.has(attachment.id)) : current;
        if (came.length > 0) {
          const existingIds = new Set<string>();
          for (let i = 0; i < next.length; i += 1) existingIds.add(next[i]!.id);
          let copied = next !== current;
          for (let i = 0; i < came.length; i += 1) {
            const id = came[i]!;
            if (existingIds.has(id)) continue;
            // Undo or cut-paste: same attachment. A copy beside its original gets a copy under the node's id.
            const source = sourceFor(id);
            if (source) {
              if (!copied) {
                next = next.slice();
                copied = true;
              }
              next.push({ ...source, id });
              existingIds.add(id);
            }
          }
        }
        return orderedByMarks(next, now);
      };
      attachmentsRef.current = update(attachmentsRef.current);
      setAttachments(update);
    },
    /// A strip chip's ×: its node leaves the text too.
    remove(id: string) {
      const { attachmentsRef, setAttachments, field } = live.current;
      const attachment = attachmentsRef.current.find((each) => each.id === id);
      if (attachment) keep(attachment);
      attachmentsRef.current = attachmentsRef.current.filter((each) => each.id !== id);
      setAttachments((current) => current.filter((each) => each.id !== id));
      field.current?.removeInline(id);
    },
    /// Cancelling a loading chip in the strip removes its text place too.
    cancel(id: string) {
      placed.current.delete(id);
      live.current.cancel(id);
      live.current.field.current?.removeInline(id);
    },
    /// A strip drag also reorders the attachments placed in the text.
    reorder(id: string, index: number) {
      const { attachmentsRef, setAttachments, field } = live.current;
      const next = reordered(attachmentsRef.current, id, index);
      attachmentsRef.current = next;
      setAttachments(() => next);
      const inText = new Set(placedIn(seen.current));
      if (inText.size > 1)
        field.current?.orderInline(next.filter((each) => inText.has(each.id)).map((each) => each.id));
    },
    /// Sent attachments are gone for good, no undo. The send's clear follows in the same task
    /// (Composer.tsx `clear`).
    sent(ids: Iterable<string>) {
      for (const id of ids) {
        removed.current.delete(id);
        placed.current.delete(id);
        sentIds.current.add(id);
      }
      clearing.current = true;
      queueMicrotask(() => {
        clearing.current = false;
      });
    },
    /// Opens a pasted chip; stable across renders so chips stay still while typing (InlineChip is
    /// memoized). Kept first so undoing restores its text too.
    expand: (id: string) => {
      const attachment = live.current.attachmentsRef.current.find((each) => each.id === id);
      if (attachment) keep(attachment);
      live.current.expand(id);
    },
    /// Sends a pasted chip as a .txt file; kept first, like open, so undo restores its text too.
    keepFile: (id: string) => {
      const attachment = live.current.attachmentsRef.current.find((each) => each.id === id);
      if (attachment) keep(attachment);
      live.current.keepFile?.(id);
    },
    known,
    /// Attachments in the text, from `markdown` (host's value) plus this composer's placeholders whose
    /// node the editor holds but the host may not show yet. A new chip is the text's at once, never
    /// drawn in the strip for a frame (Leo, 2026-11-07: "it pasted above the original picture, which would, like, extend
    /// the composer"). One whose node an outside value removed (command clear) returns to the strip.
    inText(markdown: string): ReadonlySet<string> {
      // Field nodes are where the person sees attachments: every known one with a node is in the text,
      // even if the markdown lacks its token yet. Leo, 2026-11-27, inline view: "did we fix that inline + top isn't the thing that gets displayed
      // when you select inline?" A pasted image whose placeholder became its chip also drew in the row
      // above when read from a value without its token.
      const ids = new Set(inlineTokenIds(markdown, known));
      for (const id of live.current.field.current?.inlineIds() ?? []) if (known(id)) ids.add(id);
      return ids;
    },
    /// The field reports its nodes' elements in a microtask (MarkdownField `tellInlineViews`); chips
    /// draw before that frame paints, so a placeholder shows in the paste's own frame
    /// (composer-paste-instant.test.tsx).
    onInlineViews: (next: ReadonlyMap<string, HTMLElement>) => flushSync(() => setViews(next)),
  }));

  useLayoutEffect(() => {
    for (const attachment of options.attachments) sentIds.current.delete(attachment.id);
    api.ready();
  }, [options.attachments, api]);
  // After `ready`, which reads the previous commit's placeholders.
  useLayoutEffect(() => {
    loading.current = new Set(options.pending.map((chip) => chip.id));
  }, [options.pending]);
  // Also when placing starts (strip switched to inline, shell mode ended): additions meanwhile
  // enter the text. Read after commit, not in render: a consumer's `placing` may use state declared
  // after this hook.
  const placingWas = useRef<boolean | undefined>(undefined);
  useLayoutEffect(() => {
    const now = live.current.placing();
    if (now === placingWas.current) return;
    placingWas.current = now;
    if (now) api.ready();
  });

  // Each tile's rendered shape: a changed or new one makes the field move to its new height this
  // commit (fieldGrowth.ts TILE_SHAPE_EVENT), before layout.
  const shapes = useRef(new Map<string, string>());
  useLayoutEffect(() => {
    if (views.size === 0) {
      if (shapes.current.size > 0) shapes.current = new Map();
      return;
    }
    let pendingById: Map<string, PendingAttachment> | undefined;
    let attachmentIds: Set<string> | undefined;
    if (views.size > 1) {
      pendingById = new Map<string, PendingAttachment>();
      for (let i = 0; i < options.pending.length; i += 1) {
        const chip = options.pending[i]!;
        if (!pendingById.has(chip.id)) pendingById.set(chip.id, chip);
      }
      attachmentIds = new Set<string>();
      for (let i = 0; i < options.attachments.length; i += 1) attachmentIds.add(options.attachments[i]!.id);
    }
    let changed: HTMLElement | undefined;
    const next = new Map<string, string>();
    for (const [id, dom] of views) {
      const pending = pendingById ? pendingById.get(id) : options.pending.find((chip) => chip.id === id);
      const ready = attachmentIds
        ? attachmentIds.has(id)
        : options.attachments.some((attachment) => attachment.id === id);
      const size = pending?.size ? `${pending.size.width}x${pending.size.height}` : "";
      const shape = `${ready}|${pending ? `${pending.sizing ?? false}|${pending.failed ?? ""}|${size}` : "none"}`;
      next.set(id, shape);
      const before = shapes.current.get(id);
      // New tiles count too: a node swap (placeholder to attachment) has the field follow before the
      // new tile draws.
      if (before !== shape) changed = dom;
    }
    shapes.current = next;
    if (!changed) return;
    // The tile's own window builds the event so tiles in another document (test DOM) work.
    const Custom = changed.ownerDocument.defaultView?.CustomEvent ?? CustomEvent;
    changed.dispatchEvent(new Custom(TILE_SHAPE_EVENT, { bubbles: true }));
  }, [views, options.pending, options.attachments]);

  let chips: ReactNode = null;
  if (views.size > 0) {
    let attachmentById: Map<string, ComposerAttachment> | undefined;
    let pendingById: Map<string, PendingAttachment> | undefined;
    if (views.size > 1) {
      attachmentById = new Map<string, ComposerAttachment>();
      for (let i = 0; i < options.attachments.length; i += 1) {
        const attachment = options.attachments[i]!;
        if (!attachmentById.has(attachment.id)) attachmentById.set(attachment.id, attachment);
      }
      pendingById = new Map<string, PendingAttachment>();
      for (let i = 0; i < options.pending.length; i += 1) {
        const chip = options.pending[i]!;
        if (!pendingById.has(chip.id)) pendingById.set(chip.id, chip);
      }
    }
    const portals: ReactNode[] = [];
    for (const [id, dom] of views) {
      portals.push(
        createPortal(
          <InlineChip
            id={id}
            attachment={
              attachmentById ? attachmentById.get(id) : options.attachments.find((attachment) => attachment.id === id)
            }
            pending={pendingById ? pendingById.get(id) : options.pending.find((chip) => chip.id === id)}
            onRemove={api.remove}
            onCancel={api.cancel}
            onExpand={api.expand}
            {...(options.keepFile ? { onKeepFile: api.keepFile } : {})}
            codex={options.codex ?? false}
            originalFailed={options.originalFailures?.[id]}
          />,
          dom,
          id,
        ),
      );
    }
    chips = portals;
  }
  return { ...api, chips };
}
