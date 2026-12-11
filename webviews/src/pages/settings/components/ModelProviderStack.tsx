// l10n-allow-file: collapsible provider stacks and multi-method inline account drawer.
import { useEffect, useId, useRef, useState } from "react";
import { Spinner } from "../../../agent-session/acpmux/conversation/icons";
import { Button } from "../../../ui/Button";
import { focusRoute } from "../../../ui/focusRoute";
import { Input } from "../../../ui/Input";
import { Menu, MenuButton, MenuItem, MenuPopup, MenuSeparator } from "../../../ui/Menu";
import { Tooltip } from "../../../ui/Tooltip";
import { ChiefHost } from "../../home-channels/chiefEditing";
import {
  defaultAccountLabel,
  rememberAccountEmails,
  resolveAccountLabel,
  setAccountLabel,
  useAccountLabels,
} from "../../shared/accountLabels";
import { ACCOUNT_ACTIONS } from "../../shared/signIn/accountSignIn";
import { DeviceSignInCard } from "../../shared/signIn/DeviceSignInCard";
import { userMessage } from "../../shared/userMessage";
import { useSettingsState, useStore } from "../context";
import { Switch } from "../editors/ToggleEditor";
import { planName } from "../harnesses";
import { Icon } from "../icons";
import {
  SETTINGS_SENTENCES,
  type HarnessesRun,
  type ModelConnection,
  type ModelsState,
  type ProviderAccount,
} from "../ops";
import { MAC_GOOGLE_SIGN_IN_HARNESS, providerById } from "../providerCatalog";
import type { SettingsStore } from "../store";
import { t } from "../strings";
import { ChatGPTBrowserForm, ChatGPTDeviceForm } from "./ChatGPTDevicePanel";
import { ClaudeLoginForm } from "./ClaudeLoginForm";
import { ClaudeSetupTokenForm } from "./ClaudeSetupTokenForm";
import { ConnectionError, ConnectionFooter, ConnectionRegion } from "./ModelConnectionFields";
import { ModelConnectionRow, type RowAction } from "./ModelConnectionRow";
import { ModelKeyForm } from "./ModelKeyForm";
import { ModelProviderMark } from "./ModelProviderMark";
import { modelEndpointBackend, type Run, type SetupSelection } from "./modelConnections";
import type { ProviderStack, StackItem, StackLoginMethod } from "./modelStacks";
import { terminalSignIn, useSettingsSignIn } from "./useSettingsSignIn";

/** Refreshes both Settings > Models and Swift's cached Harnesses accounts from acpmux. */
export async function refreshModelsAndHarnesses(store: SettingsStore): Promise<void> {
  await Promise.all([
    store.refreshModels(),
    store.runHarnesses({ action: "refresh" }).catch(() => ({ ok: false as const })),
  ]);
}

function isNotFoundText(text: string | undefined): boolean {
  if (!text) return false;
  const lower = text.toLowerCase();
  return (
    lower === "not_found" ||
    lower === "unknown_account" ||
    lower === "unknown_route" ||
    lower.includes("not found") ||
    lower.includes("unknown connection") ||
    lower.includes("unknown account") ||
    lower.includes("must be a listed account") ||
    lower.includes("needs a listed account")
  );
}

function isNotFoundError(err: unknown): boolean {
  if (!err || typeof err !== "object") return isNotFoundText(typeof err === "string" ? err : undefined);
  const value = err as { code?: unknown; reason?: unknown; message?: unknown };
  return (
    isNotFoundText(typeof value.code === "string" ? value.code : undefined) ||
    isNotFoundText(typeof value.reason === "string" ? value.reason : undefined) ||
    isNotFoundText(typeof value.message === "string" ? value.message : undefined)
  );
}

function collectMemberIds(members: readonly StackItem[]): string[] {
  const ids = new Set<string>();
  for (const member of members) {
    if (member.kind === "connection") {
      ids.add(member.connection.id);
      if (member.harnessAccount) ids.add(member.harnessAccount.id);
    } else {
      ids.add(member.account.id);
    }
  }
  return [...ids];
}

function familyForSubscription(conn: ModelConnection, harnessAccount?: ProviderAccount): "claude" | "codex" | null {
  if (conn.families[0] === "claude" || harnessAccount?.family === "claude") return "claude";
  if (conn.families[0] === "codex" || harnessAccount?.family === "codex") return "codex";
  return null;
}

/**
 * Nightly-safe, anti-hydra disconnect across every underlying member of a stack row.
 * Uses `ACCOUNT_ACTIONS.remove` first for non-builtin subscription/harness accounts so removal
 * never fails when Nightly omits `credentialInstance`, disables signed-out built-ins when other
 * accounts remain or a merged group is disconnected, clears local labels/emails, and refreshes
 * both models and harnesses.
 */
