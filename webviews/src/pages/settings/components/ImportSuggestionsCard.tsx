// Settings › Import: import sources detected on this Mac (CmuxNextImportCards, `import_suggestions`
// in the host lists), grouped into actionable imports vs. sources cmux already reads automatically.
// Every button runs the catalog action `import.card {id, action}`.
import { Button } from "../../../ui/Button";
import { parseImportCards, type ImportCardButton, type ImportCardData } from "../../../ui/ImportCards";
import { deepEqual, useSettingsSelector, useStore } from "../context";
import { LOAD_FADE_CLASS, useLoadFade } from "../../../agent-session/shared/loadFade";
import { EmptyCallout } from "./EmptyCallout";
import { t } from "../strings";

const SYNCED_KINDS = new Set(["claudeCode", "codex", "ghostty"]);
const CHAT_HISTORY_KINDS = new Set(["claudeCode", "codex"]);
const EMPTY_SECONDARY: readonly ImportCardButton[] = [];
const OPEN_CHATS_PRIMARY: ImportCardButton = { action: "open", title: "Open Chats" };

function isSyncedSource(card: ImportCardData): boolean {
  return !card.requestedBy && SYNCED_KINDS.has(card.kind);
}

function visibleSecondaryActions(card: ImportCardData): readonly ImportCardButton[] {
  if (isSyncedSource(card) || card.secondary.length === 0) return EMPTY_SECONDARY;
  const secondary = card.secondary;
  let out: ImportCardButton[] | undefined;
  if (card.requestedBy) {
    for (let i = 0; i < secondary.length; i += 1) {
      const btn = secondary[i]!;
      if (btn.action === "dismiss" && btn.title !== "Dismiss") {
        if (!out) out = secondary.slice(0, i);
        out.push({ ...btn, title: "Dismiss" });
      } else if (out) {
        out.push(btn);
      }
    }
    return out ?? secondary;
  }
  for (let i = 0; i < secondary.length; i += 1) {
    const btn = secondary[i]!;
    if (btn.action === "dismiss" || btn.action === "restore") {
      if (!out) out = secondary.slice(0, i);
    } else if (out) {
      out.push(btn);
    }
  }
  return out ?? secondary;
}

function SyncedCheck() {
  return (
    <svg
      className="agent-tools-check"
      width="14"
      height="14"
      viewBox="0 0 13 13"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.7"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M2.5 6.8l2.5 2.5 5.5-5.5" />
    </svg>
  );
}

function ImportRow({ card, onAction }: { card: ImportCardData; onAction: (id: string, action: string) => void }) {
  const busy = card.state === "running";
  const synced = isSyncedSource(card);
  const isChatHistory = synced && CHAT_HISTORY_KINDS.has(card.kind);
  const secondary = visibleSecondaryActions(card);
  const primary = synced
    ? card.primary
      ? {
          action: card.primary.action,
          title: isChatHistory ? "Open Chats" : card.primary.title,
        }
      : isChatHistory
        ? OPEN_CHATS_PRIMARY
        : undefined
    : card.primary;
  const facts = card.kind === "ghostty" ? "" : card.facts;
  const description = isChatHistory ? "Indexed automatically and searchable in Chat Search." : card.benefit;
  const showJobStatus = !synced && Boolean(card.status);

  return (
    <article
      className="row accounts-row import-row"
      data-import-card={card.id}
      data-state={card.state}
      aria-busy={busy || undefined}
    >
      <div className="row-main import-row-main">
        <span className="accounts-service-icon import-row-icon" aria-hidden="true">
          {card.icon ? (
            <img className="import-row-img" src={card.icon} alt="" width={24} height={24} draggable={false} />
          ) : (
            <svg
              viewBox="0 0 18 18"
              width="20"
              height="20"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.45"
              strokeLinecap="round"
              strokeLinejoin="round"
            >
              <path d="M9 3v8m0 0-3-3m3 3 3-3M3.5 12v1.75A1.5 1.5 0 0 0 5 15.25h8a1.5 1.5 0 0 0 1.5-1.5V12" />
            </svg>
          )}
        </span>
        <div className="row-label">
          <div className="import-row-title-line">
            <span className="row-title">{card.title}</span>
            {facts && <span className="import-row-facts">{facts}</span>}
          </div>
          {card.reason && <div className="row-help import-row-reason">“{card.reason}”</div>}
          {description && <div className="row-help">{description}</div>}
          {!synced && card.progress !== undefined && (card.state === "running" || card.state === "paused") && (
            <progress
              className="import-row-progress"
              max={100}
              value={Math.round(card.progress * 100)}
              aria-label={card.status ?? card.title}
            />
          )}
          {showJobStatus && (
            <div
              className={card.state === "failed" ? "row-error import-row-status" : "row-help import-row-status"}
              role={card.state === "failed" ? "alert" : "status"}
            >
              {card.status}
            </div>
          )}
        </div>
        {(synced || primary || secondary.length > 0) && (
          <div className="row-control accounts-buttons import-row-actions">
            {synced && (
              <span className="agent-tools-status import-row-synced" data-status="success">
                <SyncedCheck />
                Synced
              </span>
            )}
            {secondary.map((btn) => (
              <Button
                key={btn.action}
                type="button"
                variant="ghost"
                size="sm"
                className="accounts-ghost-btn"
                data-action={btn.action}
                onClick={() => onAction(card.id, btn.action)}
              >
                {btn.title}
              </Button>
            ))}
            {primary && (
              <Button
                type="button"
                variant="subtle"
                size="sm"
                className="button"
                data-action={primary.action}
                onClick={() => onAction(card.id, primary.action)}
              >
                {primary.title}
              </Button>
            )}
          </div>
        )}
      </div>
    </article>
  );
}

