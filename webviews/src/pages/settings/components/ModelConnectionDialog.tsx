import { useCallback, useRef, useState, type RefObject } from "react";
import { Input } from "../../../ui/Input";
import { Button } from "../../../ui/Button";
import { Dialog, DialogDescription, DialogTitle } from "../../../ui/Dialog";
import { keyedIconProps } from "../../../ui/DialogButton";
import { focusRoute } from "../../../ui/focusRoute";
import { defaultAccountLabel, resolveAccountLabel, useAccountLabels } from "../../shared/accountLabels";
import { DeviceSignInCard } from "../../shared/signIn/DeviceSignInCard";
import { userMessage } from "../../shared/userMessage";
import { useSettingsState, useStore } from "../context";
import { Icon } from "../icons";
import { SETTINGS_SENTENCES, type ModelConnection, type ModelsState } from "../ops";
import {
  isDeviceSignIn,
  isGoogleSignIn,
  MAC_GOOGLE_SIGN_IN_HARNESS,
  providerDialogTitle,
  regionForUrl,
  providerName,
  type CatalogProvider,
  type LocalSignIn,
  ENDPOINT_MARK,
} from "../providerCatalog";
import { t } from "../strings";
import { ChatGPTBrowserForm, ChatGPTDeviceForm } from "./ChatGPTDevicePanel";
import { ClaudeLoginForm } from "./ClaudeLoginForm";
import { ClaudeSetupTokenForm, ClaudeTokenForm } from "./ClaudeSetupTokenForm";
import { GoogleLoginForm } from "./GoogleLoginForm";
import { ConnectionError, ConnectionFooter, ConnectionRegion, SignInWaiting } from "./ModelConnectionFields";
import { ModelEndpointForm } from "./ModelEndpointForm";
import { ModelKeyForm } from "./ModelKeyForm";
import type { RowAction } from "./ModelConnectionRow";
import { ModelProviderMark } from "./ModelProviderMark";
import { InlineAddAccountDrawer } from "./ModelProviderStack";
import { disconnectStackMembers, refreshModelsAndHarnesses } from "./modelStackActions";
import { stackById, stackRouteForCatalogId, type StackItem } from "./modelStacks";
import { ChiefHost } from "../../home-channels/chiefEditing";
import { chatgptErrorText, markOf, modelEndpointBackend, type Run } from "./modelConnections";
import { useSettingsSignIn, terminalSignIn } from "./useSettingsSignIn";

/** Stacks whose first sign-in opens their own drawer from Add Provider. Antigravity keeps its own
 * form below: it installs agy first when it is missing. */
const SIGN_IN_STACKS = new Set(["grok", "copilot"]);

