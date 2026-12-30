// Code cards while a reply streams (plans/cmux-next/acp-streaming.md "Code"). Highlighting the
// whole fence on every delta rebuilt Pierre's lines 150-700 times a turn and left the card empty
// (collapsed to its chrome) on some frames. An open fence now draws plain lines in the card's own
// metrics (12px on 20px lines), so its height is final as it grows; when it closes, Pierre renders
// it once underneath, and the highlighted card fades in over the plain one only after Pierre has
// painted its lines. Same metrics, so nothing moves; only the colors arrive.
import { prefersReducedMotion } from "../../../ui/mediaQuery";
import { observeRootAttributes } from "../../../ui/rootAttributeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { memo, useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { CodeBlock } from "./CodeBlock";
import { CodeHeader } from "./CodeHeader";
import { codeHeaderClass, useCodeHeaderLook } from "./codeHeaderModel";
import { isDiagram } from "./codeShape";
import { CopyButton } from "./CopyButton";
import { useT } from "../i18n";
import { menuPartRef } from "./menuParts";
import { OpenPreview } from "./OpenPreview";
import { isAgentMotionOff } from "../../shared/motion";
import { entranceAllowed } from "../../shared/pageReveal";
import type { LineWindow } from "./lineWindow";

/// The card's chrome over plain lines: an open fence, or a closed one drawn plain (the highlighted
/// card's chunk still loading, a fence over the highlight limits, a highlight past its budget). A
/// closed fence keeps the highlighted card's Open preview, so the panel opens from either card.
export function PlainCode({
  code,
  lang,
  label,
  open = false,
  actions,
  artifactIdentity,
  artifactRevision,
}: {
  code: string;
  lang: string;
  label?: string;
  open?: boolean;
  actions?: ReactNode;
  artifactIdentity?: string;
  artifactRevision?: number;
}) {
  const t = useT();
  const look = useCodeHeaderLook(lang, label);
  // A tree drawn in box-drawing characters (├─ │) draws on lines that touch (conversation.css
  // `.cv-codeblock--diagram`); read once per code, not per render.
  const diagram = useMemo(() => isDiagram(code, lang), [code, lang]);
  return (
    <div
      className={`cv-codeblock cv-codeblock--plain${codeHeaderClass(look)}${diagram ? " cv-codeblock--diagram" : ""}`}
      ref={menuPartRef({ code, codeLanguage: lang })}
    >
      <CodeHeader look={look} lang={lang} label={label}>
        <OpenPreview code={code} lang={lang} identity={artifactIdentity} revision={artifactRevision} />
        <CopyButton text={code} label={t("code.copy")} />
        {actions}
      </CodeHeader>
      <div className="cv-codeblock__body">
        <PlainCodeLines code={code} trimTrailingLine={open || !diagram} />
      </div>
    </div>
  );
}

/// The same visible lines serve the lazy chunk and the worker wait. Pierre treats a final newline
/// as the end of the last line, not an extra empty row. In a box that scrolls them (a read's peek,
/// FileResultCard.tsx), `lineWindow` names the lines in its view, and two spacers stand for the rest.
/// Completed chunks of 32 lines keep their exact `text` substring while a streaming code block
/// appends to its tail, so React skips reconciling every finished line chunk on each token with
/// zero extra DOM wrapper elements.
const CODE_CHUNK_LINES = 32;

const PlainCodeChunk = memo(function PlainCodeChunk({ text, baseIndex }: { text: string; baseIndex: number }) {
  const lines = useMemo(() => text.split("\n"), [text]);
  return (
    <>
      {lines.slice(0, CODE_CHUNK_LINES).map((line, i) => (
        <div key={baseIndex + i} className="cv-code-plain__line">
          {line || "​"}
        </div>
      ))}
    </>
  );
});

/// Splits `source` into frozen `CODE_CHUNK_LINES`-line chunk strings plus one active tail string.
/// Each completed chunk's exact substring stays byte-identical as newer lines stream below it,
/// so `PlainCodeChunk` (`React.memo`) skips every finished chunk in O(lines / 32) comparisons.
function splitCodeChunks(source: string): { text: string; baseIndex: number }[] {
  const chunks: { text: string; baseIndex: number }[] = [];
  let start = 0;
  let baseIndex = 0;
  let lineCount = 0;
  let pos = 0;
  while (pos <= source.length) {
    const nl = source.indexOf("\n", pos);
    if (nl < 0) {
      chunks.push({ text: source.slice(start), baseIndex });
      break;
    }
    lineCount += 1;
    if (lineCount === CODE_CHUNK_LINES) {
      chunks.push({ text: source.slice(start, nl), baseIndex });
      start = nl + 1;
      baseIndex += CODE_CHUNK_LINES;
      lineCount = 0;
      if (start === source.length) {
        chunks.push({ text: "", baseIndex });
        break;
      }
    }
    pos = nl + 1;
  }
  return chunks;
}

