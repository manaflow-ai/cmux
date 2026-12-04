// The message composer, one rounded box: a Markdown format toolbar on top, the agent pane's prompt
// editor (Shift-Return for a new line, Return sends), then a bar with the format toggle (Aa),
// emoji, @ mention, attach and Send. Every control does something real: the formats are Markdown
// marks in the sent text, the emoji and the mention are inserted text, and files (the attach
// button, a drop on the composer or its drop zone, a paste) upload at once with their progress in
// the tray above the field; Send waits until they are stored. Send Later (when the owner keeps a
// queue) opens a time picker (SendLater.tsx) from a clock among the tools or a segment on Send and
// queues the message, files and all, for that time. There is no voice send.
// In an empty composer, Up edits my last message. The text clears only when the owner took the
// message; the owner's event shows it. A right-click in the field opens the composer's own menu
// (POLISH.md right-click contract): Cut, Copy, Paste, Paste as Plain Text, Attach Files… and
// Insert Mention; the edits run in the app (composerEdit.ts). Cmd-Z and Shift-Cmd-Z undo and redo
// the text and the staged files on one line (attachmentUndo.ts).
import { useContext, useEffect, useRef, useState, type RefObject } from "react";
import { pastedImageFiles, pasteIsOnlyFileNames } from "../../agent-session/acpmux/attachments";
import { pastePlan } from "../../agent-session/acpmux/composer/composerCopy";
import { PromptEditor, type PromptEditorHandle } from "../../agent-session/acpmux/composer/PromptEditor";
import type { MarkdownFormat } from "../../agent-session/acpmux/markdownFormat";
import type { EmojiTable } from "../../icon-picker/emojiData";
import { ContextMenu, type ContextMenuItem } from "../../ui/ContextMenu";
import { Popover } from "../../ui/Popover";
import { Toolbar, ToolbarButton, ToolbarSeparator } from "../../ui/Toolbar";
import type { Strings } from "../shared/i18n";
import { AttachmentTray, type PendingAttachment } from "./AttachmentViews";
import { ComposerEdit, type ComposerEditCommand } from "./composerEdit";
import { QUOTE_EVENT, quoteMarkdown } from "./quoteSelection";
import { attachmentClass, attachmentType, refusal, type AttachmentService } from "./attachmentService";
import { useFileUndo } from "./useFileUndo";
import { Avatar } from "./Avatar";
import { EmojiPicker, loadEmoji } from "./EmojiPicker";
import { HomeIcon, type HomeIconName } from "./icons";
import { SendLaterPicker, type SendLaterStyle } from "./SendLater";
import { useWebSwapHold } from "../shared/useWebSwapHold";
import { isAbort, withAttachmentRetries } from "../shared/attachmentRetry";
import type { HomeAttachment, HomeParticipant } from "./types";

export interface ComposerProps {
  placeholder: string;
  label: string;
  strings: Strings;
  disabled?: boolean;
  /** The link is down (offline, reconnecting): typing, formatting, emoji and mentions go on, undimmed;
   * only Send and attaching wait for it, and the draft stays put (Leo, 2026-11-24 11:57Z). */
  held?: boolean;
  /** Resolves true when the owner took the message; the text and the sent files clear only then. */
  onSend(text: string, attachments?: readonly HomeAttachment[]): Promise<boolean>;
  /** Files upload to this conversation through this service (absent: no attach). */
  attachments?: { service: AttachmentService; conversation: string };
  /** A wider element that also takes dropped files (the conversation column). */
  dropZone?: RefObject<HTMLElement | null>;
  /** The people an @ mention can name (the conversation's participants other than me). */
  people?: readonly HomeParticipant[];
  /** Up in an empty composer: edit my last message. */
  onEditLast?(): void;
  /** The starting text (an edit of an existing message). */
  initialValue?: string;
  /** An inline edit: Cancel and Save replace Send; Escape cancels. */
  onCancel?(): void;
  /** Take the keyboard focus when it opens (an inline edit started from the keyboard). */
  focusOnOpen?: boolean;
  /** Send Later: queues the message for `at` (ms); resolves true when the owner took it. */
  sendLater?: {
    style: SendLaterStyle;
    onSchedule(text: string, attachments: readonly HomeAttachment[] | undefined, at: number): Promise<boolean>;
  };
  className?: string;
}

