// A viewer's send dock (Lucas, 2026-12-06: "that floating menu thingy so that we can use it to send to
// our chats/panes"): the browser's annotate dock for a page's annotations. A grip that moves it
// (double-click puts it back), the count, and Send with a caret: Send (⌘Return) sends every annotation
// as one message to the pane the routing picks, the caret's menu picks another visible pane or Chief.
// Shown while the page has an annotation.
import { sameJson } from "../sameJson";
import { useEffect, useLayoutEffect, useRef, useState, type PointerEvent as ReactPointerEvent } from "react";
import { ViewerIcon as Icon } from "../agent-session/acpmux/icons/ViewerIcon";
import { Button } from "../ui/Button";
import { Menu, MenuButton, MenuGroup, MenuItem, MenuPopup } from "../ui/Menu";
import { MenuCheckGlyph } from "../ui/MenuCheckGlyph";
import { Surface } from "../ui/surface/Surface";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import { currentTarget, type SendTarget, type SendTargets } from "./sendTargets";
import "./viewerSendDock.css";

export type ViewerSendDockLabels = {
  send: string;
  sendTo: string;
  /** "1 annotation", "3 annotations". */
  count(count: number): string;
  move: string;
  failed: string;
};

const isMac = typeof navigator !== "undefined" && /Mac/.test(navigator.platform);
const EDGE = 8;
/** The shortcut drawn in Send (Lucas, 2026-12-06: "show Cmd Enter shortcut on Send"). */
const SEND_KEYS = isMac ? "⌘↩" : "Ctrl ↩";

function runDockSend(
  send: (targetId: string | undefined) => Promise<boolean>,
  id: string | undefined,
): Promise<boolean> {
  try {
    return Promise.resolve(send(id)).catch(() => false);
  } catch {
    return Promise.resolve(false);
  }
}

const path = (d: string) => (
  <path d={d} fill="none" stroke="currentColor" strokeWidth="1.875" strokeLinecap="round" strokeLinejoin="round" />
);
/** Each target's icon: the one its tab shows (the chat, terminal and Chief tabs' own). */
const ICONS = { chat: "agent.chat", terminal: "tab.terminal", chief: "agent.chief" } as const satisfies Record<
  SendTarget["kind"],
  "agent.chat" | "tab.terminal" | "agent.chief"
>;
function Glyph({ paths, size = 16 }: { paths: string[]; size?: number }) {
  return (
    <svg viewBox="0 0 24 24" width={size} height={size} aria-hidden="true" focusable="false">
      {paths.map((d) => (
        <g key={d}>{path(d)}</g>
      ))}
    </svg>
  );
}
const CARET_PATHS = ["M8 14L12 10L16 14"];
const GRIP_DOTS = [
  [9, 6],
  [15, 6],
  [9, 12],
  [15, 12],
  [9, 18],
  [15, 18],
] as const;

function GripGlyph() {
  return (
    <svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true" focusable="false">
      {GRIP_DOTS.map(([x, y]) => (
        <circle key={`${x}-${y}`} cx={x} cy={y} r="1.6" fill="currentColor" />
      ))}
    </svg>
  );
}

