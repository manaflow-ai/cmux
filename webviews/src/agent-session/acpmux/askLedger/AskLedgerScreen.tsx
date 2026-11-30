import { useEffect, useRef, useState } from "react";
import { intl } from "../../../ui/intl";
import { VirtualList } from "../../../ui/VirtualList";
import { useT } from "../i18n";
import "./askLedger.css";

type AskLedgerEntry = {
  id: string;
  text: string;
  createdAt: number;
  harness: string;
  sessionId: string;
  host: string;
  truncated: boolean;
};

/** A one-line ask with its meta line, before the row is measured. */
const ROW_ESTIMATE = 76;

function formatTime(createdAt: number): string {
  return intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" }).format(createdAt);
}

export function AskLedgerScreen({ load }: { load(): Promise<unknown> }) {
  const t = useT();
  const [entries, setEntries] = useState<AskLedgerEntry[]>();
  const [failed, setFailed] = useState(false);
  // The page loads once, on mount, with the loader it mounted with.
  const loadRef = useRef(load);
  useEffect(() => {
    let active = true;
    void loadRef.current().then(
      (reply) => {
        if (!active) return;
        const rows = (reply as { entries?: AskLedgerEntry[] } | null)?.entries;
        if (Array.isArray(rows)) setEntries(rows);
        else setFailed(true);
      },
      () => {
        if (active) setFailed(true);
      },
    );
    return () => {
      active = false;
    };
  }, []);
  return (
    <section className="acpmux-ask-ledger" aria-labelledby="acpmux-ask-ledger-title">
      <h2 id="acpmux-ask-ledger-title" className="acpmux-ask-ledger-title">
        {t("askLedger.title")}
      </h2>
      <p className="acpmux-ask-ledger-empty">{t("askLedger.scope")}</p>
      {failed ? (
        <p role="alert">{t("askLedger.failed")}</p>
      ) : !entries ? (
        <p>{t("ledger.loading")}</p>
      ) : entries.length === 0 ? (
        <p className="acpmux-ask-ledger-empty">{t("askLedger.empty")}</p>
      ) : (
        // Only rows in and near view mount; each sizes to its text once drawn.
        <VirtualList
          className="acpmux-ask-ledger-list"
          // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- VirtualList draws its own element and takes the role
          role="list"
          label={t("askLedger.title")}
          count={entries.length}
          estimateSize={() => ROW_ESTIMATE}
          measureRows
          itemKey={(index) => entries[index]!.id}
          overscan={8}
          renderRow={(index, style, measure) => {
            const entry = entries[index]!;
            return (
              <div
                key={entry.id}
                ref={measure}
                data-index={index}
                style={style}
                // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a positioned row inside VirtualList's div
                role="listitem"
                className="acpmux-ask-ledger-row"
              >
                <p className="acpmux-ask-ledger-text">
                  {entry.text}
                  {entry.truncated && "…"}
                </p>
                <p className="acpmux-ask-ledger-meta">
                  <time dateTime={new Date(entry.createdAt).toISOString()}>{formatTime(entry.createdAt)}</time>
                  {entry.harness && <span>{entry.harness}</span>}
                  {entry.sessionId && <span>{entry.sessionId}</span>}
                  <span>{entry.host}</span>
                </p>
              </div>
            );
          }}
        />
      )}
    </section>
  );
}
