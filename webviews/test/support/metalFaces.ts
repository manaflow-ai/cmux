// The app's side of a gallery page's transcript, and its drawing of the rows the page laid out for it (metalRows/face.ts) in the
// page's own rows' places, for a test to hold the two pictures beside each other. The functions given to the page stand alone:
// they are sent there as they are written.
import type { Page } from "playwright";
import type { MetalFace, MetalPaints, MetalRow } from "../../src/agent-session/acpmux/metalRows/schema";

type App = {
  rows: MetalRow[];
  held: unknown[];
  paints: MetalPaints["list"][number][];
  g: number;
  open: boolean;
  last: number;
  batches: number;
  hovering: unknown;
  /** The pictures it was sent, by what it asks for them by. */
  pics: Record<string, string | undefined>;
};
declare global {
  interface Window {
    __app: App;
  }
}

/** Before a page's own scripts: keeps what the page tells the app. */
export function standIn(): void {
  const app: App = {
    rows: [],
    held: [],
    paints: [],
    g: -1,
    open: false,
    last: 0,
    batches: 0,
    hovering: false,
    pics: {},
  };
  window.__app = app;
  const apply = (ops: any[]) => {
    for (const op of ops) {
      const row: any = app.rows[op.at];
      if (op.op === "splice") app.rows.splice(op.at, op.remove, ...op.rows);
      else if (op.op === "text") app.rows[op.at] = { ...row, text: (row.text ?? "") + op.add };
      else if (op.op === "md") {
        const md = [...(row.md ?? [])];
        md.splice(op.from, (op.to ?? md.length) - op.from, ...op.md);
        app.rows[op.at] = { ...row, md };
      }
    }
  };
  let host: any;
  Object.defineProperty(window, "webkit", {
    configurable: true,
    get: () => host,
    set: (next) => {
      host = next;
      const session = next?.messageHandlers?.agentSession;
      if (!session || session.standsIn) return;
      session.standsIn = true;
      const own = session.postMessage;
      session.postMessage = (message: any) => {
        if (message?.method !== "pane.metalRows") return own(message);
        if ("hovering" in message.params) app.hovering = message.params.hovering;
        const batch = message.params.batch && JSON.parse(message.params.batch);
        if (batch) {
          app.batches += 1;
          app.last = performance.now();
          if (batch.g !== app.g) Object.assign(app, { rows: [], held: [], paints: [], g: batch.g });
          for (const { id, data } of batch.pics ?? []) app.pics[id] = data;
          if (batch.paints) app.paints = [...app.paints.slice(0, batch.paints.from), ...batch.paints.list];
          app.held.push(...batch.ops);
          app.open = batch.part === true;
          if (!batch.part) apply(app.held.splice(0));
        }
        return Promise.resolve({ ok: true, value: {} });
      };
    },
  });
}

/** Has the page send its rows, and waits until it has sent them all. */
export async function ask(page: Page): Promise<boolean> {
  await page.evaluate(() => {
    document.documentElement.dataset.metalRows = "page md";
    window.dispatchEvent(new CustomEvent("cmux-metal-rows"));
  });
  const sent = await settled(page);
  await page.evaluate(() => {
    const pics = window.__app.rows.flatMap(({ face }) => face?.at.flatMap(({ img }) => img ?? []) ?? []);
    if (pics.length) window.dispatchEvent(new CustomEvent("cmux-metal-rows", { detail: { pics } }));
  });
  return (await settled(page)) && sent;
}

export const settled = (page: Page): Promise<boolean> =>
  page.evaluate(async () => {
    const { __app: app } = window;
    const start = performance.now();
    while (performance.now() - start < 6_000) {
      await new Promise((done) => setTimeout(done, 80));
      if (app.batches > 0 && !app.open && performance.now() - app.last > 350) return true;
    }
    return false;
  });

/** A face where it stands in the page: its box in page px, and its row's. */
export type Placed = { id: string; kind: string; box: [x: number, y: number, w: number, h: number]; face: MetalFace };

/** The rows of transcript row `of` that stand from its top on, as far as each one's height is known: a line is 32 tall. */
export function facesIn(): Placed[] {
  const out: Placed[] = [];
  const known = new Map<string, number>();
  for (const row of window.__app.rows) {
    const of = row.row ?? row.id;
    const article = document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${CSS.escape(of)}"]`);
    if (!article) continue;
    const top = known.get(of) ?? 0;
    if (!row.face) {
      known.set(of, row.k === "line" && !row.open ? top + 32 : Number.NaN);
      continue;
    }
    const y = top + (top > 0 ? (row.above ?? 0) : 0);
    known.set(of, y + row.face.h);
    if (Number.isNaN(y)) continue;
    const at = article.getBoundingClientRect();
    out.push({
      id: row.id,
      kind: String(article.className.split(" ")[1]),
      box: [at.x, at.y + y, row.face.w, row.face.h],
      face: row.face,
    });
  }
  return out;
}

