// A terminal drawn by Ghostty's own renderer (ghostty-web.wasm) on a WebGL2 canvas.
//
// It only shows what the program writes. It answers no queries, and it never opens a link or
// touches the clipboard by itself: the page asks it for text when the user does something.
import type { ITheme } from "ghostty-web";
import { fontImports, loadFonts } from "./font";
import { glImports } from "./gl";
import { colors, loadModule, start, type GhosttyExports } from "./wasm";

export const SELECT = { cell: 0, word: 1, line: 2, row: 3 } as const;
export const MOUSE = { release: 0, press: 1, motion: 2 } as const;
/** Mouse buttons of a wheel. */
export const WHEEL = { up: 4, down: 5, left: 6, right: 7 } as const;

/** Ghostty blinks its cursor at this rate. */
const BLINK_MS = 600;
/** A program that starts a synchronized update and never ends it must not stop the screen. */
const SYNCHRONIZED_MS = 1000;
const CHUNK = 1 << 16;

export interface GhosttyOptions {
  /** Font families in order of preference. Ghostty's own JetBrains Mono comes after them. */
  families: string[];
  size: number;
  theme: ITheme | null;
  /** The canvas changed size, so another grid fits now. */
  onFit(): void;
  /** The renderer stopped and cannot go on. */
  onStop(error: unknown): void;
}

interface Modifiers {
  shiftKey: boolean;
  altKey: boolean;
  ctrlKey: boolean;
  metaKey: boolean;
}
const modifiers = (event: Modifiers) =>
  (event.shiftKey ? 1 : 0) | (event.altKey ? 2 : 0) | (event.ctrlKey ? 4 : 0) | (event.metaKey ? 8 : 0);

export class GhosttyTerminal {
  readonly canvas = document.createElement("canvas");
  private readonly encoder = new TextEncoder();
  private readonly gl: NonNullable<ReturnType<typeof glImports>>;
  private readonly wasm: GhosttyExports;
  private readonly input: number;
  private readonly observer: ResizeObserver;
  private scale = devicePixelRatio;
  private focused = false;
  private frame = 0;
  private blink: ReturnType<typeof setInterval> | undefined;
  private held: ReturnType<typeof setTimeout> | undefined;
  private animation: ReturnType<typeof setTimeout> | undefined;
  private drawn: (() => void)[] = [];
  private stopped = false;

  static async open(host: HTMLElement, options: GhosttyOptions): Promise<GhosttyTerminal> {
    const [module] = await Promise.all([loadModule(), loadFonts()]);
    return new GhosttyTerminal(module, host, options);
  }

  private constructor(
    module: WebAssembly.Module,
    private readonly host: HTMLElement,
    private readonly options: GhosttyOptions,
  ) {
    let gl: ReturnType<typeof glImports> = null;
    this.wasm = start(
      module,
      (memory) => {
        gl = glImports(this.canvas, memory);
        if (!gl) throw new Error("WebGL2 is not available");
        return gl.imports;
      },
      fontImports,
    );
    this.gl = gl!;
    this.input = this.wasm.webAlloc(CHUNK);
    if (!this.input) throw new Error("ghostty: out of memory");

    const family = this.encoder.encode(options.families.join("\n"));
    const palette = colors(options.theme);
    this.bytes(this.input, family.length).set(family);
    const at = (this.input + family.length + 3) & ~3;
    new Uint32Array(this.wasm.memory.buffer, at, palette.length).set(palette);
    if (!this.wasm.init(this.input, family.length, options.size, this.scale, at, 80, 24))
      throw new Error("ghostty: the renderer did not start");

    this.canvas.style.display = "block";
    this.canvas.addEventListener("webglcontextlost", this.lost);
    this.canvas.addEventListener("webglcontextrestored", this.restored);
    document.addEventListener("visibilitychange", this.shown);
    host.append(this.canvas);
    this.fill();
    this.observer = new ResizeObserver(() => {
      this.guard(() => this.fill());
      options.onFit();
    });
    this.observer.observe(host);
  }

