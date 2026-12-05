// People's Customize card and the `Open in cmux` card (RFD 0170 phase 4, behind the `team-directory`
// experiment). Customize draws acpmux's `_acpmux/team/customization` page (the choices in force, the
// readable spaces with their pins and notification, the agents with their labels and composer
// mode) and sends each change as one `_acpmux/team/customize` write, whose answer is the next page.
// The handoff card draws `_acpmux/team/handoff`'s answer for one Slack message: the cmux thread it
// opens, none yet, or cmux's own reply coming back (not imported again: the loop stop). Rust
// resolves, filters, bounds and refuses (settings.rs); choices never grant access or wake.
import { useEffect, useRef, useState } from "react";
import { Button } from "../../../../ui/Button";
import { Input } from "../../../../ui/Input";
import { Select } from "../../../../ui/Select";
import { useT, type StringKey } from "../../i18n";
import type { DirectoryLoad } from "../TeamDirectoryScreen";
import type { RefKey } from "../teamDirectoryModel";
import {
  editableScopes,
  readCustomization,
  readHandoff,
  settingsReason,
  togglePin,
  withLabel,
  type ComposeMode,
  type Customization,
  type CustomizationPage,
  type HandoffAnswer,
  type Notify,
  type Scope,
  type SettingsReason,
  type SlackMessage,
} from "./teamSettingsModel";
import "./teamSettings.css";

const REASON_KEY: Record<SettingsReason, StringKey> = {
  off: "teamDirectory.reason.off",
  notReady: "teamDirectory.reason.notReady",
  unknownViewer: "teamDirectory.reason.unknownViewer",
  notVisible: "teamDirectory.reason.notVisible",
  older: "teamDirectory.reason.older",
  failed: "teamDirectory.reason.failed",
  notAdmin: "teamDirectory.custom.adminOnly",
  personOnly: "teamDirectory.custom.personOnly",
  refused: "teamDirectory.custom.refused",
};
const NOTIFY: { value: Notify; key: StringKey }[] = [
  { value: "inbox", key: "teamDirectory.custom.notify.inbox" },
  { value: "digest", key: "teamDirectory.custom.notify.digest" },
  { value: "muted", key: "teamDirectory.custom.notify.muted" },
];
const COMPOSE: { value: ComposeMode; key: StringKey }[] = [
  { value: "fyi", key: "teamDirectory.mode.fyi" },
  { value: "ask", key: "teamDirectory.mode.ask" },
  { value: "wake", key: "teamDirectory.mode.wake" },
];

const NOTIFY_KEY = Object.fromEntries(NOTIFY.map((n) => [n.value, n.key])) as Record<Notify, StringKey>;
const MODE_KEY = Object.fromEntries(COMPOSE.map((m) => [m.value, m.key])) as Record<ComposeMode, StringKey>;

type PanelState = { page?: CustomizationPage; reason?: SettingsReason; saving: boolean };

/// The page for `teamId` (unset: the current team), and a write that replaces it with the answer.
function useCustomization(load: DirectoryLoad, teamId: string | undefined) {
  const [state, setState] = useState<PanelState>({ saving: false });
  const loadRef = useRef(load);
  useEffect(() => {
    loadRef.current = load;
  });
  useEffect(() => {
    let live = true;
    loadRef.current("customization", teamId ? { teamId } : {}).then(
      (value) => {
        if (!live) return;
        const page = readCustomization(value);
        setState(page ? { page, saving: false } : { reason: "failed", saving: false });
      },
      (error: unknown) => {
        if (live) setState({ reason: settingsReason(error), saving: false });
      },
    );
    return () => {
      live = false;
    };
  }, [teamId]);
  const write = (scope: Scope, customization: Customization) => {
    const team = state.page?.teamId ?? teamId;
    setState((s) => ({ ...s, saving: true }));
    loadRef.current("customize", { scope, customization, ...(team ? { teamId: team } : {}) }).then(
      (value) => {
        const page = readCustomization(value);
        setState((s) => (page ? { page, saving: false } : { ...s, reason: "failed", saving: false }));
      },
      // A refused write keeps the page it was made on and says why beside it.
      (error: unknown) => setState((s) => ({ ...s, reason: settingsReason(error), saving: false })),
    );
  };
  return { ...state, write };
}

