// The charts and diagrams in the app's rows (conversation/DiagramBlock.tsx draws the page's): each is drawn here once the
// app's reader is near it, out of sight, and goes to the app as a picture. What its card says and shows is kept here.
import { cancelDiagram } from "../../../pages/markdown/diagrams";
import { pngOffThread } from "../composer/imagePool";
import { codeCacheKey } from "../conversation/codeCacheKey";
import {
  diagramOf,
  drawDiagram,
  refusalOf,
  refusalWords,
  saveDiagram,
  type Diagram,
} from "../conversation/diagramDraw";
import type { Translate } from "../i18n";
import { Asks, STOPPED, type AskPorts } from "./asks";
import { settling } from "./colors";
import type { MetalChart } from "./md/schema";
import type { MetalButton, MetalPic } from "./schema";

/** What a chart's picture is asked for by starts with it. */
const CHART = "chart:";
export const isChartPic = (id: string): boolean => id.startsWith(CHART);

/** Its renderer may be a script of some megabytes, read and compiled first. */
const GIVE_UP_MS = 60_000;
/** Pixels for each px of the box, and at most on a side: what the app decodes. */
const DENSITY = 2;
const MOST = 4096;

/** What the drawing takes from the page around it (conversation.css `.cv-diagram__chart svg.ondine`). */
const VARIABLES = ["fg", "bg", "muted", "line", "border", "surface-alt"].map((name) => `--ondine-${name}`);
/** The font it has there, by parts: `font` itself reads as nothing where a part of it has no place in it. */
const FONT = ["family", "size", "style", "weight"].map((name) => `font-${name}`);

type Size = { width: number; height: number };
type Chart = {
  lang: string;
  code: string;
  diagram: Diagram;
  /** What its picture is asked for by, in the theme now. */
  pic: string;
  showsCode: boolean;
  saved: boolean;
  /** Why it was not drawn (`refusalOf`). */
  refusal?: string | null;
  svg?: SVGSVGElement;
  size?: Size;
  /** What the app has of it, until something of it changes. */
  card?: { t: Translate; of: MetalChart };
};

/** The page's viewer of a drawn chart (conversation/DiagramViewer.tsx). */
export type ChartView = { svg: SVGSVGElement; label: string; saved: boolean; save: () => Promise<boolean | undefined> };

export class Charts {
  private readonly all = new Map<string, Chart>();
  private readonly byPic = new Map<string, Chart>();
  /** Asked for by an app that has rows of the chat from before, whose blocks the page has not read yet. */
  private readonly early = new Set<string>();
  private readonly asks: Asks<string>;
  /** Where they are drawn: in the transcript's tree, for its rules and variables. */
  private host: HTMLElement | null = null;
  private theme: string | undefined;

  /** `changed`: what a chart's card says or shows is another now. `view`: opens the viewer. */
  constructor(
    ports: AskPorts,
    private readonly send: (pic: MetalPic) => void,
    private readonly changed: () => void,
    private readonly view: (view: ChartView) => void,
  ) {
    this.asks = new Asks(
      ports,
      (pic) => pic,
      (pic, signal) => this.answer(pic, signal),
      GIVE_UP_MS,
    );
  }

  place(host: HTMLElement | null): void {
    this.host = host;
  }

  ask(pics: readonly string[]): void {
    this.asks.ask(pics);
  }

  stop(): void {
    this.asks.stop();
  }

  /** The card of the chart `code`, the same object until it is drawn otherwise. */
  look(lang: string, code: string, t: Translate): MetalChart {
    const key = `${lang}\n${code}`;
    let chart = this.all.get(key);
    if (!chart) {
      chart = { lang, code, diagram: diagramOf(lang, code), pic: "", showsCode: false, saved: false };
      this.all.set(key, chart);
      this.name(chart);
    }
    if (chart.card?.t !== t) chart.card = { t, of: cardOf(chart, t) };
    return chart.card.of;
  }

  /** The theme may be another: every chart is another picture then. */
  recolor(): void {
    if (!this.all.size || !this.host || settling(this.host.ownerDocument)) return;
    const theme = this.themeNow();
    if (theme === this.theme) return;
    this.theme = theme;
    this.byPic.clear();
    for (const chart of this.all.values()) {
      this.name(chart);
      chart.card = undefined;
    }
    this.changed();
  }

  /** A press on one of the bar's buttons, or on the picture. */
  press(pic: string, tool: string): void {
    const chart = this.byPic.get(pic);
    if (!chart) return;
    if (tool === "code") {
      chart.showsCode = !chart.showsCode;
      this.redo(chart);
    } else if (tool === "expand" && chart.svg) {
      const { svg, saved, diagram } = chart;
      this.view({ svg, label: diagram.label, saved, save: () => this.save(chart) });
    } else if (tool === "save") void this.save(chart);
  }

  private async save(chart: Chart): Promise<boolean | undefined> {
    const saved = chart.svg && (await saveDiagram(chart.svg, chart.diagram.mode));
    if (saved !== undefined && saved !== chart.saved) {
      chart.saved = saved;
      this.redo(chart);
    }
    return saved;
  }

