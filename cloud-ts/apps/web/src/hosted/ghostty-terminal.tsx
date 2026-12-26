import { type RefObject, useEffect, useRef, useState } from "react";
import { TermSession, type TermState } from "../../../../packages/client/src/streams.ts";
import { streamClient, type TerminalView, type TermLink, type ViewHandlers } from "../terminals.tsx";
import { CLICK_UNITS, countClicks, type Clicks } from "./ghostty/clicks.ts";
import { debounce } from "./ghostty/debounce.ts";
import { GhosttyTerminal, MOUSE, WHEEL } from "./ghostty/index.ts";
import { controlByte, FIELD_PAD, fieldEdit, macKeyBytes } from "./ghostty/keys.ts";
import { answer, pasted, QueryScanner } from "./ghostty/queries.ts";
import type { Theme } from "./ghostty/wasm.ts";
import { Icon } from "./icons.tsx";

// A Cloud terminal drawn by Ghostty's own renderer (ghostty/index.ts) over a TermSession. The
// keyboard goes through a text field, which also takes a phone's keyboard and input methods; the
// mouse and touch layers scroll, select, and send the mouse to a program that asked for it.

/** cmux's default colors. */
const THEME = {
  background: "#272822",
  foreground: "#fdfff1",
  cursor: "#c0c1b5",
  cursorAccent: "#8d8e82",
  selectionBackground: "#57584f",
  selectionForeground: "#fdfff1",
  black: "#272822",
  red: "#f92672",
  green: "#a6e22e",
  yellow: "#e6db74",
  blue: "#fd971f",
  magenta: "#ae81ff",
  cyan: "#66d9ef",
  white: "#fdfff1",
  brightBlack: "#6e7066",
  brightRed: "#f92672",
  brightGreen: "#a6e22e",
  brightYellow: "#e6db74",
  brightBlue: "#fd971f",
  brightMagenta: "#ae81ff",
  brightCyan: "#66d9ef",
  brightWhite: "#fdfff1",
} satisfies Theme;
const FAMILIES = ["Menlo", "SFMono-Regular", "Consolas", "Liberation Mono"];
const FONT_SIZE = 12;
const LONG_PRESS_MS = 420;
const touch = () => matchMedia("(pointer: coarse)").matches;

interface Live {
  terminal: GhosttyTerminal;
  send(data: string): void;
}

const NOTICE: Partial<Record<TermState, string>> = { connecting: "Opening the terminal…", disconnected: "Disconnected. Trying again…", exited: "The program ended." };

