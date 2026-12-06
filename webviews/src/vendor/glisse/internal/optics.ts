// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { mediaQuery } from "./env";
import { depthOf, flat, mask, outline, shapeOf, tuning, whenIdle, type Lens, type LensOptions, type Shape } from "./lens";

// Glass over a picture, a video or a canvas draws all of itself. What's
// behind it is already pixels, so it's made a texture straight from the
// element, and one shader draws the glass's whole face from it, the same in
// every browser: bent through the bevel as Apple's own shader bends it, each
// colour a little further than the last, softened as far as the glass
// frosts, then saturated and tinted as the glass's CSS would.
//
// The bend is the system's: a point `depth` in from the edge by a share x of
// the bevel's width shows what's `bend * (1 - sqrt((2 - x) * x))` further
// in, along the way in from the rim. A bevel as wide as the glass makes it a
// dome, bending all the way to its middle: a lens.
//
// A still picture is uploaded once, and its glass drawn again only when it
// moves. A video or a canvas is uploaded each frame it's on screen, once
// however many glasses are over it.

const MEDIA = /^(IMG|VIDEO|CANVAS)$/;

type Media = HTMLImageElement | HTMLVideoElement | HTMLCanvasElement;

const VERTEX = `#version 300 es
out vec2 st;
void main() {
  vec2 corner = vec2(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0);
  st = vec2(corner.x + 1.0, 1.0 - corner.y) * 0.5;
  gl_Position = vec4(corner, 0.0, 1.0);
}`;

