// Charts and diagrams in replies: a finished ```vega-lite or ```vega fence with a JSON spec, or a
// finished ```mermaid fence, draws as SVG with the markdown page's renderers
// (pages/markdown/diagrams.ts) and the markdown viewer's bundled libraries, which the pane's scheme
// handler and the page host (AgentPageResources) serve as same-origin scripts (`__lib/vega.js`,
// `__lib/ondine.js`, `__lib/mermaid.js`).
// Vega runs with its AST interpreter (no eval); Mermaid draws with Ondine (WebAssembly, no imports),
// Mermaid 11 as fallback, and the SVG is cleaned before it is shown. The block draws once it nears the
// viewport; Code shows the source, Expand or clicking the diagram opens it in a zoomable vector
// lightbox (DiagramViewer.tsx), and Save exports the SVG. A source the renderer refuses shows the
// source and why; a renderer that did not load says so in plain words (never its internal name)
// above the source. A ```chart fence (small JSON, chartSpec.ts) compiles to a Vega-Lite spec and
// draws the same way; Code shows what the agent wrote.
import { useEffect, useMemo, useRef, useState, type CSSProperties, type ReactNode } from "react";
import {
  cancelDiagram,
  DiagramLibraries,
  DiagramLoadError,
  renderMermaid,
  renderVega,
} from "../../../pages/markdown/diagrams";
import { sharedXMLSerializer } from "../../../ui/domParser";
import { useT } from "../i18n";
import { useViewportReach } from "../useNearViewport";
import { postNative } from "../native";
import { copyText } from "./clipboard";
import { chartSpec } from "./chartSpec";
import { chartBox } from "./chartBox";
import { CodeBlock } from "./CodeBlock";
import { DiagramViewer } from "./DiagramViewer";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { COPIED_MS } from "./copyButtonModel";
import { Check, Expand, SaveTray } from "./icons";
import { useUnsettledHeight } from "./unsettledHeights";
const libraries = new DiagramLibraries((name) => new URL(`__lib/${name}.js`, document.baseURI).href);

function runSaveDiagram(text: string, mode: string): Promise<"saved" | "cancelled" | "unavailable"> {
  try {
    return Promise.resolve(postNative<boolean>("pane.saveFile", { text, suggestedName: mode, kind: "svg" })).then(
      (done) => (done === true ? "saved" : "cancelled"),
      () => "unavailable",
    );
  } catch {
    return Promise.resolve("unavailable");
  }
}

function runCopyDiagram(text: string): Promise<void> {
  try {
    return Promise.resolve(copyText(text)).catch(() => undefined);
  } catch {
    return Promise.resolve();
  }
}