export function ModelConnectionDialog({
  visit,
  cloud,
  recoverClaude,
  allowClaudeToken,
  allowChatGPTBrowser,
  tokenPending,
  claudePending,
  devicePending,
  claudeAttemptBlocked,
  useSettingsClaudeLogin,
  provider,
  models,
  busy,
  error,
  run,
  setSaving,
  onClose,
  onDismiss,
  onPickProvider,
  target,
  edit,
  onKeyReplaced,
  rowAction,
  returnFocus,
}: {
  visit: string;
  cloud: boolean;
  recoverClaude?: boolean;
  allowClaudeToken: boolean;
  allowChatGPTBrowser: boolean;
  tokenPending: boolean;
  claudePending: boolean;
  devicePending: boolean;
  claudeAttemptBlocked?: boolean;
  useSettingsClaudeLogin?: boolean;
  provider?: CatalogProvider;
  models?: ModelsState;
  busy: boolean;
  error: string | null;
  run: Run;
  setSaving(saving: boolean): void;
  onClose(): void;
  onDismiss(): void;
  onPickProvider?(id: string): void;
  target?: string;
  edit?: ModelConnection;
  onKeyReplaced?(): void;
  rowAction?: RowAction;
  returnFocus: RefObject<HTMLElement | null>;
}) {
  const store = useStore();
  // acpmux's harness health says whether Claude Code is below the floor cmux runs (`updateNeeded`):
  // the dialog asks for an update from that record only, never from a sign-in reply.
  const claudeUpdateNeeded =
    useSettingsState().harnesses?.harnesses.some((row) => row.id === "claude" && row.updateNeeded === true) ?? false;
  const accountLabels = useAccountLabels();
  const accountSignIn = useSettingsSignIn(() => {
    void store.refreshModels();
    if (!cloud) void store.runHarnesses({ action: "refresh" });
    onClose();
  });
  const heading = useRef<HTMLDivElement>(null);
  const focusHeading = useCallback((node: HTMLDivElement | null) => {
    heading.current = node;
    focusRoute(node, "system", "Focus the current model connection dialog heading", { preventScroll: true });
  }, []);
  const connection = rowAction && "connection" in rowAction ? rowAction.connection : undefined;
  const harnessAccount = rowAction?.kind === "disconnect" ? rowAction.harnessAccount : undefined;
  const directClaude = provider?.kind === "claude-login" || provider?.id === "claude-login";
  const standaloneChatGPT = models?.personal.connections.some(
    (row) => row.id === target && row.kind === "chatgpt-plan",
  );
  const chatgptAccount = models?.personal.connections.find((row) => row.id === target && row.kind === "chatgpt-plan");
  const localClaudeUnavailable =
    !cloud && directClaude
      ? claudeUpdateNeeded
        ? t("settingsWindow.models.claude.update")
        : models?.claudeCodeAvailable === false || models?.claudeLogin?.error === "cli_missing"
          ? t("settingsWindow.models.catalog.needsClaudeCode")
          : undefined
      : undefined;
  const browserPending = allowChatGPTBrowser && !!models?.chatgpt.attempt;
  // ChatGPT's device code, the fallback the person asked for (a browser that cannot reach localhost).
  const [useCode, setUseCode] = useState(false);
  // A device attempt already on screen (its code, its failure) stays the device form.
  const chatgptDeviceShown =
    (models?.deviceProvider ?? "chatgpt") === "chatgpt" &&
    !!models?.chatgptDevice &&
    (models?.deviceTarget ?? undefined) === target;
  // A Claude Code below the minimum (acpmux `CLAUDE_AUTH_MIN_VERSION`): the dialog's one action
  // updates it in place, no red text (Leo 2026-12-08: "it's telling me to update for some reason").
  const updateClaude = !cloud && directClaude && claudeUpdateNeeded;
  // Sign-ins (Claude, ChatGPT, Antigravity) show their title and one action: no paragraphs.
  const signInDialog = !rowAction && (directClaude || provider?.kind === "subscription");
  const accountFamily =
    !cloud &&
    !useSettingsClaudeLogin &&
    accountSignIn.inPlace &&
    !browserPending &&
    !(allowClaudeToken && tokenPending) &&
    !localClaudeUnavailable
      ? directClaude
        ? "claude"
        : (provider?.id === "chatgpt" && !standaloneChatGPT) || provider?.id === "codex-login"
          ? "codex"
          : // Antigravity's and Gemini's Google sign-in in place (Leo, 2026-12-08: "there's no thing that
            // pops up and it takes me to a terminal even though i dont think it needs to do that"): the
            // card opens Google's page beside the window and takes the code it ends on. Connect on a
            // signed-in Antigravity adds another Google account ("it's not even asking me to do a new one").
            provider?.kind === "subscription" && isGoogleSignIn(provider.signIn)
            ? provider.signIn
            : undefined
      : undefined;
  // A first sign-in for a provider with no stack yet (SuperGrok, Copilot) gets the
  // same drawer its stack shows, opened on the picked way. Its API key keeps the key form below.
  const pickedRoute = provider ? stackRouteForCatalogId(provider.id) : null;
  const pickedSignInStack =
    pickedRoute && SIGN_IN_STACKS.has(pickedRoute.stackId) && pickedRoute.methodId !== "key" ? pickedRoute : null;
  const unifiedMultiMethodStack =
    !cloud && !rowAction && !target && !edit && !useSettingsClaudeLogin
      ? directClaude
        ? stackById("claude")
        : provider?.id === "chatgpt"
          ? stackById("codex")
          : pickedSignInStack
            ? stackById(pickedSignInStack.stackId)
            : undefined
      : undefined;
  const dismiss = () => {
    if (accountFamily) accountSignIn.card.onCancel?.();
    onDismiss();
  };
  const replacingClaudeToken = rowAction?.kind === "replaceClaudeToken";
  const rowActionLabel = connection
    ? resolveAccountLabel(
        connection.id,
        defaultAccountLabel(connection.id, connection.label, connection.email),
        accountLabels,
      )
    : harnessAccount
      ? resolveAccountLabel(
          harnessAccount.id,
          defaultAccountLabel(harnessAccount.id, harnessAccount.name, harnessAccount.email),
          accountLabels,
        )
      : "";
  const title = rowAction
    ? t(
        replacingClaudeToken
          ? "settingsWindow.models.editTitle"
          : rowAction.kind === "rename"
            ? "settingsWindow.models.renameTitle"
            : "settingsWindow.models.disconnectTitle",
        rowActionLabel,
      )
    : provider
      ? edit
        ? t("settingsWindow.models.editTitle", edit.kind === "endpoint" ? edit.label : providerName(provider))
        : directClaude
          ? t(cloud ? "settingsWindow.models.claude.cloudTitle" : "settingsWindow.models.claude.title")
          : providerDialogTitle(provider)
      : "";
  const disconnectMembers = rowAction?.kind === "disconnect" ? rowAction.members : undefined;
  const revokeCopilot =
    rowAction?.kind === "disconnect" &&
    (connection?.kind === "copilot-plan" ||
      disconnectMembers?.some((m) => m.kind === "connection" && m.connection.kind === "copilot-plan") === true);
  const hasChatGPTPlan =
    connection?.kind === "chatgpt-plan" ||
    disconnectMembers?.some((m) => m.kind === "connection" && m.connection.kind === "chatgpt-plan") === true;
  const description =
    rowAction?.kind === "disconnect"
      ? t(hasChatGPTPlan ? "settingsWindow.models.removeChatGPT" : "settingsWindow.models.removeConfirm")
      : undefined;
  const mark =
    provider?.mark ??
    (connection?.kind === "endpoint"
      ? ENDPOINT_MARK
      : connection
        ? { agent: markOf(connection) }
        : harnessAccount
          ? { agent: harnessAccount.family === "codex" ? "openai" : harnessAccount.family }
          : undefined);
  return (
    <Dialog
      open={!!(provider || rowAction)}
      disablePointerDismissal={rowAction?.kind === "disconnect"}
      onOpenChange={(open) => {
        if (!open) dismiss();
      }}
      className="models-dialog ui-glass ui-glass-floats"
      backdropClassName="ui-glass-scrim"
      initialFocus={heading}
      finalFocus={returnFocus}
      onKeyDown={(event) => {
        if (
          event.key !== "Enter" ||
          event.nativeEvent.isComposing ||
          event.defaultPrevented ||
          event.metaKey ||
          event.altKey ||
          event.ctrlKey ||
          event.shiftKey ||
          (event.target !== heading.current && event.target !== event.currentTarget)
        )
          return;
        const submit = event.currentTarget.querySelector<HTMLButtonElement>('button[type="submit"]:enabled');
        if (submit?.form) {
          event.preventDefault();
          submit.form.requestSubmit(submit);
        }
      }}
    >
      {(provider || rowAction) && models && (
        <div
          key={JSON.stringify([
            visit,
            provider?.id,
            target,
            edit?.id,
            rowAction?.kind,
            connection?.id ?? harnessAccount?.id,
          ])}
          className="models-dialog-content"
          data-models-dialog={provider?.id ?? rowAction?.kind}
        >
          <div className="models-dialog-heading" ref={focusHeading} tabIndex={-1}>
            {mark && <ModelProviderMark mark={mark} large />}
            <DialogTitle>{title}</DialogTitle>
            {description && (
              <DialogDescription>
                {description}
                {revokeCopilot && (
                  <>
                    {" "}
                    <a
                      className="channel-link"
                      href="https://github.com/settings/applications"
                      target="_blank"
                      rel="noreferrer"
                    >
                      {t("settingsWindow.models.copilot.revoke")}
                    </a>
                  </>
                )}
              </DialogDescription>
            )}
            {provider && !signInDialog && (
              <DialogDescription>
                {t(
                  directClaude
                    ? cloud
                      ? "settingsWindow.models.claude.cloudBody"
                      : "settingsWindow.models.dialog.claude.description"
                    : !cloud && provider.kind === "subscription" && isGoogleSignIn(provider.signIn)
                      ? "settingsWindow.models.dialog.antigravity.description"
                      : provider.dialog.description,
                )}
              </DialogDescription>
            )}
          </div>
          <Button
            variant="ghost"
            size="sm"
            icon
            className="models-dialog-close"
            {...keyedIconProps(t("settingsWindow.studio.close"), "escape")}
            onClick={dismiss}
          >
            <Icon name="xmark" />
          </Button>
          {replacingClaudeToken && connection?.credentialInstance && (
            <ClaudeTokenForm
              busy={busy}
              run={run}
              replacement={{ id: connection.id, instance: connection.credentialInstance, label: connection.label }}
              error={error}
              onDone={onClose}
              onCancel={onDismiss}
            />
          )}
          {rowAction && !replacingClaudeToken && (
            <ModelRowActionForm
              action={rowAction}
              models={models}
              cloud={cloud}
              busy={busy}
              error={error}
              setSaving={setSaving}
              run={run}
              onClose={onClose}
            />
          )}
          {unifiedMultiMethodStack && (
            <InlineAddAccountDrawer
              stack={unifiedMultiMethodStack}
              initialMethod={tokenPending ? "token" : devicePending ? "device" : pickedSignInStack?.methodId}
              inDialog
              models={models}
              busy={busy}
              error={error}
              panelRun={run}
              onClose={onClose}
              onCancel={dismiss}
            />
          )}
          {!unifiedMultiMethodStack &&
            accountFamily &&
            (accountSignIn.running ? (
              <DeviceSignInCard
                family={accountFamily}
                view={accountSignIn.running.view}
                {...accountSignIn.card}
                onDone={() => {
                  accountSignIn.card.onDone?.();
                  onClose();
                }}
                onCancel={dismiss}
              />
            ) : (
              <form
                className="models-form"
                onSubmit={(event) => {
                  event.preventDefault();
                  accountSignIn.begin(
                    accountFamily,
                    target ?? null,
                    () => void store.runHarnesses(terminalSignIn(accountFamily, target ?? null)),
                    undefined,
                    accountFamily === "codex" ? "browser" : undefined,
                  );
                }}
              >
                <ConnectionFooter
                  busy={busy}
                  onClose={dismiss}
                  label={accountFamily === "codex" ? t("settingsWindow.cloud.chatgpt.signIn") : undefined}
                  connectAction={accountFamily === "codex" ? "chatgptBrowser" : undefined}
                  secondary={
                    accountFamily === "codex" ? (
                      <button
                        type="button"
                        className="models-link-button"
                        data-models-action="chatgptDeviceCode"
                        disabled={busy}
                        onClick={() =>
                          accountSignIn.begin(
                            "codex",
                            target ?? null,
                            () => void store.runHarnesses(terminalSignIn("codex", target ?? null)),
                            undefined,
                            "device",
                          )
                        }
                      >
                        {t("settingsWindow.models.chatgpt.useCode")}
                      </button>
                    ) : undefined
                  }
                />
              </form>
            ))}
          {updateClaude && !accountSignIn.running && (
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
                onClose={dismiss}
                label={t("settingsWindow.models.claude.update")}
                connectAction="updateClaude"
              />
            </form>
          )}
          {!unifiedMultiMethodStack &&
            !accountFamily &&
            !updateClaude &&
            directClaude &&
            !(allowClaudeToken && tokenPending) && (
              <ClaudeLoginForm
                models={models}
                cloud={cloud}
                busy={busy}
                run={run}
                onClose={onClose}
                onCancel={onDismiss}
                replace={target}
                recover={recoverClaude}
                blocked={claudeAttemptBlocked}
                allowConnected={useSettingsClaudeLogin}
                unavailable={localClaudeUnavailable}
                error={error}
              />
            )}
          {!unifiedMultiMethodStack &&
            allowClaudeToken &&
            !claudePending &&
            !accountSignIn.running &&
            !updateClaude && (
              <ClaudeSetupTokenForm
                compact={!!accountFamily || directClaude}
                state={models.claudeToken}
                unavailable={localClaudeUnavailable}
                busy={busy}
                run={run}
                error={tokenPending || accountFamily ? error : null}
                onDone={onClose}
                onCancel={onDismiss}
              />
            )}
          {!unifiedMultiMethodStack &&
            provider &&
            (provider.kind === "api-key" || provider.kind === "openai-endpoint") && (
              <ProviderConnectForm
                provider={provider}
                models={models}
                cloud={cloud}
                busy={busy}
                edit={edit}
                target={target}
                setSaving={setSaving}
                onKeyReplaced={onKeyReplaced}
                error={error}
                run={run}
                onClose={onClose}
                onDismiss={onDismiss}
              />
            )}
          {!unifiedMultiMethodStack &&
            !accountFamily &&
            provider?.kind === "subscription" &&
            !directClaude &&
            !browserPending &&
            (cloud && (provider.id === "antigravity" || provider.id === "gemini") ? (
              <GoogleLoginForm
                agent={provider.id}
                models={models}
                busy={busy}
                run={run}
                onClose={onClose}
                onCancel={onDismiss}
                onUseApiKey={onPickProvider ? () => onPickProvider("google") : undefined}
                error={error}
              />
            ) : provider.signIn === "chatgpt" &&
              allowChatGPTBrowser &&
              !devicePending &&
              !useCode &&
              !chatgptDeviceShown ? (
              <form
                className="models-form"
                data-models-way="chatgpt"
                data-chatgpt-browser=""
                onSubmit={(event) => {
                  event.preventDefault();
                  if (!busy) {
                    void run({
                      action: "connectChatGPT",
                      ...(target ? { id: target } : {}),
                      ...(cloud ? { servesCloud: true } : {}),
                    });
                  }
                }}
              >
                {chatgptAccount?.email && (
                  <output className="row-help">
                    {t("settingsWindow.models.chatgpt.deviceSignedIn", chatgptAccount.email)}
                  </output>
                )}
                {(models.chatgpt.error || error) && (
                  <ConnectionError>
                    {models.chatgpt.error
                      ? chatgptErrorText(models.chatgpt.error, {
                          actual: models.chatgpt.actual ?? undefined,
                          expected: models.chatgpt.expected ?? undefined,
                        })
                      : error}
                  </ConnectionError>
                )}
                <ConnectionFooter
                  busy={busy}
                  onClose={onDismiss}
                  label={t("settingsWindow.cloud.chatgpt.signIn")}
                  connectAction="connectChatGPT"
                  secondary={
                    <button
                      type="button"
                      className="models-link-button"
                      data-models-action="chatgptDeviceCode"
                      disabled={busy}
                      onClick={() => setUseCode(true)}
                    >
                      {t("settingsWindow.models.chatgpt.useCode")}
                    </button>
                  }
                />
              </form>
            ) : isDeviceSignIn(provider.signIn) ? (
              <ChatGPTDeviceForm
                signIn={provider.signIn}
                models={models}
                busy={busy}
                run={run}
                onClose={onClose}
                onCancel={onDismiss}
                target={target}
                error={error}
              />
            ) : (
              <LocalSignInForm
                signIn={provider.signIn}
                target={target}
                busy={busy}
                error={error}
                setSaving={setSaving}
                onClose={onClose}
                onCancel={onDismiss}
              />
            ))}
          {/* ChatGPT signs in with a device code (the Connect above). The browser form only shows a
              browser sign-in already running (its wait and Cancel); it never starts one beside Connect. */}
          {!unifiedMultiMethodStack && browserPending && !devicePending && !accountSignIn.running && (
            <ChatGPTBrowserForm
              models={models}
              busy={busy}
              failure={null}
              target={target}
              servesCloud={cloud}
              run={run}
              onClose={onClose}
            />
          )}
        </div>
      )}
    </Dialog>
  );
}

