"use client";

import { type RefObject, useEffect, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import {
  ClaudeMark,
  CopilotMark,
  GeminiMark,
  OpenAIMark,
  OpenCodeMark,
} from "./brand-marks";
import { useDemoWindowPortal, useWindowPopoverPosition } from "./demo-popover-portal";
import {
  MODEL_CATALOG,
  REASONING_LEVELS,
  type ModelOption,
  type ProviderId,
  type ReasoningLevel,
} from "./interactive-data";
import { Search } from "./icons";
import { showsComposerCaret } from "./typing-focus";

type Props = {
  open: boolean;
  selectedModel: ModelOption;
  reasoning: ReasoningLevel;
  fastMode: boolean;
  placement?: "below" | "above";
  forcedProvider?: ProviderId | null;
  /** The demo tour is playing: it opens the picker itself, so the picker leaves focus alone. */
  tourPlaying?: boolean;
  /** The button that opens the picker; it gets focus back when the picker closes with focus inside. */
  triggerRef?: RefObject<HTMLButtonElement | null>;
  onSelectModel: (model: ModelOption) => void;
  onSelectReasoning: (level: ReasoningLevel) => void;
  onToggleFast: () => void;
  onClose: () => void;
};

function CheckIcon() {
  return (
    <svg width="12" height="12" viewBox="0 0 12 12" fill="none" aria-hidden="true">
      <path
        d="M2.5 6.2 5 8.6l4.6-5.2"
        stroke="currentColor"
        strokeWidth="1.6"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function StarOutline() {
  return (
    <svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path
        d="M8 1.8l1.9 3.9 4.3.6-3.1 3 .7 4.3L8 11.6l-3.8 2 .7-4.3-3.1-3 4.3-.6z"
        stroke="currentColor"
        strokeWidth="1.2"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function scrollChildIntoView(container: HTMLElement | null, child: HTMLElement | null) {
  if (!container || !child) return;
  const top = child.offsetTop;
  const bottom = top + child.offsetHeight;
  if (top < container.scrollTop) {
    container.scrollTop = Math.max(0, top - 4);
  } else if (bottom > container.scrollTop + container.clientHeight) {
    container.scrollTop = bottom - container.clientHeight + 4;
  }
}

/**
 * Exact 3-column Model Picker Popover matched pixel-for-pixel to cmux NEXT Screenshot 6:
 * Left provider icon rail (44px) | Middle searchable model list | Right Reasoning + Fast toggle.
 */
export function ModelPickerPopover({
  open,
  selectedModel,
  reasoning,
  fastMode,
  placement = "below",
  forcedProvider = null,
  tourPlaying = false,
  triggerRef,
  onSelectModel,
  onSelectReasoning,
  onToggleFast,
  onClose,
}: Props) {
  // Each time the picker opens it shows the selected model's provider.
  const [localProvider, setLocalProvider] = useState<ProviderId>(selectedModel.provider);
  const [wasOpen, setWasOpen] = useState(open);
  const [query, setQuery] = useState("");
  if (open !== wasOpen) {
    setWasOpen(open);
    if (open) {
      setLocalProvider(selectedModel.provider);
      setQuery("");
    }
  }
  const [searchFocused, setSearchFocused] = useState(false);
  const tourDriven = tourPlaying || forcedProvider !== null;
  const rootRef = useRef<HTMLDivElement>(null);
  const railScrollRef = useRef<HTMLDivElement>(null);
  const listRef = useRef<HTMLDivElement>(null);
  const searchInputRef = useRef<HTMLInputElement>(null);
  const portalHost = useDemoWindowPortal();
  const usePortal = portalHost !== null && triggerRef !== undefined;
  const focusInsideRef = useRef(false);
  const pointerDismissedRef = useRef(false);
  const wasOpenRef = useRef(open);

  useWindowPopoverPosition({
    open: open && usePortal,
    portalHost,
    triggerRef,
    popoverRef: rootRef,
    placement,
    align: "end",
  });

  // Focus the search field after the portaled popover is positioned so focusing never scrolls
  // the viewport back to (0, 0).
  useLayoutEffect(() => {
    if (!open || tourDriven || !usePortal) return;
    searchInputRef.current?.focus({ preventScroll: true });
  }, [open, tourDriven, usePortal]);

  // Close when the user clicks, focuses outside, or presses Escape (even if focus left the demo).
  useEffect(() => {
    if (!open || tourDriven) return;
    const isOutside = (target: Node | null) =>
      !target || (!rootRef.current?.contains(target) && !triggerRef?.current?.contains(target));
    const onPointerDown = (e: PointerEvent) => {
      if (!isOutside(e.target as Node | null)) return;
      pointerDismissedRef.current = true;
      onClose();
    };
    const onFocusIn = (e: FocusEvent) => {
      if (!isOutside(e.target as Node | null)) return;
      pointerDismissedRef.current = true;
      onClose();
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        pointerDismissedRef.current = false;
        onClose();
      }
    };
    document.addEventListener("pointerdown", onPointerDown);
    document.addEventListener("focusin", onFocusIn);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      document.removeEventListener("pointerdown", onPointerDown);
      document.removeEventListener("focusin", onFocusIn);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [open, tourDriven, triggerRef, onClose]);

  // Closing via keyboard/selection unmounts the focused search or option; return focus to the
  // trigger button, but never yank focus back after an outside pointer click or tab-out.
  useEffect(() => {
    const active = document.activeElement;
    if (
      wasOpenRef.current &&
      !open &&
      focusInsideRef.current &&
      !pointerDismissedRef.current &&
      (!active || active === document.body)
    ) {
      triggerRef?.current?.focus({ preventScroll: true });
    }
    if (!open) {
      focusInsideRef.current = false;
      pointerDismissedRef.current = false;
    }
    wasOpenRef.current = open;
  }, [open, triggerRef]);
  const provider = forcedProvider ?? localProvider;

  useEffect(() => {
    if (!open) return;
    scrollChildIntoView(
      railScrollRef.current,
      railScrollRef.current?.querySelector<HTMLElement>(".mp-rail-btn.on") ?? null,
    );
    scrollChildIntoView(
      listRef.current,
      listRef.current?.querySelector<HTMLElement>(".mp-row.on") ?? null,
    );
  }, [open, provider, selectedModel.id, query]);

  if (!open) return null;

  const q = query.trim().toLowerCase();
  const visibleModels = MODEL_CATALOG.filter((m) => {
    if (q) return m.name.toLowerCase().includes(q) || m.provider.includes(q);
    if (provider === "favorites") return Boolean(m.favorite);
    if (provider === "account") return m.provider === "claude";
    return m.provider === provider;
  });

  const showModelSettings = visibleModels.some((model) => model.id === selectedModel.id);
  const fastActive = showModelSettings && fastMode;

  const chooseModel = (model: ModelOption) => {
    onSelectModel(model);
    if (q || (localProvider !== "favorites" && localProvider !== "account")) {
      setLocalProvider(model.provider);
    }
    if (q) setQuery("");
  };

  const railItems: { id: ProviderId; label: string; render: () => React.ReactNode }[] = [
    {
      id: "account",
      label: "Claude account",
      render: () => (
        <span className="mp-avatar-wrap">
          <span className="mp-avatar-disc">
            <svg width="13.44" height="13.44" viewBox="0 0 12 12" fill="none" stroke="#0e0e10" strokeWidth="1.1" aria-hidden="true">
              <circle cx="6" cy="4.2" r="2.1" />
              <path d="M2.2 10.6c.6-2 2-3 3.8-3s3.2 1 3.8 3" strokeLinecap="round" />
            </svg>
          </span>
          <span className="mp-avatar-badge">
            <ClaudeMark size={9} />
          </span>
        </span>
      ),
    },
    {
      id: "favorites",
      label: "Starred models",
      render: () => <StarOutline />,
    },
    {
      id: "claude",
      label: "Claude",
      render: () => <ClaudeMark size={16} />,
    },
    {
      id: "openai",
      label: "OpenAI",
      render: () => <OpenAIMark size={16} />,
    },
    {
      id: "gemini",
      label: "Gemini",
      render: () => <GeminiMark size={16} idSuffix="mp" />,
    },
    {
      id: "opencode",
      label: "OpenCode",
      render: () => <OpenCodeMark size={16} />,
    },
    {
      id: "copilot",
      label: "Copilot",
      render: () => <CopilotMark size={16} />,
    },
  ];

  const popover = (
    <div
      ref={rootRef}
      onFocus={() => {
        focusInsideRef.current = true;
      }}
      onBlur={(e) => {
        if (!rootRef.current?.contains(e.relatedTarget as Node | null)) focusInsideRef.current = false;
      }}
      className={`mp-popover mp-${placement}${usePortal ? " is-portaled" : ""}`}
      data-placement={placement}
      role="dialog"
      aria-label="Model picker"
      onPointerDown={(e) => e.stopPropagation()}
      onClick={(e) => e.stopPropagation()}
    >
      {/* Column 1: Left provider icon rail */}
      <div className="mp-rail" role="tablist" aria-label="Providers">
        <button
          key={railItems[0].id}
          type="button"
          role="tab"
          aria-selected={provider === railItems[0].id}
          aria-label={railItems[0].label}
          title={railItems[0].label}
          className={`mp-rail-btn mp-rail-corner${provider === railItems[0].id ? " on" : ""}`}
          data-tour={`mp-provider-${railItems[0].id}`}
          onClick={() => {
            setLocalProvider(railItems[0].id);
            setQuery("");
          }}
        >
          {railItems[0].render()}
        </button>
        <div ref={railScrollRef} className="mp-rail-scroll" role="presentation">
          {railItems.slice(1).map((item) => (
            <button
              key={item.id}
              type="button"
              role="tab"
              aria-selected={provider === item.id}
              aria-label={item.label}
              title={item.label}
              className={`mp-rail-btn${provider === item.id ? " on" : ""}`}
              data-tour={`mp-provider-${item.id}`}
              onClick={() => {
                setLocalProvider(item.id);
                setQuery("");
              }}
            >
              {item.render()}
            </button>
          ))}
        </div>
      </div>

      {/* Column 2: Search + Model rows */}
      <div className="mp-mid">
        <div className="mp-search">
          <Search size={14} strokeWidth={1.6} className="mp-search-ic" />
          <div className="mp-search-input-wrap">
            {showsComposerCaret({ empty: !query, focused: searchFocused, tourDriven }) && (
              <span className="nt-amber-caret mp-caret" aria-hidden="true" />
            )}
            <input
              ref={searchInputRef}
              type="text"
              value={query}
              autoFocus={!tourDriven && !usePortal}
              onFocus={() => setSearchFocused(true)}
              onBlur={() => setSearchFocused(false)}
              onChange={(e) => setQuery(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter" && !e.nativeEvent.isComposing && q && visibleModels.length > 0) {
                  e.preventDefault();
                  chooseModel(visibleModels[0]);
                }
              }}
              placeholder="Type to search models"
              className="mp-search-input"
              aria-label="Search models"
            />
          </div>
        </div>

        <div ref={listRef} className="mp-list" role="listbox" aria-label="Models">
          {visibleModels.map((model) => {
            const active = model.id === selectedModel.id;
            return (
              <button
                key={model.id}
                type="button"
                role="option"
                aria-selected={active}
                className={`mp-row${active ? " on" : ""}`}
                data-tour={`mp-model-${model.id}`}
                onClick={() => chooseModel(model)}
              >
                <span className="mp-row-name">{model.name}</span>
                {active && (
                  <span className="mp-check">
                    <CheckIcon />
                  </span>
                )}
              </button>
            );
          })}
          {visibleModels.length === 0 && <div className="mp-empty">No models match “{query}”</div>}
        </div>
      </div>

      {/* These settings belong to the selected model, not the provider being browsed. */}
      <div className="mp-right" aria-disabled={!showModelSettings}>
        <div className="mp-right-head">Reasoning</div>
        <div className="mp-reasoning-list" role="radiogroup" aria-label="Reasoning effort">
          {REASONING_LEVELS.map((level) => {
            const active = showModelSettings && level === reasoning;
            return (
              <button
                key={level}
                type="button"
                role="radio"
                disabled={!showModelSettings}
                aria-checked={active}
                className={`mp-row mp-reason-row${active ? " on-text" : ""}`}
                data-tour={`mp-reason-${level.toLowerCase().replace(/\s+/g, "-")}`}
                onClick={() => {
                  onSelectReasoning(level);
                  onClose();
                }}
              >
                <span>{level}</span>
                {active && (
                  <span className="mp-check-right">
                    <CheckIcon />
                  </span>
                )}
              </button>
            );
          })}
        </div>
        <div className="mp-fast-foot">
          <button
            type="button"
            role="switch"
            aria-checked={fastActive}
            disabled={!showModelSettings}
            className="mp-fast-btn"
            onClick={onToggleFast}
          >
            <span>Fast</span>
            <span className={`mp-switch${fastActive ? " on" : ""}`}>
              <span className="mp-switch-thumb" />
            </span>
          </button>
        </div>
      </div>
    </div>
  );

  return usePortal && portalHost ? createPortal(popover, portalHost) : popover;
}