export function PlainCodeLines({
  code,
  trimTrailingLine = true,
  wrap = false,
  lineWindow,
}: {
  code: string;
  trimTrailingLine?: boolean;
  wrap?: boolean;
  lineWindow?: LineWindow;
}) {
  const trimmed = useMemo(() => (trimTrailingLine ? code.replace(/\n$/, "") : code), [code, trimTrailingLine]);
  const lines = useMemo(() => (lineWindow ? trimmed.split("\n") : undefined), [trimmed, lineWindow]);
  const chunks = useMemo(() => (lineWindow ? undefined : splitCodeChunks(trimmed)), [trimmed, lineWindow]);
  // Read off the window once: `ref={lineWindow.top}` makes the compiler treat `lineWindow` as a ref.
  const top = lineWindow?.top;
  const bottom = lineWindow?.bottom;
  const setsize = lineWindow?.setsize;
  const from = lineWindow?.from ?? 0;
  const drawn = lineWindow && lines ? lines.slice(from, lineWindow.to) : undefined;
  return (
    <pre
      className="cv-code-plain selectable"
      style={wrap ? { whiteSpace: "pre-wrap", overflowWrap: "anywhere" } : undefined}
    >
      {lineWindow && (
        <div ref={top} className="cv-line-spacer" aria-hidden="true" style={{ height: lineWindow.before }} />
      )}
      {drawn
        ? drawn.map((line, index) => (
            <div
              key={from + index}
              className="cv-code-plain__line"
              role={setsize ? "listitem" : undefined}
              aria-posinset={setsize ? from + index + 1 : undefined}
              aria-setsize={setsize}
            >
              {line || "​"}
            </div>
          ))
        : chunks!.map((chunk) => (
            <PlainCodeChunk key={chunk.baseIndex} text={chunk.text} baseIndex={chunk.baseIndex} />
          ))}
      {lineWindow && (
        <div ref={bottom} className="cv-line-spacer" aria-hidden="true" style={{ height: lineWindow.after }} />
      )}
    </pre>
  );
}

/// How long the plain card waits for Pierre's lines before handing over anyway.
const HANDOFF_LIMIT_MS = 1_000;

/// A fence that closed while the reply streamed: highlighted once, then faded in over the plain card.
type CodeHandoffProps = {
  code: string;
  lang: string;
  actions?: ReactNode;
  artifactIdentity?: string;
  artifactRevision?: number;
};

export function CodeHandoff(props: CodeHandoffProps) {
  // A diagram stays the plain card (CodeBlock.tsx): nothing to hand over.
  const diagram = useMemo(() => isDiagram(props.code, props.lang), [props.code, props.lang]);
  if (diagram) return <PlainCode {...props} />;
  return <CodeHandoffFade {...props} />;
}

function CodeHandoffFade({ code, lang, actions, artifactIdentity, artifactRevision }: CodeHandoffProps) {
  const [stage, setStage] = useState<"plain" | "fading" | "done">("plain");
  const ref = useRef<HTMLDivElement>(null);
  // A fence that closed while the chat was hidden (or as it shows again) hands over without the
  // fade: nobody watched it close (shared/pageReveal.ts).
  const [closedAway] = useState(() => !entranceAllowed());
  useLayoutEffect(() => {
    if (stage !== "plain") return;
    let frame = 0;
    const started = performance.now();
    const check = () => {
      if (isAgentMotionOff() || isPageHidden(document)) {
        setStage("done");
        return;
      }
      const host = ref.current?.querySelector("diffs-container");
      if (host?.shadowRoot?.querySelector("[data-line]") || performance.now() - started > HANDOFF_LIMIT_MS)
        // Under Reduce Motion nothing fades: the highlighted card replaces the plain one at once.
        setStage(
          isAgentMotionOff() || closedAway || !entranceAllowed() || prefersReducedMotion(window) ? "done" : "fading",
        );
      else frame = requestAnimationFrame(check);
    };
    const stopVis = onPageVisibilityChange((hidden) => {
      if (!hidden) return;
      cancelAnimationFrame(frame);
      setStage("done");
    }, document);
    check();
    return () => {
      stopVis();
      cancelAnimationFrame(frame);
    };
  }, [stage, closedAway]);
  // `ui.animationSpeed: off` removes CSS animations globally, and a hidden page pauses them, so a
  // card already fading may never get its animationend event. Finish when either occurs mid-fade,
  // so the plain card does not stay mounted under the highlighted one.
  useEffect(() => {
    if (stage !== "fading") return;
    if (isAgentMotionOff() || isPageHidden(document)) {
      setStage("done");
      return;
    }
    const stopAttr = observeRootAttributes(document, ["data-agent-motion"], () => {
      if (isAgentMotionOff()) setStage("done");
    });
    const stopVis = onPageVisibilityChange((hidden) => {
      if (hidden) setStage("done");
    }, document);
    return () => {
      stopAttr();
      stopVis();
    };
  }, [stage]);
  return (
    <div ref={ref} className={`cv-code-handoff is-${stage}`}>
      {stage !== "done" && (
        <PlainCode
          code={code}
          lang={lang}
          actions={actions}
          artifactIdentity={artifactIdentity}
          artifactRevision={artifactRevision}
        />
      )}
      <div
        className="cv-code-handoff__real"
        // Keep duplicate highlighted controls out of keyboard and assistive technology traversal
        // while the plain card is visible underneath.
        aria-hidden={stage !== "done" || undefined}
        inert={stage !== "done" || undefined}
        onAnimationEnd={() => setStage("done")}
      >
        <CodeBlock
          code={code}
          lang={lang}
          actions={stage === "done" ? actions : undefined}
          artifactIdentity={artifactIdentity}
          artifactRevision={artifactRevision}
        />
      </div>
    </div>
  );
}
