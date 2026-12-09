"use client";

import { useEffect, useRef, useState } from "react";
import { ClaudeMark, GeminiMark, OpenAIMark, OpenCodeMark, TerminalGlyph } from "./brand-marks";
import { Copy, Globe, Mic, Plus } from "./icons";
import {
  type ChatMessage,
  type ChatWorkingState,
  type ModelOption,
  type PermissionMode,
  type ReasoningLevel,
} from "./interactive-data";
import { ModelPickerPopover } from "./model-picker-popover";
import { ContextRingHover, PermissionMenuButton } from "./permission-popover";

type Props = {
  embedded?: boolean;
  tabTitle: string;
  messages: ChatMessage[];
  selectedModel: ModelOption;
  reasoning: ReasoningLevel;
  fastMode: boolean;
  permissionMode: PermissionMode;
  modelPickerOpen: boolean;
  showRightSplit: boolean;
  onToggleModelPicker: () => void;
  onCloseModelPicker: () => void;
  onSelectModel: (m: ModelOption) => void;
  onSelectReasoning: (r: ReasoningLevel) => void;
  onToggleFast: () => void;
  onSelectPermission: (mode: PermissionMode) => void;
  onSendMessage: (text: string) => void;
  onResolvePermission: (messageId: string, decision: "allowed" | "denied") => void;
  onCompleteWorking?: (messageId: string, elapsedSec: number) => void;
  onOpenNewTab: () => void;
  onSplitTerminal?: () => void;
  onSplitBrowser?: () => void;
};

function ProviderInlineMark({ provider }: { provider: ModelOption["provider"] }) {
  if (provider === "openai") return <OpenAIMark size={12} />;
  if (provider === "gemini") return <GeminiMark size={12} idSuffix="chat" />;
  if (provider === "opencode") return <OpenCodeMark size={11} />;
  return <ClaudeMark size={12} />;
}

function StepTerminalIcon() {
  return (
    <svg
      width="13.5"
      height="13.5"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.25"
      strokeLinecap="round"
      strokeLinejoin="round"
      className="cm-step-ic"
      aria-hidden="true"
    >
      <rect x="1.6" y="2.6" width="12.8" height="10.8" rx="2.4" />
      <path d="M4.6 6.2 6.8 8 4.6 9.8M8.3 9.8h3" />
    </svg>
  );
}

function StepChevron({ open = false }: { open?: boolean }) {
  return (
    <svg
      width="10"
      height="10"
      viewBox="0 0 10 10"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.4"
      strokeLinecap="round"
      strokeLinejoin="round"
      className={`cm-worked-chev${open ? " open" : ""}`}
      aria-hidden="true"
    >
      <path d="M3.5 2 6.7 5 3.5 8" />
    </svg>
  );
}

function WorkingTurnRow({
  msgId,
  working,
  onComplete,
}: {
  msgId: string;
  working: ChatWorkingState;
  onComplete?: (messageId: string, elapsedSec: number) => void;
}) {
  const [elapsed, setElapsed] = useState(() =>
    Math.max(0, Math.floor((Date.now() - working.startedAt) / 1000)),
  );
  const onCompleteRef = useRef(onComplete);
  useEffect(() => {
    onCompleteRef.current = onComplete;
  }, [onComplete]);

  useEffect(() => {
    let completed = false;
    const id = setInterval(() => {
      const next = Math.max(0, Math.floor((Date.now() - working.startedAt) / 1000));
      setElapsed(next);
      if (next >= working.durationSec && !completed) {
        completed = true;
        clearInterval(id);
        onCompleteRef.current?.(msgId, working.durationSec);
      }
    }, 250);
    return () => clearInterval(id);
  }, [msgId, working.durationSec, working.startedAt]);

  const showActivity = elapsed >= 1;
  const activeElapsed = Math.max(0, elapsed - 1);
  const activeWindow = Math.max(1, working.durationSec - 1);
  const progress = Math.min(0.99, activeElapsed / activeWindow);
  const actIdx = Math.min(
    working.activities.length - 1,
    Math.floor(progress * working.activities.length),
  );
  const activity = working.activities[actIdx] ?? "Thinking…";

  return (
    <div className="cm-working-wrap" data-tour="chat-working" aria-live="polite">
      <div className="cm-worked-rule">
        <div className="cm-working-head">
          <span className="cm-working-shimmer">Working for {elapsed}s</span>
          <StepChevron open={showActivity} />
        </div>
      </div>
      {showActivity && (
        <div key={activity} className="cm-worked-step cm-working-activity cm-activity-in">
          <StepTerminalIcon />
          <span className="cm-step-label">{activity}</span>
          <StepChevron />
        </div>
      )}
    </div>
  );
}

/**
 * Pixel-perfect cmux NEXT Agent Chat pane matching Screenshots 2 & 3:
 * Tab bar | Right-aligned sub-toolbar | User bubble + Worked for fold + prose + actions | 2-layer composer.
 */