const FORMAT_GROUPS: ReadonlyArray<ReadonlyArray<{ format: MarkdownFormat; icon: HomeIconName; key: string }>> = [
  [
    { format: "bold", icon: "bold", key: "format.bold" },
    { format: "italic", icon: "italic", key: "format.italic" },
    { format: "strike", icon: "strike", key: "format.strike" },
  ],
  [{ format: "link", icon: "link", key: "format.link" }],
  [
    { format: "orderedList", icon: "orderedList", key: "format.orderedList" },
    { format: "bulletList", icon: "bulletList", key: "format.bulletList" },
  ],
  [
    { format: "quote", icon: "quote", key: "format.quote" },
    { format: "code", icon: "code", key: "format.code" },
    { format: "codeBlock", icon: "codeBlock", key: "format.codeBlock" },
  ],
];

type Pop = { kind: "emoji" | "mention" | "link" | "later"; anchor: Element };

const formatKey = (formats: Set<MarkdownFormat>) => [...formats].sort().join(" ");

export function Composer({
  placeholder,
  label,
  strings,
  disabled,
  held = false,
  onSend,
  people = [],
  onEditLast,
  initialValue = "",
  onCancel,
  focusOnOpen,
  className,
  attachments,
  dropZone,
  sendLater,
}: ComposerProps) {
  const { t } = strings;
  const [value, setValue] = useState(initialValue);
  const [showFormats, setShowFormats] = useState(false);
  const [active, setActive] = useState("");
  const [pop, setPop] = useState<Pop | undefined>();
  const [emoji, setEmoji] = useState<EmojiTable | undefined>();
  const [href, setHref] = useState("");
  const editor = useRef<PromptEditorHandle | null>(null);
  const root = useRef<HTMLDivElement | null>(null);
  const focusedOnce = useRef(false);
  /** A control's glyph inside this composer: where its popover opens. */
  const glyph = (selector: string): Element => root.current?.querySelector(selector) ?? document.body;
  const editing = onCancel !== undefined;
  const [files, setFiles] = useState<readonly PendingAttachment[]>([]);
  const [dropping, setDropping] = useState(false);
  const picker = useRef<HTMLInputElement | null>(null);
  const uploads = useRef(new Map<string, AbortController>());
  const nextFile = useRef(1);
  const ready = files.filter((item) => item.part).map((item) => item.part as HomeAttachment);
  const uploading = files.some((item) => !item.part && !item.error);
  // WEB-SWAP: staged files live only in this composer (an upload aborts on unmount), so a web
  // update's reload waits for them to be sent or removed (pages/shared/webSwap.ts).
  useWebSwapHold(uploading ? "home.uploading" : files.length ? "home.attachments" : null);
  const empty = !value.trim() && ready.length === 0;
  /** Send and attaching need the link; the rest of the composer does not. */
  const cantSend = Boolean(disabled || held);
  const patchFile = (id: string, patch: Partial<PendingAttachment>) =>
    setFiles((current) => current.map((item) => (item.id === id ? { ...item, ...patch } : item)));
  const filesNow = useRef(files);
  filesNow.current = files;
  const addFiles = (list: Iterable<File>) => {
    if (!attachments || cantSend) return;
    const added: PendingAttachment[] = [];
    for (const file of list) {
      const id = `f${nextFile.current++}`;
      const refused = refusal(file);
      const item: PendingAttachment = { id, file, progress: { sent: 0, total: file.size } };
      if (refused) {
        added.push({ ...item, error: t("attach.tooLarge") });
        continue;
      }
      added.push(item);
      // A small local picture of an image while it uploads (a data URL: any page policy).
      if (attachmentClass(attachmentType(file) ?? "") === "image" && file.size <= 8_000_000) {
        const reader = new FileReader();
        reader.onload = () => typeof reader.result === "string" && patchFile(id, { thumb: reader.result });
        reader.readAsDataURL(file);
      }
      upload(id, file);
    }
    if (!added.length) return;
    const index = filesNow.current.length;
    filesNow.current = [...filesNow.current, ...added];
    setFiles((current) => [...current, ...added]);
    noteFileEdit({ kind: "add", items: added, index });
  };
  /// Takes `items` out of the tray; an upload still running stops.
  const takeOut = (items: readonly PendingAttachment[]) => {
    const ids = new Set(items.map((item) => item.id));
    for (const id of ids) {
      uploads.current.get(id)?.abort();
      uploads.current.delete(id);
    }
    filesNow.current = filesNow.current.filter((item) => !ids.has(item.id));
    setFiles((current) => current.filter((item) => !ids.has(item.id)));
  };
  /// Puts `items` back at `index` as they were (with the newest picture, progress and stored part
  /// they had); one whose upload was stopped uploads again.
  const putBack = (items: readonly PendingAttachment[], index: number) => {
    for (const item of items)
      if (!item.part && !item.error && !uploads.current.has(item.id)) upload(item.id, item.file);
    const place = (current: readonly PendingAttachment[]) => {
      const ids = new Set(items.map((item) => item.id));
      const rest = current.filter((item) => !ids.has(item.id));
      const at = Math.min(index, rest.length);
      return [...rest.slice(0, at), ...items, ...rest.slice(at)];
    };
    filesNow.current = place(filesNow.current);
    setFiles(place);
  };
  /// Uploads `file` for tray item `id`. A failed upload is tried again on its own a few times
  /// (pages/shared/attachmentRetry.ts; the daemon keeps a hash it already has, so a try again
  /// sends only what is missing); one that still fails shows Retry on its tray item, never nothing.
  const upload = (id: string, file: File) => {
    if (!attachments) return;
    const { service, conversation } = attachments;
    const controller = new AbortController();
    uploads.current.set(id, controller);
    withAttachmentRetries(
      () => service.upload(conversation, file, (progress) => patchFile(id, { progress }), controller.signal),
      { retries: (error) => !isAbort(error) && retryableUpload(error), signal: controller.signal },
    )
      .then(
        (part) => patchFile(id, { part }),
        (error: unknown) => {
          if (!controller.signal.aborted)
            patchFile(id, { error: uploadError(error, t), retryable: retryableUpload(error) });
        },
      )
      .finally(() => {
        if (uploads.current.get(id) === controller) uploads.current.delete(id);
      });
  };
  const retryFile = (id: string) => {
    const item = files.find((candidate) => candidate.id === id);
    if (!item?.retryable) return;
    patchFile(id, { error: undefined, retryable: undefined, progress: { sent: 0, total: item.file.size } });
    upload(id, item.file);
  };
  const removeFile = (id: string) => {
    const index = filesNow.current.findIndex((item) => item.id === id);
    const item = filesNow.current[index];
    if (!item) return;
    takeOut([item]);
    noteFileEdit({ kind: "remove", items: [item], index });
  };
  /// The files an add or remove left in the tray, as they are now (a picture or upload that ended
  /// after the edit stays with them).
  const current = (items: readonly PendingAttachment[]) =>
    items.map((item) => filesNow.current.find((each) => each.id === item.id) ?? item);
  /// The staged files' adds and removes share Cmd-Z and Shift-Cmd-Z with the text (useFileUndo.ts).
  const fileUndo = useFileUndo(editor, root, { takeOut, putBack, current });
  const noteFileEdit = fileUndo.noteFileEdit;
  /// Text the composer writes itself (a quote, the clear after a send): a new edit like typing, though
  /// the editor reports no change for it.
  const writeText = (update: (current: string) => string) => {
    setValue(update);
    fileUndo.textWritten();
  };
  const writeTextRef = useRef(writeText);
  writeTextRef.current = writeText;
  // Every upload ends with the composer (a conversation switch makes a new one).
  useEffect(() => {
    const live = uploads.current;
    return () => {
      for (const controller of live.values()) controller.abort();
    };
  }, []);
  // The wider drop zone: files dropped anywhere on the conversation column come here.
  const addRef = useRef(addFiles);
  addRef.current = addFiles;
  useEffect(() => {
    const zone = dropZone?.current;
    if (!zone || !attachments) return;
    // A nested drop zone (the thread sheet over the conversation column) takes its own drops.
    const nested = (event: DragEvent) => {
      const owner = (event.target as Element | null)?.closest?.("[data-drop-zone]");
      return owner !== null && owner !== undefined && owner !== zone;
    };
    const over = (event: DragEvent) => {
      if (!event.dataTransfer?.types.includes("Files")) return;
      // Over the nested zone: that composer shows the hint, this one stops.
      if (nested(event)) return setDropping(false);
      event.preventDefault();
      setDropping(true);
    };
    const leave = (event: DragEvent) => {
      if (!zone.contains(event.relatedTarget as Node | null)) setDropping(false);
    };
    const drop = (event: DragEvent) => {
      if (nested(event)) return setDropping(false);
      if (!event.dataTransfer?.files.length) return;
      event.preventDefault();
      setDropping(false);
      addRef.current(event.dataTransfer.files);
    };
    zone.addEventListener("dragover", over);
    zone.addEventListener("dragleave", leave);
    zone.addEventListener("drop", drop);
    return () => {
      zone.removeEventListener("dragover", over);
      zone.removeEventListener("dragleave", leave);
      zone.removeEventListener("drop", drop);
    };
  }, [dropZone, attachments]);
  const refreshFormats = () => {
    const formats = editor.current?.formats();
    if (formats) setActive(formatKey(formats));
  };
  /** Sends now, or with `at` queues it for then (Send Later). */
  const submit = (markdown: string, at?: number) => {
    if (cantSend || uploading || (!markdown.trim() && ready.length === 0)) return;
    // A picked time never sends now, even when Send Later went away meanwhile.
    if (at !== undefined && !sendLater) return;
    const sending = ready;
    const files = sending.length ? sending : undefined;
    const taken = at !== undefined && sendLater ? sendLater.onSchedule(markdown, files, at) : onSend(markdown, files);
    void taken.then((sent) => {
      if (!sent) return;
      writeText((current) => (current === markdown ? "" : current));
      if (sending.length) {
        setFiles((current) => current.filter((item) => !item.part || !sending.includes(item.part)));
        // Sent files are gone for good: no undo brings them back.
        fileUndo.clear();
      }
    });
  };
  const format = (kind: MarkdownFormat, anchor: Element) => {
    // A new link asks for its address first; an existing one comes off at once.
    if (kind === "link" && !active.split(" ").includes("link")) {
      setHref("");
      setPop({ kind: "link", anchor });
      return;
    }
    editor.current?.format(kind);
    refreshFormats();
  };
  const insert = (text: string) => {
    setPop(undefined);
    editor.current?.focus();
    editor.current?.insertTyped(text);
  };
  /** A popover closed without a pick (Escape, a press outside): typing goes on in the field. */
  const closePop = () => {
    setPop(undefined);
    editor.current?.focus();
  };
  const openEmoji = (anchor: Element) => {
    setPop({ kind: "emoji", anchor });
    loadEmoji().then(setEmoji, () => setPop(undefined));
  };
  // Quote in Reply (quoteSelection.ts): the quote goes ahead of what is typed, and typing goes on after
  // it. A composer that cannot send (offline, a thread I cannot post in) takes none.
  const disabledRef = useRef(disabled);
  disabledRef.current = disabled;
  useEffect(() => {
    const node = root.current;
    if (!node) return;
    const take = (event: Event) => {
      const text = (event as CustomEvent<string>).detail;
      if (!text || disabledRef.current) return;
      writeTextRef.current((current) => quoteMarkdown(text) + current);
      editor.current?.focus();
    };
    node.addEventListener(QUOTE_EVENT, take);
    return () => node.removeEventListener(QUOTE_EVENT, take);
  }, []);
  // The field's right-click menu. Cut and Copy need a selection in the field, read as it opens.
  const edit = useContext(ComposerEdit);
  const [selected, setSelected] = useState(false);
  const noteSelection = () => {
    const selection = window.getSelection();
    const element = editor.current?.element();
    setSelected(Boolean(selection && !selection.isCollapsed && element?.contains(selection.anchorNode)));
  };
  const runEdit = (command: ComposerEditCommand) => {
    editor.current?.focus();
    edit?.(command);
  };
  const canAttach = Boolean(attachments) && !editing;
  const fieldMenu: ContextMenuItem[] = [
    {
      id: "cut",
      label: t("composer.menu.cut"),
      disabled: !edit || !selected || disabled,
      onSelect: () => runEdit("cut"),
    },
    { id: "copy", label: t("composer.menu.copy"), disabled: !edit || !selected, onSelect: () => runEdit("copy") },
    { id: "paste", label: t("composer.menu.paste"), disabled: !edit || disabled, onSelect: () => runEdit("paste") },
    {
      id: "pasteAsPlainText",
      label: t("composer.menu.pasteAsPlainText"),
      disabled: !edit || disabled,
      onSelect: () => runEdit("pasteAsPlainText"),
    },
    ...(canAttach
      ? [
          {
            id: "attach",
            label: t("composer.menu.attachFiles"),
            separatorBefore: true,
            disabled: cantSend,
            onSelect: () => picker.current?.click(),
          },
        ]
      : []),
    ...(people.length > 0
      ? [
          {
            id: "mention",
            label: t("composer.menu.insertMention"),
            separatorBefore: !canAttach,
            disabled,
            onSelect: () => setPop({ kind: "mention", anchor: glyph('[data-bar="mention"]') }),
          },
        ]
      : []),
  ];
  return (
    <div
      ref={root}
      className={`hc-composer${disabled ? " disabled" : ""}${editing ? " hc-edit" : ""}${dropping ? " dropping" : ""}${className ? ` ${className}` : ""}`}
      onDragOver={(event) => {
        if (!attachments || dropZone || !event.dataTransfer.types.includes("Files")) return;
        event.preventDefault();
        setDropping(true);
      }}
      onDragLeave={(event) => {
        if (!dropZone && !event.currentTarget.contains(event.relatedTarget as Node | null)) setDropping(false);
      }}
      onDrop={(event) => {
        if (!attachments || dropZone || !event.dataTransfer.files.length) return;
        event.preventDefault();
        setDropping(false);
        addFiles(event.dataTransfer.files);
      }}
      onPasteCapture={(event) => {
        // Pasted files (a screenshot, files copied in a file manager) attach; text still pastes as text.
        if (!attachments) return;
        // A composer's copy pasted where the engine gives only its files (Chromium hides the text
        // beside file URLs): its text comes back from the copy kept here, then its files attach.
        // With text or HTML the field reads the text itself (pasteText.ts).
        const data = event.clipboardData;
        const filesOnly = data.files.length > 0 && !data.getData("text/plain") && !data.getData("text/html");
        const plan = filesOnly ? pastePlan(data, () => false) : undefined;
        if (plan) {
          event.preventDefault();
          editor.current?.insertText(plan.flatMap((part) => ("text" in part ? [part.text] : [])).join(""));
          addFiles(plan.flatMap((part) => ("file" in part ? [part.file] : [])));
          return;
        }
        if (event.clipboardData.files.length === 0) {
          // Images copied as HTML or `![…](data:…)` text (a composer's copy of a draft with images, a
          // page's Copy Image) attach too; the field pastes the text without them (issue 74005).
          const images = pastedImageFiles(event.clipboardData).files;
          if (images.length) addFiles(images);
          return;
        }
        // A file copied in a file manager also carries its name (or path) as text: drop that text.
        if (pasteIsOnlyFileNames(event.clipboardData)) event.preventDefault();
        addFiles(event.clipboardData.files);
      }}
    >
      {dropping && <div className="hc-drop-hint">{t("attach.drop")}</div>}
      <AttachmentTray items={files} strings={strings} onRemove={removeFile} onRetry={retryFile} />
      {showFormats && (
        <Toolbar label={t("format.toolbar")} className="hc-format">
          {FORMAT_GROUPS.map((group, index) => (
            <span key={index} className="hc-format-group">
              {index > 0 && <ToolbarSeparator />}
              {group.map((item) => (
                <ToolbarButton
                  key={item.format}
                  label={t(item.key)}
                  className="hc-tool"
                  pressed={active.split(" ").includes(item.format)}
                  disabled={disabled}
                  keepsFocus
                  onPress={() => format(item.format, glyph(`[data-format="${item.format}"]`))}
                >
                  <span data-format={item.format} className="hc-tool-glyph">
                    <HomeIcon name={item.icon} />
                  </span>
                </ToolbarButton>
              ))}
            </span>
          ))}
        </Toolbar>
      )}
      <ContextMenu className="hc-composer-field-menu" items={fieldMenu} selection="menu" onOpen={noteSelection}>
        <PromptEditor
          ref={(handle) => {
            editor.current = handle;
            // Once, on mount: the handle exists before the editor, which applies the focus when ready.
            if (handle && focusOnOpen && !focusedOnce.current) {
              focusedOnce.current = true;
              handle.focus();
            }
          }}
          value={value}
          onChange={(markdown) => {
            setValue(markdown);
            refreshFormats();
            fileUndo.textChanged();
          }}
          onCaret={refreshFormats}
          onKeyDown={(event) => {
            if (fileUndo.keyDown(event)) return;
            if (event.key === "Escape" && onCancel) {
              event.preventDefault();
              onCancel();
            } else if (event.key === "ArrowUp" && onEditLast && !event.shiftKey && editor.current?.value() === "") {
              event.preventDefault();
              onEditLast();
            }
          }}
          onSubmit={(markdown, { cmd }) => (cmd ? undefined : submit(markdown))}
          placeholder={placeholder}
          attributes={{ "aria-label": label }}
          features={{ multiline: true }}
          className="hc-composer-field"
        />
      </ContextMenu>
      <Toolbar label={t("composer.actions")} className="hc-composer-bar">
        <ToolbarButton
          label={t(showFormats ? "format.hide" : "format.show")}
          className="hc-tool hc-tool-format"
          pressed={showFormats}
          keepsFocus
          onPress={() => setShowFormats((shown) => !shown)}
        >
          <HomeIcon name="format" />
        </ToolbarButton>
        <ToolbarButton
          label={t("emoji.title")}
          tooltip={false}
          className="hc-tool"
          disabled={disabled}
          keepsFocus
          onPress={() => openEmoji(glyph('[data-bar="emoji"]'))}
        >
          <span data-bar="emoji" className="hc-tool-glyph">
            <HomeIcon name="emoji" />
          </span>
        </ToolbarButton>
        {attachments && !editing && (
          <ToolbarButton
            label={t("attach.add")}
            tooltip={false}
            className="hc-tool"
            disabled={cantSend}
            onPress={() => picker.current?.click()}
          >
            <HomeIcon name="attach" />
          </ToolbarButton>
        )}
        {attachments && (
          // oxlint-disable-next-line jsx-a11y/control-has-associated-label -- a hidden picker; the labeled attach button opens it
          <input
            ref={picker}
            type="file"
            multiple
            hidden
            aria-label={t("attach.add")}
            onChange={(event) => {
              if (event.target.files) addFiles(event.target.files);
              event.target.value = "";
            }}
          />
        )}
        {people.length > 0 && (
          <ToolbarButton
            label={t("mention.title")}
            tooltip={false}
            className="hc-tool"
            disabled={disabled}
            keepsFocus
            onPress={() => setPop({ kind: "mention", anchor: glyph('[data-bar="mention"]') })}
          >
            <span data-bar="mention" className="hc-tool-glyph">
              <HomeIcon name="mention" />
            </span>
          </ToolbarButton>
        )}
        <span className="hc-composer-spacer" />
        {!empty && !editing && <span className="hc-composer-hint">{t("composer.newlineHint")}</span>}
        {editing ? (
          <>
            <button type="button" className="hc-text-button" onClick={onCancel}>
              {t("edit.cancel")}
            </button>
            <button
              type="button"
              className="hc-text-button primary"
              disabled={empty}
              onClick={() => submit(editor.current?.value() ?? value)}
            >
              {t("edit.save")}
            </button>
          </>
        ) : (
          <>
            {sendLater?.style === "clock" && (
              <ToolbarButton
                label={t("sendLater.open")}
                className="hc-tool"
                disabled={empty || cantSend || uploading}
                keepsFocus
                onPress={() => setPop({ kind: "later", anchor: glyph('[data-bar="later"]') })}
              >
                <span data-bar="later" className="hc-tool-glyph">
                  <HomeIcon name="clock" />
                </span>
              </ToolbarButton>
            )}
            <ToolbarButton
              label={t("composer.send")}
              tooltip={false}
              className={`hc-send${empty || cantSend || uploading ? "" : " ready"}${sendLater?.style === "split" ? " hc-send-split" : ""}`}
              disabled={empty || cantSend || uploading}
              onPress={() => submit(editor.current?.value() ?? value)}
            >
              <HomeIcon name="send" />
            </ToolbarButton>
            {sendLater?.style === "split" && (
              <ToolbarButton
                label={t("sendLater.open")}
                className={`hc-send hc-send-later${empty || cantSend || uploading ? "" : " ready"}`}
                disabled={empty || cantSend || uploading}
                keepsFocus
                onPress={() => setPop({ kind: "later", anchor: glyph('[data-bar="later"]') })}
              >
                <span data-bar="later" className="hc-tool-glyph">
                  <HomeIcon name="chevronDown" />
                </span>
              </ToolbarButton>
            )}
          </>
        )}
      </Toolbar>
      {pop?.kind === "later" && (
        <SendLaterPicker
          anchor={pop.anchor}
          strings={strings}
          onClose={closePop}
          onPick={(at) => {
            setPop(undefined);
            submit(editor.current?.value() ?? value, at);
          }}
        />
      )}
      {pop?.kind === "emoji" && (
        <EmojiPicker anchor={pop.anchor} emoji={emoji} strings={strings} onPick={insert} onClose={closePop} />
      )}
      {pop?.kind === "mention" && (
        <Popover
          open
          onOpenChange={(open) => !open && closePop()}
          anchor={pop.anchor}
          side="top"
          label={t("mention.title")}
          className="hc-pick"
          finalFocus={false}
        >
          <ul className="hc-pick-list">
            {people.map((person) => (
              <li key={person.id}>
                <button type="button" className="hc-pick-row" onClick={() => insert(`@${person.name} `)}>
                  <Avatar participant={person} size={20} />
                  <span className="hc-pick-name">{person.name}</span>
                  {person.chief && <span className="hc-tag">{t("chief.badge")}</span>}
                </button>
              </li>
            ))}
          </ul>
        </Popover>
      )}
      {pop?.kind === "link" && (
        <Popover
          open
          onOpenChange={(open) => !open && closePop()}
          anchor={pop.anchor}
          side="top"
          label={t("format.link")}
          className="hc-link"
          finalFocus={false}
        >
          <form
            onSubmit={(event) => {
              event.preventDefault();
              setPop(undefined);
              editor.current?.format("link", href);
              refreshFormats();
            }}
          >
            <input
              className="hc-link-field"
              type="url"
              value={href}
              placeholder={t("link.placeholder")}
              aria-label={t("link.address")}
              onChange={(event) => setHref(event.target.value)}
            />
            <button type="submit" className="hc-text-button primary" disabled={!href.trim()}>
              {t("link.add")}
            </button>
          </form>
        </Popover>
      )}
    </div>
  );
}

function uploadCode(error: unknown): string {
  return typeof error === "object" && error && "code" in error ? String((error as { code: unknown }).code) : "";
}

function uploadError(error: unknown, t: (key: string) => string): string {
  if (uploadCode(error) === "cmux.page.unavailable") return t("attach.unavailable");
  return t("attach.failed");
}

/** Whether trying again can work: a page that cannot send files here never will. */
function retryableUpload(error: unknown): boolean {
  return uploadCode(error) !== "cmux.page.unavailable";
}