// Lengths are in the canvas's pixels. `under` is the media, which lies over
// `span` pixels with the glass's corner `origin` into it, `finest` being how
// many of its texels a pixel covers, as a level of detail.
//
// The colours split as the system's foreground pass splits them: seven
// readings along the bend, red weighted to the far end, blue to the near,
// green between.
const FRAGMENT = `#version 300 es
precision highp float;
uniform sampler2D under;
uniform vec2 size;
uniform float radius;
uniform float curve;
uniform float turn;
uniform float depth;
uniform float bend;
uniform float split;
uniform float zoom;
uniform float soft;
uniform float finest;
uniform vec2 origin;
uniform vec2 span;
uniform float saturation;
uniform float gain;
uniform vec3 light;
uniform vec4 tint;
uniform float backed;
uniform int count;
uniform vec4 boxes[4];
uniform float rounds[4];
uniform float curves[4];
uniform vec4 paints[4];
in vec2 st;
out vec4 colour;

// A coarse level read once shows its texels as blocks. Nine readings a texel
// apart, weighted as a Gaussian, one level finer, are as soft and smooth.
vec3 media(vec2 point, float level) {
  vec2 uv = (origin + point) / span;
  if (level < 0.5) return textureLod(under, uv, level).rgb;
  float finer = max(level - 1.0, 0.0);
  vec2 step_ = exp2(finer) / vec2(textureSize(under, 0));
  vec3 sum = textureLod(under, uv, finer).rgb * 4.0;
  sum += (textureLod(under, uv + vec2(step_.x, 0.0), finer).rgb + textureLod(under, uv - vec2(step_.x, 0.0), finer).rgb +
          textureLod(under, uv + vec2(0.0, step_.y), finer).rgb + textureLod(under, uv - vec2(0.0, step_.y), finer).rgb) * 2.0;
  sum += textureLod(under, uv + step_, finer).rgb + textureLod(under, uv - step_, finer).rgb +
         textureLod(under, uv + vec2(step_.x, -step_.y), finer).rgb + textureLod(under, uv + vec2(-step_.x, step_.y), finer).rgb;
  return sum / 16.0;
}

// The way a corner's curve faces where it passes through a point, the curve
// being x^e + y^e = 1: e is 2 for a circle's and more for a squarer one, as
// CSS's corner-shape has it (see lens.ts). The larger of the two is brought
// to 1 first, as a high power of a small number is nothing at all.
vec2 facing(vec2 at, float e) {
  return normalize(pow(at / max(at.x, at.y), vec2(e - 1.0)));
}

// The point of that curve in line with a point, from the corner's centre.
vec2 onto(vec2 at, float e) {
  float most = max(at.x, at.y);
  return at / (most * pow(pow(at.x / most, e) + pow(at.y / most, e), 1.0 / e));
}

// How far outside a rounded box's edge a point is, given how far past the
// centre of its nearest corner it is, the corner being r across. In a corner
// squarer than a circle's there's no formula for it: from the point of the
// curve it's in line with, it's a few steps along the curve to the nearest.
float outside(vec2 corner, float r, float e) {
  if (e == 2.0 || r <= 0.0 || corner.x <= 0.0 || corner.y <= 0.0)
    return length(max(corner, 0.0)) + min(max(corner.x, corner.y), 0.0) - r;
  vec2 at = corner / r;
  vec2 near = onto(at, e);
  for (int i = 0; i < 6; i++) {
    vec2 along = facing(near, e).yx * vec2(-1.0, 1.0);
    near = onto(max(near + along * dot(at - near, along), 1e-6), e);
  }
  return sign(dot(at - near, facing(near, e))) * distance(at, near) * r;
}

// What's under the glass at a point: the media, if there is any, then each
// layer over it, a rounded box of one colour, softened as far as the frost.
vec4 seen(vec2 point, float level) {
  vec4 shown = backed > 0.5 ? vec4(media(point, level), 1.0) : vec4(0.0);
  float feather = max(1.0, exp2(soft) * 0.5);
  for (int i = 0; i < 4; i++) {
    if (i >= count) break;
    float away = outside(abs(point - boxes[i].xy) - boxes[i].zw + rounds[i], rounds[i], curves[i]);
    float cover = clamp(0.5 - away / feather, 0.0, 1.0) * paints[i].a;
    shown = shown * (1.0 - cover) + vec4(paints[i].rgb * cover, cover);
  }
  return shown;
}

void main() {
  vec2 point = st * size;
  vec2 from = point - size * 0.5;
  float edge = outside(abs(from) - size * 0.5 + radius, radius, curve);

  // The way in from the rim, turned smoothly round each corner.
  vec2 round = abs(from) - size * 0.5 + turn;
  vec2 out_ = round.x > 0.0 && round.y > 0.0
    ? sign(from) * (curve == 2.0 ? normalize(round) : facing(round, curve))
    : round.x > round.y ? vec2(sign(from.x), 0.0) : vec2(0.0, sign(from.y));

  float x = clamp(-edge / max(depth, 0.001), 0.0, 1.0);
  float pull = bend * (1.0 - sqrt((2.0 - x) * x));
  vec2 base = size * 0.5 + from / zoom - out_ * pull;
  vec2 spread = out_ * pull * split;
  // What's bent is also squeezed, so it's read a little softer.
  float level = max(0.0, finest + soft);

  vec4 shown;
  if (dot(spread, spread) < 0.04) {
    shown = seen(base, level);
  } else {
    // Read as softly as the readings are apart, so the colours run into each other and don't band.
    float wide = max(level, finest + log2(max(length(spread) / 3.0, 1.0)));
    vec4 a = seen(base + spread, wide);
    vec4 b = seen(base + spread * 0.6667, wide);
    vec4 c = seen(base + spread * 0.3333, wide);
    vec4 d = seen(base, wide);
    vec4 e = seen(base - spread * 0.3333, wide);
    vec4 f = seen(base - spread * 0.6667, wide);
    vec4 g = seen(base - spread, wide);
    shown = vec4(
      (a.r + b.r * 0.6667 + c.r * 0.3333) * 0.5,
      (b.g * 0.3333 + c.g * 0.6667 + d.g + e.g * 0.6667 + f.g * 0.3333) / 3.0,
      (e.b * 0.3333 + f.b * 0.6667 + g.b) * 0.5,
      (a.a + b.a + c.a + d.a + e.a + f.a + g.a) / 7.0
    );
  }

  // Colours are held times their alpha.
  shown.rgb = min(shown.rgb * gain, shown.a);
  float grey = dot(shown.rgb, vec3(0.2126, 0.7152, 0.0722));
  shown.rgb = clamp(mix(vec3(grey), shown.rgb, saturation), 0.0, shown.a);
  shown = shown * (1.0 - tint.a) + vec4(tint.rgb * tint.a, tint.a);

  // The rim catches the light as the system's key and fill highlights do: a
  // fine line along the edge and a soft glow inside it, brightest where they
  // face the light from the upper left and, less, its echo from the lower right.
  if (light.y > 0.0) {
    float line = clamp(1.0 + edge / light.x, 0.0, 1.0);
    float glow = clamp(1.0 + edge / light.z, 0.0, 1.0);
    float key = clamp(dot(out_, vec2(-0.7071, -0.7071)), 0.0, 1.0);
    float fill = clamp(dot(out_, vec2(0.7071, 0.7071)), 0.0, 1.0);
    float lit = light.y * (0.3 + 0.7 * max(key, 0.6 * fill)) * max(line * line, 0.45 * glow * glow);
    shown = shown * (1.0 - lit) + vec4(lit);
  }
  colour = shown * clamp(0.5 - edge, 0.0, 1.0);
}`;

const UNIFORMS = [
  "size",
  "radius",
  "curve",
  "turn",
  "depth",
  "bend",
  "split",
  "zoom",
  "soft",
  "finest",
  "origin",
  "span",
  "saturation",
  "gain",
  "light",
  "tint",
  "backed",
  "count",
  "boxes",
  "rounds",
  "curves",
  "paints",
] as const;

