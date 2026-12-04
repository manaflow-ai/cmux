import { useId, useLayoutEffect, useRef, type ReactNode } from "react";
import { Spinner } from "../../../agent-session/acpmux/conversation/icons";
import { Button } from "../../../ui/Button";
import { useConnectionQuiet } from "../../../ui/lasting";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator } from "../../../ui/Menu";
import { useSettingsState, useStore } from "../context";
import { Switch } from "../editors/ToggleEditor";
import { Tooltip } from "../../../ui/Tooltip";
import { DeviceSignInCard } from "../../shared/signIn/DeviceSignInCard";
import { parseAccountRow } from "../../shared/signIn/accountSignIn";
import { useSettingsSignIn } from "./useSettingsSignIn";
import { planName } from "../harnesses";
import { Icon } from "../icons";
import { revealRow } from "../keyboard";
import type { ModelConnection } from "../ops";
import { endpointPresetId, providerById, type CatalogProvider, ENDPOINT_MARK } from "../providerCatalog";
import { locale, t } from "../strings";
import { ModelAccess, useModelAccess } from "./ModelConnectionFields";
import { ModelProviderMark } from "./ModelProviderMark";
import { isCloudSubscription, markOf, tokenTimeRemaining, type Run, type SetupSelection } from "./modelConnections";

export type RowAction = {
  kind: "rename" | "disconnect" | "replaceClaudeToken" | "edit";
  connection: ModelConnection;
  /** `edit`: the sign-in that renews this row (its Reconnect inside Edit), when it has one. */
  reconnect?: SetupSelection;
  /** `edit`: whether the row's name can change. */
  canRename?: boolean;
};