  dispose(): void {
    this.stopped = true;
    this.observer.disconnect();
    cancelAnimationFrame(this.frame);
    clearInterval(this.blink);
    clearTimeout(this.held);
    clearTimeout(this.animation);
    this.canvas.removeEventListener("webglcontextlost", this.lost);
    this.canvas.removeEventListener("webglcontextrestored", this.restored);
    document.removeEventListener("visibilitychange", this.shown);
    this.canvas.remove();
    this.gl.release();
  }

  // Size

  get cols(): number {
    return this.wasm.cols();
  }
  get rows(): number {
    return this.wasm.rows();
  }
  /** The size of a cell in CSS pixels. */
  get cell(): { width: number; height: number } {
    return { width: this.wasm.cellWidth() / this.scale, height: this.wasm.cellHeight() / this.scale };
  }
  /** The largest grid that fits the canvas, or null while it has no size. */
  fit(): { cols: number; rows: number } | null {
    const cols = Math.floor(this.canvas.width / this.wasm.cellWidth());
    const rows = Math.floor(this.canvas.height / this.wasm.cellHeight());
    return cols > 1 && rows > 1 ? { cols, rows } : null;
  }
  resize(cols: number, rows: number): void {
    this.change(() => this.wasm.resize(cols, rows));
  }

  // Output

  /** `done` runs after the screen shows the data. */
  write(data: Uint8Array, done?: () => void): void {
    this.change(() => {
      for (let at = 0; at < data.length; at += CHUNK) {
        const part = data.subarray(at, at + CHUNK);
        this.bytes(this.input, part.length).set(part);
        this.wasm.feed(this.input, part.length);
      }
    });
    if (done) this.drawn.push(done);
  }
  reset(): void {
    this.change(() => this.wasm.reset());
  }

  // View

  setFocus(focused: boolean): void {
    this.focused = focused;
    clearInterval(this.blink);
    this.wasm.setBlinkVisible(1);
    let visible = true;
    if (focused)
      this.blink = setInterval(() => {
        if (document.hidden || !this.wasm.cursorBlinks()) {
          if (visible) return;
          visible = true;
        } else visible = !visible;
        this.change(() => this.wasm.setBlinkVisible(visible ? 1 : 0));
      }, BLINK_MS);
    this.change(() => this.wasm.setFocus(focused ? 1 : 0));
  }
  /** Shows the cursor at once and starts its blink again, as typing does. */
  wake(): void {
    if (this.focused) this.setFocus(true);
  }
  setPreedit(text: string): void {
    this.change(() => this.withText(text, (pointer, length) => this.wasm.setPreedit(pointer, length)));
  }
  scroll(rows: number): void {
    this.change(() => this.wasm.scroll(rows));
  }
  scrollToBottom(): void {
    this.change(() => this.wasm.scrollToBottom());
  }
  /** Where the cursor is, in cells, or null when it is not in view. */
  get cursor(): { column: number; row: number } | null {
    const cell = this.wasm.cursorCell();
    return cell < 0 ? null : { column: cell & 0xffff, row: cell >> 16 };
  }

  // Selection. Rows count from the oldest row there is, so a selection can go past the screen.

