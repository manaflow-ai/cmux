// The Cloud page (plans/cmux-next/cloud-app.md L7, cloud-parity.md "cmux-next UI mapping"). State
// lives in `CloudStore`; this file only renders it and turns plain keys and clicks into intents.
// Cmd and Ctrl chords never reach a page handler (`plain`): the app's key dispatcher owns them.
import { useMemo, useState, useSyncExternalStore } from "react";
import type { Strings } from "../shared/i18n";
import { useLasting, useLoadingShown } from "../../ui/lasting";
import { AccountPanel } from "./AccountPanel";
import { ArchiveList } from "./ArchiveList";
import { CreateSheet } from "./CreateSheet";
import { MachineDetailView } from "./MachineDetail";
import { MachineList } from "./MachineList";
import { MigrationBanner, PlanNotice, SpendCapBanner } from "./Notices";
import type { CloudStore } from "./store";
import { Storefront } from "./Storefront";
import { errorText, L } from "./strings";
import { StartTimings } from "./StartTimings";
import type { StartTraceSnapshot, StartTraceStore } from "./startTraceStore";
import { shownSurge } from "./surge";
import { SurgeCard } from "./SurgeCard";

const NO_TIMINGS: StartTraceSnapshot = { available: false, loading: false };
const noSubscribe = () => () => undefined;