function LabelField({ handle, value, onCommit }: { handle: string; value: string; onCommit(label: string): void }) {
  const t = useT();
  const [draft, setDraft] = useState(value);
  useEffect(() => setDraft(value), [value]);
  return (
    <Input
      size="sm"
      className="tset-label"
      value={draft}
      placeholder={t("teamDirectory.custom.label", { handle })}
      aria-label={t("teamDirectory.custom.label", { handle })}
      onChange={(event) => setDraft(event.currentTarget.value)}
      onBlur={() => draft !== value && onCommit(draft)}
      onKeyDown={(event) => event.key === "Enter" && event.currentTarget.blur()}
    />
  );
}

export function TeamSettingsPanel({
  load,
  teamId,
  initialScope,
  onClose,
}: {
  load: DirectoryLoad;
  teamId?: string;
  initialScope?: Scope;
  onClose?(): void;
}) {
  const t = useT();
  const { page, reason, saving, write } = useCustomization(load, teamId);
  const scopes = page ? editableScopes(page) : [];
  const [picked, setPicked] = useState<Scope | undefined>(initialScope);
  const scope = picked && scopes.includes(picked) ? picked : scopes[0];
  const stored = page && scope ? ((scope === "team" ? page.team : page.person) ?? {}) : {};
  return (
    <article
      className="tdir-card tset"
      aria-label={t("teamDirectory.custom.open")}
      data-saving={saving ? "" : undefined}
    >
      <header className="tdir-card-head">
        <h2 className="tdir-heading">{t("teamDirectory.custom.open")}</h2>
        <span className="tdir-fill" />
        {scopes.length > 1 && (
          <ul className="tdir-teams" aria-label={t("teamDirectory.custom.open")}>
            {scopes.map((s) => (
              <li key={s}>
                <Button
                  bare
                  className="tdir-team"
                  aria-current={s === scope ? "true" : undefined}
                  onClick={() => setPicked(s)}
                >
                  {t(s === "team" ? "teamDirectory.custom.scope.team" : "teamDirectory.custom.scope.person")}
                </Button>
              </li>
            ))}
          </ul>
        )}
        {onClose && (
          <Button size="sm" variant="ghost" onClick={onClose}>
            {t("teamDirectory.session.close")}
          </Button>
        )}
      </header>
      {reason && (
        <p className="tdir-status" data-reason={reason}>
          {t(REASON_KEY[reason])}
        </p>
      )}
      {page && (
        <>
          {!scope && <p className="tdir-quiet">{t("teamDirectory.custom.personOnly")}</p>}
          <div className="tset-fields">
            <span className="tset-field-name">{t("teamDirectory.custom.notify")}</span>
            <Select
              value={stored.notify ?? page.effective.notify}
              label={t("teamDirectory.custom.notify")}
              disabled={!scope || saving}
              closeOnPick
              options={NOTIFY.map((n) => ({ value: n.value, label: t(n.key) }))}
              onChange={(value) => scope && write(scope, { ...stored, notify: value as Notify })}
            />
            <span className="tset-field-name">{t("teamDirectory.custom.compose")}</span>
            <Select
              value={stored.composeMode ?? page.effective.composeMode}
              label={t("teamDirectory.custom.compose")}
              disabled={!scope || saving}
              closeOnPick
              options={COMPOSE.map((m) => ({ value: m.value, label: t(m.key) }))}
              onChange={(value) => scope && write(scope, { ...stored, composeMode: value as ComposeMode })}
            />
          </div>
          <p className="tdir-quiet">{t("teamDirectory.custom.wakeNote")}</p>
          {page.spaces.length > 0 && (
            <section className="tdir-section">
              <h3 className="tdir-heading">{t("teamDirectory.custom.spaces")}</h3>
              <ul className="tdir-rows">
                {page.spaces.map((space) => (
                  <li key={space.id} className="tdir-row">
                    <div className="tdir-row-button">
                      <span className="tdir-row-label">{space.title}</span>
                      <span className="tdir-tag">{t(NOTIFY_KEY[space.notify])}</span>
                      <Button
                        size="sm"
                        variant="ghost"
                        aria-pressed={space.pinned}
                        disabled={!scope || saving}
                        onClick={() => scope && write(scope, togglePin(page, scope, space.id))}
                      >
                        {t("teamDirectory.custom.pin")}
                      </Button>
                    </div>
                  </li>
                ))}
              </ul>
            </section>
          )}
          {page.agents.length > 0 && (
            <section className="tdir-section">
              <h3 className="tdir-heading">{t("teamDirectory.custom.agents")}</h3>
              <ul className="tdir-rows">
                {page.agents.map((agent) => (
                  <li key={agent.id} className="tdir-row">
                    <div className="tdir-row-button">
                      <span className="tdir-row-label">@{agent.handle}</span>
                      <span className="tdir-tag" data-mode={agent.composeMode}>
                        {t(MODE_KEY[agent.composeMode])}
                      </span>
                      {scope ? (
                        <LabelField
                          handle={agent.handle}
                          value={stored.agentLabels?.[agent.id] ?? ""}
                          onCommit={(label) => write(scope, withLabel(page, scope, agent.id, label))}
                        />
                      ) : (
                        agent.label && <span className="tdir-row-detail">{agent.label}</span>
                      )}
                    </div>
                  </li>
                ))}
              </ul>
            </section>
          )}
          {page.truncated && <p className="tdir-quiet">{t("teamDirectory.custom.truncated")}</p>}
        </>
      )}
    </article>
  );
}

