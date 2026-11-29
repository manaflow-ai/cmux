// Documents (People's side column, behind the `team-directory` experiment): RFD 0170's shared
// documents. The list is `_acpmux/team/docs`; one document is `_acpmux/team/doc`, opened with a
// presence lease and polled with the revision this view has, so an unchanged poll carries no body.
// Its suggestions, who is here, access requests and grants are acpmux's (cmux-team-messaging
// doc_store.rs), each with the actions the page says this viewer may take; this file keeps no rule
// of its own beyond which call a button sends.
import { useEffect, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { useT, type StringKey } from "../i18n";
import {
  docReason,
  readDoc,
  readDocs,
  type DocAnswer,
  type DocPage,
  type DocReason,
  type DocRole,
  type DocRow,
  type SuggestionRow,
} from "./sharedDocModel";

/// One `_acpmux/team/docs` or `_acpmux/team/doc` call (direct.ts `teamDirectory`).
export type DocLoad = (method: "docs" | "doc", params: Record<string, unknown>) => Promise<unknown>;

/// How often an open document asks again, and the lease it holds (doc_room.rs renews on each).
const POLL_MS = 4_000;
const LEASE_MS = 15_000;

const ROLE_KEY: Record<DocRole, StringKey> = {
  view: "teamDirectory.doc.role.view",
  suggest: "teamDirectory.doc.role.suggest",
  edit: "teamDirectory.doc.role.edit",
};
const REASON_KEY: Record<DocReason, StringKey> = {
  off: "teamDirectory.reason.off",
  notReady: "teamDirectory.reason.notReady",
  unknownViewer: "teamDirectory.reason.unknownViewer",
  notVisible: "teamDirectory.reason.notVisible",
  older: "teamDirectory.reason.older",
  failed: "teamDirectory.reason.failed",
  stale: "teamDirectory.doc.stalePage",
  refused: "teamDirectory.doc.refused",
};

const updateId = () => crypto.randomUUID();

function Reason({ reason }: { reason: DocReason }) {
  const t = useT();
  return (
    <p className="tdir-status" data-reason={reason}>
      {t(REASON_KEY[reason])}
    </p>
  );
}

function Suggestion({ s, act }: { s: SuggestionRow; act(action: Record<string, unknown>): void }) {
  const t = useT();
  const by = { suggestionId: s.id };
  return (
    <li className="tdoc-suggestion" data-stale={s.stale ? "" : undefined}>
      <div className="tdir-card-head">
        <span className="tdir-row-label">{s.authorName}</span>
        {s.stale && <span className="tdir-tag">{t("teamDirectory.doc.stale")}</span>}
        <span className="tdir-fill" />
        {s.canAccept && (
          <Button size="sm" variant="ghost" onClick={() => act({ action: "accept", updateId: updateId(), ...by })}>
            {t("teamDirectory.doc.accept")}
          </Button>
        )}
        {s.canReject && (
          <Button size="sm" variant="ghost" onClick={() => act({ action: "reject", updateId: updateId(), ...by })}>
            {t("teamDirectory.doc.reject")}
          </Button>
        )}
        {s.canWithdraw && (
          <Button size="sm" variant="ghost" onClick={() => act({ action: "withdraw", updateId: updateId(), ...by })}>
            {t("teamDirectory.doc.withdraw")}
          </Button>
        )}
      </div>
      <p className="tdoc-edit">
        {s.replaces && <del>{s.replaces}</del>}
        {s.edit.insert && <ins>{s.edit.insert}</ins>}
      </p>
    </li>
  );
}

function OpenDoc({ page, act }: { page: DocPage; act(action: Record<string, unknown>): void }) {
  const t = useT();
  return (
    <>
      <p className="tdir-row-detail">
        {t("teamDirectory.doc.by", { name: page.ownerName })} · {t(ROLE_KEY[page.role])}
        {page.rfdDraft && <span className="tdir-tag">{t("teamDirectory.doc.rfdDraft")}</span>}
      </p>
      {page.viewers.length > 0 && (
        <ul className="tdir-chips" aria-label={t("teamDirectory.doc.here")}>
          {page.viewers.map((v) => (
            <li key={v.principalId} className="tdir-chip">
              <span className="tdir-dot" data-status="active" />
              <span className="tdir-chip-name">{v.name}</span>
            </li>
          ))}
        </ul>
      )}
      <pre className="tdoc-body">{page.body}</pre>
      {page.prPlan && (
        <p className="tdir-quiet">{t("teamDirectory.doc.pr", { path: `${page.prPlan.repo}/${page.prPlan.path}` })}</p>
      )}
      <section className="tdir-section">
        <h3 className="tdir-heading">{t("teamDirectory.doc.suggestions")}</h3>
        {page.suggestions.length === 0 ? (
          <p className="tdir-quiet">{t("teamDirectory.doc.noSuggestions")}</p>
        ) : (
          <ul className="tdir-rows">
            {page.suggestions.map((s) => (
              <Suggestion key={s.id} s={s} act={act} />
            ))}
          </ul>
        )}
      </section>
      {page.requests.length > 0 && (
        <section className="tdir-section">
          <h3 className="tdir-heading">{t("teamDirectory.doc.requests")}</h3>
          <ul className="tdir-rows">
            {page.requests.map((r) => (
              <li key={r.principalId} className="tdir-row tdir-card-head">
                <span className="tdir-row-label">{r.name}</span>
                <span className="tdir-fill" />
                <Button
                  size="sm"
                  variant="ghost"
                  onClick={() => act({ action: "approve", updateId: updateId(), principalId: r.principalId })}
                >
                  {t("teamDirectory.doc.approve")}
                </Button>
                <Button
                  size="sm"
                  variant="ghost"
                  onClick={() => act({ action: "decline", principalId: r.principalId })}
                >
                  {t("teamDirectory.doc.decline")}
                </Button>
              </li>
            ))}
          </ul>
        </section>
      )}
      {page.grants.length > 0 && (
        <section className="tdir-section">
          <h3 className="tdir-heading">{t("teamDirectory.doc.access")}</h3>
          <ul className="tdir-rows">
            {page.grants.map((g) => (
              <li key={g.principalId} className="tdir-row tdir-card-head">
                <span className="tdir-row-label">{g.name}</span>
                <span className="tdir-row-detail">{t(ROLE_KEY[g.role])}</span>
                <span className="tdir-fill" />
                <Button
                  size="sm"
                  variant="ghost"
                  onClick={() => act({ action: "revoke", updateId: updateId(), principalId: g.principalId })}
                >
                  {t("teamDirectory.doc.revoke")}
                </Button>
              </li>
            ))}
          </ul>
        </section>
      )}
    </>
  );
}

type Held = { page?: DocAnswer };

/// Send one `team/doc` action and keep its page (a poll's page without a body keeps the last body).
function send(
  load: DocLoad,
  id: string,
  held: Held,
  action: Record<string, unknown>,
  setPage: (page: DocAnswer) => void,
  setReason: (reason: DocReason | undefined) => void,
): Promise<void> {
  return load("doc", { docId: id, action }).then(
    (value) => {
      const next = readDoc(value, held.page);
      if (!next) return setReason("failed");
      held.page = next;
      setPage(next);
      setReason(undefined);
    },
    (error: unknown) => setReason(docReason(error)),
  );
}

/// One document, held open with a lease while this card shows; it leaves on close.
function DocCard({ load, id, onClose }: { load: DocLoad; id: string; onClose(): void }) {
  const t = useT();
  const [page, setPage] = useState<DocAnswer | undefined>(undefined);
  const [reason, setReason] = useState<DocReason | undefined>(undefined);
  const held = useRef<Held>({});
  const connId = useRef(`pane-${updateId()}`);
  const loadRef = useRef(load);
  useEffect(() => {
    loadRef.current = load;
  });
  useEffect(() => {
    held.current = {};
    const conn = connId.current;
    const open = () => {
      const have = held.current.page;
      const known = have?.access === "open" && have.body !== undefined ? { knownRevision: have.revision } : {};
      void send(
        loadRef.current,
        id,
        held.current,
        { action: "open", connId: conn, leaseMs: LEASE_MS, ...known },
        setPage,
        setReason,
      );
    };
    open();
    const timer = setInterval(open, POLL_MS);
    return () => {
      clearInterval(timer);
      void loadRef.current("doc", { docId: id, action: { action: "leave", connId: conn } }).catch(() => undefined);
    };
  }, [id]);
  const act = (action: Record<string, unknown>) =>
    void send(loadRef.current, id, held.current, action, setPage, setReason);
  return (
    <article className="tdir-card tdoc" aria-label={page?.title ?? t("teamDirectory.doc.title")}>
      <header className="tdir-card-head">
        <h2 className="tdir-heading">{page?.title}</h2>
        <span className="tdir-fill" />
        <Button size="sm" variant="ghost" onClick={onClose}>
          {t("teamDirectory.session.close")}
        </Button>
      </header>
      {reason && <Reason reason={reason} />}
      {page?.access === "open" && <OpenDoc page={page} act={act} />}
      {page?.access === "locked" && (
        <div className="tdir-card-head">
          <p className="tdir-quiet">{t("teamDirectory.doc.locked")}</p>
          <span className="tdir-fill" />
          {page.requested ? (
            <span className="tdir-tag">{t("teamDirectory.doc.requested")}</span>
          ) : (
            page.canRequest && (
              <Button size="sm" variant="ghost" onClick={() => act({ action: "request" })}>
                {t("teamDirectory.doc.request")}
              </Button>
            )
          )}
        </div>
      )}
    </article>
  );
}

type Props = { load: DocLoad; initialDocId?: string };

/// The documents this viewer can read, and the one open.
export function SharedDocs({ load, initialDocId }: Props) {
  const t = useT();
  const [docs, setDocs] = useState<DocRow[] | undefined>(undefined);
  const [reason, setReason] = useState<DocReason | undefined>(undefined);
  const [open, setOpen] = useState<string | undefined>(initialDocId);
  const loadRef = useRef(load);
  useEffect(() => {
    loadRef.current = load;
  });
  useEffect(() => {
    let live = true;
    const read = () =>
      loadRef.current("docs", {}).then(
        (value) => {
          if (!live) return;
          const rows = readDocs(value);
          setDocs(rows);
          setReason(rows ? undefined : "failed");
        },
        (error: unknown) => {
          if (live) setReason(docReason(error));
        },
      );
    void read();
    const timer = setInterval(() => void read(), POLL_MS * 2);
    return () => {
      live = false;
      clearInterval(timer);
    };
  }, []);
  // Off, not ready or an older acpmux: People already says so above; no second line here.
  if (reason && reason !== "failed" && reason !== "refused" && reason !== "stale") return null;
  return (
    <>
      {open && <DocCard key={open} load={load} id={open} onClose={() => setOpen(undefined)} />}
      <section className="tdir-card tdoc-list">
        <h2 className="tdir-heading">{t("teamDirectory.doc.title")}</h2>
        {reason && <Reason reason={reason} />}
        {docs && docs.length === 0 && <p className="tdir-quiet">{t("teamDirectory.doc.none")}</p>}
        <ul className="tdir-rows">
          {docs?.map((d) => (
            <li key={d.id} className="tdir-row">
              <Button
                bare
                className="tdir-row-button"
                aria-current={d.id === open ? "true" : undefined}
                onClick={() => setOpen(d.id)}
              >
                <span className="tdir-row-label">{d.title}</span>
                <span className="tdir-row-detail">{t(ROLE_KEY[d.role])}</span>
                {d.pending > 0 && (
                  <Tooltip label={t("teamDirectory.doc.suggestions")}>
                    <span className="tdir-count">{d.pending}</span>
                  </Tooltip>
                )}
                {d.viewers > 0 && (
                  <Tooltip label={t("teamDirectory.doc.here")}>
                    <span className="tdir-count" data-tone="unread">
                      {d.viewers}
                    </span>
                  </Tooltip>
                )}
              </Button>
            </li>
          ))}
        </ul>
      </section>
    </>
  );
}