export function GhosttyView(p: TerminalView & { onUnsupported?: (error: unknown) => void }) {
  const host = useRef<HTMLDivElement>(null);
  const field = useRef<HTMLTextAreaElement>(null);
  const live = useRef<Live | null>(null);
  const [typing, setTyping] = useState(false);
  const [ctrl, setCtrl] = useState(false);
  const [state, setState] = useState<{ s: TermState; detail?: string }>({ s: "connecting" });
  const [selection, setSelection] = useState("");
  const [again, setAgain] = useState(0);
  const coarse = touch();
  const now = useRef(p);
  now.current = p;

  useEffect(() => {
    const node = host.current;
    if (!node) return;
    let gone = false;
    let cleanup = () => {};
    setState({ s: "connecting" });
    void (async () => {
      let report = () => {};
      let dead = false;
      const terminal = await GhosttyTerminal.open(node, {
        families: FAMILIES,
        size: FONT_SIZE,
        theme: THEME,
        onFit: () => report(),
        onStop: (error) => {
          console.error(error);
          dead = true;
          live.current = null;
          setState({ s: "error", detail: "The terminal's renderer stopped." });
        },
      });
      if (gone) return terminal.dispose();
      const first = terminal.fit();
      if (first) terminal.resize(first.cols, first.rows);
      let scanner = new QueryScanner();
      // A replay repeats questions that were answered when they were new. Only output after it gets answers.
      let replayed = now.current.fresh ? 0 : Number.POSITIVE_INFINITY;
      let attached = 0;
      let asked = first;
      const handlers: ViewHandlers = {
        data: (bytes, done) => {
          if (dead) return done();
          const start = session.next - bytes.length;
          let at = 0;
          for (const q of scanner.scan(bytes)) {
            if (start + q.end <= replayed) continue;
            // Up to the question first: the answer may be where the cursor is.
            terminal.write(bytes.subarray(at, q.end));
            at = q.end;
            const said = answer(q, { cols: terminal.cols, rows: terminal.rows, cursor: terminal.cursor, mode: (m) => terminal.mode(m) }, THEME);
            if (said) session.write(said);
          }
          terminal.write(bytes.subarray(at));
          // The renderer has the bytes: a hidden page, which draws nothing, must not hold the program up.
          done();
        },
        reset: () => {
          scanner = new QueryScanner();
          if (!dead) terminal.reset();
        },
        state: (s, detail) => {
          if (s === "attached" && (attached++ > 0 || !now.current.fresh)) replayed = session.info?.head ?? 0;
          setState({ s, detail });
          now.current.onState?.(s);
        },
        grid: (cols, rows) => {
          if (!dead) terminal.resize(cols, rows);
        },
      };
      const size = { cols: first?.cols, rows: first?.rows };
      const session: TermLink = now.current.open
        ? now.current.open(size, handlers)
        : new TermSession(streamClient(), { machineId: p.machineId, termId: p.termId, ...size, create: { cwd: p.cwd } }, handlers);
      if (!dead) live.current = { terminal, send: (data) => session.write(data) };
      terminal.setFocus(document.activeElement === field.current);
      const resized = debounce(() => {
        const next = dead ? null : terminal.fit();
        if (!next || (next.cols === asked?.cols && next.rows === asked.rows)) return;
        asked = next;
        // Where others view the terminal too, its grid comes back as `grid`.
        if (!now.current.open) terminal.resize(next.cols, next.rows);
        void session.resize(next.cols, next.rows);
      }, 120);
      report = resized;
      resized();
      if (!coarse) field.current?.focus({ preventScroll: true });
      cleanup = () => {
        session.detach();
        resized.cancel();
        live.current = null;
        terminal.dispose();
      };
    })().catch((error: unknown) => {
      if (!gone) now.current.onUnsupported?.(error);
    });
    return () => {
      gone = true;
      cleanup();
    };
  }, [p.machineId, p.termId, coarse, again]);

  const text = (value: string) => {
    if (!value) return;
    live.current?.terminal.scrollToBottom();
    live.current?.terminal.clearSelection();
    live.current?.terminal.wake();
    const single = ctrl ? controlByte(value) : null;
    live.current?.send(single ?? value);
    setCtrl(false);
  };
  const paste = (value: string) => {
    const terminal = live.current?.terminal;
    if (!terminal || !value) return;
    terminal.scrollToBottom();
    live.current?.send(pasted(value, terminal.mode(2004)));
  };
  const press = (key: string) => {
    const event = { key, code: key, ctrlKey: ctrl, altKey: false, shiftKey: false, metaKey: false };
    const terminal = live.current?.terminal;
    const sent = terminal?.key(event);
    if (terminal && sent) {
      terminal.scrollToBottom();
      terminal.clearSelection();
      terminal.wake();
      live.current?.send(sent);
    }
    setCtrl(false);
  };
  /** Empties the text field. On a phone it keeps characters that the keyboard can delete. */
  const clear = (input: HTMLTextAreaElement) => {
    input.value = coarse ? FIELD_PAD : "";
    input.setSelectionRange(input.value.length, input.value.length);
  };
  /** Puts the text field on the cursor, where an input method opens its window. */
  const follow = () => {
    const input = field.current;
    const terminal = live.current?.terminal;
    const cursor = terminal?.cursor;
    if (coarse || !input || !terminal || !cursor) return;
    input.style.left = `${terminal.canvas.offsetLeft + cursor.column * terminal.cell.width}px`;
    input.style.top = `${terminal.canvas.offsetTop + cursor.row * terminal.cell.height}px`;
  };

  return (
    <div className="terminal">
      <div className="terminal-stage">
        <div className="terminal-canvas" ref={host} />
        {coarse && (
          <TouchLayer
            live={live}
            onTap={() => {
              setSelection("");
              live.current?.terminal.clearSelection();
              field.current?.focus({ preventScroll: true });
            }}
            onSelect={setSelection}
          />
        )}
        {!coarse && <PointerLayer live={live} onPress={() => field.current?.focus({ preventScroll: true })} />}
        <textarea
          ref={field}
          className="terminal-field"
          aria-label="Terminal"
          autoCapitalize="off"
          autoCorrect="off"
          autoComplete="off"
          spellCheck={false}
          enterKeyHint="enter"
          onFocus={(event) => {
            clear(event.currentTarget);
            setTyping(true);
            live.current?.terminal.setFocus(true);
          }}
          onBlur={() => {
            setTyping(false);
            live.current?.terminal.setFocus(false);
          }}
          onKeyDown={(event) => {
            const terminal = live.current?.terminal;
            if (!terminal || event.nativeEvent.isComposing) return;
            // Off a Mac, Ctrl+Shift+V is the browser's paste and Ctrl+Shift+C is copy.
            const chord = event.ctrlKey && event.shiftKey ? event.key.toLowerCase() : "";
            if (chord === "v") return;
            if ((event.metaKey && event.key === "c") || chord === "c") {
              const copied = terminal.selection;
              if (!copied) return;
              event.preventDefault();
              void navigator.clipboard.writeText(copied).catch(() => undefined);
              return;
            }
            const sent = event.metaKey
              ? macKeyBytes(event)
              : (macKeyBytes(event) ?? terminal.key(event, event.repeat ? 2 : 1));
            // Plain text goes through the field, which also takes it from input methods.
            if (!sent || sent === event.key) return;
            event.preventDefault();
            terminal.scrollToBottom();
            terminal.clearSelection();
            terminal.wake();
            live.current?.send(sent);
            setCtrl(false);
          }}
          onKeyUp={(event) => {
            const sent = event.metaKey ? "" : live.current?.terminal.key(event, 0);
            if (sent) live.current?.send(sent);
          }}
          onPaste={(event) => {
            event.preventDefault();
            paste(event.clipboardData.getData("text"));
          }}
          onInput={(event) => {
            const input = event.currentTarget;
            const { isComposing, inputType } = event.nativeEvent as InputEvent;
            if (isComposing) return;
            const edit = fieldEdit(input.value, inputType);
            clear(input);
            if ("key" in edit) press(edit.key);
            else text(edit.text);
          }}
          onCompositionStart={follow}
          onCompositionUpdate={(event) => live.current?.terminal.setPreedit(event.data)}
          onCompositionEnd={(event) => {
            live.current?.terminal.setPreedit("");
            const edit = fieldEdit(event.currentTarget.value, "");
            clear(event.currentTarget);
            if ("text" in edit) text(edit.text);
          }}
        />
        {selection && (
          <button
            type="button"
            className="copy-pill"
            onClick={() => {
              void navigator.clipboard.writeText(selection).finally(() => {
                setSelection("");
                live.current?.terminal.clearSelection();
              });
            }}
          >
            Copy
          </button>
        )}
        {state.s !== "attached" && (
          <div className="terminal-notice" role="status">
            <span>{state.detail ?? NOTICE[state.s] ?? "The terminal stopped."}</span>
            {state.s === "error" && (
              <button type="button" onClick={() => setAgain((n) => n + 1)}>
                Try again
              </button>
            )}
          </div>
        )}
      </div>
      {coarse && typing && (
        // The bar must not take focus, or the keyboard would close.
        <div
          className="key-bar"
          role="toolbar"
          aria-label="Terminal"
          onPointerDown={(event) => event.preventDefault()}
        >
          <button type="button" onClick={() => press("Escape")}>
            esc
          </button>
          <button type="button" onClick={() => press("Tab")}>
            tab
          </button>
          <button type="button" aria-pressed={ctrl} onClick={() => setCtrl(!ctrl)}>
            ctrl
          </button>
          {Object.entries({ ArrowLeft: "←", ArrowDown: "↓", ArrowUp: "↑", ArrowRight: "→" }).map(([key, label]) => (
            <button type="button" key={key} aria-label={key} onClick={() => press(key)}>
              {label}
            </button>
          ))}
          {["/", "-", "|", "~"].map((character) => (
            <button type="button" key={character} onClick={() => text(character)}>
              {character}
            </button>
          ))}
          <button
            type="button"
            onClick={() =>
              void navigator.clipboard.readText().then(
                (value) => paste(value),
                () => undefined,
              )
            }
          >
            Paste
          </button>
          <button type="button" aria-label="Hide the keyboard" onClick={() => field.current?.blur()}>
            <span className="chevron-down">
              <Icon name="chevron" size={14} />
            </span>
          </button>
        </div>
      )}
    </div>
  );
}

