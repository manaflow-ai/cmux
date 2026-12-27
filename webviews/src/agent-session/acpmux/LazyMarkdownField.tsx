// Lazy shell for MarkdownField (Milkdown + ProseMirror + Micromark + Unified). Keeps the ~560 KiB
// rich markdown editor engine out of pane.js's synchronous cold-open entry script while preserving
// exact layout geometry (zero CLS) and forwarding early focus/reset handle calls until the chunk lands.
import React, {
  useCallback,
  useContext,
  useEffect,
  useImperativeHandle,
  useInsertionEffect,
  useRef,
  useState,
} from "react";
import { KeyHint } from "../../ui/KeyHint";
import { MINIMAL_SCROLLER_ATTRIBUTE, SHOWN_SCROLLER_ATTRIBUTE } from "../../scrollers";
import { experimentArm } from "../../experiments/experiment";
import { draftFoot } from "./draftFoot.experiment";
import { FADE_BAND_PX } from "./markdownFieldModel";
import { ChatViewParked } from "./pickerOpeners";
import { loadMarkdownField, loadedMarkdownField } from "./lazyAgentPaneChunks";
import type { MarkdownFieldHandle, MarkdownFieldProps } from "./MarkdownField";

const EMPTY_FORMATS = new Set<never>();

export const LazyMarkdownField = React.forwardRef<MarkdownFieldHandle, MarkdownFieldProps>(
  function LazyMarkdownField(props, ref) {
    const parked = useContext(ChatViewParked);
    const [mod, setMod] = useState(loadedMarkdownField);
    const realRef = useRef<MarkdownFieldHandle | null>(null);
    const standInWrapper = useRef<HTMLDivElement | null>(null);
    const pendingFocus = useRef(false);
    const latestValue = useRef(props.value);
    useInsertionEffect(() => {
      latestValue.current = props.value;
    });

    useEffect(() => {
      if (mod || parked) return;
      let live = true;
      void loadMarkdownField().then(
        (loaded) => {
          if (live) setMod(() => loaded);
        },
        () => undefined,
      );
      return () => {
        live = false;
      };
    }, [mod, parked]);

    const attachReal = useCallback((instance: MarkdownFieldHandle | null) => {
      realRef.current = instance;
      if (instance && pendingFocus.current) {
        pendingFocus.current = false;
        // Only replay an early focus() if nothing else intentionally took focus while the chunk loaded.
        const el = instance.element();
        const doc = el?.ownerDocument;
        const active = doc?.activeElement;
        if (
          !active ||
          active === doc?.body ||
          active === doc?.documentElement ||
          standInWrapper.current?.contains(active)
        ) {
          // focus-route: forwards to MarkdownFieldHandle.focus(), which routes focus via focusRoute().
          instance.focus();
        }
      }
    }, []);

    useImperativeHandle(
      ref,
      () => ({
        focus: () => {
          // focus-route: forwards to MarkdownFieldHandle.focus(), which routes focus via focusRoute().
          if (realRef.current) realRef.current.focus();
          else pendingFocus.current = true;
        },
        setCaret: (offset) => realRef.current?.setCaret(offset),
        setSelection: (start, end, direction) => realRef.current?.setSelection(start, end, direction),
        value: () => realRef.current?.value() ?? latestValue.current,
        caret: () => realRef.current?.caret() ?? 0,
        type: (markdown) => realRef.current?.type(markdown) ?? false,
        quoteReply: (markdown) => realRef.current?.quoteReply(markdown) ?? false,
        text: () =>
          realRef.current?.text() ?? {
            value: latestValue.current,
            selectionStart: latestValue.current.length,
            selectionEnd: latestValue.current.length,
            selectionDirection: "none",
          },
        atStart: () => realRef.current?.atStart() ?? true,
        caretOnEdgeLine: (direction) => realRef.current?.caretOnEdgeLine(direction) ?? true,
        writeText: (value, start, end, direction) => realRef.current?.writeText(value, start, end, direction),
        focused: () => realRef.current?.focused() ?? false,
        element: () => realRef.current?.element() ?? standInWrapper.current,
        plainText: () => realRef.current?.plainText() ?? latestValue.current,
        insertTyped: (text) => realRef.current?.insertTyped(text),
        pasteText: (text) => realRef.current?.pasteText(text),
        plainPaste: () => realRef.current?.plainPaste(),
        reset: (markdown = "") => {
          latestValue.current = markdown;
          realRef.current?.reset(markdown);
        },
        agentText: (markdown) => realRef.current?.agentText(markdown) ?? markdown,
        format: (format, href) => realRef.current?.format(format, href),
        formats: () => realRef.current?.formats() ?? EMPTY_FORMATS,
        history: () => realRef.current?.history() ?? { undo: false, redo: false, depth: 0, redoDepth: 0 },
        undo: () => realRef.current?.undo(),
        redo: () => realRef.current?.redo(),
        closeHistory: () => realRef.current?.closeHistory(),
        selectAll: () => realRef.current?.selectAll(),
        insertText: (text) => realRef.current?.insertText(text),
        insertInline: (ids, replace, at) => realRef.current?.insertInline(ids, replace, at) ?? false,
        removeInline: (id, caret) => realRef.current?.removeInline(id, caret),
        orderInline: (ids) => realRef.current?.orderInline(ids),
        inlineIds: () => realRef.current?.inlineIds(),
        insertCommand: (name, insert) => realRef.current?.insertCommand(name, insert) ?? false,
        textBeforeCaret: () => realRef.current?.textBeforeCaret(),
        replaceBeforeCaret: (back, insert, space) => realRef.current?.replaceBeforeCaret(back, insert, space) ?? false,
        typeThenReplace: (typed, back, insert) => realRef.current?.typeThenReplace(typed, back, insert) ?? false,
        mentionWord: () => realRef.current?.mentionWord(),
        insertMention: (text) => realRef.current?.insertMention(text) ?? false,
        tableCapabilities: (at) => realRef.current?.tableCapabilities(at) ?? null,
        runTableAction: (action) => realRef.current?.runTableAction(action) ?? false,
      }),
      [],
    );

    if (mod) {
      const Loaded = mod.MarkdownField;
      return <Loaded ref={attachReal} {...props} />;
    }

    const footArm = experimentArm(draftFoot);
    const empty = !props.value;
    return (
      <div
        ref={standInWrapper}
        className={`acpmux-md-field ${props.className ?? ""}`}
        data-empty={empty ? "" : undefined}
        {...{ [SHOWN_SCROLLER_ATTRIBUTE]: "", [MINIMAL_SCROLLER_ATTRIBUTE]: "" }}
        data-draft-foot={footArm}
        style={{ "--acpmux-md-fade-band": `${FADE_BAND_PX}px` } as React.CSSProperties}
      >
        <span
          className={props.placeholderKey ? "acpmux-md-placeholder has-key" : "acpmux-md-placeholder"}
          aria-hidden="true"
        >
          {props.placeholderKey ? (
            <span className="acpmux-md-placeholder-text">{props.placeholder}</span>
          ) : (
            props.placeholder
          )}
          {props.placeholderKey && <KeyHint keys={props.placeholderKey} />}
        </span>
        <div className="acpmux-md-standin" aria-hidden="true">
          {props.value}
        </div>
        <div className="acpmux-md-root" />
      </div>
    );
  },
);
