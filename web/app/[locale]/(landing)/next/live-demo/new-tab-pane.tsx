"use client";

import { useEffect, useRef, useState } from "react";
import { ClaudeMark, GeminiMark, OpenAIMark, OpenCodeMark, TerminalGlyph } from "./brand-marks";
import { PackIcon, TOOLBAR_GLYPH } from "./browser-toolbar-icons";
import { ArrowUp, ChevronDown, Globe, Laptop, Mic, Plus, SquarePlus } from "./icons";
import {
  type ModelOption,
  type PermissionMode,
  type ProviderId,
  type ReasoningLevel,
} from "./interactive-data";
import { ModelPickerPopover } from "./model-picker-popover";
import { PermissionMenuButton } from "./permission-popover";
import { mayTakeTypingFocus, showsComposerCaret } from "./typing-focus";

type Props = {
  embedded?: boolean;
  compact?: boolean;
  project: string;
  machine: string;
  selectedModel: ModelOption;
  reasoning: ReasoningLevel;
  fastMode: boolean;
  permissionMode: PermissionMode;
  modelPickerOpen: boolean;
  /** The demo tour is playing; it types into the composer itself and keeps the visitor's focus. */
  tourPlaying?: boolean;
  tourInput?: string | null;
  tourOmnibarOpen?: boolean;
  tourOmnibarInput?: string | null;
  tourProvider?: ProviderId | null;
  onCycleProject: () => void;
  onCycleMachine: () => void;
  onSelectPermission: (mode: PermissionMode) => void;
  onToggleModelPicker: () => void;
  onCloseModelPicker: () => void;
  onSelectModel: (m: ModelOption) => void;
  onSelectReasoning: (r: ReasoningLevel) => void;
  onToggleFast: () => void;
  onSubmitPrompt: (text: string) => void;
  onQuickOpen?: (kind: "chat" | "browser" | "terminal") => void;
};

type OmniSuggestion = {
  id: string;
  kind: "history" | "globe";
  title: string;
  domain?: string;
  url: string;
  tourId?: string;
};

const RECENT_OMNI_SUGGESTIONS: OmniSuggestion[] = [
  { id: "gh-pulls", kind: "history", title: "manaflow-ai/cmux · Pull requests", domain: "github.com", url: "github.com/manaflow-ai/cmux/pulls" },
  { id: "gh-pr", kind: "history", title: "Atomic sliding-window quota checks · PR #418", domain: "github.com", url: "github.com/manaflow-ai/cmux/pull/418" },
  { id: "x-home", kind: "history", title: "Home / X", domain: "x.com", url: "x.com/home", tourId: "omni-row-x-home" },
  { id: "redis-docs", kind: "history", title: "Redis Transactions · MULTI / EXEC", domain: "redis.io", url: "github.com/manaflow-ai/cmux/pull/418" },
  { id: "stripe-api", kind: "history", title: "Stripe Webhooks API Reference", domain: "docs.stripe.com", url: "github.com/manaflow-ai/cmux/pulls" },
];

const X_OMNI_SUGGESTIONS: OmniSuggestion[] = [
  { id: "x-home", kind: "history", title: "Home / X", domain: "x.com", url: "x.com/home", tourId: "omni-row-x-home" },
  { id: "x-direct", kind: "globe", title: "x.com", url: "x.com/home" },
  { id: "x-explore", kind: "history", title: "Explore / X", domain: "x.com", url: "x.com/home" },
  { id: "x-notifs", kind: "history", title: "Notifications / X", domain: "x.com", url: "x.com/home" },
  { id: "x-dev", kind: "history", title: "Developer Platform / X", domain: "docs.x.com", url: "x.com/home" },
];

function buildOmniSuggestions(query: string): { rows: OmniSuggestion[]; suffix: string; isUrl: boolean } {
  const q = query.trim().toLowerCase();
  if (!q) return { rows: RECENT_OMNI_SUGGESTIONS, suffix: "", isUrl: false };
  if ("x.com".startsWith(q) || q.startsWith("x.com")) {
    const suffix = q === "x.com" ? "/home" : "x.com/home".slice(q.length);
    return { rows: X_OMNI_SUGGESTIONS, suffix, isUrl: true };
  }
  const filtered = RECENT_OMNI_SUGGESTIONS.filter(
    (item) => item.title.toLowerCase().includes(q) || item.url.toLowerCase().includes(q),
  );
  if (filtered.length > 0) return { rows: filtered, suffix: "", isUrl: q.includes(".") };
  return {
    rows: [{ id: "typed", kind: "globe", title: query.trim(), url: query.trim() }],
    suffix: "",
    isUrl: true,
  };
}