interface Stage {
  canvas: HTMLCanvasElement;
  gl: WebGL2RenderingContext;
  at: Record<(typeof UNIFORMS)[number], WebGLUniformLocation | null>;
  largest: number;
  /** For reading colours, and for scaling down pictures too large for a texture. */
  pen: CanvasRenderingContext2D;
}

let shared: Stage | null | undefined;
// How many contexts were lost one after another, each soon after it was made.
let losses = 0;
let made = 0;

function stage(): Stage | null {
  if (shared !== undefined) return shared;
  shared = null;
  if (typeof document === "undefined") return null;
  try {
    shared = build();
  } catch {
    // No WebGL 2 to be had: the glass bends its backdrop another way.
  }
  return shared;
}

function build(): Stage | null {
  const canvas = document.createElement("canvas");
  const gl = canvas.getContext?.("webgl2", { antialias: false, depth: false, stencil: false, premultipliedAlpha: true });
  const pen = document.createElement("canvas").getContext?.("2d", { willReadFrequently: true });
  if (!gl || !pen) return null;
  const program = gl.createProgram();
  for (const [type, source] of [
    [gl.VERTEX_SHADER, VERTEX],
    [gl.FRAGMENT_SHADER, FRAGMENT],
  ] as const) {
    const shader = gl.createShader(type)!;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
  }
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) return null;
  gl.useProgram(program);
  gl.uniform1i(gl.getUniformLocation(program, "under"), 0);
  gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
  gl.enable(gl.SCISSOR_TEST);
  // A lost context comes back as a new stage, and every texture with it;
  // one lost again and again isn't asked for any more.
  canvas.addEventListener(
    "webglcontextlost",
    () => {
      // One the browser took back from a hidden page says nothing of the next,
      // and one that lasted a while was a good one.
      if (document.visibilityState !== "hidden") losses = performance.now() - made > 10_000 ? 1 : losses + 1;
      shared = losses > 3 ? null : undefined;
      for (const source of sources.values()) source.texture = null;
    },
    { once: true },
  );
  made = performance.now();
  // WebKit readies a shader for the GPU only as it first draws with it, which holds a frame up for some 50ms: it
  // draws once now, so the first glass to be lifted doesn't wait for that.
  const blank = gl.createTexture();
  gl.bindTexture(gl.TEXTURE_2D, blank);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array(4));
  gl.viewport(0, 0, 1, 1);
  gl.scissor(0, 0, 1, 1);
  gl.drawArrays(gl.TRIANGLES, 0, 3);
  pen.drawImage(canvas, 0, 0);
  gl.deleteTexture(blank);
  const at = Object.fromEntries(UNIFORMS.map((name) => [name, gl.getUniformLocation(program, name)])) as Stage["at"];
  return { canvas, gl, at, largest: Math.min(Number(gl.getParameter(gl.MAX_TEXTURE_SIZE)) || 4096, 8192), pen };
}

/** A picture, video or canvas behind glass, as a texture. */
interface Source {
  media: Media;
  texture: WebGLTexture | null;
  /** The texture's size, in texels. */
  width: number;
  height: number;
  /** What the texture was last uploaded from, and on which frame. */
  shows: unknown;
  frame: number;
  /** Counts up each time the texture changes. */
  version: number;
  /** Set once the media turns out to be from another origin, which no page may read. */
  barred: boolean;
  /** How many frames a video has shown, where the browser tells. */
  shot?: number;
  /** The lenses drawing from it now, and how many were made over it, drawing or not. */
  lenses: Set<Drawn>;
  held: number;
  /** Lenses that gave way to another kind when it was barred, to draw again should it load something else. */
  again: Set<() => void>;
  /** Stops listening for that. */
  unwatch?: () => void;
  /** The wait to let go of it, once no lens is over it. */
  spare?: ReturnType<typeof setTimeout>;
}

// How long a picture read for glass is kept once no glass is over it, in ms:
// a menu opened over it again, as one asked for at the pointer is time after
// time, then has it ready, where reading it anew would hold up its first frame.
const KEPT = 30_000;

const sources = new Map<Media, Source>();

/** The media's own size, in its pixels, or null until it has one. */
function natural(media: Media): [number, number] | null {
  const [width, height] =
    media instanceof HTMLImageElement
      ? [media.naturalWidth, media.naturalHeight]
      : media instanceof HTMLVideoElement
        ? [media.videoWidth, media.videoHeight]
        : [media.width, media.height];
  if (!width || !height) return null;
  if (media instanceof HTMLImageElement && !media.complete) return null;
  if (media instanceof HTMLVideoElement && media.readyState < 2) return null;
  return [width, height];
}