type ImportSectionGroup = {
  id: string;
  title: string;
  description?: string;
  cards: ImportCardData[];
};

function groupImportCards(cards: ImportCardData[]): ImportSectionGroup[] {
  const requests: ImportCardData[] = [];
  const browsers: ImportCardData[] = [];
  const workspaces: ImportCardData[] = [];
  let hasThemes = false;
  // Other cmux builds on this Mac (`cmux import`): Import adds only; Replace Differing… asks natively first.
  const installs: ImportCardData[] = [];
  const synced: ImportCardData[] = [];

  for (let i = 0; i < cards.length; i += 1) {
    const card = cards[i]!;
    if (card.requestedBy) {
      requests.push(card);
    } else if (SYNCED_KINDS.has(card.kind)) {
      synced.push(card);
    } else if (card.kind === "cmuxInstall") {
      installs.push(card);
    } else if (card.kind === "browser") {
      browsers.push(card);
    } else {
      workspaces.push(card);
      if (card.kind === "iterm2") hasThemes = true;
    }
  }

  const groups: ImportSectionGroup[] = [];
  if (requests.length > 0) {
    groups.push({ id: "requests", title: "Requested by Chief", cards: requests });
  }
  if (browsers.length > 0) {
    groups.push({ id: "browsers", title: "Browsers", cards: browsers });
  }
  if (workspaces.length > 0) {
    groups.push({
      id: "workspaces",
      title: hasThemes ? "Workspaces & Themes" : "Workspaces",
      cards: workspaces,
    });
  }
  if (installs.length > 0) {
    groups.push({
      id: "installs",
      title: t("settingsPage.import.installs.title"),
      description: t("settingsPage.import.installs.description"),
      cards: installs,
    });
  }
  if (synced.length > 0) {
    groups.push({
      id: "synced",
      title: "Already in cmux",
      description: "cmux reads these automatically. Nothing to import.",
      cards: synced,
    });
  }
  return groups;
}

export function ImportSuggestionsCard() {
  const store = useStore();
  const importSuggestions = useSettingsSelector((state) => state.host?.import_suggestions, deepEqual);
  const list = parseImportCards(importSuggestions);
  // The card arrives with the host's lists: after a blank first paint it fades in (shared/loadFade.ts).
  const fade = useLoadFade(Boolean(list));
  if (!list) return null;
  const onAction = (id: string, action: string) => void store.runAction("import.card", { id, action });
  const groups = groupImportCards(list.cards);

  if (groups.length === 0) {
    return (
      <section
        className={fade ? `group ${LOAD_FADE_CLASS}` : "group"}
        data-card="importSuggestions"
        aria-label={list.title || undefined}
      >
        {list.title && <h3 className="group-title">{list.title}</h3>}
        <div className="rows">
          <div className="row row-callout">
            <EmptyCallout icon="download" body={list.empty} />
          </div>
        </div>
      </section>
    );
  }

  return (
    <div
      className={fade ? `import-groups ${LOAD_FADE_CLASS}` : "import-groups"}
      data-card="importSuggestions"
      aria-label={list.title || undefined}
    >
      {groups.map((group) => (
        <section key={group.id} className="group" data-import-group={group.id}>
          <h3 className="group-title">{group.title}</h3>
          {group.description && <p className="accounts-sec-desc import-group-desc">{group.description}</p>}
          <div className="rows">
            {group.cards.map((card) => (
              <ImportRow key={card.id} card={card} onAction={onAction} />
            ))}
          </div>
        </section>
      ))}
    </div>
  );
}