  get top(): number {
    return this.wasm.viewportRow();
  }
  select(unit: keyof typeof SELECT, from: { column: number; row: number }, to: { column: number; row: number }): void {
    this.change(() => this.wasm.selectRange(SELECT[unit], from.column, from.row, to.column, to.row));
  }
  clearSelection(): void {
    this.change(() => this.wasm.clearSelection());
  }
  get selection(): string {
    return this.text(this.wasm.selectionText());
  }
  /** The web link at a cell of the screen. Other kinds are not for a page to open. */
  link(column: number, row: number): string | null {
    const text = this.text(this.wasm.linkText(column, row));
    if (!/^https?:\/\//i.test(text)) return null;
    return URL.canParse(text) ? new URL(text).href : null;
  }

  // Input. Each returns what to send to the program.

  mode(mode: number): boolean {
    return this.wasm.mode(mode) !== 0;
  }
  get mouse(): boolean {
    return this.wasm.mouseTracking() !== 0;
  }
  get alternate(): boolean {
    return this.wasm.alternateScreen() !== 0;
  }
  key(event: Modifiers & { key: string; code: string }, action: 0 | 1 | 2 = 1): string {
    const text = [...event.key].length === 1 ? event.key : "";
    // A phone's keyboard may leave out the code. The name of a key that types nothing is also its code.
    const code = event.code || (/^[a-z]$/i.test(text) ? `Key${text.toUpperCase()}` : event.key);
    const plain = /^Key([A-Z])$/.exec(code)?.[1].toLowerCase() ?? text;
    const encoded = this.encoder.encode(code);
    this.bytes(this.input, encoded.length).set(encoded);
    const typed = this.encoder.encode(text);
    this.bytes(this.input + encoded.length, typed.length).set(typed);
    return this.text(
      this.wasm.encodeKey(
        action,
        this.input,
        encoded.length,
        this.input + encoded.length,
        typed.length,
        plain.codePointAt(0) ?? 0,
        modifiers(event),
        0,
      ),
    );
  }
  /** `x` and `y` are CSS pixels from the corner of the canvas. */
  pointer(event: Modifiers, action: number, button: number, x: number, y: number, held: boolean): string {
    return this.text(
      this.wasm.encodeMouse(action, button, x * this.scale, y * this.scale, modifiers(event), held ? 1 : 0),
    );
  }

  private bytes(pointer: number, length: number): Uint8Array {
    return new Uint8Array(this.wasm.memory.buffer, pointer, length);
  }
  private text(pointer: number): string {
    return new TextDecoder().decode(this.bytes(pointer, this.wasm.outLen()));
  }
  private withText(text: string, use: (pointer: number, length: number) => void): void {
    const data = this.encoder.encode(text).subarray(0, CHUNK);
    this.bytes(this.input, data.length).set(data);
    use(this.input, data.length);
  }

  /** Runs a call that may stop the renderer. After that, no call of it is safe. */
  private guard(work: () => void): void {
    if (this.stopped) return;
    try {
      work();
    } catch (error) {
      this.dispose();
      this.options.onStop(error);
    }
  }
  private change(work: () => void): void {
    this.guard(work);
    this.schedule();
  }
  private schedule(): void {
    if (this.stopped || this.frame) return;
    this.frame = requestAnimationFrame(() => {
      this.frame = 0;
      this.guard(() => this.paint());
    });
  }
  private paint(): void {
    if (this.wasm.draw()) {
      clearTimeout(this.held);
      this.held = undefined;
    } else
      this.held ??= setTimeout(() => {
        this.held = undefined;
        this.change(() => this.wasm.endSynchronizedOutput());
      }, SYNCHRONIZED_MS);
    const delay = this.wasm.animationDelay();
    clearTimeout(this.animation);
    if (delay >= 0) this.animation = setTimeout(() => this.schedule(), delay);
    for (const done of this.drawn.splice(0)) done();
  }

  /** Makes the canvas as large as its host, in whole device pixels. */
  private fill(): void {
    if (devicePixelRatio !== this.scale) {
      this.scale = devicePixelRatio;
      this.wasm.setFontSize(this.options.size, this.scale);
    }
    const width = Math.floor(this.host.clientWidth * this.scale);
    const height = Math.floor(this.host.clientHeight * this.scale);
    if (width === this.canvas.width && height === this.canvas.height) return;
    this.canvas.width = width;
    this.canvas.height = height;
    this.canvas.style.width = `${width / this.scale}px`;
    this.canvas.style.height = `${height / this.scale}px`;
    this.wasm.setScreenSize(width, height);
    // A new size clears the canvas, so draw before the browser shows it.
    cancelAnimationFrame(this.frame);
    this.frame = 0;
    this.paint();
  }

  private readonly lost = (event: Event) => {
    event.preventDefault();
    this.guard(() => this.wasm.contextLost());
  };
  private readonly restored = () => {
    this.change(() => {
      if (!this.wasm.contextRestored()) throw new Error("ghostty: the renderer did not start again");
    });
  };
  private readonly shown = () => {
    if (!document.hidden) this.schedule();
  };
}