// What the media shows now. A video says when it has a new frame, where the
// browser tells (its time moves on between frames too); a canvas can't say,
// so it's taken to change every frame.
const showing = ({ media, shot }: Source, frame: number): unknown =>
  media instanceof HTMLImageElement ? decodedAs(media) : media instanceof HTMLVideoElement ? (shot ?? media.currentTime) : frame;

const decodes = new WeakMap<HTMLImageElement, { of: string; done: boolean }>();

// WebKit gives a texture black for a picture it has loaded but not yet
// decoded, and says nothing when it has: a picture shows something else once
// it's decoded, so it's taken again then.
function decodedAs(picture: HTMLImageElement): string {
  const of = picture.currentSrc || picture.src;
  if (typeof picture.decode !== "function") return of;
  let decode = decodes.get(picture);
  if (decode?.of !== of) {
    const made = { of, done: false };
    decodes.set(picture, (decode = made));
    const settle = () => void (made.done = true);
    picture.decode().then(settle, settle);
  }
  return decode.done ? of : `${of} `;
}

// Follows the media for as long as glass is over it: a picture or video that
// loads something else may be readable where the last wasn't, and a video's
// frames are counted as they're shown.
function watch(source: Source): void {
  const video = source.media;
  if (video instanceof HTMLCanvasElement) return;
  const loaded = () => {
    if (!source.barred) return;
    source.barred = false;
    const again = [...source.again];
    source.again.clear();
    for (const draw of again) draw();
  };
  const event = video instanceof HTMLVideoElement ? "loadeddata" : "load";
  video.addEventListener(event, loaded);
  source.unwatch = () => video.removeEventListener(event, loaded);
  if (!(video instanceof HTMLVideoElement) || !video.requestVideoFrameCallback) return;
  source.shot = 0;
  const next = () => {
    if (!source.held) return;
    source.shot!++;
    video.requestVideoFrameCallback(next);
  };
  video.requestVideoFrameCallback(next);
}

/** Brings the source's texture up to date. False until there's something to show. */
function refresh(on: Stage, source: Source, frame: number): boolean {
  if (source.barred) return false;
  if (source.frame === frame) return !!source.texture;
  source.frame = frame;
  const { media } = source;
  // Taken off the page, it's shown as it last was: a canvas removed may have nothing left to read.
  if (!media.isConnected) return !!source.texture;
  if (media instanceof HTMLCanvasElement) painted = true;
  const own = natural(media);
  if (!own) return !!source.texture;
  const shows = showing(source, frame);
  if (source.texture && shows === source.shows) return true;
  const { gl } = on;
  if (!source.texture) {
    source.texture = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, source.texture);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  } else gl.bindTexture(gl.TEXTURE_2D, source.texture);
  try {
    const fits = Math.min(1, on.largest / own[0], on.largest / own[1]);
    if (fits < 1) {
      // Too large for a texture: scaled down on a canvas first.
      const paper = on.pen.canvas;
      paper.width = Math.floor(own[0] * fits);
      paper.height = Math.floor(own[1] * fits);
      on.pen.drawImage(media, 0, 0, paper.width, paper.height);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, paper);
      [source.width, source.height] = [paper.width, paper.height];
    } else {
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, media);
      [source.width, source.height] = own;
    }
  } catch {
    source.barred = true;
    gl.deleteTexture(source.texture);
    source.texture = null;
    for (const lens of source.lenses) lens.bar();
    return false;
  }
  gl.generateMipmap(gl.TEXTURE_2D);
  source.shows = shows;
  source.version++;
  return true;
}

/** How far a filter's `name()` goes, as a number: 1 where it has none. */
function amountOf(filter: string, name: string): number {
  const [, amount, percent] = new RegExp(`${name}\\(\\s*([\\d.]+)(%?)\\s*\\)`).exec(filter) ?? [];
  return amount ? parseFloat(amount) / (percent ? 100 : 1) : 1;
}

/**
 * How glass finishes what's behind it before its tint, as styles.css does:
 * brightened by `gain`, which clips its highlights, then saturated. Read from
 * its `--lg-filter` where that's set, else from `--lg-gain` and `--lg-saturate`.
 */
export function finishOf(style: CSSStyleDeclaration): { gain: number; saturation: number } {
  const filter = style.getPropertyValue("--lg-filter");
  if (filter.trim()) return { gain: amountOf(filter, "brightness"), saturation: amountOf(filter, "saturate") };
  const gain = parseFloat(style.getPropertyValue("--lg-gain"));
  const saturation = parseFloat(style.getPropertyValue("--lg-saturate"));
  return { gain: Number.isFinite(gain) ? gain : 1, saturation: Number.isFinite(saturation) ? saturation : 1.5 };
}

