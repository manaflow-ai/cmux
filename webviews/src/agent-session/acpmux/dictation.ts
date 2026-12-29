import { escapeSurfaceOpen } from "./paneSurface";
import type React from "react";
import { runResumedSubmit } from "./composer/resumedSend";
import { useEffect, useMemo, useRef, useState, useLayoutEffect } from "react";
import {
  applyDictation,
  type DictationAnchor,
  type DictationRecording,
  type DictationState,
  type DictationUpdate,
} from "./dictationText";
import type { MarkdownFieldHandle } from "./MarkdownField";
import { composerSettingsSnapshot } from "./composerSettings";
import { handoffFailure } from "./dictationSources";
import { useT } from "./i18n";
import { NativeError } from "./nativeError";
import { focusRoute } from "../../ui/focusRoute";

/// Native dictation for the composer. Swift owns the microphone and speech engine
/// (CmuxNextAgentPane `AgentPaneDictation`); this splices its text at the prompt's cursor,
/// keeps what the user typed, and drives the mic button (DictationButton). While idle nothing
/// runs: no timer, no key listener, only the bridge hook and passive composition listeners.

type Call = (method: string, params?: Record<string, unknown>) => Promise<unknown>;

const listeners = new Set<(update: DictationUpdate) => void>();
let listenersSnapshot: ((update: DictationUpdate) => void)[] | null = null;
/// The host's `cmuxAcpmuxBridge.dictation(update)`. The waveform takes one sample per update,
/// however many composers listen.
export function deliverDictation(update: DictationUpdate): void {
  setLevel(update.level, isActive(update.state));
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!(update);
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener(update);
  }
}

const handoffListeners = new Set<(code: string) => void>();
let handoffListenersSnapshot: ((code: string) => void)[] | null = null;
/// The host's `dictationHandoff {code}`: the Toggle Dictation shortcut's hand-off to the picked app
/// did not happen; each composer shows why, as for the mic's click (dictationSources.ts).
export function deliverHandoffFailure(value: unknown): void {
  const code = (value as { code?: unknown } | null | undefined)?.code;
  if (typeof code !== "string") return;
  const size = handoffListeners.size;
  if (size === 0) return;
  if (size === 1) {
    handoffListeners.values().next().value!(code);
    return;
  }
  let snapshot = handoffListenersSnapshot;
  if (snapshot === null) {
    snapshot = [...handoffListeners];
    handoffListenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (handoffListeners.has(listener)) listener(code);
  }
}

let autoSend = false;
/// `layout.json` `{"dictation": {"autoSend": true}}` sends the prompt when a session ends with
/// words. Off by default: dictated text waits for the user. The host gates it, not this page:
/// every session/prompt needs a real key or click in the pane within 30 s (AgentPaneUserGestures),
/// which page script cannot make. A session the user stops in the pane (the mic, or its shortcut
/// while the pane has focus) sends. One that ends by itself (sleep, the engine, a push-to-talk hold
/// past 30 s) or from the palette, a menu or the CLI is refused, and its prompt stays in the
/// composer with "Not sent. Send it again." (cx-w2p8r).
export function configureDictation(layout: Record<string, unknown> | undefined): void {
  const dictation = layout?.dictation as { autoSend?: unknown } | undefined;
  autoSend = dictation?.autoSend === true;
}

/// The last few input levels, oldest first, read only by the waveform beside the mic
/// (DictationWave): it moves about 12 times a second without re-rendering the pane.
const WAVE_BARS = 11;
const silence: readonly number[] = Array(WAVE_BARS).fill(0);
const level = {
  samples: silence,
  listeners: new Set<() => void>(),
  snapshot: null as (() => void)[] | null,
};
/// Adds the latest level while a session runs; anything else clears the waveform.
function setLevel(value: number, active: boolean): void {
  if (!active && level.samples === silence) return;
  if (active) {
    const prev = level.samples;
    const next: number[] = [];
    next.length = WAVE_BARS;
    for (let i = 1; i < WAVE_BARS; i += 1) next[i - 1] = prev[i]!;
    next[WAVE_BARS - 1] = value;
    level.samples = next;
  } else {
    level.samples = silence;
  }
  const size = level.listeners.size;
  if (size === 0) return;
  if (size === 1) {
    level.listeners.values().next().value!();
    return;
  }
  let snapshot = level.snapshot;
  if (snapshot === null) {
    snapshot = [...level.listeners];
    level.snapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (level.listeners.has(listener)) listener();
  }
}
export const subscribeLevel = (listener: () => void) => {
  level.listeners.add(listener);
  level.snapshot = null;
  return () => {
    if (level.listeners.delete(listener)) level.snapshot = null;
  };
};
export const readLevel = () => level.samples;

