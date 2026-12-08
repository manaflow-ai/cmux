// Settings > Accounts > Delete Account: deletes the signed-in cmux account through cmux.com's existing
// `DELETE /api/account`, by way of the app's `cmux.settings.account.delete` (CmuxNextApp
// SettingsAccountDelete.swift). One click never deletes anything:
//   1. Delete Account… opens this panel, which names what goes (the route's own list);
//   2. Delete My Account stays disabled until the person types DELETE;
//   3. this Mac's own dialog (native, destructive, Return presses nothing) names the account and asks again,
//      and only a call the person approved there that carries the typed word reaches the route.
// Coordinator relay of the first-time-user walk-through (hq#45681), 2026-12-01: "there is no account delete".
import { useState } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useStore } from "../context";
import { t } from "../strings";

/** The word the person types; the app checks the same word (SettingsAccountDelete.phrase). */
export const DELETE_PHRASE = "DELETE";

const ITEMS = [
  "settingsPage.accountDelete.item.account",
  "settingsPage.accountDelete.item.machines",
  "settingsPage.accountDelete.item.vault",
  "settingsPage.accountDelete.item.devices",
  "settingsPage.accountDelete.item.teams",
  "settingsPage.accountDelete.item.plan",
] as const;

export type AccountDeleteState =
  | { kind: "closed" }
  | { kind: "open"; typed: string }
  | { kind: "deleting" }
  | { kind: "failed"; typed: string; reason: string }
  | { kind: "done" };

export function AccountDeleteCard() {
  const store = useStore();
  const [state, setState] = useState<AccountDeleteState>({ kind: "closed" });
  const remove = async (typed: string) => {
    setState({ kind: "deleting" });
    const reply = await store.deleteAccount(typed);
    if (reply.ok) setState({ kind: "done" });
    // The person said no on the dialog: back to the open panel, nothing deleted.
    else if (reply.error.code === "cmux.page.cancelled") setState({ kind: "open", typed });
    else setState({ kind: "failed", typed, reason: reply.message });
  };
  return <AccountDeleteCardView state={state} onChange={setState} onDelete={(typed) => void remove(typed)} />;
}

export type AccountDeleteCardViewProps = {
  state: AccountDeleteState;
  onChange(state: AccountDeleteState): void;
  onDelete(typed: string): void;
};

/** The card itself (the gallery draws it in each state). */
export function AccountDeleteCardView({ state, onChange, onDelete }: AccountDeleteCardViewProps) {
  const typed = state.kind === "open" || state.kind === "failed" ? state.typed : "";
  const ready = typed === DELETE_PHRASE;
  return (
    <section
      className="group"
      data-card="accountDelete"
      data-account-delete={state.kind}
      aria-labelledby="account-delete-title"
    >
      <h3 className="group-title" id="account-delete-title">
        {t("settingsPage.accountDelete.title")}
      </h3>
      <div className="rows">
        {state.kind === "closed" && (
          <div className="row">
            <div className="flex flex-wrap items-center justify-between gap-4">
              <p className="row-help m-0">{t("settingsPage.accountDelete.intro")}</p>
              <Button
                size="sm"
                danger
                onClick={() => onChange({ kind: "open", typed: "" })}
                data-account-delete-action="open"
              >
                {t("settingsPage.accountDelete.open")}
              </Button>
            </div>
          </div>
        )}
        {(state.kind === "open" || state.kind === "failed") && (
          <div className="row flex flex-col gap-2">
            <p className="m-0">{t("settingsPage.accountDelete.removes")}</p>
            <ul className="row-help m-0 flex flex-col gap-1 pl-5" data-account-delete-items="">
              {ITEMS.map((key) => (
                <li key={key}>{t(key)}</li>
              ))}
            </ul>
            <p className="row-error m-0">{t("settingsPage.accountDelete.irreversible")}</p>
            <label className="flex flex-col gap-1">
              <span className="row-help">{t("settingsPage.accountDelete.typePrompt", DELETE_PHRASE)}</span>
              <Input
                className="field"
                autoComplete="off"
                spellCheck={false}
                aria-label={t("settingsPage.accountDelete.typePrompt", DELETE_PHRASE)}
                value={typed}
                onChange={(event) =>
                  onChange(
                    state.kind === "failed"
                      ? { ...state, typed: event.target.value }
                      : { kind: "open", typed: event.target.value },
                  )
                }
                data-account-delete-field=""
              />
            </label>
            {state.kind === "failed" && (
              <p className="row-error m-0" role="alert" data-account-delete-failed="">
                {t("settingsPage.accountDelete.failed", state.reason)}
              </p>
            )}
            <div className="flex justify-end gap-2">
              <Button size="sm" onClick={() => onChange({ kind: "closed" })} data-account-delete-action="cancel">
                {t("settingsPage.accountDelete.cancel")}
              </Button>
              <Button
                size="sm"
                variant="solid"
                danger
                disabled={!ready}
                onClick={() => ready && onDelete(typed)}
                data-account-delete-action="confirm"
              >
                {t("settingsPage.accountDelete.confirm")}
              </Button>
            </div>
          </div>
        )}
        {state.kind === "deleting" && (
          <div className="row" aria-busy>
            <p className="row-help m-0">{t("settingsPage.accountDelete.deleting")}</p>
          </div>
        )}
        {state.kind === "done" && (
          <div className="row">
            <p className="row-help m-0" role="status">
              {t("settingsPage.accountDelete.done")}
            </p>
          </div>
        )}
      </div>
    </section>
  );
}