export function ChatPane({
  embedded = false,
  tabTitle,
  messages,
  selectedModel,
  reasoning,
  fastMode,
  permissionMode,
  modelPickerOpen,
  showRightSplit,
  onToggleModelPicker,
  onCloseModelPicker,
  onSelectModel,
  onSelectReasoning,
  onToggleFast,
  onSelectPermission,
  onSendMessage,
  onResolvePermission,
  onCompleteWorking,
  onOpenNewTab,
  onSplitTerminal,
  onSplitBrowser,
}: Props) {
  const [draft, setDraft] = useState("");
  const [expandedTurns, setExpandedTurns] = useState<Record<string, boolean>>({});
  const [copiedId, setCopiedId] = useState<string | null>(null);
  const copyTimerRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const isTurnWorking = messages.some((m) => Boolean(m.working));

  useEffect(() => () => clearTimeout(copyTimerRef.current), []);

  const submit = () => {
    const trimmed = draft.trim();
    if (!trimmed) return;
    onSendMessage(trimmed);
    setDraft("");
  };

  const content = (
    <>
      {!embedded && (
        <div className="cm-tabbar">
          <div className="cm-tab on">
            <ClaudeMark size={12} fill="currentColor" className="cm-tab-ic cm-tab-spark" />
            <span className="cm-tab-title">{tabTitle}</span>
          </div>
          <button type="button" className="cm-tab-plus" aria-label="New tab" onClick={onOpenNewTab}>
            <Plus size={14} strokeWidth={1.6} />
          </button>
          <div className="cm-tabbar-actions">
            <button
              type="button"
              className="cm-subbar-btn"
              title="Session tasks"
              aria-label="Session tasks"
            >
              <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4" aria-hidden="true">
                <path d="M2.5 4.5h1.5M6.5 4.5h7M2.5 8h1.5M6.5 8h7M2.5 11.5h1.5M6.5 11.5h7" strokeLinecap="round" />
              </svg>
            </button>
            <button
              type="button"
              className={`cm-subbar-btn${showRightSplit ? " lit" : ""}`}
              title="Split Ghostty terminal"
              aria-label="Split Ghostty terminal"
              onClick={onSplitTerminal}
            >
              <TerminalGlyph size={12} />
            </button>
            <button
              type="button"
              className={`cm-subbar-btn${showRightSplit ? " lit" : ""}`}
              title="Split Chromium browser"
              aria-label="Split Chromium browser"
              onClick={onSplitBrowser}
            >
              <Globe size={13} strokeWidth={1.6} />
            </button>
            <button type="button" className="cm-subbar-btn" title="More actions" aria-label="More actions">
              <svg width="13" height="13" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
                <circle cx="3.5" cy="8" r="1.15" />
                <circle cx="8" cy="8" r="1.15" />
                <circle cx="12.5" cy="8" r="1.15" />
              </svg>
            </button>
          </div>
        </div>
      )}

      {/* Chat transcript */}
      <div className="cm-chat-scroll">
        {messages.map((msg) => {
          if (msg.role === "user") {
            return (
              <div key={msg.id} className="cm-msg-user-row">
                <div className="cm-msg-user-bubble">{msg.text}</div>
              </div>
            );
          }
          if (msg.working) {
            return (
              <div key={msg.id} className="cm-msg-assistant">
                <WorkingTurnRow
                  msgId={msg.id}
                  working={msg.working}
                  onComplete={onCompleteWorking}
                />
              </div>
            );
          }
          const isOpen = Boolean(expandedTurns[msg.id]);
          return (
            <div key={msg.id} className="cm-msg-assistant cm-msg-reveal">
              {msg.workedLabel && (
                <div className="cm-worked-wrap">
                  <div className="cm-worked-rule">
                    <button
                      type="button"
                      className="cm-worked-btn"
                      data-tour="worked-toggle"
                      onClick={() =>
                        setExpandedTurns((prev) => ({ ...prev, [msg.id]: !prev[msg.id] }))
                      }
                    >
                      <span>{msg.workedLabel}</span>
                      <StepChevron open={isOpen} />
                    </button>
                  </div>
                  {isOpen && msg.steps && (
                    <div className="cm-worked-steps" data-tour="worked-steps">
                      {msg.steps.map((st, idx) => (
                        <div key={idx} className="cm-worked-step">
                          <StepTerminalIcon />
                          <span className="cm-step-label">
                            {st.tool} {st.detail}
                          </span>
                          <StepChevron />
                        </div>
                      ))}
                    </div>
                  )}
                </div>
              )}

              <p className="cm-msg-text">{msg.text}</p>
              {msg.codeChip && (
                <p className="cm-msg-text cm-msg-text-gap">
                  Ran{" "}
                  <button
                    type="button"
                    className="cm-inline-code"
                    onClick={() => onSendMessage(msg.codeChip!)}
                    title={`Run ${msg.codeChip}`}
                  >
                    {msg.codeChip}
                  </button>{" "}
                  {msg.afterChip}
                </p>
              )}

              {msg.permissionCard && (
                <div className="cm-perm-card">
                  <div className="cm-perm-head">
                    <span className="cm-perm-dot" />
                    <span>Permission requested</span>
                  </div>
                  <code className="cm-perm-cmd">{msg.permissionCard.command}</code>
                  <div className="cm-perm-reason">{msg.permissionCard.reason}</div>
                  {msg.permissionCard.resolved ? (
                    <div className="cm-perm-done">
                      {msg.permissionCard.resolved === "allowed"
                        ? "✓ Allowed: migration applied cleanly (0 table locks)"
                        : "Declined"}
                    </div>
                  ) : (
                    <div className="cm-perm-actions">
                      <button
                        type="button"
                        className="cm-perm-allow"
                        onClick={() => onResolvePermission(msg.id, "allowed")}
                      >
                        Allow once
                      </button>
                      <button
                        type="button"
                        className="cm-perm-deny"
                        onClick={() => onResolvePermission(msg.id, "denied")}
                      >
                        Deny
                      </button>
                    </div>
                  )}
                </div>
              )}

              {/* Subtle message action row matching Screenshots 2 & 3 */}
              <div className="cm-msg-actions">
                <button
                  type="button"
                  className="cm-act-ic"
                  aria-label="Copy reply"
                  onClick={() => {
                    clearTimeout(copyTimerRef.current);
                    setCopiedId(msg.id);
                    copyTimerRef.current = setTimeout(
                      () => setCopiedId((cur) => (cur === msg.id ? null : cur)),
                      1400,
                    );
                  }}
                >
                  {copiedId === msg.id ? (
                    <svg width="12" height="12" viewBox="0 0 12 12" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
                      <path d="M2 6.2 4.7 8.8 10 3.2" strokeLinecap="round" strokeLinejoin="round" />
                    </svg>
                  ) : (
                    <Copy size={12} strokeWidth={1.6} />
                  )}
                </button>
                <span className="cm-act-ic" aria-hidden="true">
                  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4">
                    <circle cx="4" cy="4" r="1.5" />
                    <circle cx="12" cy="4" r="1.5" />
                    <circle cx="8" cy="12" r="1.5" />
                    <path d="M4 5.5v1.8a2 2 0 0 0 2 2h4a2 2 0 0 0 2-2V5.5M8 9.3v1.2" />
                  </svg>
                </span>
                <span className="cm-act-ic" aria-hidden="true">
                  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4">
                    <circle cx="8" cy="8" r="5.5" />
                    <path d="M8 5v3.2l2 1.2" strokeLinecap="round" />
                  </svg>
                </span>
                <span className="cm-act-ic" aria-hidden="true">
                  <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.4">
                    <path d="M3 6.5h2.4l3-2.5v8l-3-2.5H3v-3Z" strokeLinejoin="round" />
                    <path d="M11 6a2.8 2.8 0 0 1 0 4" strokeLinecap="round" />
                  </svg>
                </span>
                <span className="cm-act-ic" aria-hidden="true">
                  ···
                </span>
              </div>
            </div>
          );
        })}
      </div>

      {/* Exact 2-layer bottom composer matching Screenshots 2 & 3 */}
      <div className="cm-chat-composer-wrap">
        <div className="cm-chat-pill">
          <button type="button" className="cm-pill-ic-btn" aria-label="Attach context" onClick={onOpenNewTab}>
            <Plus size={14} strokeWidth={1.7} />
          </button>
          <input
            type="text"
            value={draft}
            onChange={(e) => setDraft(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") {
                e.preventDefault();
                submit();
              }
            }}
            placeholder="Type / for commands"
            className="cm-chat-input"
            aria-label="Message agent"
          />
          {draft.trim() ? (
            <button type="button" className="cm-send-disc" onClick={submit} aria-label="Send message">
              <svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="2" aria-hidden="true">
                <path d="M8 12.5V3.5M4 7.2 8 3.2l4 4" strokeLinecap="round" strokeLinejoin="round" />
              </svg>
            </button>
          ) : isTurnWorking ? (
            <span className="cm-working-stop" aria-label="Agent is working" aria-hidden="true">
              <span className="cm-working-stop-sq" />
            </span>
          ) : (
            <span className="cm-pill-ic-btn" aria-hidden="true">
              <Mic size={13} strokeWidth={1.7} />
            </span>
          )}
        </div>

        <div className="cm-chat-foot">
          <PermissionMenuButton
            mode={permissionMode}
            provider={selectedModel.provider}
            placement="above"
            triggerClassName="cm-foot-perm"
            onSelect={onSelectPermission}
          />

          <div className="cm-foot-right">
            <ContextRingHover />
            <div className="cm-mp-anchor">
              <button
                type="button"
                className={`cm-foot-model${modelPickerOpen ? " active" : ""}`}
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
                placement="above"
                onSelectModel={onSelectModel}
                onSelectReasoning={onSelectReasoning}
                onToggleFast={onToggleFast}
                onClose={onCloseModelPicker}
              />
            </div>
          </div>
        </div>
      </div>
    </>
  );

  if (embedded) return content;
  return (
    <section className="cm-pane cm-chat-pane" aria-label="Agent chat pane">
      {content}
    </section>
  );
}