export function ModelConnectionRow({
  connection,
  index,
  count,
  tools,
  cloud,
  busy,
  now,
  cloudRunnerStatus,
  focusRequest,
  menuOpen,
  onMenuOpenChange,
  connecting,
  run,
  onMove,
  onSetup,
  onAction,
  onCloudChange,
  onMakeDefault,
  isDefault,
}: {
  connection: ModelConnection;
  index: number;
  count: number;
  tools: boolean;
  cloud: boolean;
  busy: boolean;
  now: number;
  cloudRunnerStatus?: "updating" | "offline" | "notReady";
  focusRequest?: string;
  menuOpen: boolean;
  onMenuOpenChange(open: boolean): void;
  connecting: boolean;
  run: Run;
  onMove(to: number): void;
  onSetup(selection: SetupSelection, trigger: HTMLElement): void;
  onAction(action: RowAction, trigger: HTMLElement): void;
  onCloudChange?(): void;
  /** Cloud: puts this row first among the rows serving its models (the order picks the account). */
  onMakeDefault?(): void;
  /** Cloud: the row Cloud chats of its models use first, beside another that serves them. */
  isDefault?: boolean;
}) {
  const row = useRef<HTMLDivElement>(null);
  const nameId = useId();
  const menu = useRef<HTMLButtonElement>(null);
  useLayoutEffect(() => {
    if (focusRequest) revealRow(row.current);
  }, [focusRequest]);
  const store = useStore();
  const listed = useSettingsState().accounts?.signInAccounts;
  const signIn = useSettingsSignIn(() => void store.refreshModels());
  const access = useModelAccess();
  const action = (next: RowAction) => {
    if (menu.current) onAction(next, menu.current);
  };
  const nativeLogin = connection.kind === "native-login";
  const builtin = connection.kind === "codex-login" || connection.kind === "claude-login";
  const apiKey = connection.kind === "api-key";
  const endpoint = connection.kind === "endpoint";
  const cloudSubscription = isCloudSubscription(connection);
  const otherBuild = connection.signInReason === "keychain_other_build";
  const kimiOtherBuild = otherBuild && connection.kind === "kimi-plan";
  const checking = access.state === "checking";
  const failure = access.result && "failure" in access.result;
  const expires = cloud && connection.expiresAt ? new Date(connection.expiresAt * 1000) : undefined;
  const remaining = tokenTimeRemaining(connection, now);
  const date = expires?.toLocaleDateString(locale(), { dateStyle: "medium" });
  const renewal =
    date && remaining <= 30 * 24 * 60 * 60 * 1000
      ? remaining <= 0
        ? t("settingsWindow.models.cloud.expired")
        : t("settingsWindow.models.cloud.renew", date)
      : undefined;
  // A Cloud setup token says its state in words; only a token that no longer works warns, and its
  // action is Update token (Edit), never a browser sign-in.
  const cloudToken = cloud && connection.kind === "claude-token";
  const tokenState = !cloudToken
    ? undefined
    : remaining <= 0
      ? { invalid: true, words: t("settingsWindow.models.token.expired") }
      : failure
        ? { invalid: true, words: t("settingsWindow.models.token.refused") }
        : !connection.signedIn
          ? { invalid: true, words: t("settingsWindow.models.status.signInNeeded") }
          : { invalid: false, words: renewal ?? t("settingsWindow.models.token.saved") };
  const warning = !connection.enabled
    ? undefined
    : tokenState
      ? tokenState.invalid
        ? tokenState.words
        : undefined
      : (renewal ??
        (kimiOtherBuild
          ? t("settingsWindow.models.kimi.keychainOtherBuild")
          : failure
            ? t("settingsWindow.models.status.refused")
            : !connection.signedIn && !endpoint
              ? t(otherBuild ? "settingsWindow.models.keychainOtherBuild" : "settingsWindow.models.status.signInNeeded")
              : undefined));
  const kind = t(
    endpoint
      ? "settingsWindow.models.kind.custom"
      : apiKey
        ? "settingsWindow.models.key.field"
        : "settingsWindow.models.kind.subscription",
  );
  const provider = apiKey ? providerById(connection.provider) : undefined;
  const edit =
    (apiKey && connection.canReplaceKey && !!connection.credentialInstance && provider?.kind === "api-key") ||
    (endpoint && !!connection.endpoint);
  // Cloud Claude connects only with a setup token: a token row's Edit (or Update token) runs
  // `claude setup-token` again and replaces that token (ModelConnectionDialog), keeping one row.
  const reauthProvider =
    connection.id === "claude-cloud-login" || cloudToken
      ? "claude"
      : connection.kind === "kimi-plan"
        ? kimiOtherBuild
          ? undefined
          : "kimi-code"
        : cloudSubscription && connection.kind !== "claude-token"
          ? connection.kind.slice(0, -"-plan".length)
          : builtin
            ? connection.kind
            : connection.kind === "subscription"
              ? connection.families[0] === "claude"
                ? "claude-login"
                : "codex-login"
              : undefined;
  const reauthTarget = !builtin || connection.id === "claude-cloud-login" ? connection.id : undefined;
  const rename =
    tools &&
    !nativeLogin &&
    connection.kind !== "claude-login" &&
    (endpoint ? !!connection.endpoint : connection.kind === "codex-login" || !!connection.credentialInstance);
  const disconnect = cloud
    ? cloudSubscription || (apiKey && connection.servesCloud && !!connection.credentialInstance)
    : !nativeLogin && !builtin && (!endpoint || !!connection.endpoint);
  // Cloud rows keep one Edit: their name and their sign-in or token, in one dialog (ModelConnectionDialog).
  const cloudEdit = cloud && !edit && (!!reauthProvider || rename);
  const enableCloudSubscription = cloud && cloudSubscription && !cloudToken && !connection.enabled;
  const status =
    !connection.enabled && connection.kind === "claude-token"
      ? t("settingsWindow.models.status.turnedOff")
      : connection.kind === "claude-token"
        ? undefined
        : cloud && !connection.servesCloud && connection.kind !== "claude-login" && !cloudToken
          ? t(onCloudChange ? "settingsWindow.cloud.status.offForNewChats" : "settingsWindow.cloud.status.notUsed")
          : !connection.enabled
            ? t("settingsWindow.models.status.turnedOff")
            : (warning ??
              (cloudRunnerStatus === "updating"
                ? t("settingsWindow.cloud.status.updating")
                : cloudRunnerStatus === "offline"
                  ? t("settingsWindow.cloud.status.offline")
                  : cloudRunnerStatus === "notReady"
                    ? t("settingsWindow.cloud.status.notReady")
                    : undefined));
  const plan = planName(connection.families[0] ?? "", connection.plan);
  // Two rows of one provider read apart in Cloud: each says its account, and the one used first says so.
  const rowDetail = cloud
    ? [
        isDefault ? t("settingsPage.agents.defaultBadge") : undefined,
        tokenState ? t("settingsWindow.models.token.kind") : kind,
        connection.enabled ? tokenState?.words : undefined,
      ]
        .filter(Boolean)
        .join(" · ")
    : kind;
  const details = [
    connection.email,
    plan,
    connection.kind !== "claude-token" &&
      connection.signedIn &&
      connection.enabled &&
      date &&
      !renewal &&
      t("settingsWindow.models.cloud.readyUntil", date),
  ]
    .filter(Boolean)
    .join(" · ");
  const emailSuffix = connection.kind === "chatgpt-plan" && connection.email ? ` (${connection.email})` : "";
  const label =
    emailSuffix && connection.label.endsWith(emailSuffix)
      ? connection.label.slice(0, -emailSuffix.length)
      : connection.label;
  const canCheck = tools && connection.canCheckAccess;

  return (
    <div
      className="row models-connection"
      data-connection={connection.id}
      ref={row}
      tabIndex={focusRequest ? -1 : undefined}
    >
      <ModelRow
        mark={endpoint ? ENDPOINT_MARK : { agent: markOf(connection) }}
        label={label}
        nameId={nameId}
        detail={rowDetail}
        account={builtin || cloud ? (connection.email ?? undefined) : undefined}
        status={status}
        warning={warning}
        loading={connecting || checking}
        checking={checking}
      >
        {cloud && apiKey && !connection.enabled && (
          <Button
            variant="solid"
            size="sm"
            disabled={busy}
            onClick={() => void run({ action: "enable", id: connection.id, on: true })}
          >
            {t("settingsWindow.cloud.turnOn")}
          </Button>
        )}
        {cloudToken && reauthProvider && tokenState?.invalid && connection.enabled && (
          <Button
            variant="solid"
            size="sm"
            data-connection-action="updateToken"
            disabled={busy}
            onClick={() =>
              action({
                kind: "edit",
                connection,
                reconnect: { id: reauthProvider, target: reauthTarget },
                canRename: rename,
              })
            }
          >
            {t("settingsWindow.models.token.update")}
          </Button>
        )}
        {(!nativeLogin || details) && (
          <Menu
            open={menuOpen}
            onOpenChange={(open) => {
              if (!open || !busy) onMenuOpenChange(open);
            }}
          >
            <MenuButton
              className="ui-btn models-more"
              variant="ghost"
              size="sm"
              aria-haspopup="menu"
              buttonRef={menu}
              label={t("settingsWindow.models.more", label)}
              data-menu={`connection-${connection.id}`}
              aria-disabled={busy || undefined}
            >
              <Icon name="ellipsis" />
            </MenuButton>
            <MenuPopup align="end" className="models-row-menu">
              {details && <div className="ui-menu-group-label models-menu-details">{details}</div>}
              {onCloudChange && (
                <MenuItem data-value="setCloud" onSelect={onCloudChange}>
                  <Icon name="cloud" />
                  {t(
                    connection.servesCloud ? "settingsWindow.models.cloud.stopUse" : "settingsWindow.models.cloud.use",
                  )}
                </MenuItem>
              )}
              {edit && (
                <MenuItem
                  data-value="edit"
                  disabled={checking}
                  onSelect={() => {
                    if (menu.current)
                      onSetup(
                        {
                          id: connection.endpoint ? endpointPresetId(connection.endpoint) : connection.provider,
                          target: connection.id,
                          edit: connection,
                          onKeyReplaced: apiKey ? access.clear : undefined,
                        },
                        menu.current,
                      );
                  }}
                >
                  <Icon name="square.and.pencil" />
                  {t("settingsWindow.models.edit")}
                </MenuItem>
              )}
              {cloudEdit && (
                <MenuItem
                  data-value="edit"
                  onSelect={() =>
                    action({
                      kind: "edit",
                      connection,
                      reconnect: reauthProvider ? { id: reauthProvider, target: reauthTarget } : undefined,
                      canRename: rename,
                    })
                  }
                >
                  <Icon name="square.and.pencil" />
                  {t("settingsWindow.models.edit")}
                </MenuItem>
              )}
              {reauthProvider && !cloudEdit && (
                <MenuItem
                  data-value="signInAgain"
                  onSelect={() => {
                    if (!cloud && connection.kind === "claude-login") {
                      const fallback = () => {
                        if (menu.current) onSetup({ id: "claude-login", useSettingsClaudeLogin: true }, menu.current);
                      };
                      if (!signIn.inPlace) return fallback();
                      const own = (listed ?? [])
                        .flatMap((raw) => parseAccountRow(raw) ?? [])
                        .find((account) => account.family === "claude" && account.builtin);
                      return signIn.begin("claude", own && !own.signedIn ? own.id : null, fallback);
                    }
                    if (menu.current) onSetup({ id: reauthProvider, target: reauthTarget }, menu.current);
                  }}
                >
                  <Icon name="reset" />
                  {t(
                    cloud
                      ? "settingsWindow.models.reconnect"
                      : otherBuild
                        ? "settingsWindow.models.signInAgain"
                        : "settingsWindow.models.reauthenticate",
                  )}
                </MenuItem>
              )}
              {rename && !cloudEdit && (
                <MenuItem data-value="rename" onSelect={() => action({ kind: "rename", connection })}>
                  <Icon name="textformat" />
                  {t("settingsWindow.menus.rename")}
                </MenuItem>
              )}
              {onMakeDefault && (
                <MenuItem data-value="makeDefault" onSelect={onMakeDefault}>
                  <Icon name="checkmark" />
                  {t("settingsWindow.harnesses.accounts.makeDefault")}
                </MenuItem>
              )}
              {canCheck && (
                <MenuItem
                  data-value="checkAccess"
                  disabled={checking}
                  onSelect={() => void access.check({ action: "checkAccess", id: connection.id })}
                >
                  <Icon name="checkmark" />
                  {t("settingsWindow.models.access.check")}
                </MenuItem>
              )}
              {access.result && <ModelAccess access={access} />}
              {!cloud && !nativeLogin && (edit || reauthProvider || rename || canCheck) && <MenuSeparator />}
              {!cloud && !nativeLogin && (
                <>
                  <MenuItem data-value="moveUp" disabled={index === 0} onSelect={() => onMove(index - 1)}>
                    <Icon name="chevron" className="models-move-up" />
                    {t("settingsWindow.models.moveUp")}
                  </MenuItem>
                  <MenuItem data-value="moveDown" disabled={index === count - 1} onSelect={() => onMove(index + 1)}>
                    <Icon name="chevron" />
                    {t("settingsWindow.models.moveDown")}
                  </MenuItem>
                </>
              )}
              {enableCloudSubscription && (
                <>
                  <MenuSeparator />
                  <MenuItem
                    data-value="enable"
                    onSelect={() => void run({ action: "enable", id: connection.id, on: true })}
                  >
                    <Icon name="link" />
                    {t("settingsWindow.cloud.turnOn")}
                  </MenuItem>
                </>
              )}
              {connection.kind === "claude-login" && connection.signedIn && (
                <MenuItem data-value="signOutClaude" onSelect={() => void run({ action: "signOutClaude", cloud })}>
                  <Icon name="link.slash" />
                  {t("settingsWindow.models.claude.signOut")}
                </MenuItem>
              )}
              {cloud &&
                (connection.id === "antigravity-cloud-login" || connection.id === "gemini-cloud-login") &&
                connection.signedIn && (
                  <MenuItem
                    data-value="signOutGoogleLogin"
                    onSelect={() =>
                      void run({
                        action: "signOutGoogleLogin",
                        agent: connection.id === "antigravity-cloud-login" ? "antigravity" : "gemini",
                      })
                    }
                  >
                    <Icon name="link.slash" />
                    {t("settingsWindow.models.claude.signOut")}
                  </MenuItem>
                )}
              {disconnect && (
                <>
                  <MenuSeparator />
                  <MenuItem
                    className="ui-menu-item-destructive"
                    data-value="remove"
                    onSelect={() => action({ kind: "disconnect", connection })}
                  >
                    <Icon name="link.slash" />
                    {t(cloud ? "settingsPage.remove" : "settingsWindow.models.disconnect")}
                  </MenuItem>
                </>
              )}
            </MenuPopup>
          </Menu>
        )}
        {((!cloud && !nativeLogin && !endpoint) || cloudToken) && (
          <Switch
            checked={connection.enabled}
            disabled={busy}
            labelId={nameId}
            onToggle={(on) => void run({ action: "enable", id: connection.id, on })}
          />
        )}
      </ModelRow>
      {signIn.running && (
        <div className="harness-sign-in" data-connection-sign-in={connection.id}>
          <DeviceSignInCard family={signIn.running.family} view={signIn.running.view} {...signIn.card} />
        </div>
      )}
      <div className="visually-hidden" aria-live="polite">
        {access.result &&
          ("failure" in access.result
            ? access.result.failure
            : access.result.models.length === 1
              ? t("settingsWindow.models.access.oneModel")
              : t("settingsWindow.models.access.modelCount", access.result.models.length))}
      </div>
    </div>
  );
}

