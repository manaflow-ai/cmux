// How a fence draws as a chart or diagram, for its card (DiagramBlock.tsx) and for the app's rows (metalRows/charts.ts).
import { DiagramLibraries, DiagramLoadError, renderMermaid, renderVega } from "../../../pages/markdown/diagrams";
import type { Translate } from "../i18n";
import { postNative } from "../native";
import { chartBox } from "./chartBox";
import { chartSpec } from "./chartSpec";
import { copyText } from "./clipboard";

const libraries = new DiagramLibraries((name) => new URL(`__lib/${name}.js`, document.baseURI).href);

export type Diagram = {
  /** What the card's bar says. */
  label: string;
  mode: "mermaid" | "vega" | "vega-lite";
  /** What the renderer reads: the fence's source, or the spec a ```chart fence compiles to. */
  spec: string;
  /** The box the drawing takes, when its spec gives one. */
  box?: { width: number; height: number };
};

export function diagramOf(lang: string, code: string): Diagram {
  const language = lang.toLowerCase();
  const mode = language === "mermaid" ? "mermaid" : language === "vega" ? "vega" : "vega-lite";
  const spec = language === "chart" ? (chartSpec(code) ?? code) : code;
  return {
    label: language === "chart" ? "chart" : mode,
    mode,
    spec,
    box: mode === "mermaid" ? undefined : chartBox(spec),
  };
}

export const drawDiagram = ({ mode, spec }: Pick<Diagram, "mode" | "spec">, target: HTMLElement): Promise<void> =>
  mode === "mermaid" ? renderMermaid(libraries, spec, target) : renderVega(libraries, mode, spec, target);

/// Why a drawing failed: the source's reason, or null when a renderer did not load, which is the app's fault, not the
/// source's: plain words then, no library name.
export const refusalOf = (error: unknown): string | null =>
  error instanceof DiagramLoadError ? null : error instanceof Error ? error.message : String(error);

export const refusalWords = (t: Translate, reason: string | null): string =>
  reason === null ? t("diagram.unavailable") : t("diagram.failed", { reason });

/// Whether the host's save panel (`pane.saveFile`, as the side panel's Save) saved `svg`; undefined with a host that has
/// none, or failed to write, which is as good as none: the SVG is copied instead.
export async function saveDiagram(svg: SVGSVGElement, mode: Diagram["mode"]): Promise<boolean | undefined> {
  const text = new XMLSerializer().serializeToString(svg);
  try {
    return (await postNative<boolean>("pane.saveFile", { text, suggestedName: mode, kind: "svg" })) === true;
  } catch {
    void copyText(text);
    return undefined;
  }
}
