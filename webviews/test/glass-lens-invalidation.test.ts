// Fast JSDOM unit tests for GlassLens mutation/motion filtering and active-vertex bufferSubData uploads.
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { importWithDom } from "./support/importWithDom";

const { installGlassLens, glassLensState } = await importWithDom(() => import("../src/ui/glass/lens"));

let dom: JSDOM | undefined;

afterEach(() => {
  dom?.window.close();
  dom = undefined;
});

test("lens ignores unrelated DOM mutations and motion events, and uploads only active vertices", async () => {
  dom = new JSDOM(
    `<!doctype html><html data-glass="lens"><body>
      <div id="transcript"><div id="row"><span>hello</span></div></div>
      <div id="glass-wrap"><div class="ui-glass" id="pill"></div></div>
    </body></html>`,
    { pretendToBeVisual: true },
  );
  const win = dom.window as unknown as Window & typeof globalThis & { cmuxTheme?: unknown };
  const doc = dom.window.document;

  const uploadedLengths: number[] = [];
  const fakeGl = {
    VERTEX_SHADER: 0x8b31,
    FRAGMENT_SHADER: 0x8b30,
    COMPILE_STATUS: 0x8b81,
    LINK_STATUS: 0x8b82,
    ARRAY_BUFFER: 0x8892,
    DYNAMIC_DRAW: 0x88e8,
    FLOAT: 0x1406,
    TEXTURE_2D: 0x0de1,
    RGBA: 0x1908,
    UNSIGNED_BYTE: 0x1401,
    LINEAR_MIPMAP_LINEAR: 0x2703,
    LINEAR: 0x2601,
    CLAMP_TO_EDGE: 0x812f,
    TEXTURE_MIN_FILTER: 0x2801,
    TEXTURE_MAG_FILTER: 0x2800,
    TEXTURE_WRAP_S: 0x2802,
    TEXTURE_WRAP_T: 0x2803,
    UNPACK_PREMULTIPLY_ALPHA_WEBGL: 0x9241,
    COLOR_BUFFER_BIT: 0x4000,
    TRIANGLES: 0x0004,
    BLEND: 0x0be2,
    ONE: 1,
    ONE_MINUS_SRC_ALPHA: 0x0303,
    TEXTURE0: 0x84c0,
    drawingBufferWidth: 800,
    drawingBufferHeight: 600,
    createShader: () => ({}),
    shaderSource: () => {},
    compileShader: () => {},
    getShaderParameter: () => true,
    getShaderInfoLog: () => "",
    deleteShader: () => {},
    createProgram: () => ({}),
    attachShader: () => {},
    bindAttribLocation: () => {},
    linkProgram: () => {},
    getProgramParameter: () => true,
    getProgramInfoLog: () => "",
    deleteProgram: () => {},
    useProgram: () => {},
    createBuffer: () => ({}),
    bindBuffer: () => {},
    bufferData: () => {},
    bufferSubData: (_target: number, _offset: number, data: ArrayBufferView) => {
      uploadedLengths.push((data as Float32Array).length);
    },
    getAttribLocation: () => 0,
    enableVertexAttribArray: () => {},
    vertexAttribPointer: () => {},
    getUniformLocation: () => ({}),
    createTexture: () => ({}),
    activeTexture: () => {},
    bindTexture: () => {},
    pixelStorei: () => {},
    texImage2D: () => {},
    texParameteri: () => {},
    generateMipmap: () => {},
    enable: () => {},
    blendFunc: () => {},
    viewport: () => {},
    clearColor: () => {},
    clear: () => {},
    uniform1i: () => {},
    uniform1f: () => {},
    uniform2f: () => {},
    uniform3f: () => {},
    uniform4f: () => {},
    drawArrays: () => {},
    getExtension: () => null,
  };
  const fake2d = {
    imageSmoothingQuality: "high",
    drawImage: () => {},
  };

  Object.defineProperty(win.HTMLCanvasElement.prototype, "getContext", {
    configurable: true,
    value(kind: string) {
      if (kind === "2d") return fake2d;
      if (kind === "webgl" || kind === "webgl2") return fakeGl;
      return null;
    },
  });
  Object.defineProperty(win.HTMLImageElement.prototype, "naturalWidth", { configurable: true, get: () => 64 });
  Object.defineProperty(win.HTMLImageElement.prototype, "naturalHeight", { configurable: true, get: () => 64 });
  win.HTMLImageElement.prototype.decode = () => Promise.resolve();

  class FakeResizeObserver {
    observe() {}
    unobserve() {}
    disconnect() {}
  }
  (win as unknown as { ResizeObserver: unknown }).ResizeObserver = FakeResizeObserver;

  const pill = doc.getElementById("pill")!;
  let pillLeft = 40;
  pill.getBoundingClientRect = () =>
    ({
      left: pillLeft,
      top: 40,
      right: pillLeft + 120,
      bottom: 84,
      width: 120,
      height: 44,
      x: pillLeft,
      y: 40,
      toJSON: () => ({}),
    }) as DOMRect;

  const queue: FrameRequestCallback[] = [];
  let rafCount = 0;
  win.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    rafCount += 1;
    queue.push(cb);
    return rafCount;
  }) as typeof win.requestAnimationFrame;
  win.cancelAnimationFrame = () => {};

  const drainFrames = (max = 40) => {
    for (let i = 0; i < max && queue.length > 0; i += 1) {
      const next = queue.shift()!;
      next(i * 8);
    }
  };

  const g = globalThis as Record<string, unknown>;
  const saved = {
    Image: g.Image,
    Event: g.Event,
    CustomEvent: g.CustomEvent,
    MutationObserver: g.MutationObserver,
    ResizeObserver: g.ResizeObserver,
  };
  g.Image = win.Image;
  g.Event = win.Event;
  g.CustomEvent = win.CustomEvent;
  g.MutationObserver = win.MutationObserver;
  g.ResizeObserver = FakeResizeObserver;
  try {
    installGlassLens(doc);
    (win.cmuxTheme as { backdrop(partial: unknown): void }).backdrop({
      image: "data:image/jpeg;base64,/9j/",
      key: "still-1",
      rect: { x: 0, y: 0, width: 800, height: 600 },
      blur: 0,
      tint: "rgba(0, 0, 0, 0)",
    });
    await Promise.resolve();
    await Promise.resolve();
    drainFrames(40);

    expect(glassLensState(doc)?.running).toBe(true);
    expect(glassLensState(doc)?.draws).toBe(1);
    // 1 active glass rect * 6 vertices * 18 floats = 108 floats (not full MAX_RECTS=32 -> 3456 floats).
    expect(uploadedLengths).toEqual([108]);
    expect(queue.length).toBe(0);

    const rafBeforeUnrelated = rafCount;
    const row = doc.getElementById("row")!;
    row.style.transform = "translateY(120px)";
    row.classList.add("is-hovered");
    const chunk = doc.createElement("span");
    chunk.textContent = " streamed token";
    row.append(chunk);
    row.dispatchEvent(new win.Event("transitionrun", { bubbles: true }));
    row.dispatchEvent(new win.Event("animationstart", { bubbles: true }));
    await Promise.resolve();
    await Promise.resolve();

    expect(rafCount).toBe(rafBeforeUnrelated);
    expect(queue.length).toBe(0);

    // Mutating the glass surface itself (or its wrapper) still invalidates and redraws.
    pillLeft = 96;
    pill.style.left = "96px";
    await Promise.resolve();
    await Promise.resolve();
    expect(rafCount).toBeGreaterThan(rafBeforeUnrelated);
    drainFrames(40);
    expect(glassLensState(doc)?.draws).toBe(2);
    expect(uploadedLengths).toEqual([108, 108]);
  } finally {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete g[k];
      else g[k] = v;
    }
  }
});