/** Where the media's pixels lie on the page: its box, as `object-fit` and `object-position` place them in it. */
export function placed(media: Media, own: [number, number], style: CSSStyleDeclaration): DOMRect {
  const box = media.getBoundingClientRect();
  const fit = style.objectFit;
  if (fit === "fill" || !fit) return box;
  const across = box.width / own[0];
  const down = box.height / own[1];
  let scale = fit === "cover" ? Math.max(across, down) : fit === "contain" ? Math.min(across, down) : 1;
  // `none` shows the media at its own size, as the layout sizes it; a transform scales that too.
  if (fit === "none" || fit === "scale-down") {
    const laid = media.offsetWidth ? box.width / media.offsetWidth : 1;
    scale = fit === "none" ? laid : Math.min(laid, across, down);
  }
  const width = own[0] * scale;
  const height = own[1] * scale;
  const [x = "50%", y = "50%"] = style.objectPosition.split(" ");
  const along = (value: string, free: number, laid: number) =>
    value.endsWith("%") ? (free * parseFloat(value)) / 100 : (parseFloat(value) || 0) * laid;
  return new DOMRect(
    box.x + along(x, box.width - width, media.offsetWidth ? box.width / media.offsetWidth : 1),
    box.y + along(y, box.height - height, media.offsetHeight ? box.height / media.offsetHeight : 1),
    width,
    height,
  );
}

interface Drawn {
  draw(on: Stage, frame: number): void;
  /**
   * The media can't be read, or there's no drawing any more (`lost`): the
   * glass goes back to frosting its backdrop.
   */
  bar(lost?: boolean): void;
}

const lenses = new Set<Drawn>();
let ticking = 0;
let frames = 0;
// Whether a canvas was read this frame.
let painted = false;
// A canvas the page draws afresh each frame, as WebGL's is, shows nothing
// until it's drawn that frame. So over a canvas the next tick is asked for
// only once this frame's callbacks have asked for theirs, in a task of its
// own: it then comes after them, whichever of them began first.
const LATER = -1;
let after: MessageChannel | undefined;
function later(): void {
  if (!after) {
    after = new MessageChannel();
    after.port1.onmessage = () => {
      if (ticking === LATER) ticking = lenses.size ? requestAnimationFrame(tick) : 0;
    };
  }
  ticking = LATER;
  after.port2.postMessage(0);
}

function tick(): void {
  frames++;
  painted = false;
  const on = stage();
  if (on) {
    for (const lens of lenses) lens.draw(on, frames);
  } else {
    // The context was lost and no other is to be had.
    for (const lens of [...lenses]) lens.bar(true);
    lenses.clear();
  }
  if (!lenses.size) ticking = 0;
  else if (painted && typeof MessageChannel !== "undefined") later();
  else ticking = requestAnimationFrame(tick);
}

const colours = new Map<string, [number, number, number, number]>();
let swatch: CanvasRenderingContext2D | null | undefined;

// A CSS colour as red, green, blue and alpha, each from 0 to 1.
function parse(colour: string): [number, number, number, number] {
  let parsed = colours.get(colour);
  if (parsed) return parsed;
  if (swatch === undefined) {
    const canvas = document.createElement("canvas");
    canvas.width = canvas.height = 1;
    swatch = canvas.getContext("2d", { willReadFrequently: true });
  }
  const pen = swatch;
  if (!pen) return [0, 0, 0, 0];
  pen.clearRect(0, 0, 1, 1);
  pen.fillStyle = "#0000";
  pen.fillStyle = colour;
  pen.fillRect(0, 0, 1, 1);
  const [r = 0, g = 0, b = 0, a = 0] = pen.getImageData(0, 0, 1, 1).data;
  parsed = [r / 255, g / 255, b / 255, a / 255];
  if (colours.size > 64) colours.clear();
  colours.set(colour, parsed);
  return parsed;
}

/** Whether glass over `source` draws all of itself: it's a picture, a video or a canvas, and there's WebGL 2. */
export const drawsWhole = (source: HTMLElement): source is Media => MEDIA.test(source.tagName) && !!stage();

/** Whether there's WebGL 2 to draw glass with at all. */
export const drawsGlass = (): boolean => !!stage();

/** How wide the glass's bevel is, in px: `--lg-glass-depth` of half its shorter side when that's set. */
export function bevel(style: CSSStyleDeclaration, shape: Shape, options: LensOptions): number {
  const share = parseFloat(style.getPropertyValue("--lg-glass-depth"));
  return Number.isFinite(share) ? (Math.max(0, Math.min(1, share)) * Math.min(shape.width, shape.height)) / 2 : depthOf(shape, options);
}

