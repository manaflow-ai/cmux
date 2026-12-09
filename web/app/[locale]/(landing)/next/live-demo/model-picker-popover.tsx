"use client";

import { useState } from "react";
import {
  ClaudeMark,
  CopilotMark,
  GeminiMark,
  OpenAIMark,
  OpenCodeMark,
} from "./brand-marks";
import {
  MODEL_CATALOG,
  REASONING_LEVELS,
  type ModelOption,
  type ProviderId,
  type ReasoningLevel,
} from "./interactive-data";
import { Search } from "./icons";

type Props = {
  open: boolean;
  selectedModel: ModelOption;
  reasoning: ReasoningLevel;
  fastMode: boolean;
  placement?: "below" | "above";
  forcedProvider?: ProviderId | null;
  onSelectModel: (model: ModelOption) => void;
  onSelectReasoning: (level: ReasoningLevel) => void;
  onToggleFast: () => void;
  onClose: () => void;
};

function CheckIcon() {
  return (
    <svg width="12" height="12" viewBox="0 0 12 12" fill="none" aria-hidden="true">
      <path
        d="M2.2 6.3 4.8 8.9 9.8 3.4"
        stroke="currentColor"
        strokeWidth="1.5"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function StarOutline() {
  return (
    <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7" aria-hidden="true">
      <polygon points="12 2 15.09 8.26 22 9.27 17 14.14 18.18 21.02 12 17.77 5.82 21.02 7 14.14 2 9.27 8.91 8.26 12 2" />
    </svg>
  );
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
  onSelectModel,
  onSelectReasoning,
  onToggleFast,
  onClose,
}: Props) {
  const [localProvider, setLocalProvider] = useState<ProviderId>("claude");
  const [query, setQuery] = useState("");
  const provider = forcedProvider ?? localProvider;

  if (!open) return null;

  const q = query.trim().toLowerCase();
  const visibleModels = MODEL_CATALOG.filter((m) => {
    if (q) return m.name.toLowerCase().includes(q) || m.provider.includes(q);
    if (provider === "favorites") return Boolean(m.favorite);
    if (provider === "account") return m.provider === "claude";
    return m.provider === provider;
  });

  const railItems: { id: ProviderId; label: string; render: () => React.ReactNode }[] = [
    {
      id: "account",
      label: "Claude account",
      render: () => (
        <span className="mp-avatar-wrap">
          <span className="mp-avatar-disc">
            <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="#18181b" strokeWidth="2.1" aria-hidden="true">
              <circle cx="12" cy="8.5" r="3.5" />
              <path d="M5.5 19.5c1.5-3.4 4.2-4.8 6.5-4.8s5 1.4 6.5 4.8" strokeLinecap="round" />
            </svg>
          </span>
          <span className="mp-avatar-badge">
            <ClaudeMark size={8} />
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
      render: () => <ClaudeMark size={15} />,
    },
    {
      id: "openai",
      label: "OpenAI",
      render: () => <OpenAIMark size={15} />,
    },
    {
      id: "gemini",
      label: "Gemini",
      render: () => <GeminiMark size={15} idSuffix="mp" />,
    },
    {
      id: "opencode",
      label: "OpenCode",
      render: () => <OpenCodeMark size={14} />,
    },
    {
      id: "copilot",
      label: "Copilot",
      render: () => <CopilotMark size={15} />,
    },
  ];

  return (
    <div
      className={`mp-popover mp-${placement}`}
      role="dialog"
      aria-label="Model picker"
      onClick={(e) => e.stopPropagation()}
    >
      {/* Column 1: Left provider icon rail */}
      <div className="mp-rail" role="tablist" aria-label="Providers">
        {railItems.map((item) => (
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

      {/* Column 2: Search + Model rows */}
      <div className="mp-mid">
        <div className="mp-search">
          <Search size={13} strokeWidth={1.8} className="mp-search-ic" />
          <div className="mp-search-input-wrap">
            {!query && <span className="nt-amber-caret mp-caret" aria-hidden="true" />}
            <input
              type="text"
              value={query}
              onChange={(e) => setQuery(e.target.value)}
              placeholder="Type to search models"
              className="mp-search-input"
              aria-label="Search models"
            />
          </div>
        </div>

        <div className="mp-list" role="listbox" aria-label="Models">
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
                onClick={() => {
                  onSelectModel(model);
                }}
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

      {/* Column 3: Reasoning effort + Fast toggle */}
      <div className="mp-right">
        <div className="mp-right-head">Reasoning</div>
        <div className="mp-reasoning-list" role="radiogroup" aria-label="Reasoning effort">
          {REASONING_LEVELS.map((level) => {
            const active = level === reasoning;
            return (
              <button
                key={level}
                type="button"
                role="radio"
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
            aria-checked={fastMode}
            className="mp-fast-btn"
            onClick={onToggleFast}
          >
            <span>Fast</span>
            <span className={`mp-switch${fastMode ? " on" : ""}`}>
              <span className="mp-switch-thumb" />
            </span>
          </button>
        </div>
      </div>
    </div>
  );
}
