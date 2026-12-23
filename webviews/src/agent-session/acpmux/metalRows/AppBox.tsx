// What the page lays over the app's transcript in a box the app leaves for it (useEditing.ts), and no part of it outside the
// transcript while that is scrolled half out. The page may have none of its own rows then.
import { useEffect, useEffectEvent, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { transcriptClip } from "../conversation/selectionReplyModel";
import { onMetalEditing, type EditingAt } from "./asked";
import "./AppEdit.css";

const scroller = () => document.querySelector(".acpmux-scroll");

/** How wide the transcript's rows are (conversation.css `.acpmux-row`). */
function columnIn(shell: Element): number {
  const thread = shell.querySelector(".acpmux-scroll .acpmux-thread");
  if (!thread) return (scroller() ?? shell).getBoundingClientRect().width;
  const row = document.createElement("div");
  row.className = "acpmux-row";
  row.style.visibility = "hidden";
  thread.append(row);
  const { width } = row.getBoundingClientRect();
  row.remove();
  return width;
}

/** Where the pane is in the window, and from where to where its transcript shows. */
function roomIn(shell: Element) {
  const { left, top } = shell.getBoundingClientRect();
  const { top: from, bottom: to } = transcriptClip(document, scroller());
  return { left, top, from, to };
}

type Props = {
  /** The app's row that is the box. */
  id: string;
  h?: number;
  /** Of the column's width, until the app says how wide the box is. */
  share?: number;
  /** How tall `children` are. */
  tall: (h: number) => void;
  children: ReactNode;
};

export function AppBox({ id, h = 0, share = 1, tall, children }: Props) {
  const [shell] = useState(() => document.querySelector<HTMLElement>(".acpmux-shell") ?? document.body);
  const [width] = useState(() => columnIn(shell) * share);
  const [room, setRoom] = useState(() => roomIn(shell));
  const [at, setAt] = useState<EditingAt>();
  const content = useRef<HTMLDivElement>(null);
  const place = useEffectEvent((next: EditingAt | undefined) => {
    if (next && next.id !== id) return;
    setAt(next);
    setRoom(roomIn(shell));
  });
  useEffect(() => onMetalEditing((next) => place(next)), []);
  const measure = useEffectEvent(() => {
    tall(Math.round((content.current?.getBoundingClientRect().height ?? 0) * 100) / 100);
    setRoom(roomIn(shell));
  });
  useLayoutEffect(() => {
    measure();
    if (typeof ResizeObserver !== "function") return;
    const sizes = new ResizeObserver(() => measure());
    for (const node of [content.current, scroller(), document.querySelector(".acpmux-dock")])
      if (node) sizes.observe(node);
    return () => sizes.disconnect();
  }, []);

  const top = Math.max(at?.y ?? 0, room.from);
  const height = Math.min((at?.y ?? 0) + h, room.to) - top;
  const shown = at !== undefined && height > 0;
  return createPortal(
    <div
      className="metal-edit"
      data-shown={shown ? "" : undefined}
      style={
        shown
          ? { left: at.x - room.left, top: top - room.top, width: at.w, height }
          : { width: at?.w ?? width, visibility: "hidden" }
      }
    >
      <div ref={content} className="metal-edit__content" style={shown ? { marginTop: at.y - top } : undefined}>
        {children}
      </div>
    </div>,
    shell,
  );
}
