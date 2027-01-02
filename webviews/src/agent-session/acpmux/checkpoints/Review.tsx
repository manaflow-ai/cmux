import { useEffect, useRef, useState } from "react";
import { useScrollEdges } from "../../../ui/scrollEdges";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { COPIED_MS } from "../conversation/copyButtonModel";
import type { Checkpoint, CheckpointList } from "./protocol";
import type { CheckpointStrings } from "./strings";
import "./styles.css";
import { intl } from "../../../ui/intl";

const EMPTY_PATHS: ReadonlySet<string> = new Set();

/** The checked list is the Create intent. All receipts and omissions come from the Git owner. */
export function CheckpointReview({
  list,
  record,
  busy,
  error,
  pending,
  strings: s,
  variant = "compact",
  onCreate,
  onRefresh,
  onCopy,
  onKeep,
  onRelease,
  onCancel,
  onRetry,
}: {
  list?: CheckpointList;
  record?: Checkpoint;
  busy?: string;
  error?: string;
  pending?: boolean;
  strings: CheckpointStrings;
  variant?: "compact" | "expanded";
  onCreate: (paths: string[]) => void;
  onRefresh: () => void;
  onCopy: (record: Checkpoint) => Promise<void>;
  onKeep: (record: Checkpoint) => void;
  onRelease: (record: Checkpoint, pinId: string) => void;
  onCancel: () => void;
  onRetry?: () => void;
}) {
  const [selection, setSelection] = useState<{ list: CheckpointList; paths: ReadonlySet<string> }>();
  const recordId = record?.checkpoint_id;
  const [trackedRecordId, setTrackedRecordId] = useState(recordId);
  const [copiedFor, setCopiedFor] = useState<string>();
  if (trackedRecordId !== recordId) {
    setTrackedRecordId(recordId);
    if (copiedFor !== undefined) setCopiedFor(undefined);
  }
  const copySeq = useRef(0);
  const copyCleanup = useRef<(() => void) | undefined>(undefined);
  useEffect(() => {
    return () => {
      copySeq.current += 1;
      copyCleanup.current?.();
      copyCleanup.current = undefined;
    };
  }, [recordId]);
  const candidateEdges = useScrollEdges();
  const skippedEdges = useScrollEdges();
  const candidates = list?.candidates ?? [];
  let hasEligible = false;
  let defaultSelected: Set<string> | undefined;
  const usesSelection = selection !== undefined && selection.list === list;
  for (let i = 0; i < candidates.length; i += 1) {
    const candidate = candidates[i]!;
    if (!candidate.eligible) continue;
    hasEligible = true;
    if (!usesSelection) {
      if (!defaultSelected) defaultSelected = new Set();
      defaultSelected.add(candidate.path);
    } else {
      break;
    }
  }
  const selected: ReadonlySet<string> = usesSelection ? selection.paths : (defaultSelected ?? EMPTY_PATHS);
  const toggle = (path: string) => {
    if (!list) return;
    const paths = new Set(selected);
    if (paths.has(path)) paths.delete(path);
    else paths.add(path);
    setSelection({ list, paths });
  };
  const reason = (code?: string) => {
    if (code === "ignored") return s.ignored;
    if (code === "not_selected") return s.notSelected;
    if (code === "excluded" || code === "credential_excluded") return s.excluded;
    if (code === "over_limit" || code === "too_large" || code === "file_too_large") return s.tooLarge;
    return s.unavailableFile;
  };
  const count = (value: number) => intl.NumberFormat().format(value);
  const date = (value: string) => {
    const timestamp = new Date(value);
    return Number.isFinite(timestamp.getTime())
      ? intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" }).format(timestamp)
      : s.unavailable;
  };
  const pins = record?.pins ?? [];
  const userPins =
    pins.length > 0
      ? pins.filter((pin) => !pin.pin_id.startsWith("handoff:") && !pin.pin_id.startsWith("restore:"))
      : pins;
  return (
    <section className="acpmux-checkpoint-review" data-variant={variant} aria-label={s.title}>
      <header>
        <strong>{s.title}</strong>
        <button type="button" onClick={onCancel}>
          {s.cancel}
        </button>
      </header>
      {record ? (
        <div className="acpmux-checkpoint-receipt">
          <p className="acpmux-checkpoint-fidelity" data-complete={record.complete}>
            {record.complete ? s.complete : s.partial}
          </p>
          <dl className="acpmux-checkpoint-facts">
            <div>
              <dt>{s.reference}</dt>
              <dd>
                <code>{record.ref}</code>
              </dd>
            </div>
            <div>
              <dt>{s.base}</dt>
              <dd>{record.base.head?.slice(0, 12) ?? s.noHead}</dd>
            </div>
            <div>
              <dt>{s.created}</dt>
              <dd>{date(record.created_at)}</dd>
            </div>
            <div>
              <dt>{s.included}</dt>
              <dd>{count(record.coverage.included)}</dd>
            </div>
            <div>
              <dt>{s.omitted}</dt>
              <dd>{count(record.coverage.omitted)}</dd>
            </div>
            <div>
              <dt>{s.unavailable}</dt>
              <dd>{count(record.coverage.unavailable)}</dd>
            </div>
            <div>
              <dt>{s.bytes}</dt>
              <dd>{count(record.bytes.logical)}</dd>
            </div>
            <div>
              <dt>{pins.length ? s.retained : s.expires}</dt>
              <dd>{pins.length ? s.pinned : record.expires_at ? date(record.expires_at) : s.unavailable}</dd>
            </div>
          </dl>
          {record.skipped_total > 0 && (
            <details open={variant === "expanded" || !record.complete}>
              <summary>
                {s.skipped} · {count(record.skipped_total)}
              </summary>
              <ul ref={skippedEdges} className="ui-scroll-edge-fade">
                {record.skipped.map((file, index) => (
                  <li key={`${file.path}:${index}`}>
                    <code>{file.path}</code>
                    <span>{reason(file.code)}</span>
                  </li>
                ))}
              </ul>
            </details>
          )}
          <div className="acpmux-checkpoint-actions">
            <button
              type="button"
              data-copy-state={copiedFor === record.checkpoint_id ? "copied" : "ready"}
              disabled={!!busy}
              onClick={() => {
                const checkpointId = record.checkpoint_id;
                const seq = ++copySeq.current;
                copyCleanup.current?.();
                copyCleanup.current = undefined;
                setCopiedFor(undefined);
                Promise.resolve()
                  .then(() => onCopy(record))
                  .then(
                    () => {
                      if (seq !== copySeq.current) return;
                      setCopiedFor(checkpointId);
                      const start = Date.now();
                      const dueAt = start + COPIED_MS;
                      let timer: ReturnType<typeof setTimeout> | undefined;
                      let done = false;
                      let unsubscribe = () => {};
                      const clear = () => {
                        if (timer !== undefined) {
                          clearTimeout(timer);
                          timer = undefined;
                        }
                      };
                      const finish = () => {
                        if (done) return;
                        done = true;
                        clear();
                        unsubscribe();
                        if (copyCleanup.current === cleanup) copyCleanup.current = undefined;
                        if (seq === copySeq.current) setCopiedFor(undefined);
                      };
                      const arm = (now: number) => {
                        if (done || timer !== undefined) return;
                        const left = dueAt - now;
                        if (left <= 0) {
                          finish();
                          return;
                        }
                        // timeout: reset Copied state on checkpoint reference; hibernates while hidden.
                        timer = setTimeout(() => {
                          timer = undefined;
                          finish();
                        }, left);
                      };
                      const cleanup = () => {
                        done = true;
                        clear();
                        unsubscribe();
                      };
                      copyCleanup.current = cleanup;
                      if (!isPageHidden()) arm(start);
                      if (!done) {
                        unsubscribe = onPageVisibilityChange((hidden) => {
                          if (done) return;
                          if (hidden) clear();
                          else arm(Date.now());
                        });
                      }
                    },
                    () => undefined,
                  );
              }}
            >
              {copiedFor === record.checkpoint_id ? s.copied : s.copyReference}
            </button>
            <button type="button" disabled={!!busy || !!pending || pins.length > 0} onClick={() => onKeep(record)}>
              {s.keep}
            </button>
            {userPins.map((pin) => (
              <button
                type="button"
                key={pin.pin_id}
                disabled={!!busy || !!pending}
                onClick={() => onRelease(record, pin.pin_id)}
              >
                {s.release}
              </button>
            ))}
          </div>
          {!pins.length && <p className="acpmux-checkpoint-hint">{s.manualRetention}</p>}
        </div>
      ) : (
        <form
          onSubmit={(event) => {
            event.preventDefault();
            if (list && !busy && !pending) onCreate([...selected]);
          }}
        >
          <fieldset disabled={!!busy || !!pending || !list}>
            <legend>{s.untracked}</legend>
            {list && !hasEligible && <p>{s.emptyUntracked}</p>}
            <ul ref={candidateEdges} className="acpmux-checkpoint-candidates ui-scroll-edge-fade">
              {candidates.map((candidate) => (
                <li key={candidate.path}>
                  <label>
                    <input
                      type="checkbox"
                      aria-label={candidate.path}
                      checked={candidate.eligible && selected.has(candidate.path)}
                      disabled={!candidate.eligible}
                      onChange={() => toggle(candidate.path)}
                    />
                    <code>{candidate.path}</code>
                  </label>
                  <span>{candidate.eligible ? count(candidate.bytes) : reason(candidate.reason)}</span>
                </li>
              ))}
            </ul>
          </fieldset>
          <div className="acpmux-checkpoint-actions">
            <button type="submit" disabled={!!busy || !!pending || !list}>
              {s.create}
            </button>
            <button type="button" disabled={!!busy || !!pending} onClick={onRefresh}>
              {s.refresh}
            </button>
          </div>
        </form>
      )}
      {busy && <output>{busy === "creating" ? s.creating : busy === "recovering" ? s.recovering : s.loading}</output>}
      {pending && !busy && onRetry && (
        <button type="button" onClick={onRetry}>
          {/* retry-prompt-ok: sends a saved create, keep or release again, a write to the repository's checkpoints. */}
          {s.retry}
        </button>
      )}
      {error && <p role="alert">{error}</p>}
    </section>
  );
}