interface TouchLayerProps {
  live: RefObject<Live | null>;
  onTap(): void;
  onSelect(text: string): void;
}

interface Turn {
  shiftKey: boolean;
  altKey: boolean;
  ctrlKey: boolean;
  metaKey: boolean;
  /** CSS pixels from the corner of the terminal. */
  x: number;
  y: number;
}
const MOST_TURNS = 12;

/** Scrolls by lines, up when they are positive. A program that takes the mouse gets wheel turns, and
 * another full-screen program gets arrow keys: returns those. */
function turn(terminal: GhosttyTerminal, lines: number, at: Turn): string {
  const up = lines > 0;
  const count = Math.min(Math.abs(lines), MOST_TURNS);
  if (terminal.mouse)
    return terminal.pointer(at, MOUSE.press, up ? WHEEL.up : WHEEL.down, at.x, at.y, false).repeat(count);
  if (terminal.alternate) {
    const key = up ? "ArrowUp" : "ArrowDown";
    return terminal
      .key({ key, code: key, shiftKey: false, altKey: false, ctrlKey: false, metaKey: false })
      .repeat(count);
  }
  terminal.scroll(-lines);
  return "";
}

/** The mouse of a computer: it selects text and turns the wheel, or goes to a program that asked for
 * it. Shift keeps the mouse from the program. Command-click opens a link. */
