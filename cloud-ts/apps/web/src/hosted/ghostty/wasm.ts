// ghostty-web.wasm: Ghostty's terminal, font stack and renderer. ghostty-renderer/build.sh makes it.
import file from "./ghostty-web.wasm.gz" with { type: "file" };

export interface GhosttyExports {
  memory: WebAssembly.Memory;
  _initialize(): void;
  webAlloc(length: number): number;
  webFree(pointer: number, length: number): void;
  init(
    family: number,
    familyLength: number,
    size: number,
    scale: number,
    colors: number,
    cols: number,
    rows: number,
  ): number;
  setColors(colors: number): number;
  setFontSize(size: number, scale: number): number;
  cellWidth(): number;
  cellHeight(): number;
  setScreenSize(width: number, height: number): void;
  cols(): number;
  rows(): number;
  resize(cols: number, rows: number): number;
  feed(pointer: number, length: number): void;
  reset(): void;
  draw(): number;
  endSynchronizedOutput(): void;
  animationDelay(): number;
  contextLost(): void;
  contextRestored(): number;
  setFocus(focused: number): void;
  setBlinkVisible(visible: number): void;
  cursorBlinks(): number;
  setPreedit(pointer: number, length: number): void;
  scroll(rows: number): void;
  scrollToBottom(): void;
  viewportRow(): number;
  cursorCell(): number;
  selectRange(unit: number, fromColumn: number, fromRow: number, toColumn: number, toRow: number): number;
  clearSelection(): void;
  selectionText(): number;
  linkText(column: number, row: number): number;
  outLen(): number;
  mode(mode: number): number;
  mouseTracking(): number;
  alternateScreen(): number;
  encodeKey(
    action: number,
    code: number,
    codeLength: number,
    text: number,
    textLength: number,
    unshifted: number,
    modifiers: number,
    optionIsAlt: number,
  ): number;
  encodeMouse(action: number, button: number, x: number, y: number, modifiers: number, held: number): number;
}

let loading: Promise<WebAssembly.Module> | null = null;

/** Compiled once for the page. The file is stored compressed, because a host may send files as they are. */
export function loadModule(): Promise<WebAssembly.Module> {
  loading ??= (async () => {
    const answer = await fetch(file);
    if (!answer.ok) throw new Error(`ghostty-web.wasm: ${answer.status}`);
    const bytes = await answer.arrayBuffer();
    // A host that knows the name may have sent it as compressed content, and then the browser has opened it.
    const [a, b] = new Uint8Array(bytes);
    if (a !== 0x1f || b !== 0x8b) return WebAssembly.compile(bytes);
    const open = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
    return WebAssembly.compile(await new Response(open).arrayBuffer());
  })().catch((error: unknown) => {
    loading = null;
    throw error;
  });
  return loading;
}

type Functions = Record<string, (...values: number[]) => number | void>;

/** One terminal. It gets no files, no environment and no network: only a clock, a canvas and fonts. */
export function start(
  module: WebAssembly.Module,
  gl: (memory: () => ArrayBuffer) => Functions,
  font: (memory: () => ArrayBuffer) => Functions,
): GhosttyExports {
  let ghostty: GhosttyExports | null = null;
  const memory = () => ghostty!.memory.buffer as ArrayBuffer;
  const read = (pointer: number, length: number) => new TextDecoder().decode(new Uint8Array(memory(), pointer, length));
  /** An empty list: no items, no bytes. */
  const none = (count: number, size: number) => {
    const view = new DataView(memory());
    view.setUint32(count, 0, true);
    view.setUint32(size, 0, true);
    return 0;
  };
  const imports: Record<string, Functions> = {
    env: {
      now: () => performance.now(),
      log: (level, pointer, length) => (level === 0 ? console.error : console.warn)("ghostty", read(pointer, length)),
      panic: (pointer, length) => {
        throw new Error(`ghostty: ${read(pointer, length)}`);
      },
    },
    gl: gl(memory),
    font: font(memory),
    wasi_snapshot_preview1: { environ_sizes_get: none, args_sizes_get: none },
  };
  // The C library links the rest for files, and there are none: 8 is "bad file descriptor".
  for (const { module: from, name } of WebAssembly.Module.imports(module))
    if (from === "wasi_snapshot_preview1") imports[from]![name] ??= () => 8;
  ghostty = new WebAssembly.Instance(module, imports).exports as unknown as GhosttyExports;
  ghostty._initialize();
  return ghostty;
}

const PALETTE = [
  "black",
  "red",
  "green",
  "yellow",
  "blue",
  "magenta",
  "cyan",
  "white",
  "brightBlack",
  "brightRed",
  "brightGreen",
  "brightYellow",
  "brightBlue",
  "brightMagenta",
  "brightCyan",
  "brightWhite",
] as const;

export type Theme = Partial<
  Record<(typeof PALETTE)[number] | "foreground" | "background" | "cursor" | "cursorAccent" | "selectionBackground" | "selectionForeground", string>
>;

/** The theme as Ghostty's `Colors`: 24-bit RGB each, or all bits for a color that is not set. */
export function colors(theme: Theme | null): Uint32Array {
  const color = (value: string | undefined) => {
    const hex = /^#([\da-f]{3}|[\da-f]{6})(?:[\da-f]{2})?$/i.exec(value ?? "")?.[1];
    if (!hex) return 0xffffffff;
    return Number.parseInt(hex.length === 3 ? hex.replaceAll(/./g, "$&$&") : hex, 16);
  };
  const names = [
    "foreground",
    "background",
    "cursor",
    "cursorAccent",
    "selectionBackground",
    "selectionForeground",
    ...PALETTE,
  ] as const;
  return Uint32Array.from(names, (name) => color(theme?.[name]));
}
