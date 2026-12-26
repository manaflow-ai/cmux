// Questions a program asks its terminal: what it is, where the cursor is, which colors it has.
// Ghostty's web renderer draws and does not answer, and on a Cloud machine nothing else does, so
// a program that waits for one (fish, vim, less) would sit there. This finds the questions in the output.

const ESC = 0x1b;
const BEL = 0x07;
/** Longer than any question. What goes past it is a title, an image or a clipboard, and is not kept. */
const MOST = 64;

export type Query = {
  /** Offset in the chunk just after the question. */
  end: number;
  /** The sequence without its introducer: `6n`, `?2026$p`, `11;?`. */
  body: string;
  kind: "csi" | "osc";
};

/** Reads the output as it comes: a sequence may be cut at any byte between two chunks. */
export class QueryScanner {
  private state: "text" | "esc" | "csi" | "osc" | "skip" | "end" = "text";
  private from: "osc" | "skip" = "skip";
  private body = "";

  scan(bytes: Uint8Array): Query[] {
    const found: Query[] = [];
    for (let i = 0; i < bytes.length; i++) {
      const byte = bytes[i]!;
      switch (this.state) {
        case "text": {
          // Most output has no sequence: go to the next one at once.
          const next = byte === ESC ? i : bytes.indexOf(ESC, i);
          if (next < 0) return found;
          i = next;
          this.state = "esc";
          break;
        }
        case "esc":
          this.body = "";
          // "[" is CSI, "]" is OSC; DCS, SOS, PM and APC run to a string terminator.
          this.state = byte === 0x5b ? "csi" : byte === 0x5d ? "osc" : byte === 0x50 || byte === 0x58 || byte === 0x5e || byte === 0x5f ? "skip" : byte === ESC ? "esc" : "text";
          break;
        case "csi":
          if (byte === ESC) this.state = "esc";
          else if (byte === 0x18 || byte === 0x1a) this.state = "text";
          else if (byte >= 0x20) {
            if (this.body.length < MOST) this.body += String.fromCharCode(byte);
            if (byte >= 0x40) {
              found.push({ end: i + 1, body: this.body, kind: "csi" });
              this.state = "text";
            }
          }
          break;
        case "osc":
        case "skip":
          if (byte === BEL) this.finish(i, this.state, found);
          else if (byte === ESC) {
            this.from = this.state;
            this.state = "end";
          } else if (byte === 0x18 || byte === 0x1a) this.state = "text";
          else if (this.body.length <= MOST) this.body += String.fromCharCode(byte);
          break;
        case "end":
          // ESC \ ends the string. Any other sequence ends it too, and starts itself.
          if (byte === 0x5c) this.finish(i, this.from, found);
          else {
            this.state = "esc";
            i--;
          }
          break;
      }
    }
    return found;
  }

  private finish(i: number, state: "osc" | "skip", found: Query[]) {
    if (state === "osc" && this.body.length <= MOST) found.push({ end: i + 1, body: this.body, kind: "osc" });
    this.state = "text";
  }
}

export type Screen = {
  cols: number;
  rows: number;
  /** In cells from 0, or null when it is out of view. */
  cursor: { column: number; row: number } | null;
  mode(mode: number): boolean;
};
export type Colors = { foreground: string; background: string; cursor: string };

/** The private modes a program may ask about. For any other the answer is "not known here". */
const MODES = new Set([1, 6, 7, 25, 1000, 1002, 1003, 1004, 1006, 1007, 1049, 2004, 2026, 2027]);

const color = (hex: string) => `rgb:${[1, 3, 5].map((at) => hex.slice(at, at + 2).repeat(2)).join("/")}`;

/** What the terminal says to a question, or "" for a sequence that asks nothing it can answer. */
export function answer(q: Pick<Query, "body" | "kind">, screen: Screen, colors: Colors): string {
  if (q.kind === "osc") {
    const asked = /^1([012]);\?$/.exec(q.body)?.[1];
    if (!asked) return "";
    return `\x1b]1${asked};${color([colors.foreground, colors.background, colors.cursor][Number(asked)]!)}\x1b\\`;
  }
  switch (q.body) {
    case "c":
    case "0c":
      return "\x1b[?62;22c";
    case ">c":
    case ">0c":
      return "\x1b[>1;10;0c";
    case "5n":
      return "\x1b[0n";
    case "6n":
    case "?6n": {
      const at = screen.cursor ?? { row: 0, column: 0 };
      return `\x1b[${q.body === "6n" ? "" : "?"}${at.row + 1};${at.column + 1}R`;
    }
    case "18t":
      return `\x1b[8;${screen.rows};${screen.cols}t`;
  }
  const mode = /^\?(\d{1,5})\$p$/.exec(q.body)?.[1];
  if (!mode) return "";
  return `\x1b[?${mode};${!MODES.has(Number(mode)) ? 0 : screen.mode(Number(mode)) ? 1 : 2}$y`;
}

/** Pasted text as a terminal takes it: no escape, so that it cannot end its own brackets or press keys. */
export function pasted(text: string, bracketed: boolean): string {
  const plain = text.replace(/\r\n?|\n/g, "\r").replace(/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]/g, "");
  return bracketed ? `\x1b[200~${plain}\x1b[201~` : plain;
}