/// A session is starting or listening, with no words to show yet: the prompt it writes into says
/// "Listening…" (italic, as Claude's does) while empty. Composers read it from their pane's
/// dictation (App.tsx passes `dictating`), not from page-wide state.
export const isWaitingForWords = (state: DictationState) => state === "starting" || state === "listening";

export const isActive = (state: DictationState) =>
  state === "starting" || state === "listening" || state === "finalizing";

export type Dictation = {
  state: DictationState;
  /// The denied or failed state the composer shows until dismissed or the next start.
  notice: DictationUpdate | null;
  toggle(): void;
  /// Ends the session and keeps its words; `then` runs once they have landed in the prompt (the
  /// composer's Send, which ends dictation and sends), never after Esc cancels it.
  finish(then?: () => void): void;
  cancel(): void;
  openSettings(): void;
  dismiss(): void;
};

/// What dictation drives a prompt with: the composer's Markdown field, or a plain field (the New
/// Tab page's) that sends with `submit` (it is in no form).
export type DictationField = Pick<MarkdownFieldHandle, "focus" | "text" | "writeText" | "focused" | "element"> & {
  submit?(): void;
};

/// Voice input for a harness that takes it. While `accepts` (the chat's ACP
/// `promptCapabilities.audio`), the host keeps each session's audio (`dictation.audio`), and the
/// session's last update hands it to `attach` before its words land, so the recording goes with
/// the prompt the transcript is in, or tells `omitted` why it was left out. Otherwise the session
/// is dictation alone.
export type DictationAudio = {
  accepts: boolean;
  chat?(): string | undefined;
  elsewhere?(): void;
  attach(audio: DictationRecording): void;
  omitted(reason: NonNullable<DictationUpdate["audioOmitted"]>): void;
};