function ProviderConnectForm({
  provider,
  models,
  cloud,
  busy,
  edit,
  target,
  setSaving,
  onKeyReplaced,
  error,
  run,
  onClose,
  onDismiss,
}: {
  provider: Extract<CatalogProvider, { kind: "api-key" | "openai-endpoint" }>;
  models: ModelsState;
  cloud: boolean;
  busy: boolean;
  edit?: ModelConnection;
  target?: string;
  setSaving(saving: boolean): void;
  onKeyReplaced?(): void;
  error: string | null;
  run: Run;
  onClose(): void;
  onDismiss(): void;
}) {
  const signIn = provider.dialog.method === "device" ? "kimi" : null;
  // An existing key connection of a sign-in provider (an older Kimi Code key) edits as a key.
  const keyMode = !!edit || !signIn;
  const pending =
    models.deviceProvider === signIn &&
    (models.chatgptDevice?.phase === "waiting" ||
      models.chatgptDevice?.phase === "starting" ||
      models.chatgptDevice?.phase === "cancelling");
  const [region, setRegion] = useState(
    (edit?.endpoint && regionForUrl(provider, edit.endpoint.baseUrl))?.id ??
      (models.deviceProvider === signIn ? models.deviceRegion : undefined) ??
      provider.regions?.[0]?.id ??
      "",
  );
  const canCheck = models.connectionTools === true;
  if (!keyMode && signIn) {
    return (
      <ChatGPTDeviceForm
        models={models}
        signIn={signIn}
        region={target ? undefined : region}
        busy={busy}
        run={run}
        onClose={onClose}
        onCancel={onDismiss}
        target={target}
        error={error}
      >
        {!target && (
          <ConnectionRegion provider={provider} value={region} onChange={setRegion} disabled={busy || pending} />
        )}
      </ChatGPTDeviceForm>
    );
  }
  return provider.kind === "api-key" ? (
    <ModelKeyForm
      provider={provider}
      canCheck={canCheck}
      cloud={cloud}
      busy={busy}
      edit={edit}
      onKeyReplaced={onKeyReplaced}
      error={error}
      run={run}
      onClose={onClose}
      onCancel={onDismiss}
    />
  ) : (
    <ModelEndpointForm
      provider={provider}
      saving={busy}
      edit={edit}
      region={region}
      onRegionChange={setRegion}
      setSaving={setSaving}
      onDone={onClose}
      onCancel={onDismiss}
    />
  );
}

