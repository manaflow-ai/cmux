import { useEffect, useRef, useState } from "react";
import { useT } from "../i18n";
import { intl } from "../../../ui/intl";
import { VirtualList } from "../../../ui/VirtualList";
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

/** First guess at a row's height; rows are measured once drawn. */
const ROW_ESTIMATE = 72;

function formatTime(createdAt: number): string {
  return intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" }).format(createdAt);
}

export function AskLedgerScreen({ load }: { load(): Promise<unknown> }) {
  const t = useT();
  const [entries, setEntries] = useState<AskLedgerEntry[]>();
  const [failed, setFailed] = useState(false);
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
        <VirtualList
          className="acpmux-ask-ledger-list"
          // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- VirtualList's role prop, its scroller is a div
          role="list"
          label={t("askLedger.title")}
          measureRows
          count={entries.length}
          estimateSize={() => ROW_ESTIMATE}
          itemKey={(index) => entries[index]!.id}
          renderRow={(index, style, measure) => {
            const entry = entries[index]!;
            return (
              <div
                key={entry.id}
                ref={measure}
                data-index={index}
                style={style}
                // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- a row of VirtualList's div scroller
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