function ProviderInlineMark({ provider }: { provider: ModelOption["provider"] }) {
  if (provider === "openai") return <OpenAIMark size={13} />;
  if (provider === "gemini") return <GeminiMark size={13} idSuffix="nt" />;
  if (provider === "opencode") return <OpenCodeMark size={12} />;
  return <ClaudeMark size={13} />;
}

function AgentChatBubbleIcon() {
  return (
    <svg
      width="11.5"
      height="11.5"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.45"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M13.5 7.6c0 2.75-2.46 5-5.5 5a6.1 6.1 0 0 1-2.55-.55L2.5 13l.78-2.38A4.65 4.65 0 0 1 2.5 7.6c0-2.76 2.46-5 5.5-5s5.5 2.24 5.5 5Z" />
    </svg>
  );
}

function NewTabOmnibar({
  omniValue,
  omniOpen,
  onChange,
  onOpenChange,
  onNavigate,
}: {
  omniValue: string;
  omniOpen: boolean;
  onChange: (v: string) => void;
  onOpenChange: (open: boolean) => void;
  onNavigate: (url: string) => void;
}) {
  const anchorRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const { rows, suffix, isUrl } = buildOmniSuggestions(omniValue);

  useEffect(() => {
    if (!omniOpen) return;
    const onDocPointerDown = (e: PointerEvent) => {
      if (anchorRef.current && !anchorRef.current.contains(e.target as Node)) {
        onOpenChange(false);
        inputRef.current?.blur();
      }
    };
    const onWinKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        onOpenChange(false);
        inputRef.current?.blur();
      }
    };
    document.addEventListener("pointerdown", onDocPointerDown);
    window.addEventListener("keydown", onWinKeyDown);
    return () => {
      document.removeEventListener("pointerdown", onDocPointerDown);
      window.removeEventListener("keydown", onWinKeyDown);
    };
  }, [omniOpen, onOpenChange]);

  return (
    <div className="cm-nt-omnibar">
      <div className="cm-browser-nav">
        <button type="button" className="cm-bar-btn dim" aria-label="Back">
          <PackIcon name="back" size={TOOLBAR_GLYPH} />
        </button>
        <button type="button" className="cm-bar-btn dim" aria-label="Forward">
          <PackIcon name="forward" size={TOOLBAR_GLYPH} />
        </button>
        <button type="button" className="cm-bar-btn dim cm-reload" aria-label="Reload">
          <PackIcon name="reload" size={TOOLBAR_GLYPH} />
        </button>
      </div>

      <div ref={anchorRef} className="cm-nt-omni-anchor">
        <div
          className="cm-nt-omni-field"
          data-tour="nt-omnibar"
          onClick={() => {
            onOpenChange(true);
            inputRef.current?.focus({ preventScroll: true });
          }}
        >
          <PackIcon name="search" size={16} className="cm-nt-search-ic" />
          <input
            ref={inputRef}
            type="text"
            value={omniValue}
            onFocus={() => onOpenChange(true)}
            onChange={(e) => {
              onChange(e.target.value);
              onOpenChange(true);
            }}
            onKeyDown={(e) => {
              if (e.key === "Escape") {
                onOpenChange(false);
                inputRef.current?.blur();
              } else if (e.key === "Enter" && omniValue.trim()) {
                e.preventDefault();
                onNavigate(rows[0]?.url ?? omniValue.trim());
              }
            }}
            placeholder="Search or type a URL"
            className="cm-nt-omni-input"
            aria-label="Search or type a URL"
          />
        </div>

        {omniOpen && (
          <div className="cm-nt-omni-pop" role="listbox" aria-label="Omnibar suggestions">
            <div className="cm-nt-omni-pop-head">
              <PackIcon name={isUrl ? "globe" : "search"} size={16} className="cm-nt-omni-pop-ic" />
              <div className="cm-nt-omni-pop-val">
                {omniValue ? (
                  <>
                    <span className="cm-nt-omni-typed">{omniValue}</span>
                    {suffix && <span className="cm-nt-omni-suffix">{suffix}</span>}
                  </>
                ) : (
                  <>
                    <span className="nt-amber-caret cm-omni-caret" aria-hidden="true" />
                    <span className="cm-nt-omni-ph">Search or type a URL</span>
                  </>
                )}
              </div>
            </div>

            <div className="cm-nt-omni-list">
              {rows.map((row, idx) => (
                <button
                  key={row.id}
                  type="button"
                  role="option"
                  aria-selected={idx === 0 && Boolean(omniValue)}
                  data-tour={row.tourId}
                  className={`cm-nt-omni-row${idx === 0 && omniValue ? " on" : ""}`}
                  onMouseDown={(e) => e.preventDefault()}
                  onClick={() => onNavigate(row.url)}
                >
                  <PackIcon name={row.kind === "globe" ? "globe" : "history"} size={16} className="cm-nt-omni-row-ic" />
                  <span className="cm-nt-omni-row-txt">
                    <span className="cm-nt-omni-row-title">{row.title}</span>
                    {row.domain && (
                      <span className="cm-nt-omni-row-domain"> - {row.domain}</span>
                    )}
                  </span>
                </button>
              ))}
            </div>
          </div>
        )}
      </div>

      <div className="cm-browser-trail">
        <button type="button" className="cm-bar-btn" aria-label="Extensions">
          <PackIcon name="extensions" size={28} />
        </button>
        <button type="button" className="cm-bar-btn cm-profile-btn" aria-label="Browser profile">
          <span className="cm-profile-badge">D</span>
        </button>
        <button type="button" className="cm-bar-btn" aria-label="Browser menu">
          <PackIcon name="more" size={TOOLBAR_GLYPH} />
        </button>
      </div>
    </div>
  );
}