export async function disconnectStackMembers({
  store,
  run,
  members,
  hasOtherStackAccounts,
  cloud,
}: {
  store: SettingsStore;
  run: Run;
  members: readonly StackItem[];
  hasOtherStackAccounts: boolean;
  cloud: boolean;
}): Promise<{ ok: boolean; error?: string }> {
  const inPlace = Array.isArray(store.getSnapshot().accounts?.signInAccounts);
  const isMultiMember = members.length > 1;
  const disableSignedOutBuiltin = isMultiMember || hasOtherStackAccounts;
  const allIds = collectMemberIds(members);

  for (const member of members) {
    if (member.kind === "connection") {
      const conn = member.connection;
      if (conn.kind === "native-login") continue;
      const live = store.getSnapshot().models?.personal.connections.find((c) => c.id === conn.id);
      const instance = conn.credentialInstance ?? live?.credentialInstance ?? null;

      if (conn.kind === "claude-login" || conn.kind === "codex-login") {
        if (conn.signedIn) {
          if (conn.kind === "claude-login") {
            const ok = await run({ action: "signOutClaude", cloud });
            if (!ok && !isMultiMember) return { ok: false };
            if (!cloud && disableSignedOutBuiltin) {
              await run({ action: "enable", id: conn.id, on: false });
            }
          } else {
            let signedOut = false;
            if (inPlace) {
              const reply = await store.runAccountSignIn({
                action: ACCOUNT_ACTIONS.signOut,
                account: conn.id,
                provider: "codex",
              });
              if (reply.ok && !reply.value.reason && !reply.value.error) signedOut = true;
            }
            if (!signedOut) {
              await store.runHarnesses({ action: "accountSignOut", account: conn.id });
            }
            if (!cloud && disableSignedOutBuiltin) {
              await run({ action: "enable", id: conn.id, on: false });
            }
          }
        } else if (conn.enabled) {
          await run({ action: "enable", id: conn.id, on: false });
        }
        continue;
      }

      if (conn.kind === "subscription") {
        const family = familyForSubscription(conn, member.harnessAccount);
        let removed = false;
        if (inPlace && family) {
          const reply = await store.runAccountSignIn({
            action: ACCOUNT_ACTIONS.remove,
            account: conn.id,
            provider: family,
          });
          if (reply.ok && !reply.value.error && (!reply.value.reason || isNotFoundText(reply.value.reason))) {
            removed = true;
          }
        }
        if (!removed) {
          const hReply = await store.runHarnesses({ action: "accountRemove", account: conn.id });
          if (hReply.ok) {
            removed = true;
          } else if (isNotFoundError(hReply.error)) {
            if (instance !== null && live) {
              const ok = await run({ action: "remove", id: conn.id, instance });
              if (!ok) return { ok: false };
            }
            removed = true;
          } else if (instance !== null) {
            const ok = await run({ action: "remove", id: conn.id, instance });
            if (!ok) return { ok: false };
            removed = true;
          } else {
            return { ok: false, error: userMessage(hReply.error, SETTINGS_SENTENCES) };
          }
        }
        continue;
      }

      if (conn.endpoint) {
        const reply = await store.runAgents({
          action: "remove",
          id: conn.provider,
          endpointRevision: conn.endpoint.revision,
        });
        if (!reply.ok) {
          if (isMultiMember && isNotFoundError(reply.error)) continue;
          return { ok: false, error: userMessage(reply.error, SETTINGS_SENTENCES) };
        }
        continue;
      }

      const ok = await run({ action: "remove", id: conn.id, instance });
      if (!ok) return { ok: false };
      continue;
    }

    // Harness-only ProviderAccount member.
    const account = member.account;
    const family = account.family === "claude" || account.family === "codex" ? account.family : null;
    if (account.builtin) {
      if (account.signedIn && !account.key) {
        if (account.family === "claude") {
          await run({ action: "signOutClaude", cloud: false });
        } else if (account.family === "codex" && inPlace) {
          const reply = await store.runAccountSignIn({
            action: ACCOUNT_ACTIONS.signOut,
            account: account.id,
            provider: "codex",
          });
          if (!reply.ok || reply.value.reason || reply.value.error) {
            await store.runHarnesses({ action: "accountSignOut", account: account.id });
          }
        } else {
          await store.runHarnesses({ action: "accountSignOut", account: account.id });
        }
        if (disableSignedOutBuiltin) {
          await store.runHarnesses({ action: "accountEnable", account: account.id, on: false });
        }
      } else if (!account.signedIn && account.enabled) {
        await store.runHarnesses({ action: "accountEnable", account: account.id, on: false });
      }
      continue;
    }

    let removed = false;
    if (inPlace && family) {
      const reply = await store.runAccountSignIn({
        action: ACCOUNT_ACTIONS.remove,
        account: account.id,
        provider: family,
      });
      if (reply.ok && !reply.value.error && (!reply.value.reason || isNotFoundText(reply.value.reason))) {
        removed = true;
      }
    }
    if (!removed) {
      const hReply = await store.runHarnesses({ action: "accountRemove", account: account.id });
      if (!hReply.ok && !isNotFoundError(hReply.error)) {
        return { ok: false, error: userMessage(hReply.error, SETTINGS_SENTENCES) };
      }
    }
  }

  if (allIds.length > 0) {
    const clearedEmails: Record<string, null> = {};
    for (const id of allIds) {
      setAccountLabel(id, null);
      clearedEmails[id] = null;
    }
    rememberAccountEmails(clearedEmails);
  }

  if (cloud) {
    await store.refreshModels();
  } else {
    await refreshModelsAndHarnesses(store);
  }
  return { ok: true };
}

