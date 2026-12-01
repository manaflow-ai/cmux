import React, { useRef, useState, type CSSProperties } from "react";
import { ContextMenu } from "../../../ui/ContextMenu";
import { pressToOpen } from "../../../ui/pressToOpen";
import { useT } from "../../../chat/transcript/i18n";
import { EvacuateControl } from "../place/EvacuateControl";
import type { EvacuateState } from "../../../chat/transcript/place/placeModel";
import { useExperimentSwitch } from "../../../experiments/switches";
import { CLOUD_TOGGLE_SWITCH } from "../../../chat/transcript/hybrid/hybridModel";
import { ShortcutKeycaps } from "../ButtonKeycaps";
import { SHORTCUT_ACTIONS, useShortcut } from "../../../chat/transcript/shortcuts";
import { AgentMark } from "../tabMarks";
import { homeCardGlowArm, homeCardTint, type HomeCardGlowArm } from "../../../chat/transcript/newtab/homeCardGlow.experiment";
import { useListMotion } from "./listMotion";
import type { ChatCard } from "../../../chat/transcript/newtab/screenModel";
import { useNt } from "../../../chat/transcript/newtab/strings";
import "./chatCardsLoading.css";

/// "Chats" with "All Chats >" and the recent chats as cards: age, title and the last reply, or
/// the state when the chat needs the user or dropped. Routines join as a second tab once the
/// automations ops exist (hidden until then, plans/cmux-next/new-tab.md section 4).
export function ChatCards({
  cards,
  pending = false,
  variant = "cards",
  title,
  onOpen,
  onOpenInTerminal,
  onShowAll,
  onColdArchive,
  onPlace: placeProp,
  onEvacuate: evacuateProp,
  evacuate,
  onCancelEvacuate,
  onBringBack,
  glow,
}: {
  cards: ChatCard[];
  /** The first session-list read has not settled; populated cards stay visible. */
  pending?: boolean;
  /// Cards in a grid, or one line per chat (the Threads and Console templates).
  variant?: "cards" | "list";
  /// The section's name; "Chats" when unset.
  title?: string;
  onOpen(sessionId: string): void;
  /// The card menu's Open in Terminal; omitted when the chat cannot open there.
  onOpenInTerminal?(sessionId: string): void;
  /// "All Chats >"; omitted when the page shows All chats itself.
  onShowAll?(): void;
  /// The card menu's Compress Chat and Decompress Chat (acpmux `_acpmux/cold_archive`): an acpmux chat's
  /// log goes into its cold archive, or comes back. Omitted where the page cannot ask acpmux.
  onColdArchive?(sessionId: string, archived: boolean): void;
  /// The card menu's Run in Cloud, Set to Auto and Bring Back Local: the chat's place (the app decides
  /// what a pick does now). Omitted where the page cannot ask the app.
  onPlace?(sessionId: string, mode: "local" | "cloud" | "auto"): void;
  /// The card menu's Evacuate This Chat to Cloud (`sessions`), and the list's Evacuate All Chats to Cloud
  /// (none): the chats move off this Mac. Omitted where the page cannot ask the app.
  onEvacuate?(sessions?: readonly string[]): void;
  /// The running Evacuate (`pane.tabState.evacuate`) and its Cancel: drawn under the header while chats move.
  evacuate?: EvacuateState;
  onCancelEvacuate?(): void;
  /// Bring Back to This Mac (the header's button, and the finished panel's): the Cloud chats, or `sessions`.
  onBringBack?(sessions?: readonly string[]): void;
  /// The home-card-glow experiment's arm (homeCardGlow.experiment.ts); unset reads the chosen arm.
  glow?: HomeCardGlowArm;
}) {
  const nt = useNt();
  // The place and Evacuate rows are the Cloud Toggle experiment's (hybrid/hybridModel.ts), off by default.
  const cloud = useExperimentSwitch(CLOUD_TOGGLE_SWITCH);
  const onPlace = cloud ? placeProp : undefined;
  const onEvacuate = cloud ? evacuateProp : undefined;
  const t = useT();
  const allChatsKey = useShortcut(SHORTCUT_ACTIONS.searchChats);
  // The tinted glow draws on the card grid only; the one-line list keeps its plain rows.
  const glowArm = variant === "cards" ? (glow ?? homeCardGlowArm()) : "off";
  const glowing = glowArm !== "off";
  const list = useRef<HTMLDivElement>(null);
  /// Parents whose child list is open; each starts collapsed.
  const [open, setOpen] = useState<ReadonlySet<string>>(() => new Set());
  const toggle = (id: string) =>
    setOpen((was) => {
      const next = new Set(was);
      if (!next.delete(id)) next.add(id);
      return next;
    });
  const row = (card: ChatCard, child: boolean) => (
    <button
      key={card.sessionId}
      type="button"
      className="nt-card"
      data-state={card.state}
      data-child={child ? "" : undefined}
      data-archived={card.archived ? "" : undefined}
      style={glowing ? ({ "--nt-card-tint": homeCardTint(card) } as CSSProperties) : undefined}
      aria-label={nt("card.open", { title: card.title })}
      {...pressToOpen(() => onOpen(card.sessionId))}
    >
      <span className="nt-card-meta">
        <AgentMark harness={card.harness} icon={card.icon} />
        <span className="nt-card-age">{card.age}</span>
        {card.archived && <span className="nt-card-badge">{nt("card.compressed")}</span>}
      </span>
      <span className="nt-card-title">{card.title}</span>
      {(card.state !== "idle" || card.message) && (
        <span className="nt-card-message">
          {card.state === "idle"
            ? card.message
            : card.state === "failed"
              ? t("header.failed")
              : nt(`card.${card.state}`)}
        </span>
      )}
    </button>
  );
  useListMotion(
    list,
    ".nt-card-host > .nt-card, .nt-card-family > .nt-card",
    // A chat keeps its row when acpmux's session takes its device chat's slot (one active chat).
    cards.map((card) => (card.chatId ? `chat:${card.chatId}` : card.sessionId)),
  );
  return (
    <section className="nt-chats" aria-label={nt("sections")}>
      <header className="nt-chats-head">
        <span className="nt-chats-tab is-selected">{title ?? nt("chats")}</span>
        {onEvacuate && (
          <span className="nt-chats-evac">
            <EvacuateControl
              part="head"
              {...(evacuate ? { state: evacuate } : {})}
              onEvacuate={onEvacuate}
              {...(onBringBack ? { onBringBack } : {})}
              onCancel={() => onCancelEvacuate?.()}
            />
          </span>
        )}
        {onShowAll && (
          <button type="button" className="nt-chats-all" onClick={() => onShowAll()}>
            {nt("allChats")}
            <ShortcutKeycaps shortcut={allChatsKey} />
            <svg viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">
              <path
                d="m6 3.5 4.5 4.5L6 12.5"
                fill="none"
                stroke="currentColor"
                strokeWidth="1.5"
                strokeLinecap="round"
              />
            </svg>
          </button>
        )}
      </header>
      {onEvacuate && evacuate && (
        <div className="nt-chats-evac-body">
          <EvacuateControl
            part="body"
            state={evacuate}
            onEvacuate={onEvacuate}
            {...(onBringBack ? { onBringBack } : {})}
            onCancel={() => onCancelEvacuate?.()}
          />
        </div>
      )}
      {cards.length === 0 && pending ? (
        <div className="nt-cards nt-cards-loading" data-variant={variant} aria-busy="true" aria-label={nt("chats")}>
          {Array.from({ length: 3 }, (_, index) => (
            <div key={index} className="nt-card" aria-hidden="true">
              <span className="nt-card-meta">
                <svg className="nt-card-placeholder nt-card-placeholder-icon" width="16" height="16" />
                <span className="nt-card-age nt-card-placeholder">&nbsp;</span>
              </span>
              <span className="nt-card-title nt-card-placeholder">&nbsp;</span>
              <span className="nt-card-message">
                <span className="nt-card-placeholder">&nbsp;</span>
              </span>
            </div>
          ))}
        </div>
      ) : cards.length === 0 ? (
        <p className="nt-chats-empty">{nt("noChats")}</p>
      ) : (
        <div ref={list} className="nt-cards" data-variant={variant} data-glow={glowing ? glowArm : undefined}>
          {cards.map((card) => (
            // Its right-click menu: Open, Open in Terminal (cx-2lm4), and an acpmux chat's Compress
            // Chat or Decompress Chat.
            <ContextMenu
              key={card.sessionId}
              className="nt-card-host"
              items={[
                { id: "open", label: nt("row.open"), onSelect: () => onOpen(card.sessionId) },
                ...(onOpenInTerminal && card.chatKey
                  ? [
                      {
                        id: "terminal",
                        label: t("shell.openInTerminal"),
                        onSelect: () => onOpenInTerminal(card.sessionId),
                      },
                    ]
                  : []),
                ...(onPlace && !card.chatKey
                  ? [
                      {
                        id: "place-cloud",
                        label: t("place.listCloud"),
                        separatorBefore: true,
                        onSelect: () => onPlace(card.sessionId, "cloud"),
                      },
                      { id: "place-auto", label: t("place.listAuto"), onSelect: () => onPlace(card.sessionId, "auto") },
                      {
                        id: "place-local",
                        label: t("place.listLocal"),
                        onSelect: () => onPlace(card.sessionId, "local"),
                      },
                    ]
                  : []),
                ...(onEvacuate && !card.chatKey
                  ? [
                      {
                        id: "evacuate-chat",
                        label: t("place.evacuateChat"),
                        onSelect: () => onEvacuate([card.sessionId]),
                      },
                      { id: "evacuate-all", label: t("place.evacuateAll"), onSelect: () => onEvacuate() },
                    ]
                  : []),
                ...(onColdArchive && !card.chatKey
                  ? [
                      {
                        id: "cold-archive",
                        label: nt(card.archived ? "card.decompressChat" : "card.compressChat"),
                        onSelect: () => onColdArchive(card.sessionId, !card.archived),
                      },
                    ]
                  : []),
              ]}
            >
              {/* The chats this chat's agent started, collapsed under it with their count (Leo
                  2026-10-14); a click lists them below it. */}
              {card.children && card.children.length > 0 ? (
                <div className="nt-card-family">
                  {row(card, false)}
                  <button
                    type="button"
                    className="nt-card-children-toggle"
                    aria-expanded={open.has(card.sessionId)}
                    aria-label={nt("card.children", { n: String(card.children.length) })}
                    onClick={() => toggle(card.sessionId)}
                  >
                    {card.children.length}
                  </button>
                  {open.has(card.sessionId) && (
                    <div className="nt-card-children">{card.children.map((child) => row(child, true))}</div>
                  )}
                </div>
              ) : (
                row(card, false)
              )}
            </ContextMenu>
          ))}
        </div>
      )}
    </section>
  );
}
