import { useId, useLayoutEffect, useReducer, useRef } from "react";
import { usePopupHost } from "./UiProvider";
import type { AnchorBox } from "./popupHost";
import { nativePopupRows, type NativePopupEvent, type NativePopupModel, type NativePopupRow } from "./popupProtocol";
import { NativePopupEventFence } from "./nativePopupEvents";
import { onVisualViewport } from "./visualViewportBox";

export type { NativePopupEvent, NativePopupModel, NativePopupRow } from "./popupProtocol";

/** The generated model travels directly to AppKit; no mounted or hidden DOM rows. */
export interface NativePopupTransport {
  show(model: NativePopupModel): Promise<unknown>;
  update(model: NativePopupModel): void;
  hide(id: string, revision: number): void;
  listen(listener: (event: NativePopupEvent) => void): () => void;
}

export type NativePopupDescription = Omit<NativePopupModel, "schemaVersion" | "id" | "revision" | "anchor">;

export interface NativePopupOptions {
  open: boolean;
  model: NativePopupDescription;
  anchor: () => AnchorBox | null;
  onEvent(event: NativePopupEvent): void;
  onDismiss(reason?: string): void;
}

/** Native owns focus, keyboard, rendering and dismiss; callbacks only update domain state. */
export function useNativePopup(options: NativePopupOptions): { available: boolean } {
  const transport = usePopupHost()?.native;
  const id = `popup-${useId()}`;
  const latest = useRef(options);
  useLayoutEffect(() => {
    latest.current = options;
  });
  const revision = useRef(0);
  const openingRevision = useRef(0);
  const shown = useRef(false);
  const editSequences = useRef(new Map<string, { received: number; value: string | undefined; applied: number }>());
  const eventFence = useRef(new NativePopupEventFence());
  const [acknowledgment, acknowledge] = useReducer((value: number) => value + 1, 0);
  const serialized = JSON.stringify(options.model);

  useLayoutEffect(() => {
    if (!transport || !options.open) return;
    const revisionAtMount = revision;
    const stop = transport.listen((event) => {
      if (event.popupId !== id) return;
      if (event.type === "dismiss") {
        if (event.revision < openingRevision.current || event.revision > revision.current) return;
        // The native popup is gone: a later model change must show it again, not update it.
        shown.current = false;
        latest.current.onDismiss(event.reason);
      } else {
        if (event.revision < openingRevision.current || event.revision > revision.current) return;
        if (!eventFence.current.accepts(event)) return;
        if (event.editSequence !== undefined) {
          if (!event.id || !Number.isSafeInteger(event.editSequence) || event.editSequence < 0) return;
          const prior = editSequences.current.get(event.id);
          if (event.editSequence <= (prior?.received ?? -1)) return;
          editSequences.current.set(event.id, {
            received: event.editSequence,
            value: event.value,
            applied: prior?.applied ?? 0,
          });
          acknowledge();
        }
        latest.current.onEvent(event);
      }
    });
    return () => {
      stop();
      shown.current = false;
      transport.hide(id, revisionAtMount.current);
    };
  }, [transport, options.open, id]);

  useLayoutEffect(() => {
    if (!transport || !options.open) return;
    const anchor = latest.current.anchor();
    if (!anchor) {
      // A popup already on screen must not outlive its anchor at the old position.
      if (shown.current) {
        shown.current = false;
        transport.hide(id, revision.current);
        latest.current.onDismiss("anchor-gone");
      }
      return;
    }
    if (!shown.current) {
      editSequences.current.clear();
      eventFence.current.reset();
    }
    // Where the anchor shows under a trackpad pinch (visualViewportBox.ts), so the App's popup opens
    // beside it on the zoomed page. A virtual anchor (a pointer) has no document: the page's own window.
    const view = ("ownerDocument" in anchor ? (anchor as Element).ownerDocument?.defaultView : undefined) ?? window;
    const rect = onVisualViewport(anchor.getBoundingClientRect(), view);
    const model: NativePopupModel = {
      ...withEditSequences(latest.current.model, editSequences.current),
      schemaVersion: 1,
      id,
      revision: ++revision.current,
      anchor: { left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom },
    };
    eventFence.current.update(model);
    if (shown.current) transport.update(model);
    else {
      shown.current = true;
      openingRevision.current = model.revision;
      void transport.show(model).then((reply) => {
        if (openingRevision.current !== model.revision || !shown.current) return;
        if ((reply as { shown?: boolean } | undefined)?.shown !== true) {
          shown.current = false;
          // The host never drew it (an older host, a mock client): the owner may fall back.
          latest.current.onDismiss("refused");
        }
      });
    }
  }, [transport, options.open, serialized, acknowledgment, id]);

  return { available: transport !== undefined };
}

function withEditSequences(
  model: NativePopupDescription,
  sequences: Map<string, { received: number; value: string | undefined; applied: number }>,
): NativePopupDescription {
  const liveFields = new Set<string>();
  if (model.search) liveFields.add(model.search.id);
  const collect = (items: NativePopupRow[]) => {
    for (let i = 0; i < items.length; i += 1) {
      const row = items[i]!;
      if (row.kind === "textField") liveFields.add(row.id);
      if (row.children) collect(row.children);
    }
  };
  collect(nativePopupRows(model));
  for (const id of sequences.keys()) if (!liveFields.has(id)) sequences.delete(id);
  const applied = (id: string, value: string | undefined, explicit: number | undefined): number => {
    const edit = sequences.get(id);
    if (!edit) return explicit ?? 0;
    // Receipt is not application: async consumers may still be rendering the old value.
    if (value === edit.value) edit.applied = Math.max(edit.applied, edit.received);
    if (explicit !== undefined) edit.applied = Math.max(edit.applied, explicit);
    return edit.applied;
  };
  const mapRow = (row: NativePopupRow): NativePopupRow => {
    const next: NativePopupRow = { ...row };
    if (row.kind === "textField") next.editSequence = applied(row.id, row.value, row.editSequence);
    if (row.children) next.children = mapRows(row.children);
    return next;
  };
  const mapRows = (items: NativePopupRow[]): NativePopupRow[] => {
    const out: NativePopupRow[] = [];
    for (let i = 0; i < items.length; i += 1) out.push(mapRow(items[i]!));
    return out;
  };
  const next: NativePopupDescription = { ...model, rows: mapRows(model.rows) };
  if (model.search) {
    next.search = {
      ...model.search,
      editSequence: applied(model.search.id, model.search.value, model.search.editSequence),
    };
  }
  if (model.rail) next.rail = mapRows(model.rail);
  if (model.footer) next.footer = mapRows(model.footer);
  if (model.searchAccessory) next.searchAccessory = mapRow(model.searchAccessory);
  if (model.columns) {
    const columns: NonNullable<NativePopupDescription["columns"]> = [];
    for (let i = 0; i < model.columns.length; i += 1) {
      const column = model.columns[i]!;
      columns.push({ ...column, rows: mapRows(column.rows) });
    }
    next.columns = columns;
  }
  return next;
}