export function ModelProviderStack({
  stack,
  adding,
  initialMethod,
  models,
  ids,
  tools,
  busy,
  now,
  error,
  localConnectionFocus,
  request,
  openMenuKey,
  onMenuOpenChange,
  connectingId,
  onStartAdd,
  onCloseAdd,
  rowRun,
  panelRun,
  onMove,
  onSetup,
  onAction,
}: {
  stack: ProviderStack;
  adding: boolean;
  initialMethod?: StackLoginMethod["id"];
  models: ModelsState;
  ids: string[];
  tools: boolean;
  busy: boolean;
  now: number;
  error: string | null;
  localConnectionFocus?: string | null;
  request: string;
  openMenuKey: string | null;
  onMenuOpenChange(key: string, open: boolean): void;
  connectingId?: string;
  onStartAdd(): void;
  onCloseAdd(): void;
  rowRun: Run;
  panelRun: Run;
  onMove(id: string, to: number): void;
  onSetup(selection: SetupSelection, trigger: HTMLElement): void;
  onAction(action: RowAction, trigger: HTMLElement): void;
}) {
  const store = useStore();
  const [harnessBusy, setHarnessBusy] = useState(false);
  const [harnessError, setHarnessError] = useState<string | null>(null);
  const addTrigger = useRef<HTMLButtonElement>(null);
  const restoreFocusRef = useRef(false);

  const itemIdsKey = stack.items
    .map((item) => (item.kind === "connection" ? item.connection.id : `account:${item.account.id}`))
    .join(",");

  useEffect(() => {
    setHarnessError(null);
  }, [itemIdsKey, adding]);

  const count = stack.items.length;
  const countLabel = count === 1 ? "1 account" : `${count} accounts`;
  const defaultItem = findDefaultItem(stack.items);
  const rowBusy = busy || harnessBusy;

  useEffect(() => {
    if (adding) {
      restoreFocusRef.current = false;
      return;
    }
    if (!rowBusy && restoreFocusRef.current) {
      restoreFocusRef.current = false;
      focusRoute(addTrigger.current, "person", "Return focus to Add another account button after closing inline add", {
        preventScroll: true,
      });
    }
  }, [adding, rowBusy]);

  const handleCloseAdd = () => {
    restoreFocusRef.current = true;
    onCloseAdd();
  };

  const runHarness = async (gesture: HarnessesRun): Promise<boolean> => {
    setHarnessBusy(true);
    setHarnessError(null);
    try {
      const reply = await store.runHarnesses(gesture);
      if (!reply.ok) {
        setHarnessError(userMessage(reply.error, SETTINGS_SENTENCES));
        return false;
      }
      await store.refreshModels();
      return true;
    } catch (failure) {
      setHarnessError(userMessage(failure, SETTINGS_SENTENCES));
      return false;
    } finally {
      setHarnessBusy(false);
    }
  };

  const toggleMembers = async (item: StackItem, on: boolean) => {
    const members = item.members ?? [item];
    setHarnessBusy(true);
    setHarnessError(null);
    try {
      if (!on) {
        for (const member of members) {
          if (member.kind === "connection") {
            if (member.connection.kind === "native-login" || member.connection.kind === "endpoint") continue;
            if (member.connection.enabled) {
              await rowRun({ action: "enable", id: member.connection.id, on: false });
            }
          } else if (member.account.enabled) {
            const reply = await store.runHarnesses({ action: "accountEnable", account: member.account.id, on: false });
            if (!reply.ok) setHarnessError(userMessage(reply.error, SETTINGS_SENTENCES));
          }
        }
      } else {
        const signedInMembers = members.filter((m) =>
          m.kind === "connection" ? m.connection.signedIn : m.account.signedIn,
        );
        const targets = signedInMembers.length > 0 ? signedInMembers : [members[0]!];
        for (const member of targets) {
          if (member.kind === "connection") {
            if (member.connection.kind === "native-login" || member.connection.kind === "endpoint") continue;
            if (!member.connection.enabled) {
              await rowRun({ action: "enable", id: member.connection.id, on: true });
            }
          } else if (!member.account.enabled) {
            const reply = await store.runHarnesses({ action: "accountEnable", account: member.account.id, on: true });
            if (!reply.ok) setHarnessError(userMessage(reply.error, SETTINGS_SENTENCES));
          }
        }
      }
      await refreshModelsAndHarnesses(store);
    } finally {
      setHarnessBusy(false);
    }
  };

  const setDefaultForItem = async (target: DefaultTarget) => {
    setHarnessBusy(true);
    setHarnessError(null);
    try {
      const inPlace = Array.isArray(store.getSnapshot().accounts?.signInAccounts);
      if (target.kind === "chatgpt-plan") {
        let switched = false;
        if (inPlace) {
          const reply = await store.runAccountSignIn({
            action: ACCOUNT_ACTIONS.switch,
            account: target.id,
            provider: "codex",
          });
          if (reply.ok && !reply.value.reason && !reply.value.error) switched = true;
        }
        if (!switched) {
          const reply = await store.runHarnesses({ action: "accountDefault", account: target.id });
          if (!reply.ok) setHarnessError(userMessage(reply.error, SETTINGS_SENTENCES));
        }
      } else {
        const reply = await store.runHarnesses({ action: "accountDefault", account: target.id });
        if (!reply.ok) setHarnessError(userMessage(reply.error, SETTINGS_SENTENCES));
      }
      await refreshModelsAndHarnesses(store);
    } catch (failure) {
      setHarnessError(userMessage(failure, SETTINGS_SENTENCES));
    } finally {
      setHarnessBusy(false);
    }
  };

  const renameMembers = async (item: StackItem, trimmed: string): Promise<string | null> => {
    const members = item.members ?? [item];
    const allIds = collectMemberIds(members);
    const primaryEmail =
      item.kind === "connection"
        ? (item.connection.email ?? item.harnessAccount?.email ?? null)
        : (item.account.email ?? null);
    const primaryRaw = item.kind === "connection" ? item.connection.label : item.account.name;
    const primaryId = item.kind === "connection" ? item.connection.id : item.account.id;
    const emailSuffix =
      item.kind === "connection" && item.connection.kind === "chatgpt-plan" && primaryEmail ? ` (${primaryEmail})` : "";
    const baseLabel =
      emailSuffix && primaryRaw.endsWith(emailSuffix) ? primaryRaw.slice(0, -emailSuffix.length) : primaryRaw;
    const defaultLabel = defaultAccountLabel(primaryId, baseLabel, primaryEmail);

    if (!trimmed) {
      for (const id of allIds) setAccountLabel(id, null);
      return null;
    }

    let anyDaemonAttempted = false;
    let anyDaemonSucceeded = false;
    let anyNonDaemon = false;

    for (const member of members) {
      if (member.kind === "connection") {
        const conn = member.connection;
        if (conn.kind === "endpoint" && conn.endpoint) {
          if (new TextEncoder().encode(trimmed).length > 100) {
            return "Label must be 100 bytes or fewer.";
          }
          anyDaemonAttempted = true;
          try {
            await new ChiefHost(store.chiefCalls).addBackend(
              modelEndpointBackend(
                { ...conn.endpoint, name: trimmed, models: conn.endpoint.models.join(","), apiKey: "" },
                { id: conn.provider, own: true, typedKey: conn.signedIn },
                { revision: conn.endpoint.revision },
              ),
            );
            anyDaemonSucceeded = true;
          } catch (reason) {
            if (members.length === 1) return userMessage(reason, SETTINGS_SENTENCES);
            anyNonDaemon = true;
          }
          continue;
        }
        const canModelsRename =
          tools &&
          conn.kind !== "native-login" &&
          conn.kind !== "claude-login" &&
          (conn.kind === "codex-login" || !!conn.credentialInstance);
        if (canModelsRename) {
          anyDaemonAttempted = true;
          const ok = await rowRun({
            action: "rename",
            id: conn.id,
            instance: conn.credentialInstance ?? null,
            name: trimmed,
          });
          if (ok) anyDaemonSucceeded = true;
          else if (members.length === 1) return null;
          else anyNonDaemon = true;
          continue;
        }
        if (member.harnessAccount && member.harnessAccount.id !== "claude-login") {
          anyDaemonAttempted = true;
          const reply = await store.runHarnesses({
            action: "accountRename",
            account: member.harnessAccount.id,
            name: trimmed,
          });
          if (reply.ok) anyDaemonSucceeded = true;
          else if (members.length === 1) return userMessage(reply.error, SETTINGS_SENTENCES);
          else anyNonDaemon = true;
          continue;
        }
        anyNonDaemon = true;
        continue;
      }

      if (member.account.id !== "claude-login") {
        anyDaemonAttempted = true;
        const reply = await store.runHarnesses({
          action: "accountRename",
          account: member.account.id,
          name: trimmed,
        });
        if (reply.ok) anyDaemonSucceeded = true;
        else if (members.length === 1) return userMessage(reply.error, SETTINGS_SENTENCES);
        else anyNonDaemon = true;
      } else {
        anyNonDaemon = true;
      }
    }

    if (trimmed === defaultLabel || trimmed === baseLabel) {
      for (const id of allIds) setAccountLabel(id, null);
    } else if (!anyNonDaemon && anyDaemonSucceeded) {
      for (const id of allIds) setAccountLabel(id, null);
    } else {
      for (const id of allIds) setAccountLabel(id, trimmed);
    }

    if (anyDaemonAttempted) {
      await refreshModelsAndHarnesses(store);
    }
    return null;
  };

  return (
    <div className="models-stack" data-models-stack={stack.id} data-open="">
      <div className="row models-stack-parent">
        <div className="row-main">
          <ModelProviderMark mark={stack.mark} />
          <div className="row-label">
            <div className="models-title-line">
              <span className="row-title">{stack.name}</span>
              <span className="models-stack-count">{countLabel}</span>
            </div>
          </div>
        </div>
      </div>

      <div className="models-stack-children">
        {stack.items.map((item, idx) => {
          const isDefault = count > 1 && defaultItem === item;
          const defaultTarget = count > 1 && !isDefault ? defaultTargetForItem(item) : undefined;
          if (item.kind === "connection") {
            const connection = item.connection;
            const matched = item.harnessAccount;
            const key = connection.id;
            return (
              <ModelConnectionRow
                key={key}
                connection={connection}
                index={ids.indexOf(connection.id) >= 0 ? ids.indexOf(connection.id) : idx}
                count={ids.length}
                tools={tools}
                cloud={false}
                busy={rowBusy}
                now={now}
                focusRequest={localConnectionFocus === connection.id ? request : undefined}
                menuOpen={openMenuKey === key}
                onMenuOpenChange={(isOpen) => onMenuOpenChange(key, isOpen)}
                run={rowRun}
                connecting={connectingId === connection.id}
                onMove={(to) => onMove(connection.id, to)}
                onSetup={onSetup}
                onAction={onAction}
                stackChild
                harnessAccount={matched}
                isDefault={isDefault}
                members={item.members}
                mergedPlan={item.mergedPlan}
                mergedEnabled={item.mergedEnabled}
                mergedSignedIn={item.mergedSignedIn}
                hasOtherStackAccounts={count > 1}
                onToggleMerged={(on) => toggleMembers(item, on)}
                onRenameMerged={(name) => renameMembers(item, name)}
                onSetDefault={defaultTarget ? () => void setDefaultForItem(defaultTarget) : undefined}
              />
            );
          }
          return (
            <HarnessStackChildRow
              key={`account:${item.account.id}`}
              account={item.account}
              members={item.members}
              mergedPlan={item.mergedPlan}
              mergedEnabled={item.mergedEnabled}
              mergedSignedIn={item.mergedSignedIn}
              hasOtherStackAccounts={count > 1}
              isDefault={isDefault}
              canMakeDefault={Boolean(defaultTarget)}
              busy={rowBusy}
              menuOpen={openMenuKey === `account:${item.account.id}`}
              onMenuOpenChange={(isOpen) => onMenuOpenChange(`account:${item.account.id}`, isOpen)}
              runHarness={runHarness}
              onSetDefault={defaultTarget ? () => void setDefaultForItem(defaultTarget) : undefined}
              onToggle={(on) => void toggleMembers(item, on)}
              onRename={(name) => renameMembers(item, name)}
              onAction={onAction}
            />
          );
        })}

        {harnessError && (
          <div className="models-stack-error">
            <ConnectionError>{harnessError}</ConnectionError>
          </div>
        )}

        {adding ? (
          <InlineAddAccountDrawer
            key={`${stack.id}:${initialMethod ?? "default"}`}
            stack={stack}
            initialMethod={initialMethod}
            models={models}
            busy={rowBusy}
            error={error}
            panelRun={panelRun}
            runHarness={runHarness}
            onClose={handleCloseAdd}
          />
        ) : (
          stack.methods.length > 0 && (
            <button
              ref={addTrigger}
              type="button"
              className="models-stack-add-link"
              data-stack-add={stack.id}
              disabled={rowBusy}
              onClick={() => {
                if (
                  stack.methods.length === 1 &&
                  stack.methods[0]?.id === "endpoint" &&
                  stack.catalogId &&
                  addTrigger.current
                ) {
                  onSetup({ id: stack.catalogId }, addTrigger.current);
                  return;
                }
                onStartAdd();
              }}
            >
              <Icon name="plus" />
              <span>Add another {stack.name} account</span>
            </button>
          )
        )}
      </div>
    </div>
  );
}

