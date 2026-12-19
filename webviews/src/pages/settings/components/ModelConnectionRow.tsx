import { useId, useLayoutEffect, useRef, type ReactNode, useState } from "react";
import { Spinner } from "../../../agent-session/acpmux/conversation/icons";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useConnectionQuiet } from "../../../ui/lasting";
import { Switch } from "../editors/ToggleEditor";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator } from "../../../ui/Menu";
import { useSettingsSelector, useStore } from "../context";
import { Tooltip } from "../../../ui/Tooltip";
import { ChiefHost } from "../../home-channels/chiefEditing";
import {
  rememberAccountEmails,
  resolveAccountLabel,
  setAccountLabel,
  useAccountLabels,
  stackAccountLabel,
} from "../../shared/accountLabels";
import { DeviceSignInCard } from "../../shared/signIn/DeviceSignInCard";
import { parseAccountRow, ACCOUNT_ACTIONS } from "../../shared/signIn/accountSignIn";
import { userMessage } from "../../shared/userMessage";
import { useSettingsSignIn } from "./useSettingsSignIn";
import { planName } from "../harnesses";
import { Icon } from "../icons";
import { revealRow } from "../keyboard";
import { SETTINGS_SENTENCES, type ModelConnection, type ProviderAccount } from "../ops";
import { endpointPresetId, providerById, type CatalogProvider, ENDPOINT_MARK } from "../providerCatalog";
import { locale, t } from "../strings";
import { ModelAccess, useModelAccess } from "./ModelConnectionFields";
import type { AcpmuxUsageLimits } from "../../../agent-session/acpmux/model";
import { AccountUsageCells } from "./AccountUsageLine";
import { usageOut } from "../../shared/accountUsage";
import { ModelProviderMark } from "./ModelProviderMark";
import {
  isCloudSubscription,
  markOf,
  tokenTimeRemaining,
  type Run,
  type SetupSelection,
  modelEndpointBackend,
} from "./modelConnections";
import type { ModelPlace } from "./modelPlaces";
import { connectionMethodLabel, type StackItem } from "./modelStacks";
import { NATIVE_SIGN_OUT_IDS } from "./modelStackActions";

