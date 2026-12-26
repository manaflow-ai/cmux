import { useEffect, useRef, useState } from "react";
import { debounce } from "../lib/debounce";
import { GhosttyTerminal, MOUSE, WHEEL } from "../lib/ghosttyRenderer";
import { CLICK_UNITS, countClicks, type Clicks } from "./clicks";
import { Icon } from "./icons";
import { controlByte, FIELD_PAD, fieldEdit, macKeyBytes } from "./keys";
import type { MacSession } from "./session";
import { m } from "./strings";

function bytes(base64: string): Uint8Array {
  const binary = atob(base64);
  const out = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) out[index] = binary.charCodeAt(index);
  return out;
}

const FAMILIES = ["Menlo", "SFMono-Regular", "Consolas", "Liberation Mono"];
const FONT_SIZE = 12;
/** Set it to "" to use Ghostty's own JetBrains Mono, or to a font family of this device. */
const FONT_SETTING = "cmux.web.terminalFont";
function families(): string[] {
  let chosen: string | null = null;
  try {
    chosen = localStorage.getItem(FONT_SETTING);
  } catch {
    // Storage is off, so there is no choice.
  }
  return chosen === null ? FAMILIES : [chosen].filter(Boolean);
}
const LONG_PRESS_MS = 420;
const touch = () => matchMedia("(pointer: coarse)").matches;

interface Live {
  terminal: GhosttyTerminal;
  send(data: string, paste?: boolean): void;
}

interface TerminalProps {
  session: MacSession;
  surface: number;
  focused: boolean;
  /** Its shell runs on cmux Cloud, where the first look at it can start its workspace. */
  cloud?: boolean;
}

export function MacTerminal({ session, surface, focused, cloud = false }: TerminalProps) {
  const host = useRef<HTMLDivElement>(null);
  const field = useRef<HTMLTextAreaElement>(null);
  const live = useRef<Live | null>(null);
  const [typing, setTyping] = useState(false);
  const [ctrl, setCtrl] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  const [drawn, setDrawn] = useState(false);
  const [selection, setSelection] = useState("");
  const [again, setAgain] = useState(0);
  const coarse = touch();
  const wantsFocus = useRef(focused);

  useEffect(() => {
    const node = host.current;
    if (!node) return;
    let gone = false;
    let cleanup = () => undefined as void;
    setDrawn(false);
    setNotice(null);
    void (async () => {
      let report: () => void = () => undefined;
      let dead = false;
      const terminal = await GhosttyTerminal.open(node, {
        families: families(),
        size: FONT_SIZE,
        theme: session.state.theme,
        onFit: () => report(),
        onStop: (error) => {
          console.error(error);
          dead = true;
          live.current = null;
          setNotice(m("rendererStopped"));
        },
      });
      if (gone) {
        terminal.dispose();
        return;
      }
      const send = (data: string, paste = false) =>
        session.post({
          t: "in",
          surface,
          data,
          ...(paste ? { paste, bracketed: terminal.mode(2004) } : {}),
        });
      if (!dead) live.current = { terminal, send };
      terminal.setFocus(wantsFocus.current);
      let ready = false;
      let size = "";
      const resized = debounce(() => {
        const next = terminal.fit();
        if (!ready || !next) return;
        const key = `${next.cols}x${next.rows}`;
        if (key === size) return;
        size = key;
        session.post({ t: "size", surface, cols: next.cols, rows: next.rows });
      }, 120);
      report = resized;
      const stop = session.stream(
        surface,
        () => {
          const fitted = terminal.fit();
          size = fitted ? `${fitted.cols}x${fitted.rows}` : "";
          return { t: "open", surface, cols: fitted?.cols, rows: fitted?.rows };
        },
        (message) => {
          if (dead) return;
          if (message.t === "vt") {
            if (message.replay) {
              terminal.reset();
              terminal.resize(message.cols as number, message.rows as number);
              ready = true;
              setNotice(null);
              setDrawn(true);
            }
            terminal.write(bytes(message.data as string), () => {
              node.dataset.ready = "true";
            });
          } else if (message.t === "ended") setNotice(m(message.code === "cloud-taken" ? "cloudTaken" : "exited"));
          else if (message.t === "fail")
            setNotice(message.code === "cloud-lost" ? m("cloudLost") : String(message.error));
        },
      );
      if (wantsFocus.current && !coarse) field.current?.focus({ preventScroll: true });
      cleanup = () => {
        stop();
        resized.cancel();
        live.current = null;
        terminal.dispose();
      };
    })().catch((error: unknown) => setNotice(error instanceof Error ? error.message : String(error)));
    return () => {
      gone = true;
      cleanup();
    };
  }, [session, surface, coarse, again]);

  useEffect(() => {
    wantsFocus.current = focused;
    live.current?.terminal.setFocus(focused);
  }, [focused]);

  const text = (value: string) => {
    if (!value) return;
    live.current?.terminal.scrollToBottom();
    live.current?.terminal.clearSelection();
    live.current?.terminal.wake();
    const single = ctrl ? controlByte(value) : null;
    live.current?.send(single ?? value);
    setCtrl(false);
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
          aria-label={m("keys")}
          autoCapitalize="off"
          autoCorrect="off"
          autoComplete="off"
          spellCheck={false}
          enterKeyHint="enter"
          onFocus={(event) => {
            clear(event.currentTarget);
            setTyping(true);
          }}
          onBlur={() => setTyping(false)}
          onKeyDown={(event) => {
            const terminal = live.current?.terminal;
            if (!terminal || event.nativeEvent.isComposing) return;
            if (event.metaKey && event.key === "c") {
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
            live.current?.send(event.clipboardData.getData("text"), true);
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
            {m("copy")}
          </button>
        )}
        {cloud && !drawn && !notice && (
          <div className="terminal-opening" role="status">
            <span className="mark spinner" />
            {m("cloudOpening")}
          </div>
        )}
        {notice && (
          <div className="terminal-notice" role="status">
            <span>{notice}</span>
            <button type="button" onClick={() => setAgain((count) => count + 1)}>
              {m("retry")}
            </button>
          </div>
        )}
      </div>
      {coarse && typing && (
        // The bar must not take focus, or the keyboard would close.
        <div
          className="key-bar"
          role="toolbar"
          aria-label={m("keys")}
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
          {[
            ["ArrowLeft", "←"],
            ["ArrowDown", "↓"],
            ["ArrowUp", "↑"],
            ["ArrowRight", "→"],
          ].map(([key, label]) => (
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
                (value) => live.current?.send(value, true),
                () => undefined,
              )
            }
          >
            {m("paste")}
          </button>
          <button type="button" aria-label={m("hideKeyboard")} onClick={() => field.current?.blur()}>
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
  live: React.RefObject<Live | null>;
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
function PointerLayer({ live, onPress }: { live: React.RefObject<Live | null>; onPress(): void }) {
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
      unit = CLICK_UNITS[clicks.count - 1];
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
      const [point] = event.touches;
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
      const [point] = event.touches;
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