function HarnessStackChildRow({
  account,
  members,
  mergedPlan,
  mergedEnabled,
  mergedSignedIn,
  hasOtherStackAccounts,
  isDefault,
  canMakeDefault,
  busy,
  menuOpen,
  onMenuOpenChange,
  runHarness,
  onSetDefault,
  onToggle,
  onRename,
  onAction,
}: {
  account: ProviderAccount;
  members?: StackItem[];
  mergedPlan?: string | null;
  mergedEnabled?: boolean;
  mergedSignedIn?: boolean;
  hasOtherStackAccounts: boolean;
  isDefault: boolean;
  canMakeDefault: boolean;
  busy: boolean;
  menuOpen: boolean;
  onMenuOpenChange(open: boolean): void;
  runHarness(gesture: HarnessesRun): Promise<boolean>;
  onSetDefault?(): void;
  onToggle(on: boolean): void;
  onRename(name: string): Promise<string | null>;
  onAction(action: RowAction, trigger: HTMLElement): void;
}) {
  const store = useStore();
  const accountLabels = useAccountLabels();
  const menuRef = useRef<HTMLButtonElement>(null);
  const signIn = useSettingsSignIn(() => {
    void refreshModelsAndHarnesses(store);
  });
  const nameId = useId();
  const [renaming, setRenaming] = useState<string | null>(null);
  const [renameSaving, setRenameSaving] = useState(false);
  const [renameError, setRenameError] = useState<string | null>(null);
  const [signingOut, setSigningOut] = useState(false);

  const effectiveEnabled = mergedEnabled ?? account.enabled;
  const effectiveSignedIn = mergedSignedIn ?? account.signedIn;
  const isMergedMulti = (members?.length ?? 0) > 1;
  const rowBusy = busy || renameSaving || signingOut || Boolean(signIn.running);
  const loading = signingOut || Boolean(signIn.running);
  const plan = planName(account.family, mergedPlan ?? account.plan);
  const tierTag = account.key ? "API key" : (plan ?? "Subscription");
  const cardFamily = account.family === "claude" || account.family === "codex" ? account.family : null;
  const allowEmptyRename =
    account.id === "claude-login" ||
    (members?.some((m) =>
      m.kind === "connection"
        ? m.connection.kind === "claude-login" || m.connection.kind === "native-login"
        : m.account.id === "claude-login",
    ) ??
      false);
  const defaultLabel = defaultAccountLabel(account.id, account.name, account.email);
  const displayName = resolveAccountLabel(account.id, defaultLabel, accountLabels);
  const showEmailMeta = Boolean(account.email && account.email.toLowerCase() !== displayName.toLowerCase());
  const warning = effectiveEnabled && !effectiveSignedIn ? t("settingsWindow.models.status.signInNeeded") : undefined;
  const status = !effectiveEnabled ? t("settingsWindow.models.status.turnedOff") : (renameError ?? warning);
  const statusWarning = renameError ?? warning;
  const canDisconnectDialog = isMergedMulti || !account.builtin;
  const canDisconnectBuiltin = !isMergedMulti && account.builtin && !account.key && effectiveSignedIn;
  const canRemoveBuiltin = !isMergedMulti && account.builtin && !effectiveSignedIn;

  const beginSignIn = () => {
    const inTerminal = () => void runHarness({ action: "accountSignIn", account: account.id });
    if (cardFamily && signIn.inPlace) signIn.begin(cardFamily, account.id, inTerminal);
    else inTerminal();
  };

  const signOutAccount = async () => {
    if (rowBusy) return;
    setSigningOut(true);
    try {
      rememberAccountEmails({ [account.id]: null });
      if (cardFamily && signIn.inPlace) {
        const reply = await store.runAccountSignIn({
          action: ACCOUNT_ACTIONS.signOut,
          account: account.id,
          provider: cardFamily,
        });
        await refreshModelsAndHarnesses(store);
        if (reply.ok && !reply.value.reason) return;
      }
      await runHarness({ action: "accountSignOut", account: account.id });
    } finally {
      setSigningOut(false);
    }
  };

  const commitRename = async () => {
    if (renaming === null || rowBusy) return;
    const trimmed = renaming.trim();
    setRenameError(null);
    if (!trimmed && !allowEmptyRename) {
      setRenaming(null);
      return;
    }
    if (trimmed && trimmed === displayName) {
      setRenaming(null);
      return;
    }
    setRenameSaving(true);
    try {
      const err = await onRename(trimmed);
      if (err) setRenameError(err);
      else setRenaming(null);
    } finally {
      setRenameSaving(false);
    }
  };

  const iconLabel = loading ? undefined : statusWarning;

  return (
    <div className="row models-connection models-stack-child" data-account={account.id}>
      <div className="row-main">
        <div className="row-label">
          {renaming !== null ? (
            <form
              className="models-inline-rename"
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
              <Button
                type="submit"
                size="sm"
                variant="solid"
                disabled={rowBusy || (!allowEmptyRename && !renaming.trim())}
              >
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
          ) : (
            <div className="models-title-line">
              <div className="row-title models-connection-name" id={nameId}>
                {displayName}
              </div>
              {isDefault && (
                <>
                  <span className="models-row-sep" aria-hidden="true">
                    ·
                  </span>
                  <span className="models-stack-role">{t("settingsWindow.harnesses.accounts.default")}</span>
                </>
              )}
              <span className="models-row-sep" aria-hidden="true">
                ·
              </span>
              <span className="models-stack-role">{tierTag}</span>
            </div>
          )}
          {showEmailMeta && (
            <div className="row-help models-row-meta">
              <span className="models-account-email">{account.email}</span>
            </div>
          )}
          {status && (
            <div className="row-help models-row-status" data-warning={statusWarning ? "" : undefined}>
              {status}
            </div>
          )}
        </div>
        <div className="row-control">
          <Tooltip label={iconLabel} disabled={!iconLabel}>
            <span
              className="models-status-slot"
              data-warning={!loading && statusWarning ? "" : undefined}
              role={iconLabel ? "img" : undefined}
              aria-label={iconLabel}
            >
              {loading ? <Spinner size={16} loading /> : statusWarning ? <Icon name="warning" /> : null}
            </span>
          </Tooltip>
          {!account.key && !effectiveSignedIn && (
            <Button type="button" variant="solid" size="sm" disabled={rowBusy} onClick={beginSignIn}>
              {t("settingsWindow.harnesses.signIn")}
            </Button>
          )}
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
              buttonRef={menuRef}
              data-menu={`account-${account.id}`}
              label={t("settingsWindow.models.more", displayName)}
              aria-disabled={rowBusy || undefined}
            >
              <Icon name="ellipsis" />
            </MenuButton>
            <MenuPopup align="end" className="models-row-menu">
              {canMakeDefault && onSetDefault && (
                <MenuItem data-value="default" onSelect={onSetDefault}>
                  <Icon name="checkmark" />
                  {t("settingsWindow.harnesses.accounts.makeDefault")}
                </MenuItem>
              )}
              {!account.key && (
                <MenuItem data-value="signInAgain" onSelect={beginSignIn}>
                  <Icon name="reset" />
                  {t("settingsWindow.models.reauthenticate")}
                </MenuItem>
              )}
              <MenuItem
                data-value="rename"
                onSelect={() => {
                  setRenameError(null);
                  setRenaming(displayName);
                }}
              >
                <Icon name="textformat" />
                Edit label
              </MenuItem>
              {(canDisconnectBuiltin || canDisconnectDialog || canRemoveBuiltin) && <MenuSeparator />}
              {canDisconnectBuiltin && (
                <MenuItem
                  className="ui-menu-item-destructive"
                  data-value="signOut"
                  onSelect={() => void signOutAccount()}
                >
                  <Icon name="link.slash" />
                  {t("settingsWindow.models.disconnect")}
                </MenuItem>
              )}
              {canRemoveBuiltin && (
                <MenuItem
                  className="ui-menu-item-destructive"
                  data-value="remove"
                  onSelect={() => {
                    setAccountLabel(account.id, null);
                    rememberAccountEmails({ [account.id]: null });
                    void runHarness({ action: "accountEnable", account: account.id, on: false });
                  }}
                >
                  <Icon name="link.slash" />
                  {t("settingsWindow.remove")}
                </MenuItem>
              )}
              {canDisconnectDialog && (
                <MenuItem
                  className="ui-menu-item-destructive"
                  data-value="remove"
                  onSelect={() => {
                    if (menuRef.current) {
                      onAction(
                        {
                          kind: "disconnect",
                          harnessAccount: account,
                          members,
                          hasOtherStackAccounts,
                        },
                        menuRef.current,
                      );
                    }
                  }}
                >
                  <Icon name="link.slash" />
                  {t("settingsWindow.models.disconnect")}
                </MenuItem>
              )}
            </MenuPopup>
          </Menu>
          <Switch checked={effectiveEnabled} disabled={rowBusy} labelId={nameId} onToggle={onToggle} />
        </div>
      </div>
      {signIn.running && (
        <div className="harness-sign-in" data-account-sign-in={account.id}>
          <DeviceSignInCard family={signIn.running.family} view={signIn.running.view} {...signIn.card} />
        </div>
      )}
    </div>
  );
}