export type RowAction =
  | {
      kind: "rename" | "replaceClaudeToken";
      connection: ModelConnection;
    }
  | {
      kind: "disconnect";
      connection?: ModelConnection;
      harnessAccount?: ProviderAccount;
      members?: StackItem[];
      hasOtherStackAccounts?: boolean;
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
  stackChild,
  accountNumber,
  harnessAccount,
  members,
  mergedPlan,
  mergedEnabled,
  mergedSignedIn,
  hasOtherStackAccounts,
  onToggleMerged,
  onRenameMerged,
  onDisconnectMerged,
  usage,
  place,
}: {
  connection: ModelConnection;
  /** Where it serves chats (modelPlaces.ts), said on the row as Local, Cloud or Both. */
  place?: ModelPlace;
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
  stackChild?: boolean;
  harnessAccount?: ProviderAccount;
  members?: StackItem[];
  mergedPlan?: string | null;
  mergedEnabled?: boolean;
  mergedSignedIn?: boolean;
  hasOtherStackAccounts?: boolean;
  onToggleMerged?(on: boolean): void | Promise<void>;
  onRenameMerged?(name: string): Promise<string | null>;
  onDisconnectMerged?(): void;
  /** The row's plan usage at rest (a stack child's account), drawn under its email. */
  usage?: AcpmuxUsageLimits | null;
  /** The row's place in its stack, from 1: "Account N" names an account with no email. */
  accountNumber?: number;
}) {
  const row = useRef<HTMLDivElement>(null);
  const nameId = useId();
  const menu = useRef<HTMLButtonElement>(null);
  useLayoutEffect(() => {
    if (focusRequest) revealRow(row.current);
  }, [focusRequest]);
  const store = useStore();
  const listed = useSettingsSelector((state) => state.accounts?.signInAccounts);
  const signIn = useSettingsSignIn(() => {
    void store.refreshModels();
    if (!cloud) void store.runHarnesses({ action: "refresh" });
  });
  const access = useModelAccess();
  const accountLabels = useAccountLabels();
  const [renaming, setRenaming] = useState<string | null>(null);
  const [renameSaving, setRenameSaving] = useState(false);
  const [renameError, setRenameError] = useState<string | null>(null);
  const [signingOut, setSigningOut] = useState(false);
  const rowBusy = busy || renameSaving || signingOut;
  const action = (next: RowAction) => {
    if (menu.current) onAction(next, menu.current);
  };
  const nativeLogin = connection.kind === "native-login";
  const builtin = connection.kind === "codex-login" || connection.kind === "claude-login";
  const apiKey = connection.kind === "api-key";
  const endpoint = connection.kind === "endpoint";
  const cloudSubscription = isCloudSubscription(connection);
  const effectiveEnabled = mergedEnabled ?? connection.enabled;
  const effectiveSignedIn = mergedSignedIn ?? connection.signedIn;
  const isMergedMulti = (members?.length ?? 0) > 1;
  const otherBuild = (!isMergedMulti || !effectiveSignedIn) && connection.signInReason === "keychain_other_build";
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
  const warning = !effectiveEnabled
    ? undefined
    : (renewal ??
      (kimiOtherBuild
        ? t("settingsWindow.models.kimi.keychainOtherBuild")
        : failure
          ? t("settingsWindow.models.status.refused")
          : !effectiveSignedIn && !endpoint
            ? t(otherBuild ? "settingsWindow.models.keychainOtherBuild" : "settingsWindow.models.status.signInNeeded")
            : undefined));
  const provider = apiKey ? providerById(connection.provider) : undefined;
  const edit =
    (apiKey && connection.canReplaceKey && !!connection.credentialInstance && provider?.kind === "api-key") ||
    (endpoint && !!connection.endpoint);
  // Legacy Cloud token rows offer migration to the machine login.
  const legacyClaude = cloud && connection.kind === "claude-token";
  const nativeReauthProvider =
    nativeLogin && !cloud
      ? connection.id === "antigravity-login" || connection.families.includes("antigravity")
        ? "antigravity"
        : connection.id === "gemini-login" || connection.families.includes("gemini")
          ? "gemini"
          : undefined
      : undefined;
  const localAgy =
    !cloud &&
    (connection.id === "antigravity-login" ||
      (connection.kind === "subscription" && connection.families.includes("antigravity")));
  const reauthProvider = localAgy
    ? "antigravity"
    : connection.id === "claude-cloud-login" || legacyClaude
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
                : connection.families[0] === "antigravity"
                  ? "antigravity"
                  : "codex-login"
              : nativeReauthProvider;
  const reauthTarget =
    localAgy || (!builtin && !nativeLogin) || connection.id === "claude-cloud-login" ? connection.id : undefined;
  const reconnect = useRef<HTMLButtonElement>(null);
  const canDaemonRename =
    tools &&
    !nativeLogin &&
    connection.kind !== "claude-login" &&
    (endpoint ? !!connection.endpoint : connection.kind === "codex-login" || !!connection.credentialInstance);
  const rename = stackChild ? true : canDaemonRename;
  const allowEmptyRename =
    !canDaemonRename ||
    (members?.some((m) =>
      m.kind === "connection"
        ? m.connection.kind === "claude-login" || m.connection.kind === "native-login"
        : m.account.id === "claude-login" || m.account.id === "antigravity-login",
    ) ??
      false);
  const disconnect = isMergedMulti
    ? true
    : cloud
      ? cloudSubscription || (apiKey && connection.servesCloud && !!connection.credentialInstance)
      : ((localAgy || (nativeLogin && NATIVE_SIGN_OUT_IDS.has(connection.id))) && effectiveSignedIn) ||
        (!nativeLogin && !builtin && (!endpoint || !!connection.endpoint));
  const enableCloudSubscription = cloud && cloudSubscription && !legacyClaude && !effectiveEnabled;
  const status =
    !effectiveEnabled && connection.kind === "claude-token"
      ? t("settingsWindow.models.status.turnedOff")
      : connection.kind === "claude-token"
        ? undefined
        : cloud && !connection.servesCloud && connection.kind !== "claude-login" && !legacyClaude
          ? t(onCloudChange ? "settingsWindow.cloud.status.offForNewChats" : "settingsWindow.cloud.status.notUsed")
          : !effectiveEnabled
            ? t("settingsWindow.models.status.turnedOff")
            : (warning ??
              (cloudRunnerStatus === "updating"
                ? t("settingsWindow.cloud.status.updating")
                : cloudRunnerStatus === "offline"
                  ? t("settingsWindow.cloud.status.offline")
                  : cloudRunnerStatus === "notReady"
                    ? t("settingsWindow.cloud.status.notReady")
                    : undefined));
  const plan = planName(connection.families[0] ?? "", mergedPlan ?? harnessAccount?.plan ?? connection.plan);
  const effectiveEmail = connection.email ?? harnessAccount?.email ?? null;
  const emailSuffix = connection.kind === "chatgpt-plan" && effectiveEmail ? ` (${effectiveEmail})` : "";
  const baseLabel =
    emailSuffix && connection.label.endsWith(emailSuffix)
      ? connection.label.slice(0, -emailSuffix.length)
      : connection.label;
  const defaultLabel = stackAccountLabel(
    connection.id,
    baseLabel,
    effectiveEmail,
    stackChild ? accountNumber : undefined,
    (n) => t("settingsWindow.models.account.numbered", String(n)),
  );
  const label = resolveAccountLabel(connection.id, defaultLabel, accountLabels);
  const showEmail = Boolean(effectiveEmail && effectiveEmail.toLowerCase() !== label.toLowerCase());
  const details = [
    showEmail ? effectiveEmail : null,
    plan,
    connection.kind !== "claude-token" &&
      effectiveSignedIn &&
      effectiveEnabled &&
      date &&
      !renewal &&
      t("settingsWindow.models.cloud.readyUntil", date),
  ]
    .filter(Boolean)
    .join(" · ");
  const canCheck = tools && connection.canCheckAccess;
  const methodTag = stackChild ? connectionMethodLabel(connection, plan) : undefined;
  const stackMetaParts = stackChild ? [showEmail ? effectiveEmail : null].filter((part): part is string => !!part) : [];
  const hasPrimaryActions = Boolean(
    (legacyClaude && connection.credentialInstance) ||
    onCloudChange ||
    edit ||
    (reauthProvider && !legacyClaude) ||
    rename ||
    canCheck,
  );
  const showReorder = !stackChild && !cloud && !nativeLogin;
  const showClaudeSignOut = !isMergedMulti && connection.kind === "claude-login" && effectiveSignedIn;
  const showGoogleSignOut =
    cloud &&
    (connection.id === "antigravity-cloud-login" || connection.id === "gemini-cloud-login") &&
    connection.signedIn;
  const showCodexDisconnect = !isMergedMulti && !cloud && connection.kind === "codex-login" && effectiveSignedIn;
  const showSignOut = showClaudeSignOut || showGoogleSignOut || showCodexDisconnect;
  const showRemoveBuiltin = !isMergedMulti && !cloud && builtin && !effectiveSignedIn;
  const hasMenu =
    !nativeLogin ||
    !!details ||
    hasPrimaryActions ||
    showSignOut ||
    disconnect ||
    showRemoveBuiltin ||
    enableCloudSubscription;

  const signOutCodex = async () => {
    if (!showCodexDisconnect || rowBusy) return;
    setSigningOut(true);
    try {
      rememberAccountEmails({
        [connection.id]: null,
        ...(harnessAccount ? { [harnessAccount.id]: null } : {}),
      });
      if (signIn.inPlace) {
        const reply = await store.runAccountSignIn({
          action: ACCOUNT_ACTIONS.signOut,
          account: connection.id,
          provider: "codex",
        });
        await Promise.all([
          store.refreshModels(),
          store.runHarnesses({ action: "refresh" }).catch(() => ({ ok: false as const })),
        ]);
        if (reply.ok && !reply.value.reason) return;
      }
      await store.runHarnesses({ action: "accountSignOut", account: connection.id });
      await store.refreshModels();
    } finally {
      setSigningOut(false);
    }
  };

  const commitRename = async () => {
    if (renaming === null || rowBusy) return;
    const trimmed = renaming.trim();
    setRenameError(null);
    if (onRenameMerged) {
      if (!trimmed && !allowEmptyRename) {
        setRenaming(null);
        return;
      }
      if (trimmed && trimmed === label) {
        setRenaming(null);
        return;
      }
      setRenameSaving(true);
      try {
        const err = await onRenameMerged(trimmed);
        if (err) setRenameError(err);
        else setRenaming(null);
      } finally {
        setRenameSaving(false);
      }
      return;
    }
    if (!canDaemonRename) {
      if (!trimmed || trimmed === defaultLabel || trimmed === baseLabel) {
        setAccountLabel(connection.id, null);
      } else {
        setAccountLabel(connection.id, trimmed);
      }
      setRenaming(null);
      return;
    }
    if (!trimmed || trimmed === label) {
      setRenaming(null);
      return;
    }
    if (endpoint && connection.endpoint) {
      if (new TextEncoder().encode(trimmed).length > 100) {
        setRenameError("Label must be 100 bytes or fewer.");
        return;
      }
      setRenameSaving(true);
      try {
        await new ChiefHost(store.chiefCalls).addBackend(
          modelEndpointBackend(
            { ...connection.endpoint, name: trimmed, models: connection.endpoint.models.join(","), apiKey: "" },
            { id: connection.provider, own: true, typedKey: connection.signedIn },
            { revision: connection.endpoint.revision },
          ),
        );
        setAccountLabel(connection.id, null);
        await store.refreshModels();
        if (!cloud) void store.runHarnesses({ action: "refresh" });
        setRenaming(null);
      } catch (reason) {
        setRenameError(userMessage(reason, SETTINGS_SENTENCES));
      } finally {
        setRenameSaving(false);
      }
      return;
    }
    setRenameSaving(true);
    try {
      const ok = await run({
        action: "rename",
        id: connection.id,
        instance: connection.credentialInstance ?? null,
        name: trimmed,
      });
      if (ok) {
        setAccountLabel(connection.id, null);
        if (!cloud) void store.runHarnesses({ action: "refresh" });
        setRenaming(null);
      }
    } finally {
      setRenameSaving(false);
    }
  };

  const inlineRenameForm =
    stackChild && renaming !== null ? (
      <form
        className="models-inline-rename"
        data-connection-rename={connection.id}
        onSubmit={(event) => {
          event.preventDefault();
          void commitRename();
        }}
      >
        <Input
          className="field"
          aria-label="Account label"
          autoComplete="off"
          maxLength={128}
          placeholder="e.g. Personal, Work"
          value={renaming}
          disabled={rowBusy}
          onChange={(event) => setRenaming(event.target.value)}
          onFocus={(event) => event.currentTarget.select()}
          onKeyDown={(event) => {
            if (event.key === "Escape") {
              event.preventDefault();
              setRenameError(null);
              setRenaming(null);
            }
          }}
          // oxlint-disable-next-line jsx-a11y/no-autofocus -- opens directly on Edit label click.
          autoFocus
        />
        <Button type="submit" size="sm" variant="solid" disabled={rowBusy || (!allowEmptyRename && !renaming.trim())}>
          {t("settingsWindow.density.save")}
        </Button>
        <Button
          type="button"
          size="sm"
          variant="ghost"
          disabled={rowBusy}
          onClick={() => {
            setRenameError(null);
            setRenaming(null);
          }}
        >
          {t("settingsWindow.cancel")}
        </Button>
      </form>
    ) : undefined;

  // An account's usage numbers show once it is signed in and the row has nothing else to say.
  const usageShown = Boolean(stackChild && !(renameError ?? status) && effectiveSignedIn);
  return (
    <div
      className={stackChild ? "row models-connection models-stack-child" : "row models-connection"}
      data-connection={connection.id}
      ref={row}
      tabIndex={focusRequest ? -1 : undefined}
    >
      <ModelRow
        mark={stackChild ? undefined : endpoint ? ENDPOINT_MARK : { agent: markOf(connection) }}
        label={label}
        labelEditor={inlineRenameForm}
        nameId={nameId}
        place={place}
        // The plan on its own line under the name, no kind ("Subscription"): the mark and name say
        // what it is (RFD 0129). Out of usage takes its place.
        plan={
          stackChild
            ? usageShown && usageOut(usage, now)
              ? t("settingsWindow.models.usage.exhaustedNoTime")
              : methodTag
            : undefined
        }
        planOut={stackChild && usageShown && usageOut(usage, now)}
        detail={stackChild ? stackMetaParts[0] : undefined}
        account={
          stackChild
            ? stackMetaParts[1]
            : (builtin || nativeLogin) && showEmail
              ? (effectiveEmail ?? undefined)
              : undefined
        }
        noSep={stackChild}
        status={renameError ?? status}
        warning={renameError ?? warning}
        aside={usageShown ? <AccountUsageCells usage={usage} nowMs={now} /> : undefined}
        loading={connecting || checking || signingOut}
        checking={checking}
      >
        {stackChild && !effectiveSignedIn && reauthProvider && (
          <Button
            type="button"
            variant="solid"
            size="sm"
            ref={reconnect}
            disabled={rowBusy}
            onClick={() => {
              if (!cloud && connection.kind === "claude-login") {
                const fallback = () => {
                  if (reconnect.current)
                    onSetup({ id: "claude-login", useSettingsClaudeLogin: true }, reconnect.current);
                };
                if (!signIn.inPlace) return fallback();
                const own = (listed ?? [])
                  .flatMap((raw) => parseAccountRow(raw) ?? [])
                  .find((account) => account.family === "claude" && account.builtin);
                return signIn.begin("claude", own?.id ?? "claude-login", fallback);
              }
              if (reconnect.current) onSetup({ id: reauthProvider, target: reauthTarget }, reconnect.current);
            }}
          >
            {t("settingsWindow.harnesses.signIn")}
          </Button>
        )}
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
        {legacyClaude && reauthProvider && (
          <Button
            variant="solid"
            size="sm"
            ref={reconnect}
            data-connection-action="reconnect"
            disabled={busy}
            onClick={() => {
              if (reconnect.current) onSetup({ id: reauthProvider, target: reauthTarget }, reconnect.current);
            }}
          >
            {t("settingsWindow.models.reconnect")}
          </Button>
        )}
        {hasMenu && (
          <Menu
            open={menuOpen}
            onOpenChange={(open) => {
              if (!open || !rowBusy) onMenuOpenChange(open);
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
              aria-disabled={rowBusy || undefined}
            >
              <Icon name="ellipsis" />
            </MenuButton>
            <MenuPopup align="end" className="models-row-menu">
              {details && <div className="ui-menu-group-label models-menu-details">{details}</div>}
              {legacyClaude && connection.credentialInstance && (
                <MenuItem
                  data-value="replaceClaudeToken"
                  onSelect={() => action({ kind: "replaceClaudeToken", connection })}
                >
                  <Icon name="reset" />
                  {t("settingsWindow.models.org.replace")}
                </MenuItem>
              )}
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
              {reauthProvider && !legacyClaude && (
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
                      return signIn.begin("claude", own?.id ?? "claude-login", fallback);
                    }
                    if (
                      !cloud &&
                      (connection.id === "antigravity-login" ||
                        (connection.kind === "subscription" && connection.families[0] === "antigravity"))
                    ) {
                      const fallback = () => {
                        if (menu.current) onSetup({ id: reauthProvider, target: reauthTarget }, menu.current);
                      };
                      if (!signIn.inPlace) return fallback();
                      return signIn.begin("antigravity", connection.id, fallback);
                    }
                    if (menu.current) onSetup({ id: reauthProvider, target: reauthTarget }, menu.current);
                  }}
                >
                  <Icon name="reset" />
                  {t(otherBuild ? "settingsWindow.models.signInAgain" : "settingsWindow.models.reauthenticate")}
                </MenuItem>
              )}
              {rename && (
                <MenuItem
                  data-value="rename"
                  onSelect={() => {
                    if (stackChild) {
                      setRenameError(null);
                      setRenaming(label);
                    } else {
                      action({ kind: "rename", connection });
                    }
                  }}
                >
                  <Icon name="textformat" />
                  {stackChild ? "Edit label" : t("settingsWindow.menus.rename")}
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
              {showReorder && hasPrimaryActions && <MenuSeparator />}
              {showReorder && (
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
              {(showSignOut || disconnect || showRemoveBuiltin) &&
                (hasPrimaryActions || showReorder || enableCloudSubscription) && <MenuSeparator />}
              {showClaudeSignOut && (
                <MenuItem
                  className="ui-menu-item-destructive"
                  data-value="signOutClaude"
                  onSelect={() => {
                    rememberAccountEmails({
                      [connection.id]: null,
                      ...(harnessAccount ? { [harnessAccount.id]: null } : {}),
                    });
                    void run({ action: "signOutClaude", cloud }).then(() => {
                      if (!cloud) void store.runHarnesses({ action: "refresh" });
                    });
                  }}
                >
                  <Icon name={stackChild ? "link.slash" : "rectangle.portrait.and.arrow.right"} />
                  {t(stackChild ? "settingsWindow.models.disconnect" : "settingsWindow.models.claude.signOut")}
                </MenuItem>
              )}
              {showGoogleSignOut && (
                <MenuItem
                  className="ui-menu-item-destructive"
                  data-value="signOutGoogleLogin"
                  onSelect={() =>
                    void run({
                      action: "signOutGoogleLogin",
                      agent: connection.id === "antigravity-cloud-login" ? "antigravity" : "gemini",
                    })
                  }
                >
                  <Icon name="rectangle.portrait.and.arrow.right" />
                  {t("settingsWindow.models.claude.signOut")}
                </MenuItem>
              )}
              {showCodexDisconnect && (
                <MenuItem
                  className="ui-menu-item-destructive"
                  data-value="signOut"
                  onSelect={() => void signOutCodex()}
                >
                  <Icon name="link.slash" />
                  {t("settingsWindow.models.disconnect")}
                </MenuItem>
              )}
              {showRemoveBuiltin && (
                <MenuItem
                  className="ui-menu-item-destructive"
                  data-value="remove"
                  onSelect={() => {
                    setAccountLabel(connection.id, null);
                    if (harnessAccount) setAccountLabel(harnessAccount.id, null);
                    rememberAccountEmails({
                      [connection.id]: null,
                      ...(harnessAccount ? { [harnessAccount.id]: null } : {}),
                    });
                    void run({ action: "enable", id: connection.id, on: false }).then(() => {
                      void store.runHarnesses({ action: "refresh" });
                    });
                  }}
                >
                  <Icon name="link.slash" />
                  {t("settingsWindow.remove")}
                </MenuItem>
              )}
              {disconnect && (
                <MenuItem
                  className="ui-menu-item-destructive"
                  data-value="remove"
                  onSelect={() => {
                    if (onDisconnectMerged) {
                      onDisconnectMerged();
                      return;
                    }
                    action({ kind: "disconnect", connection, members, hasOtherStackAccounts });
                  }}
                >
                  <Icon name="link.slash" />
                  {t("settingsWindow.models.disconnect")}
                </MenuItem>
              )}
            </MenuPopup>
          </Menu>
        )}
        {/* No on/off switch: every account shows in the model picker, and Disconnect drops one. An
            account turned off before (or a disconnected CLI login signed in again from a terminal)
            offers Turn On, so it never stays hidden. */}
        {/* Cloud Models keeps its switch: a saved setup token there can rest off without removal. */}
        {cloud && legacyClaude && (
          <Switch
            checked={effectiveEnabled}
            disabled={rowBusy}
            labelId={nameId}
            onToggle={(on) => void run({ action: "enable", id: connection.id, on })}
          />
        )}
        {!cloud && !nativeLogin && !endpoint && !effectiveEnabled && effectiveSignedIn && (
          <Button
            type="button"
            variant="solid"
            size="sm"
            disabled={rowBusy}
            aria-describedby={nameId}
            data-turn-on=""
            onClick={() => {
              if (onToggleMerged) {
                void onToggleMerged(true);
                return;
              }
              void run({ action: "enable", id: connection.id, on: true }).then(() => {
                if (!cloud) void store.runHarnesses({ action: "refresh" });
              });
            }}
          >
            {t("settingsWindow.connections.enable")}
          </Button>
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

const PLACE_LABEL = {
  local: "settingsWindow.models.place.local",
  cloud: "settingsWindow.models.place.cloud",
  both: "settingsWindow.models.place.both",
} as const satisfies Record<ModelPlace, string>;

/** Where a Models row serves chats, the same badge on every row of Models and Cloud. Outside the row's name, so a
 * switch or menu the name labels says only the connection. */
export function ModelPlaceBadge({ place }: { place: ModelPlace }) {
  return (
    <span className="accounts-badge models-place" data-model-place={place}>
      {t(PLACE_LABEL[place])}
    </span>
  );
}

export function ModelRow({
  mark,
  label,
  labelEditor,
  nameId,
  place,
  detail,
  account,
  noSep,
  status,
  plan,
  planOut,
  aside,
  warning,
  loading,
  checking,
  children,
}: {
  mark?: CatalogProvider["mark"];
  label: string;
  labelEditor?: ReactNode;
  nameId?: string;
  place?: ModelPlace;
  detail?: string;
  account?: string;
  noSep?: boolean;
  status?: string;
  /** An account's plan, or "Out of usage" in red (`planOut`), on its own line under the name. */
  plan?: string;
  planOut?: boolean;
  /** At the row's end, before its controls: an account's usage numbers. */
  aside?: ReactNode;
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
      {mark && <ModelProviderMark mark={mark} />}
      <div className="row-label">
        {labelEditor ?? (
          <div className="models-title-line">
            <div className="row-title models-connection-name" id={nameId}>
              {label}
            </div>
            {place && <ModelPlaceBadge place={place} />}
          </div>
        )}
        {plan && (
          <div className="row-help models-row-plan" data-out={planOut ? "" : undefined}>
            {plan}
          </div>
        )}
        {(detail || account) && (
          <div className="row-help models-row-meta">
            {detail && <span className="models-row-detail">{detail}</span>}
            {detail && account && !noSep && (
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
        {aside}
        {children}
      </div>
    </div>
  );
}
