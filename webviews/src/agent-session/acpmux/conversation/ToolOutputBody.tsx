// The one readable body for non-shell tool results. Both rendered Markdown and Raw have a
// compact, scrollable viewport and the same all-lines disclosure; copy always takes the full text.
import { memo, useCallback, useId, useMemo, useRef, useState } from "react";
import { useT } from "../i18n";
import { experimentArm } from "../../../experiments/experiment";
import { hoverActions } from "../../../ui/hoverActions.experiment";
import { outputWraps, useBlockWrap } from "./blockWrap";
import { Lines, WrapButton } from "./BlockParts";
import { lineCount, SIDEWAYS_SCROLLER, usePreview, useSidewaysEdge } from "./blockPartsModel";
import { useLineWindow } from "./lineWindow";
import { CopyButton } from "./CopyButton";
import { ChevronRight } from "./icons";
import { Markdown } from "./Markdown";
import { menuPartRef } from "./menuParts";
import { watchOutputViewport } from "./outputViewport";
import { OutputMore } from "./toolOutput";
import { useOutput } from "./toolOutputModel";
import type { ToolResult } from "./toolResult";
import { wholeBlocksAfter } from "./markdownCut";

/// Its own component keeps the sideways watcher mounted with the Raw body when a reader switches
/// renderers. Markdown never mounts that watcher, and no renderer runs a tool's fences.
function MonoOutput({
  text,
  cut,
  preview,
  lang,
  viewport,
  shaped,
}: {
  text: string;
  cut: boolean;
  preview?: string;
  lang: ToolResult["lang"];
  viewport: (node: HTMLElement | null) => (() => void) | undefined;
  /** Whether this output wraps until the viewer picks (blockWrap.ts `outputWraps`). */
  shaped: boolean;
}) {
  const t = useT();
  const [wrap] = useBlockWrap("output", shaped);
  const sideways = useRef<HTMLPreElement>(null);
  useSidewaysEdge(sideways);
  // Cut to its box, it mounts only the lines in the box's view (lineWindow.ts).
  const lines = useMemo(() => countTextLines(text), [text]);
  const lineWindow = useLineWindow(sideways, lines, preview === "cut", t("handoff.tool_output"), lineCount(text));
  const ref = useCallback(
    (node: HTMLPreElement | null) => {
      sideways.current = node;
      return viewport(node);
    },
    [sideways, viewport],
  );
  return (
    <pre
      ref={ref}
      className="cv-tool-output selectable"
      data-output-viewport=""
      data-wrap={wrap}
      data-preview={preview}
      data-lang={lang === "json" ? "json" : undefined}
      // oxlint-disable-next-line jsx-a11y/no-noninteractive-tabindex -- focus the scroll body to read it with arrow keys.
      tabIndex={0}
      aria-label={t("handoff.tool_output")}
      {...SIDEWAYS_SCROLLER}
    >
      {cut && (
        <span className="cv-output-cut" aria-hidden="true">
          …{"\n"}
        </span>
      )}
      {text && <Lines text={text} lineWindow={preview === "cut" ? lineWindow : undefined} />}
    </pre>
  );
}

export const ToolOutput = memo(function ToolOutput({
  id,
  result,
  reveal = 0,
  ownCopy = true,
}: {
  id?: string;
  result: ToolResult;
  reveal?: number;
  /// Whether the card draws its own copy button; false where its heading already has one (ToolDetail.tsx).
  ownCopy?: boolean;
}) {
  const t = useT();
  const generated = useId();
  const bodyId = `${id ?? generated}:body`;
  const raw = useOutput(result.text, reveal);
  const shaped = useMemo(() => outputWraps(raw.text), [raw.text]);
  const [rawShown, setRawShown] = useState(false);
  const [revealed, setRevealed] = useState(reveal);
  // Markdown can overflow its compact viewport while still fitting the raw tail window. Keep a
  // separate viewport disclosure so every clipped result has the same Show all affordance.
  const [expanded, setExpanded] = useState(reveal > 0);
  if (revealed !== reveal) {
    setRevealed(reveal);
    if (reveal > 0) setRawShown(false);
    setExpanded(reveal > 0);
  }
  const [overflows, setOverflows] = useState(false);
  const preview = usePreview(lineCount(raw.text), reveal, overflows);
  const all = expanded || raw.all;
  const previewAttribute = preview.long ? (all ? "all" : "cut") : undefined;
  const markdown = result.lang === "markdown";
  const rendered = markdown && !rawShown;
  const viewport = useCallback(
    (node: HTMLElement | null) => (node ? watchOutputViewport(node, setOverflows) : undefined),
    [],
  );
  return (
    <div id={id} className="cv-tool-output-card" ref={menuPartRef({ output: raw.text })}>
      <div className="cv-tool-output__box" id={bodyId}>
        <span className="cv-tool-output__actions" data-find-skip="">
          {!rendered && <WrapButton kind="output" shaped={shaped} />}
          {ownCopy && experimentArm(hoverActions) === "all" && (
            <CopyButton text={raw.text ?? ""} label={t("turn.copy")} />
          )}
        </span>
        {rendered ? (
          <div
            ref={viewport}
            className="cv-tool-output__markdown selectable"
            data-output-viewport=""
            data-preview={previewAttribute}
            // oxlint-disable-next-line jsx-a11y/no-noninteractive-tabindex -- focus the scroll body to read it with arrow keys.
            tabIndex={0}
            aria-label={t("handoff.tool_output")}
          >
            {/* A cut tail starts at its first whole block: never inside a fence or a span (markdownCut.ts). */}
            {raw.shown && <Markdown plainCode>{(raw.cut && wholeBlocksAfter(raw.shown)) || raw.shown}</Markdown>}
          </div>
        ) : (
          <MonoOutput
            text={raw.shown ?? ""}
            cut={raw.cut}
            preview={previewAttribute}
            lang={result.lang}
            viewport={viewport}
            shaped={shaped}
          />
        )}
        {/* Show all output / Show less, for an output long enough that only its end is drawn, is the
            box's whole bottom row, on its own fill (ExpandRow.tsx). */}
        <OutputMore
          output={raw}
          long={preview.long || raw.long}
          open={all}
          onToggle={() => {
            setExpanded((value) => !value);
            if (raw.long) raw.toggle();
          }}
        />
      </div>
      {markdown && (
        <div className="cv-tool-output__controls" data-find-skip="">
          <button
            type="button"
            className="cv-tool-output__raw"
            aria-pressed={rawShown}
            data-fold-toggle=""
            aria-controls={bodyId}
            onClick={() => setRawShown((value) => !value)}
          >
            {t("subsession.raw")}
            <ChevronRight size={12} className={`cv-rotor${rawShown ? " is-open" : ""}`} />
          </button>
        </div>
      )}
    </div>
  );
});

function countTextLines(text: string): number {
  let count = 1;
  let pos = 0;
  while (true) {
    const nl = text.indexOf("\n", pos);
    if (nl === -1) return count;
    count += 1;
    pos = nl + 1;
  }
}