/** What a drawn lens is over, besides any media, and how it bends. */
export interface Optic {
  /**
   * Boxes of one colour under the lens, such as a track and its fill, bottom
   * first, at most four. Each is drawn by its box, corner radius, background
   * colour and opacity, read every frame.
   */
  layers?: () => readonly HTMLElement[];
  /** What the lens shows in place of: hidden under the lens, so it isn't seen twice. */
  replaces?: HTMLElement;
  /**
   * The bevel's width as a share of half the lens's shorter side, how far it
   * bends as a share of that width, how far its colours split, its frost in
   * px, and how many times larger it shows what's under it; how far it
   * saturates that, 1.5 times unless said; and how brightly its rim catches
   * the light, from 0 to 1, for glass with no lit rim of its own. Left out,
   * the glass's own settings are read (see refraction.ts).
   */
  tune?: { depth: number; bend: number; dispersion: number; blur: number; zoom?: number; saturate?: number; rim?: number };
  /**
   * Makes the lens to use instead if the media turns out to be unreadable,
   * being from another origin: one that bends without reading pixels.
   */
  instead?: () => Lens;
}

// A box the size of the lens with its corners, as a mask.
const hole = (shape: Shape) =>
  `url("data:image/svg+xml,${encodeURIComponent(
    `<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 ${shape.width} ${shape.height}' preserveAspectRatio='none'>${
      shape.exponent ? `<path d='${outline(shape)}'/>` : `<rect width='${shape.width}' height='${shape.height}' rx='${shape.radius}'/>`
    }</svg>`,
  )}")`;

/**
 * Makes `glass` a lens that draws its whole face, in a canvas kept inside
 * it, under everything else it holds: `media` bent, and over it the layers
 * of `optic`. It follows the glass and what's under it by itself, each
 * frame, so `update` does nothing.
 */
