import { useEffect, useRef, useState } from "react";
import type { FitAddon, Terminal } from "ghostty-web";
import { debounce } from "../lib/debounce";
import { Icon } from "./icons";
import { controlByte, isTerminalReply, keyBytes } from "./keys";
import type { MacSession } from "./session";
import { m } from "./strings";

type GhosttyModule = typeof import("ghostty-web");
let loading: Promise<{ module: GhosttyModule; ghostty: Awaited<ReturnType<GhosttyModule["Ghostty"]["load"]>> }> | null =
  null;

/** Ghostty's terminal core as wasm, loaded once from this origin. */
function loadGhostty() {
  loading ??= (async () => {
    const [module, wasm] = await Promise.all([import("ghostty-web"), import("ghostty-web/ghostty-vt.wasm?url")]);
    return { module, ghostty: await module.Ghostty.load(wasm.default) };
  })().catch((error: unknown) => {
    loading = null;
    throw error;
  });
  return loading;
}

function bytes(base64: string): Uint8Array {
  const binary = atob(base64);
  const out = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) out[index] = binary.charCodeAt(index);
  return out;
}

const FONT = 'Menlo, "SFMono-Regular", Consolas, "Liberation Mono", monospace';
const LONG_PRESS_MS = 420;
const touch = () => matchMedia("(pointer: coarse)").matches;

interface Live {
  terminal: Terminal;
  fit: FitAddon;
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
      const { module, ghostty } = await loadGhostty();
      if (gone) return;
      const terminal = new module.Terminal({
        ghostty,
        fontFamily: FONT,
        fontSize: 12,
        cursorStyle: "bar",
        scrollback: 10_000_000,
        theme: session.state.theme ?? undefined,
      });
      const fit = new module.FitAddon();
      terminal.loadAddon(fit);
      terminal.open(node);
      if (coarse) node.removeAttribute("contenteditable");
      const send = (data: string, paste = false) =>
        session.post({
          t: "in",
          surface,
          data,
          ...(paste ? { paste, bracketed: terminal.wasmTerm?.getMode(2004, false) ?? false } : {}),
        });
      live.current = { terminal, fit, send };
      let ready = false;
      let size = "";
      const report = () => {
        const next = fit.proposeDimensions();
        if (!ready || !next || !(next.cols > 1) || !(next.rows > 1)) return;
        const key = `${next.cols}x${next.rows}`;
        if (key === size) return;
        size = key;
        session.post({ t: "size", surface, cols: next.cols, rows: next.rows });
      };
      const resized = debounce(report, 120);
      const observer = new ResizeObserver(resized);
      observer.observe(node);
      const data = terminal.onData((text) => {
        if (!isTerminalReply(text)) send(text);
      });
      const stop = session.stream(
        surface,
        () => {
          const fitted = fit.proposeDimensions();
          size = fitted ? `${fitted.cols}x${fitted.rows}` : "";
          return { t: "open", surface, cols: fitted?.cols, rows: fitted?.rows };
        },
        (message) => {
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
      if (wantsFocus.current && !coarse) terminal.focus();
      cleanup = () => {
        stop();
        data.dispose();
        observer.disconnect();
        resized.cancel();
        live.current = null;
        terminal.dispose();
        node.replaceChildren();
      };
    })().catch((error: unknown) => setNotice(error instanceof Error ? error.message : String(error)));
    return () => {
      gone = true;
      cleanup();
    };
  }, [session, surface, coarse, again]);

  const text = (value: string) => {
    if (!value) return;
    live.current?.terminal.scrollToBottom();
    const single = ctrl ? controlByte(value) : null;
    live.current?.send(single ?? value);
    setCtrl(false);
  };
  const press = (key: string) => {
    const terminal = live.current?.terminal;
    const sent = keyBytes(
      { key, ctrlKey: ctrl, altKey: false, shiftKey: false, metaKey: false },
      terminal?.wasmTerm?.getMode(1, false) ?? false,
    );
    if (sent !== null) live.current?.send(sent);
    setCtrl(false);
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
        {coarse && (
          <textarea
            ref={field}
            className="terminal-field"
            aria-label={m("keys")}
            autoCapitalize="off"
            autoCorrect="off"
            autoComplete="off"
            spellCheck={false}
            enterKeyHint="enter"
            onFocus={() => setTyping(true)}
            onBlur={() => setTyping(false)}
            onKeyDown={(event) => {
              if (event.nativeEvent.isComposing) return;
              const sent = keyBytes(event, live.current?.terminal.wasmTerm?.getMode(1, false) ?? false);
              if (sent === null) return;
              event.preventDefault();
              live.current?.terminal.scrollToBottom();
              live.current?.send(sent);
              setCtrl(false);
            }}
            onPaste={(event) => {
              event.preventDefault();
              live.current?.send(event.clipboardData.getData("text"), true);
            }}
            onInput={(event) => {
              const input = event.currentTarget;
              if ((event.nativeEvent as InputEvent).isComposing) return;
              text(input.value.replaceAll("\n", "\r"));
              input.value = "";
            }}
            onCompositionEnd={(event) => {
              text(event.currentTarget.value);
              event.currentTarget.value = "";
            }}
          />
        )}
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
          // Focus moves on mousedown. Keeping it keeps the key bar, so the button stays under the finger.
          <div className="terminal-notice" role="status" onMouseDown={(event) => event.preventDefault()}>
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
      return terminal
        ? { terminal, height: terminal.renderer?.charHeight || 15, width: terminal.renderer?.charWidth || 7 }
        : null;
    };
    const scroll = (pixels: number) => {
      const found = cell();
      if (!found) return;
      rest += pixels;
      const lines = Math.trunc(rest / found.height);
      if (!lines) return;
      rest -= lines * found.height;
      const { terminal } = found;
      const wasm = terminal.wasmTerm;
      const up = lines > 0;
      const count = Math.min(Math.abs(lines), 12);
      if (wasm?.hasMouseTracking()) {
        const box = node.getBoundingClientRect();
        const column = Math.max(1, Math.ceil((startX - box.left) / found.width));
        const row = Math.max(1, Math.ceil((startY - box.top) / found.height));
        live.current?.send(`\x1b[<${up ? 64 : 65};${column};${row}M`.repeat(count));
      } else if (wasm?.isAlternateScreen()) live.current?.send((up ? "\x1b[A" : "\x1b[B").repeat(count));
      else terminal.scrollLines(-lines);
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
        live.current?.terminal.selectLines(anchor, anchor);
      }, LONG_PRESS_MS);
    };
    const move = (event: TouchEvent) => {
      if (!mode) return;
      event.preventDefault();
      const [point] = event.touches;
      if (mode === "select") {
        const to = row(point.clientY);
        live.current?.terminal.selectLines(Math.min(anchor, to), Math.max(anchor, to));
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
        select.current(live.current?.terminal.getSelection() ?? "");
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