export function DiagramBlock({ lang, code, actions }: { lang: string; code: string; actions?: ReactNode }) {
  const t = useT();
  const [frame, setFrame] = useState<HTMLDivElement | null>(null);
  const reach = useViewportReach(frame);
  const near = reach === "near";
  const chart = useRef<HTMLDivElement>(null);
  const [showCode, setShowCode] = useState(false);
  // Why the chart did not draw: the source's reason, or null when a renderer did not load.
  const [failure, setFailure] = useState<{ reason: string | null }>();
  const [saved, setSaved] = useState(false);
  const mounted = useRef(true);
  const saveGeneration = useRef(0);
  const savingRef = useRef(false);
  const saveCleanup = useRef<(() => void) | undefined>(undefined);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      saveGeneration.current += 1;
      savingRef.current = false;
      saveCleanup.current?.();
      saveCleanup.current = undefined;
    };
  }, []);
  const [drawn, setDrawn] = useState(false);
  const [viewerSvg, setViewerSvg] = useState<SVGSVGElement | null>(null);
  const language = lang.toLowerCase();
  const mode = language === "mermaid" ? "mermaid" : language === "vega" ? "vega" : "vega-lite";
  const label = language === "chart" ? "chart" : mode;
  const spec = useMemo(() => (language === "chart" ? (chartSpec(code) ?? code) : code), [language, code]);
  const reserve = useMemo(() => (mode === "mermaid" ? undefined : chartBox(spec)), [mode, spec]);
  // Until it is drawn (or refused) a chart with no reserved box (a Mermaid diagram, a chart whose
  // size its spec does not give) is not at its height: an opening chat waits for it
  // (unsettledHeights.ts), while it is near enough to draw. One a screen or more away (or in a hidden
  // pane) draws only once the reader comes near it, so nothing waits on it.
  const [trackedDiagram, setTrackedDiagram] = useState(() => ({ near, mode, spec }));
  if (trackedDiagram.near !== near || trackedDiagram.mode !== mode || trackedDiagram.spec !== spec) {
    setTrackedDiagram({ near, mode, spec });
    if (near) {
      if (failure !== undefined) setFailure(undefined);
      if (drawn) setDrawn(false);
      if (saved) setSaved(false);
      if (viewerSvg !== null) setViewerSvg(null);
    }
  }
  useUnsettledHeight(!reserve && reach !== "far" && !drawn && !failure && !showCode);

  useEffect(() => {
    const target = chart.current;
    if (!near || !target) return;
    let live = true;
    saveGeneration.current += 1;
    savingRef.current = false;
    saveCleanup.current?.();
    saveCleanup.current = undefined;
    const drawing =
      mode === "mermaid" ? renderMermaid(libraries, spec, target) : renderVega(libraries, mode, spec, target);
    drawing.then(
      () => {
        if (live) setDrawn(true);
      },
      (error: unknown) => {
        if (!live) return;
        // A renderer that did not load is the app's fault, not the source's: plain words, no library name.
        if (error instanceof DiagramLoadError) setFailure({ reason: null });
        else setFailure({ reason: error instanceof Error ? error.message : String(error) });
      },
    );
    return () => {
      live = false;
      // Stops the Vega view and makes a render still running drop its result, so it never replaces the
      // chart a later draw enabled Save for.
      cancelDiagram(target);
    };
  }, [near, mode, spec]);

  const canInteract = drawn && !failure && !showCode;

  const openViewer = () => {
    const svg = chart.current?.querySelector("svg");
    if (svg) setViewerSvg(svg);
  };

  const saveSvg = () => {
    if (savingRef.current) return;
    const svg = chart.current?.querySelector("svg");
    if (!svg) return;
    savingRef.current = true;
    const id = ++saveGeneration.current;
    const text = sharedXMLSerializer().serializeToString(svg);
    // The host's save panel (`pane.saveFile`, as the side panel's Save); a host that has none, or
    // failed to write, is as good as none: copy the SVG instead.
    void runSaveDiagram(text, mode).then((outcome) => {
      if (saveGeneration.current !== id) return;
      savingRef.current = false;
      if (!mounted.current) return;
      saveCleanup.current?.();
      saveCleanup.current = undefined;
      if (outcome === "saved") {
        setSaved(true);
        const start = Date.now();
        const dueAt = start + COPIED_MS;
        let timer: ReturnType<typeof setTimeout> | undefined;
        let done = false;
        let unsubscribe = () => {};
        const clear = () => {
          if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
          }
        };
        const finish = () => {
          if (done) return;
          done = true;
          clear();
          unsubscribe();
          if (saveCleanup.current !== cleanup) return;
          saveCleanup.current = undefined;
          if (mounted.current) setSaved(false);
        };
        const arm = (now: number) => {
          if (done || timer !== undefined) return;
          const left = dueAt - now;
          if (left <= 0) {
            finish();
            return;
          }
          // timeout: reset Saved badge on diagram block; hibernates while hidden.
          timer = setTimeout(() => {
            timer = undefined;
            finish();
          }, left);
        };
        const cleanup = () => {
          done = true;
          clear();
          unsubscribe();
        };
        saveCleanup.current = cleanup;
        if (!isPageHidden()) arm(start);
        if (!done) {
          unsubscribe = onPageVisibilityChange((hidden) => {
            if (done) return;
            if (hidden) clear();
            else arm(Date.now());
          });
        }
      } else {
        setSaved(false);
      }
      if (outcome === "unavailable") void runCopyDiagram(text);
    });
  };

  return (
    <div className="cv-diagram" data-language={label} ref={setFrame}>
      <div className="cv-diagram__bar">
        <span className="cv-diagram__lang">{label}</span>
        <span className="cv-diagram__tools">
          {!failure && (
            <button
              type="button"
              className="cv-diagram__toggle"
              data-fold-toggle=""
              onClick={() => setShowCode((shown) => !shown)}
            >
              {showCode ? t("diagram.chart") : t("diagram.code")}
            </button>
          )}
          {canInteract && (
            <Tooltip label={t("media.expand")}>
              <Button bare className="cv-diagram__toggle" aria-label={t("media.expand")} onClick={openViewer}>
                <Expand size={14} />
              </Button>
            </Tooltip>
          )}
          {canInteract && (
            <button
              type="button"
              className="cv-diagram__toggle"
              aria-label={saved ? t("artifact.saved") : t("artifact.save")}
              title={saved ? t("artifact.saved") : t("artifact.save")}
              onClick={saveSvg}
            >
              {saved ? <Check size={14} /> : <SaveTray size={14} />}
            </button>
          )}
        </span>
        {actions}
      </div>
      {failure && (
        <div className="cv-diagram__error">
          {failure.reason === null ? t("diagram.unavailable") : t("diagram.failed", { reason: failure.reason })}
        </div>
      )}
      {/* Click opens the diagram zoom lightbox (the Expand button above gives keyboard access). */}
      {/* oxlint-disable-next-line jsx-a11y/click-events-have-key-events, jsx-a11y/no-static-element-interactions */}
      <div
        ref={chart}
        className="cv-diagram__chart"
        hidden={showCode || Boolean(failure)}
        data-reserve={reserve ? "" : undefined}
        data-zoomable={canInteract ? "" : undefined}
        onClick={(event) => {
          if (!canInteract) return;
          if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
          if ((event.target as Element | null)?.closest("a, button")) return;
          if (event.currentTarget.ownerDocument.defaultView?.getSelection()?.toString().trim()) return;
          openViewer();
        }}
        style={
          reserve
            ? ({
                "--cv-diagram-w": `${reserve.width}px`,
                "--cv-diagram-ratio": `${reserve.width} / ${reserve.height}`,
              } as CSSProperties)
            : undefined
        }
      />
      {(showCode || failure) && <CodeBlock code={code} lang={mode === "mermaid" ? "mermaid" : "json"} />}
      {viewerSvg && (
        <DiagramViewer
          svg={viewerSvg}
          title={label}
          saved={saved}
          onSave={saveSvg}
          onClose={() => setViewerSvg(null)}
        />
      )}
    </div>
  );
}