/**
 * The New Tab composer's focus: it takes the keyboard when the New Tab opens, as in cmux, so the
 * caret it shows is where typed keys go. `tourDriven` (the tour plays or types into it) keeps the
 * visitor's focus where it is; whether to take focus is decided once, when the New Tab opens,
 * because the tour opens New Tabs before it types anything.
 */
function useComposerFocus(tourPlaying: boolean | undefined, tourInput: string | null) {
  const tourDriven = tourPlaying === true || tourInput !== null;
  const ref = useRef<HTMLInputElement>(null);
  const [focused, setFocused] = useState(false);
  const focusOnOpenRef = useRef(!tourDriven);

  useEffect(() => {
    if (!focusOnOpenRef.current || !mayTakeTypingFocus(document.activeElement)) return;
    ref.current?.focus({ preventScroll: true });
  }, []);

  return {
    composerRef: ref,
    focusComposer: () => ref.current?.focus({ preventScroll: true }),
    onComposerFocus: () => setFocused(true),
    onComposerBlur: () => setFocused(false),
    showsComposerCaret: (empty: boolean) => showsComposerCaret({ empty, focused, tourDriven }),
  };
}

/**
 * Pixel-perfect cmux NEXT New Tab page with interactive top omnibar dropdown (6.36.11 / 6.36.19 PM),
 * slim toolbar icons (6.37.29 PM), Project + Machine pickers, and Centered Composer + Model Picker.
 */
