// The create sheet: name, memory (the plan's `memory_options_mb`; sizes in
// `locked_memory_options_mb` show disabled with the reason), source (base image or one of the team's
// snapshots, sent as `from_snapshot`; a snapshot list that failed is read again on its own, keeping
// the draft, and says so in one quiet line only once that lasts) and the plan's active machine limit
// as the backend reports it.
// The page never computes a limit: a refusal (`plan_required`, `quota_exceeded`, `size_locked`)
// shows as a sentence with "See plans". Create is a money op, so the host confirms it natively. The
// draft holds one idempotency key, so a double submit or a retry creates one machine. Plain Return
// submits and Escape closes; chords are ignored.
import { useRef, type KeyboardEvent } from "react";
import { useAutoRetry } from "../../agent-session/acpmux/autoRetry";
import type { Strings } from "../shared/i18n";
import { formatMegabytes, memoryChoices, plain } from "./model";
import { PlanNotice } from "./Notices";
import type { CloudState, CloudStore, CreateDraft } from "./store";
import { errorText, format, L } from "./strings";
import { DialogButton } from "../../ui/DialogButton";
import { Sheet } from "../../ui/Sheet";

const OFFER_LABEL = {
  delete: L.capDeleteAndCreate,
  archive: L.capArchiveAndCreate,
  pause: L.capPauseAndCreate,
} as const;

export function CreateSheet({
  store,
  state,
  draft,
  strings,
}: {
  store: CloudStore;
  state: CloudState;
  draft: CreateDraft;
  strings: Strings;
}) {
  const nameInputRef = useRef<HTMLInputElement | null>(null);
  const { t, language } = strings;
  const plan = state.plan;
  // A failed snapshot list is a read: asked again on its own, nothing to press.
  const snapshotsRetry = useAutoRetry(draft.snapshotsFailed, () => store.retrySnapshots());
  const choices = memoryChoices(plan);
  // A size is required; without a plan there is no size to offer.
  const canSubmit = !draft.submitting && !draft.waitingFor && draft.memoryMb !== undefined;
  const reached = !!plan && plan.usage.active >= plan.limits.max_active;
  // Each field takes plain Escape (close) and plain Return (create when ready).
  const onKeyDown = (event: KeyboardEvent<HTMLInputElement | HTMLSelectElement>) => {
    if (!plain(event) || event.shiftKey || event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (event.key === "Escape") store.closeCreate();
    else if (event.key === "Enter") {
      if (canSubmit) void store.submitCreate();
    } else return;
    event.preventDefault();
    event.stopPropagation();
  };
  return (
    <Sheet
      open
      onOpenChange={(open) => !open && store.closeCreate()}
      label={t(L.createSheetTitle)}
      side="top"
      initialFocus={nameInputRef}
      className="ui-glass ui-glass-floats cloud-create-sheet"
      backdropClassName="cloud-sheet-backdrop"
    >
      <h2 id="cloud-create-title" className="cloud-sheet-title">
        {t(L.createSheetTitle)}
      </h2>
      <label className="cloud-field">
        <span className="cloud-field-label">{t(L.createName)}</span>
        <input
          className="cloud-input cloud-create-name"
          type="text"
          value={draft.name}
          maxLength={80}
          placeholder={t(L.createNamePlaceholder)}
          disabled={draft.submitting}
          aria-label={t(L.createName)}
          ref={nameInputRef}
          onKeyDown={onKeyDown}
          onChange={(event) => store.updateDraft({ name: event.target.value })}
        />
      </label>
      {choices.length > 0 && (
        <fieldset className="cloud-field cloud-size-choices" disabled={draft.submitting}>
          <legend className="cloud-field-label">{t(L.createSize)}</legend>
          {choices.map(({ mb, allowed }) => (
            <label key={mb} className={`cloud-size-choice${allowed ? "" : " unavailable"}`}>
              <input
                type="radio"
                name="cloud-size"
                value={mb}
                checked={draft.memoryMb === mb}
                disabled={!allowed}
                aria-label={formatMegabytes(mb, t, language)}
                onKeyDown={onKeyDown}
                onChange={() => store.updateDraft({ memoryMb: mb })}
              />
              <span className="cloud-size-name">{formatMegabytes(mb, t, language)}</span>
              {!allowed && <span className="cloud-badge cloud-size-locked">{t(L.sizeNotInPlan)}</span>}
            </label>
          ))}
        </fieldset>
      )}
      <label className="cloud-field">
        <span className="cloud-field-label">{t(L.createSnapshot)}</span>
        <select
          className="cloud-input cloud-create-snapshot"
          value={draft.from_snapshot ?? ""}
          disabled={draft.submitting}
          onKeyDown={onKeyDown}
          onChange={(event) => store.updateDraft({ from_snapshot: event.target.value || undefined })}
        >
          <option value="">{t(L.createBaseImage)}</option>
          {draft.snapshots?.map((snapshot) => (
            <option key={snapshot.id} value={snapshot.id}>
              {snapshot.name || snapshot.id}
            </option>
          ))}
        </select>
      </label>
      {draft.snapshotsFailed && snapshotsRetry.stillTrying && (
        <p className="cloud-muted cloud-create-snapshots-failed">{t(L.createSnapshotsStillTrying)}</p>
      )}
      {plan && (
        <p className={`cloud-plan-limit${reached ? " reached" : ""}`}>
          {format(t(reached ? L.createLimitReached : L.createLimit), {
            used: plan.usage.active,
            limit: plan.limits.max_active,
            plan: plan.plan_id,
          })}
        </p>
      )}
      {draft.refusal && (
        <PlanNotice
          refusal={draft.refusal}
          strings={strings}
          onCheckout={(plan) => void store.checkoutPlan(plan)}
          paymentOff={state.paymentOff}
        />
      )}
      {draft.offer && !draft.waitingFor && (
        // At a machines cap: free the machine the platform names (or the oldest paused one), then create.
        // At the running-machines limit with nothing idle: pause the running one used longest ago.
        <p className="cloud-create-offer">
          <DialogButton
            dialogKey={null}
            className="cloud-button cloud-create-make-room"
            disabled={draft.submitting}
            onClick={() => void store.makeRoom()}
          >
            {format(t(OFFER_LABEL[draft.offer.kind]), {
              name: draft.offer.name,
            })}
          </DialogButton>
        </p>
      )}
      {draft.waitingFor && (
        <output className="cloud-muted cloud-create-waiting">
          {format(t(L.capWaiting), {
            name: state.machines.find((machine) => machine.id === draft.waitingFor)?.name ?? draft.waitingFor,
          })}
        </output>
      )}
      {draft.blocked === "no_snapshot_configured" && (
        <p className="cloud-sheet-error cloud-create-blocked" role="alert">
          {t(L.noSnapshotConfigured)}
        </p>
      )}
      {draft.error && (
        <p className="cloud-sheet-error" role="alert">
          {t(L.actionFailed)} <span className="cloud-error-detail">{errorText(draft.error, draft.errorCode, t)}</span>
        </p>
      )}
      <div className="cloud-sheet-actions">
        <DialogButton
          dialogKey="escape"
          className="cloud-button"
          disabled={draft.submitting}
          onClick={() => store.closeCreate()}
        >
          {t(L.cancel)}
        </DialogButton>
        <DialogButton
          dialogKey="return"
          className="cloud-button primary cloud-create-submit"
          aria-disabled={!canSubmit}
          onClick={() => canSubmit && void store.submitCreate()}
        >
          {t(draft.submitting ? L.createSubmitting : L.createSubmit)}
        </DialogButton>
      </div>
    </Sheet>
  );
}