export function createOpticLens(glass: HTMLElement, media: Media | null, options: LensOptions, optic: Optic = {}): Lens {
  const { layers, replaces, tune, instead } = optic;
  let other: Lens | null = null;
  const layer = document.createElement("i");
  layer.className = "lg-drawn";
  layer.setAttribute("aria-hidden", "true");
  const canvas = document.createElement("canvas");
  const to = canvas.getContext("2d");
  layer.append(canvas);

  let source = media ? sources.get(media) : undefined;
  if (media && !source) {
    source = { media, texture: null, width: 0, height: 0, shows: undefined, frame: -1, version: 0, barred: false, lenses: new Set(), held: 0, again: new Set() };
    sources.set(media, source);
  }
  if (source && !source.held++) {
    clearTimeout(source.spare);
    source.unwatch?.();
    watch(source);
  }
  const from = source ?? null;
  // A lens that's lifted later, as a thumb is, has its stage and its picture made ready meanwhile, so its first
  // lift doesn't wait on either. Not for someone who's asked for less transparency, who is shown neither.
  const ready = whenIdle(() => {
    if (gone || mediaQuery("(prefers-reduced-transparency: reduce), (prefers-contrast: more)").matches) return;
    const on = stage();
    if (on && from && !from.texture && media instanceof HTMLImageElement) refresh(on, from, frames);
  });
  const boxes = new Float32Array(16);
  const rounds = new Float32Array(4);
  const curves = new Float32Array(4);
  const paints = new Float32Array(16);

  let active = false;
  let gone = false;
  let shape: Shape | null = null;
  let depth = 0;
  let bend = 0;
  let dispersion = 0;
  let blur = 0;
  let saturation = 1.5;
  let gain = 1;
  let zoom = 1;
  let last = "";
  let was = "";
  let cut = "";
  let masked = "";
  let style: CSSStyleDeclaration | null = null;
  let fit: CSSStyleDeclaration | null = null;

  const read = () => {
    style = getComputedStyle(glass);
    fit = media ? getComputedStyle(media) : null;
    shape = shapeOf(glass, style);
    if (!shape) return;
    if (tune) {
      depth = (tune.depth * Math.min(shape.width, shape.height)) / 2;
      // Flat, it shows what's under it where it is, at its own size (see lens.ts).
      const bends = !flat(glass);
      bend = bends ? tune.bend * depth : 0;
      ({ dispersion, blur } = tune);
      saturation = tune.saturate ?? 1.5;
      gain = 1;
      zoom = bends ? (tune.zoom ?? 1) : 1;
    } else {
      depth = bevel(style, shape, options);
      const tuned = tuning(style, shape, options);
      // The strength is a share of the bevel's width, and pulls from half that far (see lens.ts).
      bend = (tuned.reach / Math.max(depthOf(shape, options), 0.001)) * depth * 0.5;
      dispersion = tuned.dispersion;
      const frost = parseFloat(style.getPropertyValue("--lg-blur"));
      blur = Number.isFinite(frost) ? frost : 3;
      ({ gain, saturation } = finishOf(style));
      const grown = parseFloat(style.getPropertyValue("--lg-glass-zoom"));
      zoom = Number.isFinite(grown) ? Math.max(0.25, Math.min(8, grown)) : 1;
    }
    cut = replaces ? hole(shape) : "";
    // Read again with nothing changed, as after each render, what's drawn still stands.
    const now = [shape.width, shape.height, shape.radius, shape.exponent ?? 2, depth, bend, dispersion, blur, saturation, gain, zoom].join("|");
    if (now === was) return;
    was = now;
    last = "";
    masked = "";
  };

  const show = (on: boolean) => {
    if (on) {
      if (layer.parentNode !== glass) glass.prepend(layer);
    } else {
      layer.remove();
      glass.removeAttribute("data-drawn");
    }
  };

  // The media has loaded something else, which may be readable: the lens draws again.
  const retry = () => {
    if (gone || !other) return;
    other.setActive(false);
    other.destroy();
    other = null;
    if (!active) return;
    active = false;
    lens.setActive(true);
  };

  const drawn: Drawn = {
    bar(lost) {
      // With layers of its own to draw, the lens goes on drawing those.
      if (layers && !lost) return;
      show(false);
      if (replaces) mask(replaces);
      masked = "";
      from?.lenses.delete(drawn);
      lenses.delete(drawn);
      if (other || !instead) return;
      other = instead();
      if (!lost) from?.again.add(retry);
      if (active) other.setActive(true);
    },
    draw(on, frame) {
      if (!to || !shape || !style) return;
      // Laid out at another size, as a menu's card is while it grows, it has
      // another shape: only glass scaled as it stands keeps the one it had.
      if (glass.offsetWidth !== shape.width || glass.offsetHeight !== shape.height) {
        read();
        if (!shape) return;
      }
      const at = glass.getBoundingClientRect();
      if (!at.width || !at.height || at.bottom < 0 || at.right < 0 || at.top > innerHeight || at.left > innerWidth) return;
      // Hidden, as it is for someone who's asked for less transparency, it isn't drawn.
      if (layer.checkVisibility?.() === false) return;
      const density = Math.min(devicePixelRatio || 1, 2);
      let box = at;
      // A picture that can't be read is left out, as if there were none.
      const backing = from && !(from.barred && layers) ? from : null;
      if (backing && media && fit) {
        if (!refresh(on, backing, frame)) return;
        const own = natural(media);
        if (!own) return;
        box = placed(media, own, fit);
        if (!box.width || !box.height) return;
      }
      // React may have replaced everything in the glass.
      if (layer.parentNode !== glass) show(true);

      // Over media the drawing is solid, and covers what it replaces by itself.
      if (replaces && !backing) {
        const behind = replaces.getBoundingClientRect();
        const unit = replaces.offsetWidth ? behind.width / replaces.offsetWidth : 1;
        const position = `${((at.x - behind.x) / unit).toFixed(2)}px ${((at.y - behind.y) / unit).toFixed(2)}px, 0 0`;
        const size = `${(at.width / unit).toFixed(2)}px ${(at.height / unit).toFixed(2)}px, 100% 100%`;
        if (position + size !== masked) {
          masked = position + size;
          mask(replaces, { image: `${cut}, linear-gradient(#000, #000)`, position, size });
        }
      }

      // Each layer's box, from the glass's corner, and its colour.
      let count = 0;
      for (const each of layers?.() ?? []) {
        if (count === 4) break;
        const its = each.getBoundingClientRect();
        if (!its.width || !its.height) continue;
        const look = getComputedStyle(each);
        const [r, g, b, a] = parse(look.backgroundColor);
        const alpha = a * (parseFloat(look.opacity) || 0);
        if (alpha <= 0) continue;
        const grown = each.offsetWidth ? its.width / each.offsetWidth : 1;
        boxes.set(
          [
            (its.x + its.width / 2 - at.x) * density,
            (its.y + its.height / 2 - at.y) * density,
            (its.width / 2) * density,
            (its.height / 2) * density,
          ],
          count * 4,
        );
        const cornered = shapeOf(each, look);
        rounds[count] = (cornered?.radius ?? 0) * grown * density;
        curves[count] = cornered?.exponent ?? 2;
        paints.set([r, g, b, alpha], count * 4);
        count++;
      }
      const tint = style.backgroundColor;
      const key = [
        (at.x - box.x).toFixed(2),
        (at.y - box.y).toFixed(2),
        at.width.toFixed(2),
        at.height.toFixed(2),
        box.width.toFixed(2),
        box.height.toFixed(2),
        density,
        depth,
        bend,
        dispersion,
        blur,
        tint,
        backing?.version,
        count,
        count ? boxes.subarray(0, count * 4).join() + rounds.subarray(0, count).join() + curves.subarray(0, count).join() + paints.subarray(0, count * 4).join() : "",
      ].join("|");
      if (key === last) return;
      last = key;

      const width = Math.round(at.width * density);
      const height = Math.round(at.height * density);
      const { gl, at: set } = on;
      // The stage is made anew to be made larger, which is slow: it's given
      // room to spare, so that glass growing frame by frame, as a pressed
      // one may, has it made anew once rather than every frame.
      const roomy = (side: number) => Math.ceil((side * 1.25) / 64) * 64;
      if (on.canvas.width < width) on.canvas.width = roomy(width);
      if (on.canvas.height < height) on.canvas.height = roomy(height);
      // The glass may be scaled, and everything about it with it.
      const scale = (Math.min(at.width, at.height) / Math.min(shape.width, shape.height)) * density;
      const round = Math.min(Math.max(shape.radius, depth), Math.min(shape.width, shape.height) / 2);
      gl.viewport(0, 0, width, height);
      gl.scissor(0, 0, width, height);
      gl.clearColor(0, 0, 0, 0);
      gl.clear(gl.COLOR_BUFFER_BIT);
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, backing?.texture ?? null);
      gl.uniform1f(set.backed, backing ? 1 : 0);
      gl.uniform1i(set.count, count);
      if (count) {
        gl.uniform4fv(set.boxes, boxes);
        gl.uniform1fv(set.rounds, rounds);
        gl.uniform1fv(set.curves, curves);
        gl.uniform4fv(set.paints, paints);
      }
      gl.uniform2f(set.size, width, height);
      gl.uniform1f(set.radius, shape.radius * scale);
      gl.uniform1f(set.curve, shape.exponent ?? 2);
      gl.uniform1f(set.turn, round * scale);
      gl.uniform1f(set.depth, depth * scale);
      gl.uniform1f(set.bend, bend * scale);
      gl.uniform1f(set.split, 0.2 * dispersion);
      gl.uniform1f(set.zoom, zoom);
      gl.uniform2f(set.origin, (at.x - box.x) * density, (at.y - box.y) * density);
      gl.uniform2f(set.span, box.width * density, box.height * density);
      // A Gaussian of this deviation is about as soft as a texel 2.5 deviations wide.
      const texels = from ? Math.max(from.width / (box.width * density), from.height / (box.height * density)) : 1;
      gl.uniform1f(set.finest, Math.log2(Math.max(texels, 1e-3)));
      gl.uniform1f(set.soft, Math.log2(Math.max(1, 2.5 * blur * scale)));
      gl.uniform1f(set.saturation, saturation);
      gl.uniform1f(set.gain, gain);
      gl.uniform3f(set.light, 1.5 * density, tune?.rim ?? 0, Math.max(1.5 * density, 0.07 * Math.min(width, height)));
      gl.uniform4f(set.tint, ...parse(tint));
      gl.drawArrays(gl.TRIANGLES, 0, 3);

      if (canvas.width !== width || canvas.height !== height) {
        canvas.width = width;
        canvas.height = height;
      } else to.clearRect(0, 0, width, height);
      // The stage draws from its bottom left.
      to.drawImage(on.canvas, 0, on.canvas.height - height, width, height, 0, 0, width, height);
      // Only now is there a face to show in place of the glass's own frost.
      if (!glass.hasAttribute("data-drawn")) glass.setAttribute("data-drawn", "whole");
    },
  };

  const lens: Lens = {
    setActive(next) {
      if (next === active) return;
      active = next;
      if (instead && !other && (layers ? !stage() : from?.barred)) {
        other = instead();
        if (stage()) from?.again.add(retry);
      }
      if (other) return other.setActive(next);
      if (active) {
        if ((from?.barred && !layers) || !stage()) return;
        read();
        show(true);
        from?.lenses.add(drawn);
        lenses.add(drawn);
        // Drawn now, not on the next frame: glass first seen, or just lifted, would be a frame without its bend.
        drawn.draw(stage()!, frames);
        ticking ||= requestAnimationFrame(tick);
      } else {
        show(false);
        if (replaces) mask(replaces);
        masked = "";
        from?.lenses.delete(drawn);
        lenses.delete(drawn);
      }
    },
    update(amount) {
      other?.update(amount);
    },
    refit() {
      if (other) other.refit();
      else if (active) read();
    },
    destroy() {
      if (gone) return;
      gone = true;
      ready();
      lens.setActive(false);
      other?.destroy();
      from?.again.delete(retry);
      if (!from || !media || --from.held > 0) return;
      from.spare = setTimeout(() => {
        if (from.held) return;
        from.unwatch?.();
        if (from.texture && shared) shared.gl.deleteTexture(from.texture);
        from.texture = null;
        if (sources.get(media) === from) sources.delete(media);
      }, KEPT);
    },
  };
  return lens;
}