export function ModelRow({
  mark,
  label,
  nameId,
  detail,
  account,
  status,
  warning,
  loading,
  checking,
  children,
}: {
  mark: CatalogProvider["mark"];
  label: string;
  nameId?: string;
  detail?: string;
  account?: string;
  status?: string;
  warning?: string;
  loading?: boolean;
  checking?: boolean;
  children?: ReactNode;
}) {
  // "Connecting…" waits the shared connection bound: a connect that lands under it shows the spinner alone.
  const connectingSaid = useConnectionQuiet(!!loading && !checking);
  const iconLabel = loading
    ? checking
      ? t("settingsWindow.models.status.checking")
      : connectingSaid
        ? t("settingsWindow.models.status.connecting")
        : undefined
    : warning;
  return (
    <div className="row-main">
      <ModelProviderMark mark={mark} />
      <div className="row-label">
        <div className="row-title models-connection-name" id={nameId}>
          {label}
        </div>
        {(detail || account) && (
          <div className="row-help models-row-meta">
            {detail && <span className="models-row-detail">{detail}</span>}
            {detail && account && (
              <span className="models-row-sep" aria-hidden="true">
                ·
              </span>
            )}
            {account && <span className="models-account-email">{account}</span>}
          </div>
        )}
        {status && (
          <div className="row-help models-row-status" data-warning={warning ? "" : undefined}>
            {status}
          </div>
        )}
      </div>
      <div className="row-control">
        <Tooltip label={iconLabel} disabled={!iconLabel}>
          <span
            className="models-status-slot"
            data-warning={!loading && warning ? "" : undefined}
            role={iconLabel ? "img" : undefined}
            aria-label={iconLabel}
          >
            {loading ? <Spinner size={16} loading /> : warning ? <Icon name="warning" /> : null}
          </span>
        </Tooltip>
        {children}
      </div>
    </div>
  );
}