function PointerLayer({ live, onPress }: { live: RefObject<Live | null>; onPress(): void }) {
  const layer = useRef<HTMLDivElement>(null);
  const press = useRef(onPress);
  useEffect(() => {
    press.current = onPress;
  });
  useEffect(() => {
    const node = layer.current;
    if (!node) return;
    let anchor: { column: number; row: number } | null = null;
    let unit: (typeof CLICK_UNITS)[number] = "cell";
    let clicks: Clicks | null = null;
    let button = -1;
    let rest = 0;
    let last = "";
    const place = (event: MouseEvent) => {
      const terminal = live.current?.terminal;
      if (!terminal) return null;
      const box = node.getBoundingClientRect();
      const x = event.clientX - box.left;
      const y = event.clientY - box.top;
      const inside = (value: number, most: number) => Math.max(0, Math.min(most - 1, Math.floor(value)));
      const column = inside(x / terminal.cell.width, terminal.cols);
      const row = inside(y / terminal.cell.height, terminal.rows);
      return { terminal, x, y, column, row };
    };
    const send = (data: string) => {
      if (data) live.current?.send(data);
    };
    const down = (event: PointerEvent) => {
      const at = place(event);
      if (!at) return;
      event.preventDefault();
      press.current();
      node.setPointerCapture(event.pointerId);
      const { terminal } = at;
      if (event.metaKey && event.button === 0) {
        const link = terminal.link(at.column, at.row);
        if (link) window.open(link, "_blank", "noopener,noreferrer");
        return;
      }
      if (terminal.mouse && !event.shiftKey) {
        button = event.button;
        last = `${at.column},${at.row}`;
        send(terminal.pointer(event, MOUSE.press, button, at.x, at.y, true));
        return;
      }
      if (event.button !== 0) return;
      anchor = { column: at.column, row: terminal.top + at.row };
      clicks = countClicks(clicks, { at: event.timeStamp, ...anchor });
      unit = CLICK_UNITS[clicks.count - 1]!;
      if (unit === "cell") terminal.clearSelection();
      else terminal.select(unit, anchor, anchor);
    };
    const move = (event: PointerEvent) => {
      const at = place(event);
      if (!at) return;
      const { terminal } = at;
      if (anchor) {
        const box = node.getBoundingClientRect();
        if (event.clientY < box.top) terminal.scroll(-1);
        else if (event.clientY > box.bottom) terminal.scroll(1);
        terminal.select(unit, anchor, { column: at.column, row: terminal.top + at.row });
        return;
      }
      const cell = `${at.column},${at.row}`;
      if (!terminal.mouse || cell === last) return;
      last = cell;
      send(terminal.pointer(event, MOUSE.motion, button, at.x, at.y, button >= 0));
    };
    const up = (event: PointerEvent) => {
      const at = place(event);
      if (at && button >= 0) send(at.terminal.pointer(event, MOUSE.release, button, at.x, at.y, false));
      anchor = null;
      button = -1;
    };
    const wheel = (event: WheelEvent) => {
      const at = place(event);
      if (!at || event.ctrlKey) return;
      event.preventDefault();
      const { height } = at.terminal.cell;
      rest -= event.deltaMode === 1 ? event.deltaY * height : event.deltaY;
      const lines = Math.trunc(rest / height);
      if (!lines) return;
      rest -= lines * height;
      const { shiftKey, altKey, ctrlKey, metaKey } = event;
      send(turn(at.terminal, lines, { shiftKey, altKey, ctrlKey, metaKey, x: at.x, y: at.y }));
    };
    const menu = (event: Event) => {
      if (live.current?.terminal.mouse) event.preventDefault();
    };
    node.addEventListener("pointerdown", down);
    node.addEventListener("pointermove", move);
    node.addEventListener("pointerup", up);
    node.addEventListener("pointercancel", up);
    node.addEventListener("wheel", wheel, { passive: false });
    node.addEventListener("contextmenu", menu);
    return () => {
      node.removeEventListener("pointerdown", down);
      node.removeEventListener("pointermove", move);
      node.removeEventListener("pointerup", up);
      node.removeEventListener("pointercancel", up);
      node.removeEventListener("wheel", wheel);
      node.removeEventListener("contextmenu", menu);
    };
  }, [live]);
  return <div className="touch-layer" ref={layer} />;
}