/** Draws `faces` in place of what the page has there, as the app is told to: with the pointer on spot `on`, when there is one. */
export function drawFaces({ faces, on }: { faces: Placed[]; on?: number }): void {
  const { paints } = window.__app;
  const svgOf = "http://www.w3.org/2000/svg";
  for (const { id, box, face } of faces) {
    const row = window.__app.rows.find((one) => one.id === id)!;
    const article = document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${CSS.escape(row.row ?? id)}"]`)!;
    const layer = document.createElement("div");
    layer.className = "metal-faces";
    const at = article.getBoundingClientRect();
    layer.style.cssText = `position:absolute;visibility:visible;left:0;top:${box[1] - at.y}px;width:${face.w}px;height:${face.h}px`;
    for (const piece of face.at) {
      const [x, y, w, h] = piece.r;
      const stand = `position:absolute;left:${x}px;top:${y}px;width:${w}px;height:${h}px;box-sizing:border-box;`;
      if (piece.img !== undefined) {
        const picture = document.createElement("img");
        picture.src = window.__app.pics[piece.img] ?? "";
        picture.decoding = "sync";
        picture.style.cssText = `${stand}max-width:none;object-fit:${piece.fill ? "cover" : "fill"};border-radius:${piece.round ?? 0}px`;
        layer.append(picture);
        continue;
      }
      const slot = on === undefined ? undefined : piece.on?.find(([spot]) => spot === on)?.[1];
      const [r, g, b, a] = paints[slot ?? piece.c] ?? [0, 0, 0, 0];
      if (a === 0) continue;
      const color = `rgba(${r},${g},${b},${a})`;
      if (piece.d !== undefined) {
        const svg = document.createElementNS(svgOf, "svg");
        const path = document.createElementNS(svgOf, "path");
        const [sx, sy, dx, dy] = piece.o!;
        svg.style.cssText = `${stand}overflow:visible`;
        path.setAttribute("d", piece.d);
        path.setAttribute("transform", `matrix(${sx},0,0,${sy},${dx},${dy})`);
        path.style.cssText = piece.line
          ? `fill:none;stroke:${color};stroke-width:${piece.line};${piece.round ? "stroke-linecap:round;stroke-linejoin:round" : ""}`
          : `stroke:none;fill:${color};fill-rule:${piece.even ? "evenodd" : "nonzero"}`;
        if (piece.hole) {
          const [cx, cy, radius] = piece.hole;
          svg.style.maskImage = `radial-gradient(circle at ${cx}px ${cy}px, transparent ${radius - 0.5}px, #000 ${radius + 0.5}px)`;
        }
        svg.append(path);
        layer.append(svg);
      } else if (piece.icon !== undefined) {
        const name = `svg[data-icon="${CSS.escape(piece.icon)}"]`;
        const cut = [...article.querySelectorAll(name), ...document.querySelectorAll(name)].find(
          (one) => one.getAttribute("viewBox")!.startsWith("2.5") === (piece.row === true),
        );
        const icon = cut?.cloneNode(true) as SVGElement | undefined;
        if (!icon) continue;
        icon.removeAttribute("class");
        icon.style.cssText = `${stand}color:${color};${piece.turned ? "transform:rotate(90deg)" : ""}`;
        layer.append(icon);
      } else if (piece.t !== undefined) {
        const words = document.createElement("div");
        const face = `font-family:var(${piece.mono ? "--cv-mono" : "--cv-font"});font-size:${piece.px}px;font-weight:${piece.wt ?? 400};`;
        const more = `${piece.it ? "font-style:italic;" : ""}${piece.tab ? "font-variant-numeric:tabular-nums;" : ""}`;
        const cut =
          piece.cut === undefined
            ? "width:max-content;"
            : `overflow:hidden;text-overflow:${piece.cut ? "ellipsis" : "clip"};`;
        words.style.cssText = `${stand}${face}${more}letter-spacing:${piece.ls ?? 0}px;line-height:${h}px;white-space:pre;color:${color};${cut}`;
        words.textContent = piece.t;
        layer.append(words);
      } else {
        const shape = document.createElement("div");
        shape.style.cssText = `${stand}border-radius:${piece.round ?? 0}px;${piece.line ? `border:${piece.line}px solid ${color}` : `background:${color}`}`;
        layer.append(shape);
      }
    }
    for (const child of article.children)
      if (child.className !== "metal-faces") (child as HTMLElement).style.visibility = "hidden";
    article.append(layer);
  }
}

/** The page's own rows again. */
export function clearFaces(): void {
  for (const layer of document.querySelectorAll(".metal-faces")) {
    for (const child of layer.parentElement!.children) (child as HTMLElement).style.visibility = "";
    layer.remove();
  }
}

/** How many pixels of each of `boxes` differ in the two pictures, by more than a letter's edge can. */
export async function differing(
  page: Page,
  own: Buffer,
  drawn: Buffer,
  boxes: readonly Placed["box"][],
  origin: readonly [x: number, y: number] = [0, 0],
): Promise<number[]> {
  const pictures = [own, drawn].map((one) => one.toString("base64"));
  return page.evaluate(
    async ({ pictures, boxes, origin }) => {
      const read = async (data: string) => {
        const image = await createImageBitmap(await (await fetch(`data:image/png;base64,${data}`)).blob());
        const canvas = new OffscreenCanvas(image.width, image.height);
        const context = canvas.getContext("2d", { willReadFrequently: true })!;
        context.drawImage(image, 0, 0);
        return { context, width: image.width, height: image.height };
      };
      const [a, b] = await Promise.all(pictures.map(read));
      return boxes.map(([x, y, w, h]) => {
        const [left, top] = [Math.max(0, Math.floor(x - origin[0]!) - 2), Math.max(0, Math.floor(y - origin[1]!))];
        const [width, height] = [Math.min(a!.width - left, Math.ceil(w) + 4), Math.min(a!.height - top, Math.ceil(h))];
        if (width <= 0 || height <= 0) return 0;
        const [one, two] = [a!, b!].map(({ context }) => context.getImageData(left, top, width, height).data);
        let count = 0;
        for (let at = 0; at < one!.length; at += 4)
          if ([0, 1, 2].some((channel) => Math.abs(one![at + channel]! - two![at + channel]!) > 40)) count += 1;
        return count;
      });
    },
    { pictures, boxes, origin },
  );
}
