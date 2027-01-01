"use client";

import { useEffect, useRef, useState } from "react";
import { ClaudeMark, GeminiMark, HarnessTabIcon, OpenAIMark, OpenCodeMark, TerminalGlyph } from "./brand-marks";
import { CmuxMentionPill, ProviderMark } from "../scenes/cmux-ui-kit";
import { Globe, Plus } from "./icons";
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
  /** The demo tour is playing: the model picker leaves focus alone. */
  tourPlaying?: boolean;
};

function ProviderInlineMark({ provider }: { provider: ModelOption["provider"] }) {
  if (provider === "openai") return <OpenAIMark size={16} />;
  if (provider === "gemini") return <GeminiMark size={16} idSuffix="chat" />;
  if (provider === "opencode") return <OpenCodeMark size={15} />;
  return <ClaudeMark size={16} />;
}

/** The agent pane's 24-unit action glyphs (data-icon action.copy, media.audio): 16 px, 1.875 stroke. */
function ActionGlyph({ children }: { children: React.ReactNode }) {
  return (
    <svg
      width="16"
      height="16"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.875"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      {children}
    </svg>
  );
}

function StepTerminalIcon() {
  return (
    <svg
      width="16"
      height="16"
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
      width="12"
      height="12"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.875"
      strokeLinecap="round"
      strokeLinejoin="round"
      className={`cm-worked-chev${open ? " open" : ""}`}
      aria-hidden="true"
    >
      <path d="M9.5 4.75 16.5 12l-7 7.25" />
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
  tourPlaying = false,
}: Props) {
  const [draft, setDraft] = useState("");
  const modelButtonRef = useRef<HTMLButtonElement>(null);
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
            <HarnessTabIcon
              provider={selectedModel.provider}
              size={12}
              className="cm-tab-ic cm-tab-spark"
            />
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
          if (msg.peer) {
            return (
              <div key={msg.id} className="cm-msg-peer cm-msg-reveal">
                <ProviderMark provider={msg.peer.provider} size={13} />
                <span className="cm-msg-peer-chip">{msg.peer.from}</span>
                <span className="cm-msg-peer-text">{msg.text}</span>
                <StepChevron />
              </div>
            );
          }
          if (msg.role === "user") {
            return (
              <div key={msg.id} className="cm-msg-user-row">
                <div className="cm-msg-user-bubble">
                  {msg.mention && (
                    <>
                      <CmuxMentionPill
                        kind={msg.mention.kind}
                        label={msg.mention.label}
                        provider={msg.mention.provider}
                        compact
                      />{" "}
                    </>
                  )}
                  {msg.text}
                </div>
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
          if (msg.workingLabel) {
            return (
              <div key={msg.id} className="cm-msg-assistant">
                <div className="cm-working-wrap">
                  <div className="cm-worked-rule">
                    <div className="cm-working-head">
                      <span className="cm-working-shimmer">{msg.workingLabel}</span>
                      <StepChevron open={Boolean(msg.workingActivity)} />
                    </div>
                  </div>
                  {msg.workingActivity && (
                    <div className="cm-worked-step cm-working-activity">
                      <StepTerminalIcon />
                      <span className="cm-step-label">{msg.workingActivity}</span>
                      <StepChevron />
                    </div>
                  )}
                </div>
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
                    <ActionGlyph>
                      <path d="M5 12.4 9.6 17 19 7" />
                    </ActionGlyph>
                  ) : (
                    <ActionGlyph>
                      <path d="M5.625 3.375H13.5c1.243 0 2.25 1.007 2.25 2.25V13.5c0 1.243-1.007 2.25-2.25 2.25H5.625a2.25 2.25 0 0 1-2.25-2.25V5.625c0-1.243 1.007-2.25 2.25-2.25Z" />
                      <path d="M15.75 8.25h2.625c1.035 0 1.875.84 1.875 1.875v8.25c0 1.035-.84 1.875-1.875 1.875h-8.25a1.875 1.875 0 0 1-1.875-1.875V15.75" />
                    </ActionGlyph>
                  )}
                </button>
                <span className="cm-act-ic" aria-hidden="true">
                  <ActionGlyph>
                    <circle cx="6" cy="5.5" r="2.25" />
                    <circle cx="18" cy="5.5" r="2.25" />
                    <circle cx="12" cy="18.5" r="2.25" />
                    <path d="M6 7.75v1.5a3 3 0 0 0 3 3h6a3 3 0 0 0 3-3v-1.5M12 12.25v4" />
                  </ActionGlyph>
                </span>
                <span className="cm-act-ic" aria-hidden="true">
                  <ActionGlyph>
                    <circle cx="12" cy="12" r="8.25" />
                    <path d="M12 7.5V12l3 1.75" />
                  </ActionGlyph>
                </span>
                <span className="cm-act-ic" aria-hidden="true">
                  <ActionGlyph>
                    <path d="M4 9.25v5.5c0 .414.336.75.75.75H7.5l4.25 3.75V4.75L7.5 8.5H4.75a.75.75 0 0 0-.75.75Z" />
                    <path d="M14.83 9.17a4 4 0 0 1 0 5.66M17.48 6.52a7.75 7.75 0 0 1 0 10.96" />
                  </ActionGlyph>
                </span>
                <span className="cm-act-ic" aria-hidden="true">
                  <svg width="16" height="16" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                    <circle cx="5.5" cy="12" r="1.6" />
                    <circle cx="12" cy="12" r="1.6" />
                    <circle cx="18.5" cy="12" r="1.6" />
                  </svg>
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
            <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.25" strokeLinecap="round" aria-hidden="true">
              <path d="M8 1.9v12.2M1.9 8h12.2" />
            </svg>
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
              <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.25" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
                <rect x="5.7" y="1.9" width="4.6" height="7.6" rx="2.3" />
                <path d="M3.5 7.4a4.5 4.5 0 0 0 9 0M8 11.9v2.2" />
              </svg>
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
                ref={modelButtonRef}
                type="button"
                className={`cm-foot-model${modelPickerOpen ? " active" : ""}`}
                onClick={(e) => {
                  e.stopPropagation();
                  onToggleModelPicker();
                }}
                aria-expanded={modelPickerOpen}
              >
                <ProviderInlineMark provider={selectedModel.provider} />
                <span className="cm-foot-model-name">{fastMode ? `${selectedModel.name} Fast` : selectedModel.name}</span>
                <span className="cm-foot-model-detail">{reasoning}</span>
              </button>
              <ModelPickerPopover
                open={modelPickerOpen}
                selectedModel={selectedModel}
                reasoning={reasoning}
                fastMode={fastMode}
                placement="above"
                tourPlaying={tourPlaying}
                triggerRef={modelButtonRef}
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
