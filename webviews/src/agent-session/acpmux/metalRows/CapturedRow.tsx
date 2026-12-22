import { useLayoutEffect, useState } from "react";
import { createPortal } from "react-dom";
import type { NativeRegistry, RowProps } from "../rows/rowProps";
import { rowKind } from "../virtualTranscriptModel";
import type { Capture } from "./drawn";
import { readRow } from "./readRow";
import type { MetalRow } from "./schema";

const WATCHED: MutationObserverInit = {
  subtree: true,
  childList: true,
  characterData: true,
  attributes: true,
  attributeFilter: ["aria-expanded", "aria-label", "open", "disabled", "data-undo", "data-wrap"],
};

export type Reads = {
  last: (key: string) => readonly MetalRow[];
  read: (capture: Capture, rows: MetalRow[]) => void;
  /// The element row `key` draws in, or undefined as it goes.
  host: (key: string, host: HTMLElement | undefined) => void;
};

/// One transcript row drawn by its own component, off the document, and read back as rows for the app
/// (readRow.ts): in the commit that draws it, and again when it changes by itself (a tick, an answer).
export function CapturedRow({
  capture,
  registry,
  reads,
  ...props
}: Omit<RowProps, "row"> & { capture: Capture; registry: NativeRegistry; reads: Reads }) {
  const [host] = useState(() => document.createElement("div"));
  const { row, capture: key } = capture;
  useLayoutEffect(() => {
    reads.host(key, host);
    return () => reads.host(key, undefined);
  }, [reads, key, host]);
  useLayoutEffect(() => {
    const read = () => {
      const last = new Map(reads.last(key).map((one) => [one.id, one]));
      const id = capture.whole ? row.id : key;
      reads.read(capture, readRow(host, { row, id, last, now: Date.now() }));
    };
    read();
    const changes = new MutationObserver(read);
    changes.observe(host, WATCHED);
    return () => changes.disconnect();
  }, [reads, key, capture, row, host]);
  const Row = registry[rowKind(row)];
  return Row ? createPortal(<Row row={row} {...props} />, host) : null;
}