function LocalSignInForm({
  signIn,
  target,
  busy,
  error,
  setSaving,
  onClose,
  onCancel,
}: {
  signIn: LocalSignIn;
  target?: string;
  busy: boolean;
  error: string | null;
  setSaving(saving: boolean): void;
  onClose(): void;
  onCancel(): void;
}) {
  const store = useStore();
  // agy isn't on this Mac yet: Connect installs it first (Leo, 2026-11-30: "cmux needs to be able to install
  // agy for you in its either model picker or settings Model or both"). The host runs Google's installer,
  // then agy's sign-in, in one terminal tab.
  const harnesses = useSettingsState().harnesses;
  const installsFirst =
    isGoogleSignIn(signIn) &&
    !!harnesses &&
    !harnesses.loading &&
    !harnesses.problem &&
    !harnesses.harnesses.some((row) => row.id === MAC_GOOGLE_SIGN_IN_HARNESS && !row.problem);
  const [failure, setFailure] = useState<string | null>(null);
  const [waiting, setWaiting] = useState(false);
  const starting = useRef(false);
  // agy is here and the daemon runs in-place sign-ins: Google's page opens in the default browser and
  // the card takes the code it shows, no terminal tab (acpmux `account_sign_in`, family antigravity).
  const accountSignIn = useSettingsSignIn(() => {
    void refreshModelsAndHarnesses(store);
    onClose();
  });
  const googleInPlace =
    isGoogleSignIn(signIn) &&
    !target &&
    accountSignIn.inPlace &&
    !!harnesses?.harnesses.some((row) => row.id === MAC_GOOGLE_SIGN_IN_HARNESS && !row.problem);
  const start = async () => {
    if (busy || starting.current) return;
    if (googleInPlace) {
      setFailure(null);
      accountSignIn.begin("antigravity", null, () => {
        void store.runHarnesses({ action: "signIn", id: MAC_GOOGLE_SIGN_IN_HARNESS }).then((reply) => {
          if (!reply.ok) setFailure(userMessage(reply.error, SETTINGS_SENTENCES));
          else onClose();
        });
      });
      return;
    }
    starting.current = true;
    setSaving(true);
    setWaiting(true);
    setFailure(null);
    try {
      if (isGoogleSignIn(signIn)) {
        // agy's own Google sign-in in a terminal tab (acpmux `harness login`), never `reauth`: the
        // Accounts list knows no "antigravity", so that answered "Something went wrong" every time.
        const reply = await store.runHarnesses({ action: "signIn", id: MAC_GOOGLE_SIGN_IN_HARNESS });
        if (!reply.ok) setFailure(userMessage(reply.error, SETTINGS_SENTENCES));
        else {
          void store.refreshModels();
          onClose();
        }
      } else if (target) {
        const reply = await store.runHarnesses({ action: "accountSignIn", account: target });
        if (!reply.ok) setFailure(userMessage(reply.error, SETTINGS_SENTENCES));
        else {
          void store.refreshModels();
          onClose();
        }
      } else {
        const refusal = await store.runAccounts({ action: "reauth", provider: signIn });
        if (refusal) setFailure(refusal);
        else {
          void refreshModelsAndHarnesses(store);
          onClose();
        }
      }
    } catch (error) {
      setFailure(userMessage(error, SETTINGS_SENTENCES));
    } finally {
      starting.current = false;
      setWaiting(false);
      setSaving(false);
    }
  };
  if (accountSignIn.running)
    return (
      <div className="models-form">
        <DeviceSignInCard
          family={accountSignIn.running.family}
          view={accountSignIn.running.view}
          {...accountSignIn.card}
          onCancel={() => {
            accountSignIn.card.onCancel?.();
            onCancel();
          }}
        />
      </div>
    );
  return (
    <form
      className="models-form"
      onSubmit={(event) => {
        event.preventDefault();
        void start();
      }}
    >
      {waiting && <SignInWaiting>{t("settingsWindow.models.waiting.browser")}</SignInWaiting>}
      {(failure || error) && <ConnectionError>{failure ?? error}</ConnectionError>}
      <ConnectionFooter
        onClose={onCancel}
        busy={busy}
        failed={!!(failure || error)}
        connectAction="localSignIn"
        label={installsFirst && !(failure || error) ? t("settingsWindow.models.antigravity.installConnect") : undefined}
        loading={waiting}
      />
    </form>
  );
}

