import { type ReactNode, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import type { PromptPart, SlashCommand } from "@cloud-ts/protocol";
import { sessionKv } from "./scope.ts";

// The message box, shared by the new-thread page and the chat view. Enter sends (while the
// agent works, the server queues it behind the turn), Shift+Enter makes a new line,
// Cmd/Ctrl+Enter steers: the message goes into the running turn. Images and files can be
// attached by button, drop or paste; they travel as the prompt's content blocks (PromptPart):
// an image as base64, a text file as text, any other file as base64. Typing "/" at the start
// offers the harness's slash commands.

export const MAX_ATTACHMENT_BYTES = 5_000_000;
/** All attachments of one prompt together: a prompt is one socket message. */
export const MAX_PROMPT_ATTACHMENT_BYTES = 10_000_000;

const partName = (p: PromptPart) => (p.type === "file" ? p.name : p.type === "image" ? (p.uri ?? "image") : "text");
const partBytes = (p: PromptPart) => (p.type === "text" ? p.text.length : p.type === "image" ? p.data.length : (p.text?.length ?? 0) + (p.data?.length ?? 0));

export function base64(bytes: Uint8Array): string {
  let s = "";
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(s);
}

/** A picked, dropped or pasted file as a prompt part, or a sentence saying why it cannot be attached. */
export async function readAttachment(f: File): Promise<PromptPart | string> {
  if (f.size > MAX_ATTACHMENT_BYTES) return `${f.name} is larger than 5 MB.`;
  const bytes = new Uint8Array(await f.arrayBuffer());
  const name = f.name || (f.type.startsWith("image/") ? `pasted.${f.type.slice(6)}` : "file");
  if (f.type.startsWith("image/")) return { type: "image", mimeType: f.type, data: base64(bytes), uri: name };
  const binary = bytes.subarray(0, 8000).includes(0);
  if (!binary) return { type: "file", name, ...(f.type ? { mimeType: f.type } : {}), text: new TextDecoder().decode(bytes) };
  return { type: "file", name, mimeType: f.type || "application/octet-stream", data: base64(bytes) };
}

export function draft(key: string | undefined, set?: string): string {
  if (!key) return "";
  try {
    if (set === undefined) return sessionKv.getItem(`cloud-ts.draft.${key}`) ?? "";
    if (set) sessionKv.setItem(`cloud-ts.draft.${key}`, set);
    else sessionKv.removeItem(`cloud-ts.draft.${key}`);
  } catch {}
  return "";
}

/** The commands a "/word" at the start of the box could become. */
export function matchCommands(text: string, commands: SlashCommand[]): SlashCommand[] {
  const m = /^\/([\w:-]*)$/.exec(text);
  if (!m || !commands.length) return [];
  const q = m[1]!.toLowerCase();
  return commands.filter((c) => c.name.toLowerCase().startsWith(q)).slice(0, 8);
}

export function Composer(p: {
  placeholder: string;
  /** A turn is running: Enter queues, and Stop and Steer are offered. */
  busy?: boolean;
  disabled?: boolean;
  autoFocus?: boolean;
  draftKey?: string;
  sendLabel?: string;
  /** The harness's slash commands, offered when the text starts with "/". */
  commands?: SlashCommand[];
  /** False when the harness takes no images; they are refused here with a sentence. */
  images?: boolean;
  /** False where only text can be sent. */
  attach?: boolean;
  onSend: (text: string, how: "send" | "steer", content: PromptPart[]) => void;
  onStop?: () => void;
  children?: ReactNode;
}) {
  const [text, setText] = useState(() => draft(p.draftKey));
  const [files, setFiles] = useState<PromptPart[]>([]);
  const [note, setNote] = useState("");
  const [over, setOver] = useState(false);
  const [pick, setPick] = useState(0);
  const area = useRef<HTMLTextAreaElement>(null);
  const picker = useRef<HTMLInputElement>(null);
  const offered = useMemo(() => matchCommands(text, p.commands ?? []), [text, p.commands]);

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
    setPick(0);
    draft(p.draftKey, v);
  }

  async function add(list: ArrayLike<File>) {
    if (p.attach === false) return setNote("Only text can be sent here.");
    setNote("");
    for (const f of Array.from(list)) {
      const a = await readAttachment(f);
      if (typeof a === "string") setNote(a);
      else if (a.type === "image" && p.images === false) setNote("This agent does not take images.");
      else
        setFiles((prev) => {
          const next = [...prev.filter((x) => partName(x) !== partName(a)), a];
          if (next.reduce((n, x) => n + partBytes(x), 0) <= MAX_PROMPT_ATTACHMENT_BYTES) return next;
          setNote("The attachments together are larger than one message can carry.");
          return prev;
        });
    }
  }

  function submit(how: "send" | "steer") {
    const body = text.trim();
    if ((!body && !files.length) || p.disabled) return;
    p.onSend(body, how, files);
    change("");
    setFiles([]);
    setNote("");
  }

  function take(c: SlashCommand) {
    change(`/${c.name} `);
    area.current?.focus();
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
      {offered.length > 0 && (
        <div className="commands" role="listbox" aria-label="Commands">
          {offered.map((c, i) => (
            <button key={c.name} type="button" role="option" aria-selected={i === pick} className={`command${i === pick ? " on" : ""}`} onMouseDown={(e) => e.preventDefault()} onClick={() => take(c)}>
              <span className="command-name">/{c.name}</span>
              {c.hint && <span className="muted small"> {c.hint}</span>}
              {c.description && <span className="muted small command-what">{c.description}</span>}
            </button>
          ))}
        </div>
      )}
      {(files.length > 0 || note) && (
        <div className="chips">
          {files.map((f) => (
            <span key={partName(f)} className="chip">
              {f.type === "image" && <img className="chip-thumb" src={`data:${f.mimeType};base64,${f.data}`} alt="" />}
              {partName(f)}
              <button type="button" aria-label={`Remove ${partName(f)}`} onClick={() => setFiles((prev) => prev.filter((x) => x !== f))}>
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
          if (offered.length && !e.nativeEvent.isComposing) {
            if (e.key === "ArrowDown" || e.key === "ArrowUp") {
              e.preventDefault();
              return setPick((n) => (n + (e.key === "ArrowDown" ? 1 : offered.length - 1)) % offered.length);
            }
            // Tab completes; Enter completes too unless the whole command is already typed.
            const c = offered[pick] ?? offered[0]!;
            if (e.key === "Tab" || (e.key === "Enter" && !e.shiftKey && text !== `/${c.name}`)) {
              e.preventDefault();
              return take(c);
            }
          }
          if (e.key !== "Enter" || e.shiftKey || e.nativeEvent.isComposing) return;
          e.preventDefault();
          submit(p.busy && (e.metaKey || e.ctrlKey) ? "steer" : "send");
        }}
      />
      <div className="composer-bar">
        <div className="composer-opts">
          {p.attach !== false && (
            <button type="button" className="btn ghost sm" title="Attach images or files" onClick={() => picker.current?.click()}>
              Attach
            </button>
          )}
          <input
            ref={picker}
            type="file"
            multiple
            hidden
            aria-label="Attach files"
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