  /** Its picture's id follows from its source and the theme, so a picture an app kept is still this one's. */
  private name(chart: Chart): void {
    this.theme ??= this.themeNow();
    chart.pic = `${CHART}${codeCacheKey(`${this.theme}\n${chart.code}`, chart.lang)!}`;
    this.byPic.set(chart.pic, chart);
    if (this.early.delete(chart.pic)) this.asks.add(chart.pic);
  }

  /** What a drawing takes its colours from. */
  private themeNow(): string {
    if (!this.host) return "";
    const style = getComputedStyle(this.host);
    const { theme = "" } = this.host.ownerDocument.documentElement.dataset;
    return [theme, ...["--agent-text", "--agent-page-bg"].map((name) => style.getPropertyValue(name).trim())].join(" ");
  }

  private redo(chart: Chart): void {
    chart.card = undefined;
    this.changed();
  }

  private async answer(pic: string, signal: AbortSignal): Promise<void> {
    const chart = this.byPic.get(pic);
    if (!chart) return void this.early.add(pic);
    signal.addEventListener("abort", () => signal.reason !== STOPPED && this.refuse(chart, pic, null), { once: true });
    try {
      const { svg, size, data } = await this.draw(chart.diagram);
      if (signal.aborted) return;
      if (!data) return this.refuse(chart, pic, null);
      Object.assign(chart, { svg, size, refusal: undefined });
      // First the box it is drawn in, then what is drawn in it.
      this.redo(chart);
      this.send({ id: pic, w: size.width, h: size.height, data });
    } catch (error) {
      if (!signal.aborted) this.refuse(chart, pic, refusalOf(error));
    }
  }

  private refuse(chart: Chart, pic: string, reason: string | null): void {
    chart.refusal = reason;
    this.redo(chart);
    this.send({ id: pic, w: 0, h: 0 });
  }

  private async draw(diagram: Diagram): Promise<{ svg: SVGSVGElement; size: Size; data: string | undefined }> {
    const target = document.createElement("div");
    this.host?.append(target);
    try {
      await drawDiagram(diagram, target);
      const svg = target.querySelector("svg");
      if (!svg) throw new Error("no drawing");
      const size = sizeOf(svg, target);
      return { svg, size, data: await pictureOf(svg, size) };
    } finally {
      cancelDiagram(target);
      target.remove();
    }
  }
}

function cardOf(chart: Chart, t: Translate): MetalChart {
  const { diagram, pic, showsCode, saved, refusal, svg } = chart;
  const box = chart.size ?? diagram.box;
  const failed = refusal !== undefined;
  const tools: MetalButton[] = failed ? [] : [{ id: "code", label: t(showsCode ? "diagram.chart" : "diagram.code") }];
  if (svg && !failed && !showsCode)
    tools.push(
      { id: "expand", icon: "view.expand", label: t("media.expand") },
      saved
        ? { id: "save", icon: "action.confirm", label: t("artifact.saved") }
        : { id: "save", icon: "action.save", label: t("artifact.save") },
    );
  return {
    label: diagram.label,
    pic,
    ...(box && { w: box.width, h: box.height }),
    ...(showsCode && !failed && { code: true }),
    ...(failed && { error: refusalWords(t, refusal) }),
    ...(tools.length > 0 && { tools }),
  };
}

/** The box `svg` takes in a card wider than it. One that would fill any card is as wide as it was drawn. */
function sizeOf(svg: SVGSVGElement, target: HTMLElement): Size {
  const { width, height } = svg.getBoundingClientRect();
  const own = svg.viewBox?.baseVal;
  if (own?.width && width >= target.getBoundingClientRect().width) return { width: own.width, height: own.height };
  return { width, height };
}

/** `svg` as a PNG, drawn alone: what its rules and variables on the page make of it goes with it. */
async function pictureOf(svg: SVGSVGElement, { width, height }: Size): Promise<string | undefined> {
  if (!width || !height || typeof OffscreenCanvas !== "function") return undefined;
  const scale = Math.min(DENSITY, MOST / Math.max(width, height));
  const alone = svg.cloneNode(true) as SVGSVGElement;
  const style = getComputedStyle(svg);
  for (const name of [...VARIABLES, ...FONT]) {
    const value = style.getPropertyValue(name);
    if (value) alone.style.setProperty(name, value);
  }
  alone.style.color = style.color;
  alone.style.maxWidth = "none";
  if (!alone.hasAttribute("viewBox")) alone.setAttribute("viewBox", `0 0 ${width} ${height}`);
  for (const [side, length] of [["width", width] as const, ["height", height] as const]) {
    const pixels = `${Math.max(1, Math.round(length * scale))}`;
    alone.setAttribute(side, pixels);
    alone.style[side] = `${pixels}px`;
  }
  const image = new Image();
  image.src = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(new XMLSerializer().serializeToString(alone))}`;
  await image.decode();
  // By way of a canvas: Chromium gives no worker the bitmap of an image with HTML in it.
  const canvas = new OffscreenCanvas(image.width, image.height);
  canvas.getContext("2d")!.drawImage(image, 0, 0);
  return (await pngOffThread(canvas.transferToImageBitmap()))?.url;
}