export function ViewerSendDock({
  count,
  labels,
  loadTargets,
  send,
  onTarget,
  failedTick,
  spawn,
}: {
  count: number;
  labels: ViewerSendDockLabels;
  /** The host's targets now; null when there is no host. */
  loadTargets(): Promise<SendTargets | null>;
  /** Sends every annotation to target `id` (undefined: the routing's); true when it went. */
  send(id: string | undefined): Promise<boolean>;
  /** The target Send goes to now, for a single annotation's Send (undefined until the list comes). */
  onTarget?(id: string | undefined): void;
  /** Bumped when a single annotation's send failed: the dock says so as for its own. */
  failedTick?: number;
  /** Where the dock (`size`) first shows, in the window; null or unset: the bottom centre. */
  spawn?(size: { width: number; height: number }): { left: number; top: number } | null;
}) {
  const [list, setList] = useState<SendTargets | null>(null);
  const [picked, setPicked] = useState<string>();
  const [menu, setMenu] = useState(false);
  const [sending, setSending] = useState(false);
  const [moved, setMoved] = useState<{ left: number; top: number } | null>(null);
  // A send the pane refused: said above the dock for a moment; the annotations stay.
  const [failed, setFailed] = useState(false);
  const [prevFailedTick, setPrevFailedTick] = useState(failedTick);
  if (prevFailedTick !== failedTick) {
    setPrevFailedTick(failedTick);
    if (failedTick) setFailed(true);
  }
  useEffect(() => {
    if (!failed) return;
    const deadline = Date.now() + 3000;
    let timer: number | undefined;
    const clearTimer = () => {
      if (timer !== undefined) {
        window.clearTimeout(timer);
        timer = undefined;
      }
    };
    const arm = () => {
      if (isPageHidden()) {
        clearTimer();
        return;
      }
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        clearTimer();
        setFailed(false);
        return;
      }
      clearTimer();
      timer = window.setTimeout(() => {
        timer = undefined;
        setFailed(false);
      }, remaining);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) clearTimer();
      else arm();
    });
    arm();
    return () => {
      clearTimer();
      stopVisibility();
    };
  }, [failed]);
  const dock = useRef<HTMLDivElement>(null);
  const shown = count > 0;
  // Spawned at the host's spot (a page's first annotation): placed before the first paint, kept in the window.
  const [spawned, setSpawned] = useState(false);
  const [visibleRetry, setVisibleRetry] = useState(0);
  const deferredSpawn = useRef(false);
  useLayoutEffect(() => {
    if (!shown) {
      deferredSpawn.current = false;
      return setSpawned(false);
    }
    const el = dock.current;
    if (!el) return;
    if (isPageHidden(el.ownerDocument)) {
      deferredSpawn.current = true;
      return;
    }
    deferredSpawn.current = false;
    const box = el.getBoundingClientRect();
    const at = spawn?.({ width: box.width, height: box.height });
    if (!at) return;
    const view = el.ownerDocument.defaultView ?? window;
    setMoved({
      left: Math.min(Math.max(EDGE, at.left), view.innerWidth - box.width - EDGE),
      top: Math.min(Math.max(EDGE, at.top), view.innerHeight - box.height - EDGE),
    });
    setSpawned(true);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [shown, visibleRetry]);
  useEffect(() => {
    if (!shown) return;
    const doc = dock.current?.ownerDocument ?? document;
    const retry = () => {
      if (deferredSpawn.current && !isPageHidden(doc)) {
        deferredSpawn.current = false;
        setVisibleRetry((tick) => tick + 1);
      }
    };
    const stop = onPageVisibilityChange((hidden) => {
      if (!hidden) retry();
    }, doc);
    retry();
    return stop;
  }, [shown]);

  // The targets, fetched when the dock shows and when the pointer comes to it, never while the menu is
  // open: a list that came back then moved its rows under the pointer (Lucas, 2026-12-06: "sometimes
  // there's also a jitter when opening it"). The same list keeps the old one, so nothing redraws.
  const mounted = useRef(true);
  const refreshSeq = useRef(0);
  const sendingRef = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      refreshSeq.current += 1;
      sendingRef.current = false;
    };
  }, []);
  const menuOpen = useRef(false);
  menuOpen.current = menu;
  const refresh = () => {
    const seq = ++refreshSeq.current;
    void loadTargets().then(
      (next) => {
        if (!mounted.current || refreshSeq.current !== seq || menuOpen.current) return;
        setList((current) => (sameJson(current, next) ? current : next));
      },
      () => undefined,
    );
  };
  // The targets when the dock shows (for Send's tooltip).
  useEffect(() => {
    if (shown) refresh();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [shown]);

  const target = currentTarget(list, picked);
  useEffect(() => onTarget?.(target?.id), [onTarget, target?.id]);
  const sendNow = (id = target?.id) => {
    if (sendingRef.current || sending) return;
    sendingRef.current = true;
    setSending(true);
    setFailed(false);
    void runDockSend(send, id).then((ok) => {
      sendingRef.current = false;
      if (!mounted.current) return;
      setFailed(!ok);
      setSending(false);
    });
  };
  const latestSend = useRef(sendNow);
  latestSend.current = sendNow;

  // ⌘Return anywhere on the page sends, unless a field took it (the comment editor sends its own).
  useEffect(() => {
    if (!shown) return;
    const keyDown = (event: KeyboardEvent) => {
      if (
        event.key !== "Enter" ||
        !(isMac ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey) ||
        event.shiftKey ||
        event.altKey
      )
        return;
      if (event.defaultPrevented || event.isComposing || event.keyCode === 229 || !event.isTrusted) return;
      const at = event.target instanceof Element ? event.target : null;
      if (at?.closest("textarea, input, .cv-annotation-editor")) return;
      event.preventDefault();
      latestSend.current();
    };
    window.addEventListener("keydown", keyDown);
    return () => window.removeEventListener("keydown", keyDown);
  }, [shown]);

  const stopDrag = useRef<(() => void) | undefined>(undefined);
  useEffect(() => () => stopDrag.current?.(), []);

  // The grip moves the dock with the pointer, inside the window.
  const startDrag = (event: ReactPointerEvent<HTMLButtonElement>) => {
    if (event.button !== 0) return;
    const box = dock.current?.getBoundingClientRect();
    if (!box) return;
    event.preventDefault();
    stopDrag.current?.();
    const grip = event.currentTarget;
    const doc = grip.ownerDocument;
    grip.setPointerCapture(event.pointerId);
    const dx = event.clientX - box.left;
    const dy = event.clientY - box.top;
    let frame = 0;
    let latestX = event.clientX;
    let latestY = event.clientY;
    let dirty = false;
    const commit = () => {
      frame = 0;
      if (!dirty) return;
      dirty = false;
      const left = Math.min(Math.max(EDGE, latestX - dx), window.innerWidth - box.width - EDGE);
      const top = Math.min(Math.max(EDGE, latestY - dy), window.innerHeight - box.height - EDGE);
      setMoved((prev) => (prev && prev.left === left && prev.top === top ? prev : { left, top }));
    };
    const move = (next: PointerEvent) => {
      if (isPageHidden(doc)) return;
      latestX = next.clientX;
      latestY = next.clientY;
      dirty = true;
      if (typeof requestAnimationFrame !== "function") {
        commit();
        return;
      }
      if (!frame) frame = requestAnimationFrame(commit);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) cancel();
    }, doc);
    const cleanup = () => {
      stopVisibility();
      if (frame) {
        cancelAnimationFrame(frame);
        frame = 0;
      }
      grip.removeEventListener("pointermove", move);
      grip.removeEventListener("pointerup", up);
      grip.removeEventListener("pointercancel", cancel);
      grip.removeEventListener("lostpointercapture", cancel);
      window.removeEventListener("blur", cancel);
      if (stopDrag.current === cleanup) stopDrag.current = undefined;
    };
    const up = (next: PointerEvent) => {
      if (dirty || frame) {
        latestX = next.clientX;
        latestY = next.clientY;
        dirty = true;
        cleanup();
        commit();
        return;
      }
      cleanup();
    };
    const cancel = () => {
      dirty = false;
      cleanup();
    };
    stopDrag.current = cleanup;
    grip.addEventListener("pointermove", move, { passive: true });
    grip.addEventListener("pointerup", up);
    grip.addEventListener("pointercancel", cancel);
    grip.addEventListener("lostpointercapture", cancel);
    window.addEventListener("blur", cancel);
  };

  if (!shown) return null;
  const sendTitle = target ? `${labels.sendTo} ${target.name}` : labels.send;
  return (
    <Surface
      ref={dock}
      // oxlint-disable-next-line jsx-a11y/aria-role -- Surface visual role prop, not an ARIA role
      role="popover"
      className="cv-send-dock"
      data-moved={moved ? "" : undefined}
      data-spawned={spawned ? "" : undefined}
      style={moved ? { left: moved.left, top: moved.top } : undefined}
      onPointerEnter={refresh}
    >
      {failed ? (
        <Surface role="tooltip" className="cv-send-dock__failed">
          {labels.failed}
        </Surface>
      ) : null}
      <Button
        bare
        className="cv-send-dock__grip"
        aria-label={labels.move}
        title={labels.move}
        onPointerDown={startDrag}
        onDoubleClick={() => {
          setMoved(null);
          setSpawned(false);
        }}
      >
        <GripGlyph />
      </Button>
      <span className="cv-send-dock__count">{labels.count(count)}</span>
      <span className="cv-send-dock__group" data-busy={sending ? "" : undefined}>
        <Button bare className="cv-send-dock__send" title={sendTitle} disabled={sending} onClick={() => sendNow()}>
          {labels.send}
          {/* The glyphs, not KeyHint's "return" word (Lucas, 2026-12-06: "do the return arrow"). */}
          <kbd className="cv-send-dock__key" aria-hidden="true">
            {SEND_KEYS}
          </kbd>
        </Button>
        <Menu open={menu} onOpenChange={setMenu}>
          <MenuButton className="cv-send-dock__caret" label={labels.sendTo} title={labels.sendTo} aria-haspopup="menu">
            <Glyph paths={CARET_PATHS} />
          </MenuButton>
          <MenuPopup side="top" align="end" className="cv-send-dock__menu">
            <MenuGroup label={labels.sendTo}>
              {(list?.targets ?? []).map((item) => (
                <MenuItem
                  key={item.id}
                  className={item.id === target?.id ? "cv-send-dock__current" : undefined}
                  data-value={item.id}
                  trailing={item.id === target?.id ? <MenuCheckGlyph /> : undefined}
                  onSelect={() => setPicked(item.id)}
                >
                  <Icon name={ICONS[item.kind]} size={14} className="ui-menu-icon" />
                  <span className="cv-send-dock__name">{item.name}</span>
                </MenuItem>
              ))}
            </MenuGroup>
          </MenuPopup>
        </Menu>
      </span>
    </Surface>
  );
}
