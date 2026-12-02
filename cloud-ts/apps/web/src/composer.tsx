import { type ReactNode, useEffect, useLayoutEffect, useRef, useState } from "react";
import { type Attachment, withAttachments } from "./transcript.ts";

// The message box, shared by the new-thread page and the chat view. Enter sends (while the
// agent works, the server queues it behind the turn), Shift+Enter makes a new line,
// Cmd/Ctrl+Enter steers: the message goes into the running turn. Text files can be attached
// by button, drop or paste; they ride inside the prompt (transcript.ts `withAttachments`).

export const MAX_ATTACHMENT_BYTES = 200_000;

export async function readAttachment(f: File): Promise<Attachment | string> {
  if (f.size > MAX_ATTACHMENT_BYTES) return `${f.name} is larger than 200 KB.`;
  const text = await f.text();
  if (text.slice(0, 8000).includes("\u0000")) return `${f.name} is not a text file. Only text files can be attached for now.`;
  return { name: f.name, text };
}

function draft(key: string | undefined, set?: string): string {
  if (!key) return "";
  try {
    if (set === undefined) return sessionStorage.getItem(`cloud-ts.draft.${key}`) ?? "";
    if (set) sessionStorage.setItem(`cloud-ts.draft.${key}`, set);
    else sessionStorage.removeItem(`cloud-ts.draft.${key}`);
  } catch {}
  return "";
}

export function Composer(p: {
  placeholder: string;
  /** A turn is running: Enter queues, and Stop and Steer are offered. */
  busy?: boolean;
  disabled?: boolean;
  autoFocus?: boolean;
  draftKey?: string;
  sendLabel?: string;
  onSend: (text: string, how: "send" | "steer") => void;
  onStop?: () => void;
  children?: ReactNode;
}) {
  const [text, setText] = useState(() => draft(p.draftKey));
  const [files, setFiles] = useState<Attachment[]>([]);
  const [note, setNote] = useState("");
  const [over, setOver] = useState(false);
  const area = useRef<HTMLTextAreaElement>(null);
  const picker = useRef<HTMLInputElement>(null);

  useEffect(() => {
    setText(draft(p.draftKey));
    setFiles([]);
    if (p.autoFocus) area.current?.focus();
  }, [p.draftKey]);

  useLayoutEffect(() => {
    const el = area.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = `${Math.min(el.scrollHeight, 320)}px`;
  }, [text]);

  function change(v: string) {
    setText(v);
    draft(p.draftKey, v);
  }

  async function add(list: ArrayLike<File>) {
    setNote("");
    for (const f of Array.from(list)) {
      const a = await readAttachment(f);
      if (typeof a === "string") setNote(a);
      else setFiles((prev) => [...prev.filter((x) => x.name !== a.name), a]);
    }
  }

  function submit(how: "send" | "steer") {
    const body = text.trim();
    if ((!body && !files.length) || p.disabled) return;
    p.onSend(withAttachments(body, files), how);
    change("");
    setFiles([]);
    setNote("");
  }

  return (
    <div
      className={`composer${over ? " over" : ""}`}
      onDragOver={(e) => {
        if (!e.dataTransfer.types.includes("Files")) return;
        e.preventDefault();
        setOver(true);
      }}
      onDragLeave={() => setOver(false)}
      onDrop={(e) => {
        e.preventDefault();
        setOver(false);
        void add(e.dataTransfer.files);
      }}
    >
      {(files.length > 0 || note) && (
        <div className="chips">
          {files.map((f) => (
            <span key={f.name} className="chip">
              {f.name}
              <button type="button" aria-label={`Remove ${f.name}`} onClick={() => setFiles((prev) => prev.filter((x) => x !== f))}>
                ×
              </button>
            </span>
          ))}
          {note && <span className="small bad-text">{note}</span>}
        </div>
      )}
      <textarea
        ref={area}
        rows={1}
        value={text}
        autoFocus={p.autoFocus}
        placeholder={p.placeholder}
        aria-label={p.placeholder}
        onChange={(e) => change(e.target.value)}
        onPaste={(e) => {
          if (e.clipboardData.files.length) {
            e.preventDefault();
            void add(e.clipboardData.files);
          }
        }}
        onKeyDown={(e) => {
          if (e.key !== "Enter" || e.shiftKey || e.nativeEvent.isComposing) return;
          e.preventDefault();
          submit(p.busy && (e.metaKey || e.ctrlKey) ? "steer" : "send");
        }}
      />
      <div className="composer-bar">
        <div className="composer-opts">
          <button type="button" className="btn ghost sm" title="Attach text files" onClick={() => picker.current?.click()}>
            Attach
          </button>
          <input
            ref={picker}
            type="file"
            multiple
            hidden
            onChange={(e) => {
              if (e.target.files) void add(e.target.files);
              e.target.value = "";
            }}
          />
          {p.children}
        </div>
        <div className="row-gap">
          {p.busy && (text.trim() || files.length > 0) && (
            <button type="button" className="btn sm" title="Send this into the running turn (Cmd/Ctrl+Enter)" onClick={() => submit("steer")}>
              Steer
            </button>
          )}
          {p.busy && p.onStop && (
            <button type="button" className="btn sm" onClick={p.onStop}>
              Stop
            </button>
          )}
          <button type="button" className="btn primary sm" disabled={p.disabled || (!text.trim() && !files.length)} onClick={() => submit("send")}>
            {p.busy ? "Queue" : (p.sendLabel ?? "Send")}
          </button>
        </div>
      </div>
    </div>
  );
}