/** Pan scrolls (or sends wheel turns to a program that takes the mouse), a tap types, a long press
 * selects lines. */
function TouchLayer({ live, onTap, onSelect }: TouchLayerProps) {
  const layer = useRef<HTMLDivElement>(null);
  const tap = useRef(onTap);
  const select = useRef(onSelect);
  useEffect(() => {
    tap.current = onTap;
    select.current = onSelect;
  });
  useEffect(() => {
    const node = layer.current;
    if (!node) return;
    let mode: "wait" | "pan" | "select" | null = null;
    let startX = 0;
    let startY = 0;
    let lastY = 0;
    let lastAt = 0;
    let speed = 0;
    let rest = 0;
    let anchor = 0;
    let frame = 0;
    let hold: ReturnType<typeof setTimeout> | undefined;
    const cell = () => {
      const terminal = live.current?.terminal;
      return terminal ? { terminal, ...terminal.cell } : null;
    };
    const scroll = (pixels: number) => {
      const found = cell();
      if (!found) return;
      rest += pixels;
      const lines = Math.trunc(rest / found.height);
      if (!lines) return;
      rest -= lines * found.height;
      const box = node.getBoundingClientRect();
      const turned = turn(found.terminal, lines, {
        shiftKey: false,
        altKey: false,
        ctrlKey: false,
        metaKey: false,
        x: startX - box.left,
        y: startY - box.top,
      });
      if (turned) live.current?.send(turned);
    };
    const glide = () => {
      speed *= 0.95;
      if (Math.abs(speed) < 0.03) return;
      scroll(speed * 16);
      frame = requestAnimationFrame(glide);
    };
    const row = (y: number) => {
      const found = cell();
      if (!found) return 0;
      const inside = Math.floor((y - node.getBoundingClientRect().top) / found.height);
      return Math.max(0, Math.min(found.terminal.rows - 1, inside));
    };
    const lines = (from: number, to: number) => {
      const terminal = live.current?.terminal;
      if (!terminal) return;
      const at = (each: number) => ({ column: 0, row: terminal.top + each });
      terminal.select("row", at(from), at(to));
    };
    const start = (event: TouchEvent) => {
      cancelAnimationFrame(frame);
      clearTimeout(hold);
      if (event.touches.length !== 1) {
        mode = null;
        return;
      }
      const point = event.touches[0]!;
      startX = point.clientX;
      startY = lastY = point.clientY;
      lastAt = event.timeStamp;
      speed = rest = 0;
      mode = "wait";
      hold = setTimeout(() => {
        mode = "select";
        anchor = row(startY);
        lines(anchor, anchor);
      }, LONG_PRESS_MS);
    };
    const move = (event: TouchEvent) => {
      if (!mode) return;
      event.preventDefault();
      const point = event.touches[0]!;
      if (mode === "select") {
        lines(anchor, row(point.clientY));
        return;
      }
      if (mode === "wait") {
        if (Math.hypot(point.clientX - startX, point.clientY - startY) < 8) return;
        clearTimeout(hold);
        mode = "pan";
      }
      const delta = point.clientY - lastY;
      const elapsed = Math.max(1, event.timeStamp - lastAt);
      speed = 0.7 * (delta / elapsed) + 0.3 * speed;
      lastY = point.clientY;
      lastAt = event.timeStamp;
      scroll(delta);
    };
    const end = (event: TouchEvent) => {
      clearTimeout(hold);
      const was = mode;
      mode = null;
      // Focus must happen inside the touch itself, or iOS keeps the keyboard down.
      if (was === "wait") {
        event.preventDefault();
        tap.current();
      } else if (was === "select") {
        event.preventDefault();
        select.current(live.current?.terminal.selection ?? "");
      } else if (was === "pan" && event.timeStamp - lastAt < 60) frame = requestAnimationFrame(glide);
    };
    const cancel = () => {
      clearTimeout(hold);
      mode = null;
    };
    node.addEventListener("touchstart", start, { passive: true });
    node.addEventListener("touchmove", move, { passive: false });
    node.addEventListener("touchend", end);
    node.addEventListener("touchcancel", cancel);
    return () => {
      cancelAnimationFrame(frame);
      clearTimeout(hold);
      node.removeEventListener("touchstart", start);
      node.removeEventListener("touchmove", move);
      node.removeEventListener("touchend", end);
      node.removeEventListener("touchcancel", cancel);
    };
  }, [live]);
  return <div className="touch-layer" ref={layer} />;
}
