import { useLayoutEffect, useState } from "react";
import { createPortal } from "react-dom";
import { ReferenceScopeContext } from "../conversation/bareReferences";
import { MarkdownReads, type DrawnMarkdown, type TakeMarkdown } from "../conversation/markdownReads";
import { ReplyPlaceContext } from "../conversation/replyPlace";
import { useT } from "../i18n";
import type { NativeRegistry, RowProps } from "../rows/rowProps";
import { rowKind } from "../virtualTranscriptModel";
import type { Capture } from "./drawn";
import type { Stage } from "./face";
import type { Words } from "./md/replies";
import { readRow } from "./readRow";
import type { MetalRow } from "./schema";

const WATCHED: MutationObserverInit = {
  subtree: true,
  childList: true,
  characterData: true,
  attributes: true,
  attributeFilter: [
    "aria-expanded",
    "aria-label",
    "aria-pressed",
    "class",
    "open",
    "disabled",
    "title",
    "data-open-session",
    "data-undo",
    "data-wrap",
  ],
};

export type Reads = {
  last: (key: string) => readonly MetalRow[];
  read: (capture: Capture, rows: MetalRow[], words: Words[]) => void;
  /// The app draws the Markdown in it as parsed blocks.
  markdown: boolean;
  /// The element row `key` draws in, or undefined as it goes.
  host: (key: string, host: HTMLElement | undefined) => void;
  /// Where a part of it that the app has no drawing of is laid out.
  stage: Stage;
};

type RowOf = Omit<RowProps, "row"> & {
  capture: Capture;
  registry: NativeRegistry;
  /// Where the editor of an answer to it is, while that is over the app's rows.
  replyIn?: HTMLElement | undefined;
  /// Hears of each Markdown in it, which draws nothing then.
  take?: TakeMarkdown | undefined;
};

/// A transcript row as its own component draws it, in the place that `capture` is of.
export function OwnRow({ capture, registry, replyIn, take, ...props }: RowOf) {
  const { row } = capture;
  const Row = registry[rowKind(row)];
  if (!Row) return null;
  return (
    <MarkdownReads.Provider value={take}>
      <ReferenceScopeContext.Provider value={capture.scope ?? null}>
        <ReplyPlaceContext.Provider value={replyIn}>
          <Row row={row} {...props} />
        </ReplyPlaceContext.Provider>
      </ReferenceScopeContext.Provider>
    </MarkdownReads.Provider>
  );
}

/// One transcript row drawn by its own component, off the document, and read back as rows for the app
/// (readRow.ts): in the commit that draws it, and again when it changes by itself (a tick, an answer).
export function CapturedRow({ capture, reads, ...props }: Omit<RowOf, "take"> & { reads: Reads }) {
  const [host] = useState(() => document.createElement("div"));
  const [drawn] = useState(() => new WeakMap<Element, DrawnMarkdown>());
  const [take] = useState<TakeMarkdown>(() => (at: Element, markdown: DrawnMarkdown) => void drawn.set(at, markdown));
  const { row, capture: key } = capture;
  const { markdown } = reads;
  const t = useT();
  useLayoutEffect(() => {
    reads.host(key, host);
    return () => reads.host(key, undefined);
  }, [reads, key, host]);
  useLayoutEffect(() => {
    const read = () => {
      const last = new Map(reads.last(key).map((one) => [one.id, one]));
      const id = capture.whole ? row.id : key;
      const read = readRow(host, {
        row,
        id,
        last,
        now: Date.now(),
        t,
        ...(markdown && { markdown: drawn }),
        face: (node, without, press) => reads.stage.face(node, host, { row, without, press }),
      });
      reads.read(capture, read.rows, read.words);
    };
    read();
    const changes = new MutationObserver(read);
    changes.observe(host, WATCHED);
    return () => changes.disconnect();
  }, [reads, key, capture, row, host, t, markdown, drawn]);
  return createPortal(<OwnRow capture={capture} take={markdown ? take : undefined} {...props} />, host);
}