/// Dictation into the composer's prompt, which `prompt` holds once the composer mounts.
export function useDictation(
  prompt: React.RefObject<DictationField | null>,
  call: Call,
  audio?: DictationAudio,
): Dictation {
  const t = useT();
  const [state, setState] = useState<DictationState>("idle");
  const [notice, setNotice] = useState<DictationUpdate | null>(null);
  const anchor = useRef<DictationAnchor | null>(null);
  /// Updates that arrived while an input method was composing; applied in order when it ends, so
  /// a splice never breaks the user's composition. Level-only repeats replace the last one.
  const pending = useRef<DictationUpdate[]>([]);
  /// A toggle went to the host and no update came back yet.
  const requested = useRef(false);
  /// What `finish(then)` waits to run: the send, once the session's last words are in the prompt.
  const afterFinish = useRef<(() => void) | null>(null);
  const attachAudio = useRef(audio?.attach);
  const omitAudio = useRef(audio?.omitted);
  const shownChat = useRef(audio?.chat);
  const audioElsewhere = useRef(audio?.elsewhere);
  const acceptsAudio = audio?.accepts === true;
  /// A session that ends after the chat moved to a harness without audio keeps its words only.
  const acceptsAudioNow = useRef(acceptsAudio);
  useLayoutEffect(() => {
    attachAudio.current = audio?.attach;
    omitAudio.current = audio?.omitted;
    shownChat.current = audio?.chat;
    audioElsewhere.current = audio?.elsewhere;
    acceptsAudioNow.current = acceptsAudio;
  });

  // The host decides for every start (the mic, its shortcut, the palette), so it hears each change.
  useEffect(() => {
    void call("dictation.audio", { enabled: acceptsAudio }).catch(() => {});
  }, [acceptsAudio, call]);

  useEffect(() => {
    let composing = false;
    /// The last update spliced; a repeat (a level-only tick) leaves the prompt and caret alone.
    let applied: DictationUpdate | null = null;
    /// The field element the session writes into.
    let owner: Element | null = null;
    const apply = (update: DictationUpdate) => {
      const field = prompt.current;
      if (!field) return;
      // The session's field went away (New Tab became the chat): its words and offsets belong to
      // that field, so the session ends rather than splicing into, or sending, another one.
      if (anchor.current && owner && owner !== field.element()) {
        anchor.current = null;
        applied = null;
        owner = null;
        if (isActive(update.state)) void call("dictation.cancel").catch(() => {});
        return;
      }
      if (applied && applied.state === update.state && applied.text === update.text && !update.cancelled) return;
      applied = isActive(update.state) ? update : null;
      // The final recording and transcript belong to the chat where recording began.
      // Never splice or auto-send either into a chat the pane navigated to while closing.
      if (update.session !== undefined && shownChat.current && update.session !== (shownChat.current() ?? "")) {
        anchor.current = null;
        owner = null;
        if (update.state === "idle" && !update.cancelled) audioElsewhere.current?.();
        return;
      }
      // The recording joins the composer before the words do, so an auto-send takes both.
      if (update.state === "idle" && !update.cancelled && acceptsAudioNow.current) {
        if (update.audio) attachAudio.current?.(update.audio);
        else if (update.audioOmitted) omitAudio.current?.(update.audioOmitted);
      }
      // A session the shortcut started writes where the user will type, as undoable edits.
      if (update.state === "starting" && document.hasFocus() && !field.focused())
        focusRoute(field, "system", "dictation started");
      const splice = applyDictation(field.text(), anchor.current, update);
      if (!splice) return;
      anchor.current = splice.anchor;
      owner = splice.anchor ? field.element() : null;
      field.writeText(splice.value, splice.selectionStart, splice.selectionEnd);
      // Submit on the next task, once the composer's state holds the dictated text. A Send that
      // ended the session sends it itself (settle, below).
      if (update.state === "idle" && !update.cancelled && autoSend && splice.placed && !afterFinish.current)
        // A resumed submit: its Computer Use hold only says why, never opens setup (composer/resumedSend.ts).
        setTimeout(
          () =>
            runResumedSubmit(() => (field.submit ? field.submit() : field.element()?.closest("form")?.requestSubmit())),
          0,
        );
    };
    /// Once a session is over, the Send that ended it goes, on the next task (the composer's state
    /// holds the words by then); a cancelled session sends nothing.
    const settle = (update: DictationUpdate) => {
      const then = afterFinish.current;
      if (!then || isActive(update.state)) return;
      afterFinish.current = null;
      // Words that belong to the chat recording began in never send from another one (apply).
      const elsewhere =
        update.session !== undefined && shownChat.current && update.session !== (shownChat.current() ?? "");
      if (!update.cancelled && !elsewhere) setTimeout(then, 0);
    };
    const receive = (update: DictationUpdate) => {
      requested.current = false;
      setState(update.state);
      if (update.state === "failed" || update.state === "denied") setNotice(update);
      else if (update.state === "starting") setNotice(null);
      if (!composing) {
        apply(update);
        settle(update);
      } else {
        const queue = pending.current;
        const last = queue.at(-1);
        if (last && isActive(last.state) && last.state === update.state && !update.cancelled)
          queue[queue.length - 1] = update;
        else queue.push(update);
      }
    };
    // The composer mounts and unmounts with the pane's state, so composition is heard where it
    // passes on its way to the prompt: in the capture phase, from the prompt's field only.
    const inPrompt = (event: Event) => {
      const element = prompt.current?.element();
      return !!element && event.target instanceof Node && element.contains(event.target);
    };
    const compositionStart = (event: Event) => {
      if (inPrompt(event)) composing = true;
    };
    const compositionEnd = (event: Event) => {
      if (!inPrompt(event)) return;
      composing = false;
      const queue = pending.current;
      pending.current = [];
      for (const update of queue) {
        apply(update);
        settle(update);
      }
    };
    document.addEventListener("compositionstart", compositionStart, true);
    document.addEventListener("compositionend", compositionEnd, true);
    listeners.add(receive);
    listenersSnapshot = null;
    return () => {
      if (listeners.delete(receive)) listenersSnapshot = null;
      document.removeEventListener("compositionstart", compositionStart, true);
      document.removeEventListener("compositionend", compositionEnd, true);
    };
  }, [prompt, call]);

  // A hand-off the shortcut asked for and the host could not make.
  useEffect(() => {
    const listener = (code: string) =>
      setNotice({
        state: "failed",
        text: "",
        level: 0,
        cancelled: false,
        message: handoffFailure(code, composerSettingsSnapshot().dictationSource, t),
      });
    handoffListeners.add(listener);
    handoffListenersSnapshot = null;
    return () => {
      if (handoffListeners.delete(listener)) handoffListenersSnapshot = null;
    };
  }, [t]);

  // Esc cancels, only while a session runs; idle composers keep every key.
  const active = isActive(state);
  useEffect(() => {
    if (!active) return;
    const onKey = (event: KeyboardEvent) => {
      // Esc that closes an input method's candidates is the input method's.
      if (
        event.key !== "Escape" ||
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.shiftKey ||
        escapeSurfaceOpen(document)
      )
        return;
      event.preventDefault();
      event.stopPropagation();
      void call("dictation.cancel").catch(() => {});
    };
    document.addEventListener("keydown", onKey, true);
    return () => document.removeEventListener("keydown", onKey, true);
  }, [active, call]);

  // A closed composer must not leave the microphone on.
  const latest = useRef(state);
  useLayoutEffect(() => {
    latest.current = state;
  }, [state]);
  useEffect(
    () => () => {
      if (isActive(latest.current) || requested.current) void call("dictation.cancel").catch(() => {});
    },
    [call],
  );

  // The same object while its state and notice are: the composer, memoized, is not drawn again for it.
  return useMemo<Dictation>(
    () => ({
      state,
      notice,
      toggle() {
        if (!active) focusRoute(prompt.current, "system", "dictation ended");
        // A dictation app the person picked gets the press (dictationSources.ts); a session of cmux's
        // own that still runs is stopped by it as before.
        const source = composerSettingsSnapshot().dictationSource;
        if (source !== "cmux" && !active) {
          setNotice(null);
          void call("dictation.handoff").catch((error: unknown) => {
            const code = error instanceof NativeError ? error.code : undefined;
            setNotice({
              state: "failed",
              text: "",
              level: 0,
              cancelled: false,
              message: handoffFailure(code, source, t),
            });
          });
          return;
        }
        requested.current = true;
        void call("dictation.toggle").catch((error: unknown) => {
          requested.current = false;
          // The host's refusal reads as "Dictation is not available." (its words go to the log);
          // a page with no host to ask says the same, never "Request failed".
          if (!(error instanceof NativeError && error.code === "native.not_connected"))
            console.warn("agent pane: dictation did not start", error);
          setNotice({ state: "failed", text: "", level: 0, cancelled: false, message: t("dictation.unavailable") });
        });
      },
      finish(then) {
        // The keyboard stays in (or returns to) the prompt, where the words are.
        focusRoute(prompt.current, "system", "dictation");
        if (then) afterFinish.current = then;
        // Already finalizing: the last words are on their way, and `then` waits for them.
        if (state !== "finalizing") void call("dictation.stop").catch(() => {});
      },
      cancel() {
        void call("dictation.cancel").catch(() => {});
      },
      openSettings() {
        if (notice?.permission) void call("dictation.openSettings", { permission: notice.permission }).catch(() => {});
      },
      dismiss() {
        setNotice(null);
      },
    }),
    [state, notice, active, prompt, call, t],
  );
}