function ModelRowActionForm({
  action,
  models,
  cloud,
  busy,
  error,
  setSaving,
  run,
  onClose,
}: {
  action: RowAction;
  models: ModelsState;
  cloud: boolean;
  busy: boolean;
  error: string | null;
  setSaving(saving: boolean): void;
  run: Run;
  onClose(): void;
}) {
  const store = useStore();
  const connection = "connection" in action ? action.connection : undefined;
  const [draft, setDraft] = useState(connection?.label ?? "");
  const [failure, setFailure] = useState<string | null>(null);
  const pending = useRef(false);
  const rename = action.kind === "rename";
  const name = draft.trim();
  const endpoint = connection?.endpoint;
  const valid =
    !rename ||
    (!!connection &&
      !!name &&
      name !== connection.label &&
      (!endpoint || new TextEncoder().encode(name).length <= 100));
  const submit = async () => {
    if (!valid || busy || pending.current) return;
    if (action.kind === "disconnect") {
      const members: StackItem[] =
        action.members && action.members.length > 0
          ? action.members
          : action.connection
            ? [{ kind: "connection", connection: action.connection }]
            : action.harnessAccount
              ? [{ kind: "harness-account", account: action.harnessAccount }]
              : [];
      pending.current = true;
      setSaving(true);
      setFailure(null);
      try {
        const result = await disconnectStackMembers({
          store,
          run,
          members,
          hasOtherStackAccounts: action.hasOtherStackAccounts === true,
          cloud,
        });
        if (result.ok) {
          onClose();
        } else if (result.error) {
          setFailure(result.error);
        }
      } catch (reason) {
        setFailure(userMessage(reason, SETTINGS_SENTENCES));
      } finally {
        pending.current = false;
        setSaving(false);
      }
      return;
    }
    if (!connection) return;
    if (!endpoint) {
      const live = models.personal.connections.find((c) => c.id === connection.id);
      const instance = connection.credentialInstance ?? live?.credentialInstance ?? null;
      if (await run({ action: "rename", id: connection.id, instance, name })) {
        if (!cloud) await refreshModelsAndHarnesses(store);
        onClose();
      }
      return;
    }
    pending.current = true;
    setSaving(true);
    setFailure(null);
    try {
      await new ChiefHost(store.chiefCalls).addBackend(
        modelEndpointBackend(
          { ...endpoint, name, models: endpoint.models.join(","), apiKey: "" },
          { id: connection.provider, own: true, typedKey: connection.signedIn },
          { revision: endpoint.revision },
        ),
      );
      if (cloud) await store.refreshModels();
      else await refreshModelsAndHarnesses(store);
      onClose();
    } catch (reason) {
      setFailure(userMessage(reason, SETTINGS_SENTENCES));
    } finally {
      pending.current = false;
      setSaving(false);
    }
  };
  return (
    <form
      className="models-form"
      data-connection-remove={rename ? undefined : ""}
      onSubmit={(event) => {
        event.preventDefault();
        void submit();
      }}
    >
      {rename && (
        <label className="models-field">
          <span>{t("settingsPage.agents.name")}</span>
          <Input
            className="field"
            value={draft}
            disabled={busy}
            maxLength={128}
            onChange={(event) => setDraft(event.target.value)}
          />
        </label>
      )}
      {(failure || error) && <ConnectionError>{failure ?? error}</ConnectionError>}
      <ConnectionFooter
        onClose={onClose}
        busy={busy}
        disabled={!valid}
        danger={!rename}
        label={t(rename ? "settingsWindow.density.save" : "settingsWindow.models.disconnect")}
        connectAction={rename ? "rename" : "confirmRemove"}
      />
    </form>
  );
}