const HANDOFF_KEY: Record<Exclude<HandoffAnswer["handoff"], "open">, StringKey> = {
  unbound: "teamDirectory.handoff.unbound",
  echo: "teamDirectory.handoff.echo",
  invalid: "teamDirectory.handoff.invalid",
};

/// `Open in cmux` for one Slack message: what acpmux's handoff answers for it, and Open thread when
/// it names a cmux thread the viewer may read.
export function SlackHandoffCard({
  load,
  message,
  openRef,
}: {
  load: DirectoryLoad;
  message: SlackMessage;
  openRef?(key: RefKey): void;
}) {
  const t = useT();
  const [state, setState] = useState<{ answer?: HandoffAnswer; reason?: SettingsReason }>({});
  const loadRef = useRef(load);
  useEffect(() => {
    loadRef.current = load;
  });
  const key = JSON.stringify(message);
  useEffect(() => {
    let live = true;
    loadRef.current("handoff", { op: "open", message: JSON.parse(key) as SlackMessage }).then(
      (value) => {
        if (!live) return;
        const answer = readHandoff(value);
        setState(answer ? { answer } : { reason: "failed" });
      },
      (error: unknown) => {
        if (live) setState({ reason: settingsReason(error) });
      },
    );
    return () => {
      live = false;
    };
  }, [key]);
  const answer = state.answer;
  return (
    <article
      className="tdir-card tset-handoff"
      aria-label={t("teamDirectory.handoff.title")}
      data-handoff={answer?.handoff}
    >
      <header className="tdir-card-head">
        <h2 className="tdir-heading">{t("teamDirectory.handoff.title")}</h2>
        <span className="tdir-row-detail">#{message.channel}</span>
        <span className="tdir-fill" />
        {answer?.handoff === "open" && answer.readable !== false && openRef && (
          <Button size="sm" variant="ghost" onClick={() => openRef(answer.thread)}>
            {t("teamDirectory.handoff.openThread")}
          </Button>
        )}
      </header>
      {state.reason ? (
        <p className="tdir-status" data-reason={state.reason}>
          {t(REASON_KEY[state.reason])}
        </p>
      ) : answer?.handoff === "open" ? (
        answer.readable === false ? (
          <p className="tdir-quiet">{t("teamDirectory.handoff.unreadable")}</p>
        ) : (
          <p className="tdir-row-detail tset-ref">{answer.thread.id}</p>
        )
      ) : answer ? (
        <p className="tdir-quiet">{t(HANDOFF_KEY[answer.handoff])}</p>
      ) : null}
    </article>
  );
}