export function InlineAddAccountDrawer({
  stack,
  initialMethod,
  inDialog,
  models,
  busy,
  error,
  panelRun,
  runHarness,
  onClose,
  onCancel,
}: {
  stack: ProviderStack;
  initialMethod?: StackLoginMethod["id"];
  inDialog?: boolean;
  models: ModelsState;
  busy: boolean;
  error: string | null;
  panelRun: Run;
  runHarness?(gesture: HarnessesRun): Promise<boolean>;
  onClose(): void;
  onCancel?(): void;
}) {
  const store = useStore();
  // acpmux's harness health says whether Claude Code is below the floor cmux runs (`updateNeeded`):
  // the drawer offers the update from that record only, never from a sign-in reply.
  const harnessRows = useSettingsState().harnesses?.harnesses;
  const claudeUpdateNeeded = harnessRows?.some((row) => row.id === "claude" && row.updateNeeded === true) ?? false;
  const labelId = useId();
  const [methodId, setMethodId] = useState<StackLoginMethod["id"]>(
    initialMethod && stack.methods.some((m) => m.id === initialMethod)
      ? initialMethod
      : (stack.methods[0]?.id ?? "browser"),
  );
  const [label, setLabel] = useState("");
  const [cliBusy, setCliBusy] = useState(false);
  const [localError, setLocalError] = useState<string | null>(null);
  const kimiCatalog = providerById("kimi-code");
  const [kimiRegion, setKimiRegion] = useState(
    (models.deviceProvider === "kimi" ? models.deviceRegion : undefined) ?? kimiCatalog?.regions?.[0]?.id ?? "",
  );
  const activeMethod = stack.methods.find((m) => m.id === methodId) ?? stack.methods[0];
  const completeAdd = () => {
    void refreshModelsAndHarnesses(store);
    onClose();
  };
  const accountSignIn = useSettingsSignIn(() => {
    completeAdd();
  });

  const dispatchHarness = async (gesture: HarnessesRun): Promise<boolean> => {
    if (runHarness) return runHarness(gesture);
    try {
      const reply = await store.runHarnesses(gesture);
      if (!reply.ok) {
        setLocalError(userMessage(reply.error, SETTINGS_SENTENCES));
        return false;
      }
      await store.refreshModels();
      return true;
    } catch (failure) {
      setLocalError(userMessage(failure, SETTINGS_SENTENCES));
      return false;
    }
  };

  const devicePhase = models.chatgptDevice?.phase;
  const devicePending = devicePhase === "starting" || devicePhase === "waiting" || devicePhase === "cancelling";
  const browserPending = !!models.chatgpt.attempt;
  const tokenPending = !!(models.claudeToken?.attempt || models.claudeToken?.phase);
  const claudePhase = models.claudeLogin?.phase;
  const claudePending =
    claudePhase === "preparing" ||
    claudePhase === "approving" ||
    claudePhase === "code" ||
    claudePhase === "cancelling";
  const inFlight =
    busy ||
    cliBusy ||
    Boolean(accountSignIn.running) ||
    devicePending ||
    browserPending ||
    tokenPending ||
    claudePending;

  const localClaudeUnavailable =
    stack.id === "claude"
      ? claudeUpdateNeeded
        ? t("settingsWindow.models.claude.update")
        : models.claudeCodeAvailable === false || models.claudeLogin?.error === "cli_missing"
          ? t("settingsWindow.models.catalog.needsClaudeCode")
          : undefined
      : undefined;
  // A Claude Code below the minimum: every way that runs the CLI offers one action, the update in
  // place (Settings > Agents' own update), with no red line. An API key needs no CLI.
  const updateClaude = stack.id === "claude" && claudeUpdateNeeded && activeMethod?.id !== "key";
  // Codex's device code on a host with the in-place sign-in: `codex login --device-auth` in its own
  // account home, so it lists and merges like a browser sign-in. An older host keeps the ChatGPT plan form.
  const codexDeviceInPlace = stack.id === "codex" && activeMethod?.id === "device" && accountSignIn.inPlace;

  const cancelAll = () => {
    if (accountSignIn.running) accountSignIn.card.onCancel?.();
    if (onCancel) {
      onCancel();
      return;
    }
    if (devicePhase === "starting" || devicePhase === "waiting") {
      void panelRun({ action: "cancelChatGPTDevice" });
    }
    if (browserPending) {
      void panelRun({ action: "cancelChatGPT" });
    }
    if (tokenPending) {
      void panelRun({ action: "cancelClaudeToken" });
    }
    if (claudePhase === "preparing" || claudePhase === "approving" || claudePhase === "code") {
      void panelRun({ action: "cancelClaudeLogin", cloud: false });
    }
    onClose();
  };

  const suggestedLabel =
    stack.items.length === 0
      ? "Personal"
      : stack.items.length === 1
        ? "Work"
        : `${stack.name} ${stack.items.length + 1}`;
  const keyProvider = activeMethod?.keyProviderId ? providerById(activeMethod.keyProviderId) : undefined;
  const isKeyProvider = keyProvider?.kind === "api-key" ? keyProvider : undefined;
  const canCheck = models.connectionTools === true;
  const trimmedLabel = label.trim();
  const showLabelField = !(
    (activeMethod?.id === "cli" && !activeMethod.accountFamily) ||
    activeMethod?.id === "endpoint"
  );

  const startBrowserSignIn = () => {
    setLocalError(null);
    if (activeMethod?.accountFamily) {
      const family = activeMethod.accountFamily;
      const fallback = () => {
        void dispatchHarness(terminalSignIn(family, null, trimmedLabel || undefined)).then((ok) => {
          if (ok) onClose();
        });
      };
      if (accountSignIn.inPlace) {
        // Codex: Sign in with ChatGPT in the browser (`codex login`), not a device code an org can turn off.
        accountSignIn.begin(
          family,
          null,
          fallback,
          trimmedLabel || undefined,
          family === "codex" ? "browser" : undefined,
        );
      } else if (family === "codex") {
        void panelRun({ action: "connectChatGPT" });
      } else {
        fallback();
      }
      return;
    }
    if (stack.id === "antigravity") startGoogleSignIn();
  };

  // Antigravity's Google sign-in: in place (the page opens in the default browser and
  // the card takes the code it shows), when agy is here and the host runs in-place sign-ins.
  // Otherwise the terminal tab, which installs Antigravity first when it is missing.
  const googleInPlace =
    stack.id === "antigravity" &&
    accountSignIn.inPlace &&
    (harnessRows?.some((row) => row.id === MAC_GOOGLE_SIGN_IN_HARNESS && !row.problem) ?? false);
  const startGoogleSignIn = () => {
    const terminal = () => {
      setCliBusy(true);
      void dispatchHarness({ action: "signIn", id: MAC_GOOGLE_SIGN_IN_HARNESS }).then((ok) => {
        setCliBusy(false);
        if (ok) onClose();
      });
    };
    if (googleInPlace) accountSignIn.begin("antigravity", null, terminal);
    else terminal();
  };

  const startDeviceSignIn = () => {
    setLocalError(null);
    const fallback = () => {
      void dispatchHarness(terminalSignIn("codex", null, trimmedLabel || undefined)).then((ok) => {
        if (ok) onClose();
      });
    };
    accountSignIn.begin("codex", null, fallback, trimmedLabel || undefined, "device");
  };

  const signInCard = () =>
    accountSignIn.running ? (
      <DeviceSignInCard
        family={accountSignIn.running.family}
        view={accountSignIn.running.view}
        {...accountSignIn.card}
        onDone={() => {
          accountSignIn.card.onDone?.();
          completeAdd();
        }}
        onCancel={cancelAll}
      />
    ) : null;

  const startCliSignIn = async () => {
    setLocalError(null);
    setCliBusy(true);
    try {
      if (activeMethod?.accountFamily) {
        const ok = await dispatchHarness({
          action: "accountAdd",
          family: activeMethod.accountFamily,
          way: "new",
          ...(trimmedLabel ? { name: trimmedLabel } : {}),
        });
        if (ok) onClose();
      } else if (stack.id === "antigravity") {
        startGoogleSignIn();
      }
    } finally {
      setCliBusy(false);
    }
  };

  return (
    <div
      className={inDialog ? "models-inline-add models-inline-add-dialog" : "models-inline-add"}
      data-models-inline-add={stack.id}
    >
      {!inDialog && (
        <div className="models-inline-add-head">
          <div>
            <div className="models-inline-add-title">Add account to {stack.name}</div>
            <div className="row-help">Give it a label and choose how to sign in or connect credentials.</div>
          </div>
          <Button
            type="button"
            variant="ghost"
            size="sm"
            icon
            aria-label={t("settingsWindow.cancel")}
            onClick={cancelAll}
          >
            <Icon name="xmark" />
          </Button>
        </div>
      )}

      {showLabelField && (
        <div className="models-field models-inline-label-field">
          <label htmlFor={labelId}>Account label (optional)</label>
          <Input
            id={labelId}
            className="field"
            autoComplete="off"
            maxLength={128}
            placeholder={`e.g. ${suggestedLabel}`}
            value={label}
            disabled={inFlight}
            onChange={(event) => setLabel(event.target.value)}
          />
        </div>
      )}

      {stack.methods.length > 1 && (
        <div className="models-method-grid" role="group" aria-label="Sign-in method">
          {stack.methods.map((method) => (
            <button
              key={method.id}
              type="button"
              className="models-method-card"
              aria-pressed={activeMethod?.id === method.id}
              disabled={inFlight}
              onClick={() => {
                setLocalError(null);
                setMethodId(method.id);
              }}
            >
              <span className="models-method-card-top">
                <Icon name={method.icon} />
                <span>{method.label}</span>
              </span>
              <span className="models-method-card-desc">{method.desc}</span>
            </button>
          ))}
        </div>
      )}

      <div className="models-inline-add-body">
        {updateClaude && (
          <form
            className="models-form"
            data-models-claude-update=""
            onSubmit={(event) => {
              event.preventDefault();
              void store.runHarnesses({ action: "update", id: "claude" });
            }}
          >
            <ConnectionFooter
              busy={busy}
              onClose={cancelAll}
              label={t("settingsWindow.models.claude.update")}
              connectAction="updateClaude"
            />
          </form>
        )}
        {!updateClaude && activeMethod?.id === "browser" && (
          <div className="models-form">
            {accountSignIn.running ? (
              signInCard()
            ) : activeMethod.accountFamily === "codex" && models.chatgpt.attempt ? (
              <ChatGPTBrowserForm
                models={models}
                busy={busy}
                failure={error}
                run={panelRun}
                onClose={completeAdd}
              />
            ) : activeMethod.accountFamily === "claude" && (!accountSignIn.inPlace || localClaudeUnavailable) ? (
              <ClaudeLoginForm
                models={models}
                cloud={false}
                busy={busy}
                run={panelRun}
                onClose={completeAdd}
                onCancel={cancelAll}
                allowConnected
                unavailable={localClaudeUnavailable}
                error={error}
              />
            ) : (
              <>
                <p className="row-help">Opens {stack.name} in your default browser.</p>
                {(localError || error) && <ConnectionError>{localError ?? error}</ConnectionError>}
                <div className="models-inline-actions">
                  <Button type="button" variant="ghost" size="sm" onClick={cancelAll}>
                    {t("settingsWindow.cancel")}
                  </Button>
                  <Button type="button" variant="solid" size="sm" disabled={inFlight} onClick={startBrowserSignIn}>
                    Sign in with {stack.name}
                  </Button>
                </div>
              </>
            )}
          </div>
        )}

        {codexDeviceInPlace && (
          <div className="models-form">
            {accountSignIn.running ? (
              signInCard()
            ) : (
              <>
                <p className="row-help">Shows a one-time code to enter on the ChatGPT page.</p>
                {(localError || error) && <ConnectionError>{localError ?? error}</ConnectionError>}
                <div className="models-inline-actions">
                  <Button type="button" variant="ghost" size="sm" onClick={cancelAll}>
                    {t("settingsWindow.cancel")}
                  </Button>
                  <Button
                    type="button"
                    variant="solid"
                    size="sm"
                    data-models-action="chatgptDeviceCode"
                    disabled={inFlight}
                    onClick={startDeviceSignIn}
                  >
                    Get a code
                  </Button>
                </div>
              </>
            )}
          </div>
        )}

        {!codexDeviceInPlace && activeMethod?.id === "device" && activeMethod.deviceProvider && (
          <ChatGPTDeviceForm
            signIn={activeMethod.deviceProvider}
            region={activeMethod.deviceProvider === "kimi" ? kimiRegion : undefined}
            models={models}
            busy={busy}
            run={panelRun}
            onClose={completeAdd}
            onCancel={cancelAll}
            error={error}
          >
            {activeMethod.deviceProvider === "kimi" && kimiCatalog && (
              <ConnectionRegion
                provider={kimiCatalog}
                value={kimiRegion}
                onChange={setKimiRegion}
                disabled={busy || devicePending}
              />
            )}
          </ChatGPTDeviceForm>
        )}

        {!updateClaude && activeMethod?.id === "token" && (
          <ClaudeSetupTokenForm
            state={models.claudeToken}
            unavailable={localClaudeUnavailable}
            busy={busy}
            run={panelRun}
            label={trimmedLabel || undefined}
            hideLabelField
            error={error}
            onDone={completeAdd}
            onCancel={cancelAll}
          />
        )}

        {!updateClaude && activeMethod?.id === "cli" && (
          <div className="models-form">
            {accountSignIn.running ? (
              signInCard()
            ) : (
              <>
                <p className="row-help">
                  {activeMethod.accountFamily
                    ? `Opens a cmux terminal running the ${stack.name} CLI login inside its own isolated profile folder.`
                    : googleInPlace
                      ? "Opens Google sign-in in your default browser."
                      : `Opens Google sign-in for ${stack.name} in a cmux terminal tab.`}
                </p>
                {(localError || error) && <ConnectionError>{localError ?? error}</ConnectionError>}
                <div className="models-inline-actions">
                  <Button type="button" variant="ghost" size="sm" onClick={cancelAll}>
                    {t("settingsWindow.cancel")}
                  </Button>
                  <Button
                    type="button"
                    variant="solid"
                    size="sm"
                    disabled={inFlight}
                    onClick={() => void startCliSignIn()}
                  >
                    {activeMethod.accountFamily
                      ? "Open CLI login"
                      : googleInPlace
                        ? "Sign in with Google"
                        : "Continue in terminal"}
                  </Button>
                </div>
              </>
            )}
          </div>
        )}

        {activeMethod?.id === "key" && isKeyProvider && (
          <ModelKeyForm
            provider={isKeyProvider}
            canCheck={canCheck}
            cloud={false}
            busy={busy}
            initialLabel={label}
            hideLabelField
            error={error}
            run={panelRun}
            onClose={completeAdd}
            onCancel={cancelAll}
          />
        )}
      </div>
    </div>
  );
}