export function NewTabPane({
  embedded = false,
  compact = false,
  project,
  machine,
  selectedModel,
  reasoning,
  fastMode,
  permissionMode,
  modelPickerOpen,
  tourPlaying,
  tourInput = null,
  tourOmnibarOpen = false,
  tourOmnibarInput = null,
  tourProvider = null,
  onCycleProject,
  onCycleMachine,
  onSelectPermission,
  onToggleModelPicker,
  onCloseModelPicker,
  onSelectModel,
  onSelectReasoning,
  onToggleFast,
  onSubmitPrompt,
  onQuickOpen,
}: Props) {
  const [localInput, setLocalInput] = useState("");
  const [localUrlInput, setLocalUrlInput] = useState("");
  const [localOmniOpen, setLocalOmniOpen] = useState(false);
  const { composerRef, focusComposer, onComposerFocus, onComposerBlur, showsComposerCaret: composerCaret } =
    useComposerFocus(tourPlaying, tourInput);
  const modelButtonRef = useRef<HTMLButtonElement>(null);

  const input = tourInput !== null ? tourInput : localInput;
  const omniValue = tourOmnibarInput !== null ? tourOmnibarInput : localUrlInput;
  const omniOpen = tourOmnibarOpen || localOmniOpen;

  const submit = () => {
    const trimmed = input.trim();
    if (!trimmed) return;
    onSubmitPrompt(trimmed);
    setLocalInput("");
  };

  const navigateOmni = (url: string) => {
    setLocalOmniOpen(false);
    setLocalUrlInput("");
    onSubmitPrompt(url);
  };

  const content = (
    <>
      {!embedded && (
        <div className="cm-tabbar">
          <div className="cm-tab on">
            <SquarePlus size={13} strokeWidth={1.7} className="cm-tab-ic" />
            <span className="cm-tab-title">New Tab</span>
          </div>
          <span className="cm-tab-plus" aria-hidden="true">
            <Plus size={14} strokeWidth={1.6} />
          </span>
        </div>
      )}

      <NewTabOmnibar
        omniValue={omniValue}
        omniOpen={omniOpen}
        onChange={setLocalUrlInput}
        onOpenChange={setLocalOmniOpen}
        onNavigate={navigateOmni}
      />

      {/* Centered New Tab composer */}
      <div className={`cm-nt-center${compact ? " is-compact" : ""}`}>
        <div className="cm-nt-stack">
          <div className="cm-nt-pickers">
            <button type="button" className="cm-nt-pick" onClick={onCycleProject}>
              <span className="cm-nt-proj-thumb" aria-hidden="true" />
              <span>{project}</span>
              <ChevronDown size={10} strokeWidth={1.9} className="cm-nt-chev" />
            </button>
            <button type="button" className="cm-nt-pick" onClick={onCycleMachine}>
              <Laptop size={13} strokeWidth={1.7} className="cm-nt-laptop" />
              <span>{machine}</span>
              <ChevronDown size={10} strokeWidth={1.9} className="cm-nt-chev" />
            </button>
          </div>

          <div className="cm-nt-card">
            <div
              className="cm-nt-input-row"
              data-tour="nt-input"
              onClick={focusComposer}
            >
              {!omniOpen && composerCaret(!input) && (
                <span className="nt-amber-caret" aria-hidden="true" />
              )}
              <input
                ref={composerRef}
                type="text"
                value={input}
                onFocus={onComposerFocus}
                onBlur={onComposerBlur}
                onChange={(e) => setLocalInput(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === "Enter") {
                    e.preventDefault();
                    submit();
                  }
                }}
                placeholder="Type a question, command, or URL"
                className="cm-nt-input"
                aria-label="Type a question, command, or URL"
              />
            </div>

            <div className="cm-nt-bar">
              <div className="cm-nt-bar-left">
                <span className="cm-nt-plus" aria-hidden="true">
                  <Plus size={15} strokeWidth={1.7} />
                </span>
                <PermissionMenuButton
                  mode={permissionMode}
                  provider={selectedModel.provider}
                  placement="below"
                  triggerClassName="cm-nt-perm"
                  onSelect={onSelectPermission}
                />
              </div>

              <div className="cm-nt-bar-right">
                <div className="cm-mp-anchor">
                  <button
                    ref={modelButtonRef}
                    type="button"
                    className={`cm-nt-model-btn${modelPickerOpen ? " active" : ""}`}
                    data-tour="nt-model-btn"
                    onClick={onToggleModelPicker}
                    aria-expanded={modelPickerOpen}
                  >
                    <ProviderInlineMark provider={selectedModel.provider} />
                    <b>{selectedModel.name}</b>
                    <span>{reasoning}</span>
                  </button>
                  <ModelPickerPopover
                    open={modelPickerOpen}
                    selectedModel={selectedModel}
                    reasoning={reasoning}
                    fastMode={fastMode}
                    placement="below"
                    forcedProvider={tourProvider}
                    tourPlaying={tourPlaying}
                    triggerRef={modelButtonRef}
                    onSelectModel={onSelectModel}
                    onSelectReasoning={onSelectReasoning}
                    onToggleFast={onToggleFast}
                    onClose={onCloseModelPicker}
                  />
                </div>
                <span className="cm-nt-bar-ic" aria-hidden="true">
                  <Mic size={13} strokeWidth={1.8} />
                </span>
                <button
                  type="button"
                  className={`cm-nt-send${input.trim() ? " ready" : ""}`}
                  data-tour="nt-send"
                  onClick={submit}
                  aria-label="Send"
                >
                  <ArrowUp size={13} strokeWidth={1.9} />
                </button>
              </div>
            </div>
          </div>

          {compact && onQuickOpen && (
            <div className="cm-nt-quick">
              <button type="button" className="cm-nt-quick-btn" data-tour="nt-quick-chat" onClick={() => onQuickOpen("chat")}>
                <AgentChatBubbleIcon />
                <span>Agent chat</span>
              </button>
              <button type="button" className="cm-nt-quick-btn" data-tour="nt-quick-browser" onClick={() => onQuickOpen("browser")}>
                <Globe size={11} strokeWidth={1.8} />
                <span>Browser</span>
              </button>
              <button type="button" className="cm-nt-quick-btn" data-tour="nt-quick-terminal" onClick={() => onQuickOpen("terminal")}>
                <TerminalGlyph size={11} />
                <span>Terminal</span>
              </button>
            </div>
          )}
        </div>
      </div>
    </>
  );

  if (embedded) return content;
  return (
    <section className="cm-pane cm-newtab-pane" aria-label="New Tab">
      {content}
    </section>
  );
}