export function CloudPage({
  store,
  strings,
  timings,
}: {
  store: CloudStore;
  strings: Strings;
  /** Cloud start timings (DEV and NIGHTLY): shown only once their first read answered. */
  timings?: StartTraceStore;
}) {
  const snap = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const timingsSnap = useSyncExternalStore(
    timings?.subscribe ?? noSubscribe,
    timings?.getSnapshot ?? (() => NO_TIMINGS),
  );
  const { t } = strings;
  // The near-cap banner's dismissal, kept across the storefront and the machine list (Notices.tsx).
  const [capNearHidden, setCapNearHidden] = useState(false);
  const capBannerProps = {
    hiddenNear: capNearHidden,
    onHideNear: () => setCapNearHidden(true),
  };
  // One set of row callbacks for the store's life: the machine rows' memo compares them.
  const machineActions = useMemo(
    () => ({
      onSelect: (id: string) => void store.select(id),
      onOpen: (id: string) => void store.connect(id),
      onPause: (id: string) => void store.pause(id),
      onResume: (id: string) => void store.resume(id),
      onKeep: (id: string, keep: boolean) => void store.keep(id, keep),
      onDismissNotice: (id: string, at: number) => store.dismissNotice(id, at),
    }),
    [store],
  );
  // Machines the page already shows (the kept list, or the owner's before the link dropped) stay on
  // screen through a drop or a failed read: the page says so in one line above them, never in their place.
  const known = !!snap.auth?.signedIn && snap.rows.length > 0;
  // The first read usually answers in well under a second: the page stays blank until then, and
  // says Loading… only once it lasts.
  const loading = !snap.auth || (snap.loading && snap.rows.length === 0);
  const loadingShown = useLoadingShown(loading);
  // A lost link or a failed page read is read again by the store on its own (store.ts
  // `readAgainLater`), so there is nothing to press: the page shows nothing while it recovers (a
  // launch, a daemon restart), and once that lasts the grace, one quiet line with no button. The
  // stretch holds across the store's attempts (`recovering`), so the line does not flash.
  const outage = snap.connection === "disconnected" || snap.connection === "failed" || (!!snap.recovering && loading);
  const outageLasting = useLasting(outage);
  const signedIn = !!snap.auth?.signedIn && snap.connection === "connected";
  // The start timings are a view only where the server serves them (DEV and NIGHTLY).
  const timingsShown = signedIn && !!timings && timingsSnap.available === true;
  const timingsView = timingsShown && snap.view === "timings";
  const storefront = signedIn && !timingsView && (snap.view === "get" || (!snap.loading && snap.rows.length === 0));
  const timingsSwitch = timingsShown ? (
    <button
      type="button"
      className="cloud-button cloud-view-switch cloud-timings-switch"
      aria-pressed={timingsView}
      onClick={() => {
        store.setView(timingsView ? "machines" : "timings");
        if (!timingsView) void timings!.refresh();
      }}
    >
      {t(L.timingsEntry)}
    </button>
  ) : null;
  // The header switches between the list and the storefront once the team has a machine.
  const viewSwitch =
    signedIn && snap.rows.length > 0 && !timingsView ? (
      <button
        type="button"
        className="cloud-button cloud-view-switch"
        onClick={() => store.setView(snap.view === "get" ? "machines" : "get")}
      >
        {t(snap.view === "get" ? L.storeYourMachines : L.storeBrowse)}
      </button>
    ) : null;
  const body = () => {
    if (outage && !known)
      return outageLasting ? (
        // The last failure's words stay reachable on hover, not as a second line.
        <div
          className="cloud-message cloud-still-trying"
          title={snap.error ? errorText(snap.error, snap.errorCode, t) : undefined}
        >
          <p>{t(L.stillTrying)}</p>
        </div>
      ) : null;
    // `!snap.auth` again so the rest of the body reads it as set.
    if (!snap.auth || loading)
      return loadingShown ? <div className="cloud-message cloud-loading">{t(L.loading)}</div> : null;
    if (timingsView) return <StartTimings store={timings!} strings={strings} />;
    // Signed out, with no machines yet, or at `#/get`: the storefront (Storefront.tsx).
    if (!snap.auth.signedIn || storefront)
      return (
        <>
          {snap.auth.signedIn && <SpendCapBanner state={snap} strings={strings} {...capBannerProps} />}
          {snap.refusal && (
            <PlanNotice
              refusal={snap.refusal}
              strings={strings}
              onDismiss={() => store.dismissError()}
              onCheckout={(plan) => void store.checkoutPlan(plan)}
              paymentOff={snap.paymentOff}
            />
          )}
          {snap.blocked === "no_snapshot_configured" && !snap.create?.blocked && (
            <div className="cloud-error cloud-blocked" role="alert">
              <span className="cloud-error-text">{t(L.noSnapshotConfigured)}</span>
              <button type="button" className="cloud-link-button" onClick={() => store.dismissError()}>
                {t(L.dismissError)}
              </button>
            </div>
          )}
          <Storefront store={store} state={snap} strings={strings} />
          {/* The last machine went to an archive: its Restore stays reachable from the storefront. */}
          {snap.auth.signedIn && snap.rows.length === 0 && (
            <ArchiveList
              archives={snap.archives}
              strings={strings}
              disabled={!signedIn}
              onRestore={(snapshot) => void store.restoreArchive(snapshot)}
            />
          )}
        </>
      );
    const selected = snap.rows.find((row) => row.id === snap.selection);
    return (
      <>
        {known && outageLasting && (
          <output
            className="cloud-error cloud-disconnected-line cloud-still-trying"
            title={snap.error ? errorText(snap.error, snap.errorCode, t) : undefined}
          >
            <span className="cloud-error-text">{t(L.stillTrying)}</span>
          </output>
        )}
        <SpendCapBanner state={snap} strings={strings} {...capBannerProps} />
        <MigrationBanner store={store} state={snap} strings={strings} />
        {snap.refusal && (
          <PlanNotice
            refusal={snap.refusal}
            strings={strings}
            onDismiss={() => store.dismissError()}
            onCheckout={(plan) => void store.checkoutPlan(plan)}
            paymentOff={snap.paymentOff}
          />
        )}
        {/* An open create sheet that says it itself takes it: one notice, not two. */}
        {snap.blocked === "no_snapshot_configured" && !snap.create?.blocked && (
          <div className="cloud-error cloud-blocked" role="alert">
            <span className="cloud-error-text">{t(L.noSnapshotConfigured)}</span>
            <button type="button" className="cloud-link-button" onClick={() => store.dismissError()}>
              {t(L.dismissError)}
            </button>
          </div>
        )}
        <div className={`cloud-body layout-${snap.layout}`}>
          <section className="cloud-machines" aria-label={t(L.machines)}>
            <div className="cloud-section-header">
              <h2 className="cloud-section-title">{t(L.machines)}</h2>
              <button type="button" className="cloud-button cloud-create-button" onClick={() => store.openCreate()}>
                {t(L.create)}
              </button>
            </div>
            <SurgeCard surge={shownSurge(snap.surge, snap.machines)} strings={strings} />
            <MachineList
              rows={snap.rows}
              layout={snap.layout}
              selection={snap.selection}
              strings={strings}
              dismissed={snap.dismissed}
              {...machineActions}
            />
            <ArchiveList
              archives={snap.archives}
              strings={strings}
              disabled={!signedIn}
              onRestore={(snapshot) => void store.restoreArchive(snapshot)}
            />
          </section>
          {selected?.machine && snap.detail?.machine === selected.id ? (
            <MachineDetailView
              key={selected.id}
              store={store}
              row={selected}
              detail={snap.detail}
              plan={snap.plan}
              migration={snap.migration}
              unavailable={snap.unavailable}
              transfers={snap.transfers}
              strings={strings}
            />
          ) : (
            <div className="cloud-message cloud-detail-placeholder">{t(L.selectMachine)}</div>
          )}
          <AccountPanel store={store} state={snap} strings={strings} />
        </div>
      </>
    );
  };
  return (
    <div className="cloud-page">
      <header className="cloud-header">
        <h1 className="cloud-title">{t(L.title)}</h1>
        {(viewSwitch || timingsSwitch) && (
          <span className="cloud-header-actions">
            {timingsSwitch}
            {viewSwitch}
          </span>
        )}
      </header>
      {snap.error && snap.connection !== "disconnected" && snap.connection !== "failed" && (
        <div className="cloud-error" role="alert">
          <span className="cloud-error-text">
            <span>{t(L.actionFailed)}</span>
            <span className="cloud-error-detail">{errorText(snap.error, snap.errorCode, t)}</span>
          </span>
          <button type="button" className="cloud-link-button" onClick={() => store.dismissError()}>
            {t(L.dismissError)}
          </button>
        </div>
      )}
      {body()}
      {snap.create && <CreateSheet store={store} state={snap} draft={snap.create} strings={strings} />}
    </div>
  );
}