type DefaultTarget = { kind: "harness"; id: string } | { kind: "chatgpt-plan"; id: string };

function defaultTargetForItem(item: StackItem): DefaultTarget | undefined {
  if (!isDefaultEligible(item)) return undefined;
  const members = item.members ?? [item];
  for (const member of members) {
    if (member.kind === "connection" && member.harnessAccount?.signedIn && member.harnessAccount.enabled) {
      return { kind: "harness", id: member.harnessAccount.id };
    }
    if (member.kind === "harness-account" && member.account.signedIn && member.account.enabled) {
      return { kind: "harness", id: member.account.id };
    }
  }
  for (const member of members) {
    if (member.kind === "connection" && member.harnessAccount?.enabled) {
      return { kind: "harness", id: member.harnessAccount.id };
    }
    if (member.kind === "harness-account" && member.account.enabled) {
      return { kind: "harness", id: member.account.id };
    }
  }
  if (
    item.kind === "connection" &&
    item.connection.kind === "chatgpt-plan" &&
    item.connection.enabled &&
    item.connection.signedIn
  ) {
    return { kind: "chatgpt-plan", id: item.connection.id };
  }
  return undefined;
}

function isDefaultEligible(item: StackItem): boolean {
  if (item.kind === "connection") {
    if (item.connection.kind === "endpoint" || item.connection.kind === "native-login") return false;
  }
  const enabled =
    item.mergedEnabled ?? (item.kind === "harness-account" ? item.account.enabled : item.connection.enabled);
  const signedIn =
    item.mergedSignedIn ?? (item.kind === "harness-account" ? item.account.signedIn : item.connection.signedIn);
  return enabled && signedIn;
}

function isExplicitDefault(item: StackItem): boolean {
  if (item.mergedDefault !== undefined) return item.mergedDefault;
  return item.kind === "harness-account"
    ? Boolean(item.account.default)
    : Boolean(item.harnessAccount?.default || item.connection.defaultFor.length > 0);
}

function findDefaultItem(items: readonly StackItem[]): StackItem | undefined {
  const eligible = items.filter(isDefaultEligible);
  return eligible.find(isExplicitDefault) ?? eligible[0];
}
