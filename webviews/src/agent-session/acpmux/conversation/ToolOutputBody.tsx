// The one readable body for non-shell tool results. Both rendered Markdown and Raw draw whole up to
// `OUTPUT_BOX_LINES` lines and scroll inside a box that tall past them (outputScrollBox.css), never
// behind a Show all button; copy always takes the full text.
import { memo, useCallback, useId, useMemo, useState } from "react";
import { useT } from "../i18n";
import { experimentArm } from "../../../experiments/experiment";
import { hoverActions } from "../../../ui/hoverActions.experiment";
import { outputWraps, useBlockWrap } from "./blockWrap";
import { Lines, WrapButton } from "./BlockParts";
import { lineCount, OUTPUT_BOX_LINES, OUTPUT_SCROLL_BOX, SIDEWAYS_SCROLLER, useSidewaysRef } from "./blockPartsModel";
import { useLineWindow } from "./lineWindow";
import { CopyButton } from "./CopyButton";
import { ChevronRight } from "./icons";
import { Markdown } from "./Markdown";
import { menuPartRef } from "./menuParts";
import { watchOutputViewport } from "./outputViewport";
import { useOutput } from "./toolOutputModel";
import type { ToolResult } from "./toolResult";
import { wholeBlocksAfter } from "./markdownCut";
import "./outputScrollBox.css";

/// Its own component keeps the sideways watcher mounted with the Raw body when a reader switches
/// renderers. Markdown never mounts that watcher, and no renderer runs a tool's fences.
function MonoOutput({
  text,
  cut,
  lang,
  viewport,
  shaped,
  whole,
}: {
  text: string;
  cut: boolean;
  /** Find in Chat revealed it: every line mounted, so its matches are. */
  whole: boolean;
  lang: ToolResult["lang"];
  viewport: (node: HTMLElement | null) => (() => void) | undefined;
  /** Whether this output wraps until the viewer picks (blockWrap.ts `outputWraps`). */
  shaped: boolean;
}) {
  const t = useT();
  const [wrap] = useBlockWrap("output", shaped);
  const sideways = useSidewaysRef<HTMLPreElement>();
  // Past its box, it mounts only the lines in the box's view (lineWindow.ts); Find in Chat draws it whole.
  const lines = useMemo(() => text.split("\n").length, [text]);
  const windowed = !whole && lines > OUTPUT_BOX_LINES;
  const lineWindow = useLineWindow(sideways, lines, windowed, t("handoff.tool_output"), lineCount(text));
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
      className={`cv-tool-output ${OUTPUT_SCROLL_BOX} selectable`}
      data-output-viewport=""
      data-wrap={wrap}
      data-lang={lang === "json" ? "json" : undefined}
      data-perf-budget-allow={whole ? "Find in Chat reveals the whole output for search" : undefined}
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
      {text && <Lines text={text} lineWindow={windowed ? lineWindow : undefined} />}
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
  if (revealed !== reveal) {
    setRevealed(reveal);
    if (reveal > 0) setRawShown(false);
  }
  const shown = raw;
  const markdown = result.lang === "markdown";
  const rendered = markdown && !rawShown;
  const viewport = useCallback((node: HTMLElement | null) => (node ? watchOutputViewport(node) : undefined), []);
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
            className={`cv-tool-output__markdown ${OUTPUT_SCROLL_BOX} selectable`}
            data-output-viewport=""
            data-perf-budget-allow={shown.all ? "Find in Chat reveals the whole output for search" : undefined}
            // oxlint-disable-next-line jsx-a11y/no-noninteractive-tabindex -- focus the scroll body to read it with arrow keys.
            tabIndex={0}
            aria-label={t("handoff.tool_output")}
          >
            {/* A cut tail starts at its first whole block: never inside a fence or a span (markdownCut.ts). */}
            {shown.shown && (
              <Markdown plainCode>{(shown.cut && wholeBlocksAfter(shown.shown)) || shown.shown}</Markdown>
            )}
          </div>
        ) : (
          <MonoOutput
            text={shown.shown ?? ""}
            cut={shown.cut}
            whole={shown.all}
            lang={result.lang}
            viewport={viewport}
            shaped={shaped}
          />
        )}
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
