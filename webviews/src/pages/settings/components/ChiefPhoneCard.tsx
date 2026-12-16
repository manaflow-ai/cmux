// Settings > Chief > Phone Number (plans/cmux-next/chief-phone-call-DESIGN.md 5): the Chief's own phone number.
// The owner calls it from their phone and talks with the Chief on this Mac. The mobile service owns the number,
// the owner check, voicemail and the recent calls (`/v1/me/chief-phone*`); the app relays them as
// `cmux.settings.chiefPhone.state` and `.run` (SettingsChiefPhone.swift), and refuses a gesture that is not the
// person's own click. Not a schema setting: account state on the server, so no palette, CLI or agent surface.
// Reads on mount and when the window regains focus; never polls, except every 5 s while a verify code is live.
// The text link to the Chief (ChiefContactSheet) is a separate feature and stays separate.
import { useEffect, useId, useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { Switch } from "../../../ui/Switch";
import { intl } from "../../../ui/intl";
import { useStore, useSettingsSelector } from "../context";
import {
  CHIEF_PHONE_SIGNED_OUT,
  callLength,
  chiefPhoneError,
  chiefPhoneView,
  displayNumber,
  ownerNumber,
} from "../chiefPhone";
import type { ChiefPhoneCall, ChiefPhoneRun, ChiefPhoneState } from "../ops";
import { settingsKeys } from "../queries";
import { locale, t } from "../strings";
import "../chiefPhone.css";

const CHIEF_PHONE_KEY = [...settingsKeys.all, "chiefPhone"] as const;
const VERIFY_POLL_MS = 5_000;

export function ChiefPhoneCard() {
  const store = useStore();
  const accounts = useSettingsSelector((state) => state.accounts);
  const explicitlySignedOut = Boolean(accounts?.cmux?.buttons.some((button) => button.id === "cmux.signIn"));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [confirmRelease, setConfirmRelease] = useState(false);
  const [now, setNow] = useState(() => Date.now());
  const query = useQuery(
    {
      queryKey: CHIEF_PHONE_KEY,
      queryFn: async () => {
        const reply = await store.chiefPhoneState();
        if (!reply.ok) throw new Error(reply.error.code);
        return reply.value;
      },
      enabled: !explicitlySignedOut,
      staleTime: 30_000,
      retry: false,
      // Only while a code is live: the owner's call from their phone finishes the check on the server.
      refetchInterval: (q) =>
        q.state.data && chiefPhoneView(q.state.data, {}, Date.now()).polling ? VERIFY_POLL_MS : false,
    },
    store.queryClient,
  );
  const refetch = query.refetch;
  useEffect(() => {
    if (explicitlySignedOut) return;
    const focused = () => {
      if (document.visibilityState === "visible") void refetch();
    };
    window.addEventListener("focus", focused);
    document.addEventListener("visibilitychange", focused);
    return () => {
      window.removeEventListener("focus", focused);
      document.removeEventListener("visibilitychange", focused);
    };
  }, [explicitlySignedOut, refetch]);
  // The clock the code's expiry is read against moves with each read.
  useEffect(() => setNow(Date.now()), [query.dataUpdatedAt]);

  const run = (gesture: ChiefPhoneRun) => {
    if (busy) return;
    setBusy(true);
    setError(null);
    void store
      .runChiefPhone(gesture)
      .then((reply) => {
        if (!reply.ok) return setError(chiefPhoneError(reply.error.code));
        if (reply.value.state) store.queryClient.setQueryData(CHIEF_PHONE_KEY, reply.value.state);
        else void refetch();
        if (!reply.value.ok) setError(chiefPhoneError(reply.value.error?.code));
      })
      .finally(() => setBusy(false));
  };

  const signedOut = explicitlySignedOut || (query.isError && CHIEF_PHONE_SIGNED_OUT.test(query.error.message));
  return (
    <ChiefPhoneCardView
      state={explicitlySignedOut ? null : (query.data ?? null)}
      failed={query.isError}
      signedOut={signedOut}
      loading={!explicitlySignedOut && query.isFetching}
      busy={busy}
      error={error}
      now={now}
      confirmRelease={confirmRelease}
      onConfirmRelease={setConfirmRelease}
      onRetry={() => void refetch()}
      onRun={(gesture) => {
        if (gesture.action === "release") setConfirmRelease(false);
        run(gesture);
      }}
      onCopy={(text) => store.copy(text)}
    />
  );
}

export type ChiefPhoneCardViewProps = {
  state: ChiefPhoneState | null;
  failed?: boolean;
  signedOut?: boolean;
  loading?: boolean;
  busy?: boolean;
  /** A catalog key: the last gesture's refusal. */
  error?: string | null;
  /** The clock (ms) the verify code's expiry is read against. */
  now: number;
  /** The inline "Release this number?" is open. */
  confirmRelease?: boolean;
  onConfirmRelease(open: boolean): void;
  onRetry(): void;
  onRun(gesture: ChiefPhoneRun): void;
  onCopy(text: string): Promise<void> | void;
};

/** The card itself: a dumb renderer of the service's state (the gallery draws it with fixtures). */
export function ChiefPhoneCardView({
  state,
  failed = false,
  signedOut = false,
  loading = false,
  busy = false,
  error = null,
  now,
  confirmRelease = false,
  onConfirmRelease,
  onRetry,
  onRun,
  onCopy,
}: ChiefPhoneCardViewProps) {
  const view = chiefPhoneView(state, { failed, signedOut }, now);
  const titleId = useId();
  const body = (() => {
    switch (view.stage) {
      case "signedOut":
        return <Line text={t("settingsPage.chiefPhone.signedOut")} attr="signed-out" />;
      case "loading":
        return <Line text={t("settingsPage.chiefPhone.loading")} attr="loading" />;
      case "loadFailed":
        return (
          <div className="row settings-error-row" data-chief-phone="load-failed">
            <p className="row-error" role="alert">
              {t("settingsPage.chiefPhone.loadFailed")}
            </p>
            <Button size="sm" disabled={loading} onClick={onRetry}>
              {t("settingsPage.chiefPhone.retry")}
            </Button>
          </div>
        );
      case "notConfigured":
        return <Line text={t("settingsPage.chiefPhone.notConfigured")} attr="not-configured" />;
      case "off":
      case "provisioning":
        return (
          <div className="row" data-chief-phone={view.stage}>
            <div className="row-main">
              <div className="row-label">
                <div className="row-help chief-phone-wrap">{t("settingsPage.chiefPhone.intro")}</div>
              </div>
              <span className="row-control">
                <Button
                  size="sm"
                  variant="solid"
                  data-chief-phone-action="provision"
                  disabled={busy || view.stage === "provisioning"}
                  onClick={() => onRun({ action: "provision" })}
                >
                  {view.stage === "provisioning" || busy
                    ? t("settingsPage.chiefPhone.provisioning")
                    : t("settingsPage.chiefPhone.getNumber")}
                </Button>
              </span>
            </div>
          </div>
        );
      default:
        return null;
    }
  })();
  return (
    <section
      className="group chief-phone-card"
      data-card="chiefPhone"
      data-chief-phone-stage={view.stage}
      aria-labelledby={titleId}
      aria-busy={loading || busy}
    >
      <h3 className="group-title" id={titleId}>
        {t("settingsPage.chiefPhone.title")}
      </h3>
      <div className="rows">
        {body ?? (
          <NumberRows
            state={state!}
            view={view}
            busy={busy}
            confirmRelease={confirmRelease}
            onConfirmRelease={onConfirmRelease}
            onRun={onRun}
            onCopy={onCopy}
          />
        )}
        {error && (
          <div className="row">
            <p className="row-error m-0" role="alert" data-chief-phone-error="">
              {t(error)}
            </p>
          </div>
        )}
        {view.stage !== "signedOut" && view.stage !== "notConfigured" && (
          <div className="row">
            <p className="row-help m-0 chief-phone-wrap" data-chief-phone-privacy="">
              {t("settingsPage.chiefPhone.privacy")}
            </p>
          </div>
        )}
      </div>
    </section>
  );
}

function Line({ text, attr }: { text: string; attr: string }) {
  return (
    <div className="row" data-chief-phone={attr}>
      <p className="row-help m-0 chief-phone-wrap">{text}</p>
    </div>
  );
}

function NumberRows({
  state,
  view,
  busy,
  confirmRelease,
  onConfirmRelease,
  onRun,
  onCopy,
}: {
  state: ChiefPhoneState;
  view: ReturnType<typeof chiefPhoneView>;
  busy: boolean;
  confirmRelease: boolean;
  onConfirmRelease(open: boolean): void;
  onRun(gesture: ChiefPhoneRun): void;
  onCopy(text: string): Promise<void> | void;
}) {
  const number = state.number ?? "";
  const shown = displayNumber(number);
  const [copied, setCopied] = useState(false);
  const takingId = useId();
  return (
    <>
      <div className="row" data-chief-phone="number">
        <div className="row-main">
          <div className="row-label">
            <div className="row-help">{t("settingsPage.chiefPhone.number")}</div>
            <div className="row-title chief-phone-number selectable" data-chief-phone-number={number}>
              {shown}
            </div>
          </div>
          <span className="row-control">
            <Button
              size="sm"
              data-chief-phone-action="copy"
              onClick={() => void Promise.resolve(onCopy(number)).then(() => setCopied(true))}
            >
              {copied ? t("settingsPage.chiefPhone.copied") : t("settingsPage.chiefPhone.copy")}
            </Button>
          </span>
        </div>
      </div>
      <div className="row" data-chief-phone="taking-calls">
        <div className="row-main">
          <div className="row-label">
            <div className="row-title" id={takingId}>
              {t("settingsPage.chiefPhone.takingCalls")}
            </div>
            {view.stage === "paused" && (
              <div className="row-help chief-phone-wrap">{t("settingsPage.chiefPhone.pausedHelp")}</div>
            )}
          </div>
          <span className="row-control">
            <Switch
              aria-labelledby={takingId}
              checked={view.stage === "active"}
              disabled={busy}
              data-chief-phone-action="pause"
              onCheckedChange={(on) => onRun({ action: on ? "resume" : "pause" })}
            />
          </span>
        </div>
      </div>
      <OwnerRow state={state} view={view} busy={busy} onRun={onRun} />
      <div className="row" data-chief-phone="mac" data-chief-phone-mac={view.mac ?? ""}>
        <div className="flex items-center gap-2">
          <span className="chief-phone-dot" data-on={view.mac === "online" ? "" : undefined} aria-hidden="true" />
          <span className="row-help">
            {view.mac === "online" ? t("settingsPage.chiefPhone.macOnline") : t("settingsPage.chiefPhone.macOffline")}
          </span>
        </div>
      </div>
      {view.voicemailWaiting > 0 && (
        <div className="row" data-chief-phone="voicemail">
          <div className="flex items-center justify-between gap-4">
            <span>{t("settingsPage.chiefPhone.voicemail")}</span>
            <span className="row-help tabular-nums">{intl.NumberFormat(locale()).format(view.voicemailWaiting)}</span>
          </div>
        </div>
      )}
      {state.recent.length > 0 && <RecentCalls calls={state.recent} />}
      {confirmRelease ? (
        <div className="row accounts-form" data-chief-phone="release-confirm">
          <div className="row-title">{t("settingsPage.chiefPhone.releaseTitle")}</div>
          <div className="row-help chief-phone-wrap">{t("settingsPage.chiefPhone.releaseBody", shown)}</div>
          <div className="accounts-buttons">
            <Button
              danger
              variant="ghost"
              data-chief-phone-action="release-confirm"
              disabled={busy}
              onClick={() => onRun({ action: "release" })}
            >
              {t("settingsPage.chiefPhone.release")}
            </Button>
            <Button data-chief-phone-action="release-cancel" onClick={() => onConfirmRelease(false)}>
              {t("settingsPage.chiefPhone.cancel")}
            </Button>
          </div>
        </div>
      ) : (
        <div className="row">
          <Button
            danger
            variant="ghost"
            size="sm"
            data-chief-phone-action="release"
            disabled={busy}
            onClick={() => onConfirmRelease(true)}
          >
            {t("settingsPage.chiefPhone.release")}
          </Button>
        </div>
      )}
    </>
  );
}

function OwnerRow({
  state,
  view,
  busy,
  onRun,
}: {
  state: ChiefPhoneState;
  view: ReturnType<typeof chiefPhoneView>;
  busy: boolean;
  onRun(gesture: ChiefPhoneRun): void;
}) {
  const [draft, setDraft] = useState("");
  const [invalid, setInvalid] = useState(false);
  const fieldId = useId();
  const masked = state.owner?.number_masked ?? "";
  if (view.owner === "verified") {
    return (
      <div className="row" data-chief-phone="owner-verified">
        <div className="row-main">
          <div className="row-label">
            <div className="row-help">{t("settingsPage.chiefPhone.owner")}</div>
            <div className="row-title">{t("settingsPage.chiefPhone.ownerVerified", masked)}</div>
          </div>
          <span className="row-control">
            <Button
              size="sm"
              variant="ghost"
              data-chief-phone-action="remove-owner"
              disabled={busy}
              onClick={() => onRun({ action: "removeOwner" })}
            >
              {t("settingsPage.chiefPhone.removeOwner")}
            </Button>
          </span>
        </div>
      </div>
    );
  }
  if (view.owner === "verifying" && state.verify) {
    const expires = intl.DateTimeFormat(locale(), { timeStyle: "short" }).format(new Date(state.verify.expires_at));
    return (
      <div className="row chief-phone-verify" data-chief-phone="owner-verifying">
        <div className="row-help">{t("settingsPage.chiefPhone.owner")}</div>
        <p className="chief-phone-step m-0">
          {t("settingsPage.chiefPhone.verifyStep", displayNumber(state.number ?? ""))}
        </p>
        <output className="chief-phone-code" aria-live="polite" data-chief-phone-code="">
          {state.verify.code}
        </output>
        <div className="flex items-center justify-between gap-4">
          <span className="row-help">{t("settingsPage.chiefPhone.verifyExpires", expires)}</span>
          <Button
            size="sm"
            variant="ghost"
            data-chief-phone-action="cancel-verify"
            disabled={busy}
            onClick={() => onRun({ action: "removeOwner" })}
          >
            {t("settingsPage.chiefPhone.cancel")}
          </Button>
        </div>
      </div>
    );
  }
  const submit = () => {
    const number = ownerNumber(draft);
    setInvalid(number === null);
    if (number) onRun({ action: "verifyOwner", number });
  };
  return (
    <form
      className="row chief-phone-owner"
      data-chief-phone={view.owner === "unverified" ? "owner-unverified" : "owner-none"}
      onSubmit={(event) => {
        event.preventDefault();
        submit();
      }}
    >
      <label className="row-title" htmlFor={fieldId}>
        {t("settingsPage.chiefPhone.owner")}
      </label>
      <p className="row-help m-0 chief-phone-wrap">
        {view.owner === "unverified"
          ? t("settingsPage.chiefPhone.ownerUnverified", masked)
          : t("settingsPage.chiefPhone.ownerIntro")}
      </p>
      <div className="flex items-center gap-2">
        <Input
          id={fieldId}
          className="field chief-phone-field"
          type="tel"
          inputMode="tel"
          autoComplete="off"
          spellCheck={false}
          placeholder={t("settingsPage.chiefPhone.ownerHint")}
          value={draft}
          aria-invalid={invalid || undefined}
          data-chief-phone-owner-input=""
          onChange={(event) => {
            setDraft(event.target.value);
            setInvalid(false);
          }}
        />
        <Button size="sm" type="submit" data-chief-phone-action="verify" disabled={busy || !draft.trim()}>
          {t("settingsPage.chiefPhone.verify")}
        </Button>
      </div>
      {invalid && (
        <p className="row-error m-0" role="alert">
          {t("settingsPage.chiefPhone.error.invalidNumber")}
        </p>
      )}
    </form>
  );
}

const KIND_KEY: Record<ChiefPhoneCall["kind"], string> = {
  answered: "settingsPage.chiefPhone.call.answered",
  voicemail: "settingsPage.chiefPhone.call.voicemail",
  refused: "settingsPage.chiefPhone.call.refused",
  missed: "settingsPage.chiefPhone.call.missed",
};

function RecentCalls({ calls }: { calls: readonly ChiefPhoneCall[] }) {
  const when = intl.DateTimeFormat(locale(), { dateStyle: "medium", timeStyle: "short" });
  return (
    <div className="row" data-chief-phone="recent">
      <div className="row-title">{t("settingsPage.chiefPhone.recent")}</div>
      <ul className="chief-phone-recent">
        {calls.slice(0, 5).map((call) => (
          <li key={call.id} data-chief-phone-call={call.kind}>
            <span>{t(KIND_KEY[call.kind])}</span>
            <span className="row-help">{when.format(new Date(call.at))}</span>
            <span className="row-help tabular-nums">{call.seconds > 0 ? callLength(call.seconds) : ""}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}
