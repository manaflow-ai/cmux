import { useSearch } from "@tanstack/react-router";
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { Skeleton } from "../../../ui/Skeleton";
import { shallowEqual, useSettingsSelector, useStore } from "../context";
import { agentBrandSpec } from "../../../agent-session/shared/agentBrands.generated";
import { CLOUD_CHATGPT_SIGN_IN_READY } from "../../../agent-session/shared/cloudModelConnections";
import {
  canAddProvider,
  cloudProviderForFamily,
  providerById,
  providerDisabledReason,
  providerName,
} from "../providerCatalog";
import type { ModelConnection } from "../ops";
import { revealRow } from "../keyboard";
import { CLOUD_MODELS_ADD_FOCUS, CLOUD_MODELS_FOCUS, MODELS_ADD_FOCUS, type SettingsSearch } from "../router";
import { t } from "../strings";
import { GroupHeader } from "./GroupHeader";
import { IncludedModelsSection } from "./IncludedModelsSection";
import { EmptyCallout } from "./EmptyCallout";
import { ModelConnectionDialog } from "./ModelConnectionDialog";
import { ModelConnectionRow, ModelRow, type RowAction } from "./ModelConnectionRow";
import { ModelProviderPicker } from "./ModelProviderPicker";
import { pickerAgents, useAgentSetup, useModelHarnesses } from "./ModelHarnessSettings";
import { ModelProviderStack } from "./ModelProviderStack";
import { SettingsErrorRow } from "./SettingsErrorRow";
import { useReleaseFlag } from "../../../experiments/releaseFlags";
import { isParticle } from "../../../experiments/particleGate";
import {
  isCloudSubscription,
  moveId,
  providerFamily,
  tokenTimeRemaining,
  useModelsRun,
  type Run,
  type SetupSelection,
} from "./modelConnections";
import { rememberAccountEmails } from "../../shared/accountLabels";
import { buildProviderStacks, stackRouteForCatalogId, type StackItem, type StackLoginMethodId } from "./modelStacks";

type Selection = (SetupSelection | RowAction) & { returnTo?: HTMLElement };
type SetupVisit = { request: string; ids: Set<string>; connected: boolean };
const skeletonRows = [0, 1, 2];

export function ModelsCard({ focus }: { focus: string | null }) {
  return <ModelConnectionsCard focus={focus} cloud={false} />;
}

export function CloudModelsCard({ focus, reveal }: { focus: string | null; reveal: boolean }) {
  return <ModelConnectionsCard focus={focus} cloud reveal={reveal} />;
}

function ModelConnectionsCard({ focus, cloud, reveal }: { focus: string | null; cloud: boolean; reveal?: boolean }) {
  const { models, modelsSettled, harnesses } = useSettingsSelector(
    (state) => ({ models: state.models, modelsSettled: state.modelsSettled, harnesses: state.harnesses }),
    shallowEqual,
  );
  // Particle is left out while its release flag is off: the Included models section, and every connection
  // that runs Particle's inference (an endpoint the person added at Particle's API; experiments/particleGate.ts).
  const particleOn = useReleaseFlag("particleInferenceRelease");
  const search = useSearch({ strict: false }) as SettingsSearch;
  const { open } = search;
  const fromSend = cloud && search.fromSend;
  const family = cloud ? search.provider?.trim().toLowerCase() : undefined;
  const machine = family === "claude" ? search.machine : undefined;
  const environment = family === "claude" ? search.environment : undefined;
  const machineName = family === "claude" && !machine ? search.machineName : undefined;
  const recoverySession = family === "claude" && machine ? search.recoverySession : undefined;
  const k = (v: string | null | undefined) => (v == null ? "-" : `${v.length}:${v}`);
  const request = `${k(focus)},${k(family)},${k(open)},${fromSend ? 1 : 0},${k(machine)},${k(environment)},${k(recoverySession)},${k(machineName)}`;
  const add = cloud ? CLOUD_MODELS_ADD_FOCUS : MODELS_ADD_FOCUS;
  const addFocus = focus?.startsWith(add + ".") ? focus.slice(add.length + 1).split(".", 1)[0] : undefined;
  const available = models?.personal.available === true;
  const loading = !available && !modelsSettled;
  const store = useStore();
  const { busy, error, run, clearError } = useModelsRun();
  const [saving, setSaving] = useState(false);
  const [selection, setSelection] = useState<Selection | null>(null);
  const [pickerOpen, setPickerOpen] = useState(false);
  const [handled, setHandled] = useState<string | null>(null);
  const [setupVisit, setSetupVisit] = useState<SetupVisit | null>(null);
  const [checkedNamedVisit, setCheckedNamedVisit] = useState<string | null>(null);
  const [formError, setFormError] = useState(false);
  const [hiddenChatGPTError, setHiddenChatGPTError] = useState<{ code: string; target?: string } | null>(null);
  const section = useRef<HTMLElement>(null);
  const addButton = useRef<HTMLButtonElement>(null);
  const returnFocus = useRef<HTMLElement | null>(null);
  const startingDevice = useRef(false);
  const startingAlternative = useRef<{ cancel: "cancelChatGPT" | "cancelClaudeToken"; dismissed: boolean }>(null);
  const locked = busy || saving;
  const allConnections = models?.personal.connections;
  const connections = useMemo(
    () => (allConnections ?? []).filter((c) => particleOn || !isParticle(c)),
    [allConnections, particleOn],
  );
  const cloudRows: ModelConnection[] = [];
  const nonNativeRows: ModelConnection[] = [];
  const nativeLoginRows: ModelConnection[] = [];
  for (let i = 0; i < connections.length; i += 1) {
    const c = connections[i]!;
    if (c.kind === "native-login") {
      nativeLoginRows.push(c);
      continue;
    }
    nonNativeRows.push(c);
    if (
      isCloudSubscription(c) ||
      (c.canServeCloud ?? c.servesCloud) ||
      c.kind === "endpoint" ||
      c.provider === "openrouter"
    ) {
      cloudRows.push(c);
    }
  }
  const routeRows = cloud ? cloudRows : nonNativeRows;
  const cloudClaude = models?.cloudClaudeLogin;
  const namedVisit = machineName ? request : null;
  const explicitVisit = machine ? request : null;
  const claudeLogin = cloud
    ? (!namedVisit || checkedNamedVisit === namedVisit) &&
      (!machine || !cloudClaude?.machine || cloudClaude.machine === machine) &&
      (!environment ||
        (!cloudClaude?.machine && !cloudClaude?.environment) ||
        cloudClaude.environment === environment) &&
      (!machineName || (!cloudClaude?.machine && !cloudClaude?.machineName) || cloudClaude.machineName === machineName)
      ? cloudClaude
      : undefined
    : models?.claudeLogin;
  const claudeConnected = cloud && claudeLogin?.phase === "connected" && !!claudeLogin.machine;
  const nativeCloud: ModelConnection | undefined =
    claudeConnected || (cloud && claudeLogin?.phase === "failed" && claudeLogin.signedIn && claudeLogin.machine)
      ? {
          id: "claude-cloud-login",
          kind: "claude-login",
          provider: "anthropic",
          families: ["claude"],
          label: "Claude Code",
          signedIn: true,
          servesCloud: true,
          enabled: true,
          email: null,
          plan: null,
          defaultFor: [],
        }
      : undefined;
  const displayed: ModelConnection[] = [];
  if (cloud) {
    if (nativeCloud) displayed.push(nativeCloud);
    const agLogin = models?.cloudAntigravityLogin;
    if (agLogin?.phase === "connected" && !!agLogin.machine) {
      displayed.push({
        id: "antigravity-cloud-login",
        kind: "subscription",
        provider: "google",
        families: ["antigravity"],
        label: "Antigravity",
        signedIn: true,
        servesCloud: true,
        enabled: true,
        email: null,
        plan: null,
        defaultFor: [],
      });
    }
    const geminiLogin = models?.cloudGeminiLogin;
    if (geminiLogin?.phase === "connected" && !!geminiLogin.machine) {
      displayed.push({
        id: "gemini-cloud-login",
        kind: "subscription",
        provider: "google",
        families: ["gemini"],
        label: "Gemini",
        signedIn: true,
        servesCloud: true,
        enabled: true,
        email: null,
        plan: null,
        defaultFor: [],
      });
    }
    for (let i = 0; i < routeRows.length; i += 1) displayed.push(routeRows[i]!);
  } else {
    for (let i = 0; i < routeRows.length; i += 1) displayed.push(routeRows[i]!);
    for (let i = 0; i < nativeLoginRows.length; i += 1) displayed.push(nativeLoginRows[i]!);
  }
  const claudeAvailable = models?.claudeCodeAvailable;
  const cloudClaudeMachine = cloud && !namedVisit && claudeLogin?.machineName;
  useEffect(() => {
    if (!cloud) void store.runHarnesses({ action: "refresh" });
  }, [cloud, store]);

  useEffect(() => {
    if (available && (cloud || claudeAvailable !== false)) {
      const checked = store.runModels({
        action: "checkClaudeLogin",
        cloud,
        ...(machine ? { machine } : {}),
        ...(environment ? { environment } : {}),
        ...(machineName ? { machineName } : {}),
      });
      if (namedVisit) {
        let current = true;
        void checked.then(async ({ failure }) => {
          if (!current || failure !== null) return;
          if ((await store.refreshModels()) && current) setCheckedNamedVisit(namedVisit);
        });
        return () => {
          current = false;
        };
      }
    }
  }, [
    available,
    cloud,
    claudeAvailable,
    cloudClaudeMachine,
    machine,
    environment,
    machineName,
    namedVisit,
    explicitVisit,
    store,
  ]);
  useEffect(() => {
    if (available && cloud) {
      void store.runModels({ action: "checkGoogleLogin", agent: "antigravity" });
      void store.runModels({ action: "checkGoogleLogin", agent: "gemini" });
    }
  }, [available, cloud, store]);
  useEffect(() => {
    const discovered: Record<string, string | null> = {};
    let hasDiscovered = false;
    for (let i = 0; i < connections.length; i += 1) {
      const c = connections[i]!;
      discovered[c.id] = c.signedIn && c.email ? c.email : null;
      hasDiscovered = true;
    }
    const harnessAccounts = harnesses?.accounts;
    if (harnessAccounts) {
      for (let i = 0; i < harnessAccounts.length; i += 1) {
        const account = harnessAccounts[i]!;
        const email = account.signedIn && account.email ? account.email : null;
        if (email || !(account.id in discovered)) {
          discovered[account.id] = email;
          hasDiscovered = true;
        }
      }
    }
    if (hasDiscovered) rememberAccountEmails(discovered);
  }, [connections, harnesses?.accounts]);
  const now = Date.now();
  const cloudRunnerStatus = (connection: ModelConnection): "updating" | "offline" | "notReady" | undefined => {
    const runner = connection.launchHarness;
    if (!runner) return undefined;
    if (models?.cloudHarnesses?.includes(runner)) return undefined;
    if (models?.cloudEndpointRunnersPending) return "updating";
    return models?.cloudRunnersOffline ? "offline" : "notReady";
  };
  const usable = (c: ModelConnection) => c.enabled && c.signedIn && tokenTimeRemaining(c, now) > 0;
  const ready = cloudRows.filter((c) => c.servesCloud && usable(c) && !cloudRunnerStatus(c));
  const servesFamily = (c: ModelConnection, family: string) => (c.cloudFamilies ?? c.families).includes(family);
  const canToggleCloud = (c: ModelConnection) =>
    c.kind === "api-key" && !!c.credentialInstance && !!c.keyRevision && (c.canServeCloud ?? c.servesCloud);
  const cloudOff =
    family && !machine && !machineName && !environment && !ready.some((c) => servesFamily(c, family))
      ? cloudRows.find((c) => canToggleCloud(c) && !c.servesCloud && usable(c) && servesFamily(c, family))
      : undefined;
  const targetFor = (id: string) => {
    if (id === "kimi-code") return connections.find((c) => c.kind === "kimi-plan")?.id;
    const provider = providerById(id);
    if (!provider || (provider.kind !== "subscription" && provider.kind !== "claude-login")) return undefined;
    const family = providerFamily(provider);
    if (!family) return undefined;
    const matches = (c: ModelConnection) => isCloudSubscription(c) && servesFamily(c, family);
    return (ready.find(matches) ?? cloudRows.find(matches))?.id;
  };
  const requestedId = family
    ? family === "codex" && fromSend && !CLOUD_CHATGPT_SIGN_IN_READY
      ? "openai"
      : cloudProviderForFamily(family)
    : addFocus;
  const requested = requestedId ? providerById(requestedId) : undefined;
  const requestedDisabled = requested && providerDisabledReason(requested);
  const device = models?.chatgptDevice?.phase;
  const deviceProvider = models?.deviceProvider ?? "chatgpt";
  const devicePreset = deviceProvider === "kimi" ? "kimi-code" : deviceProvider;
  const capture = (cloud ? cloudClaude : claudeLogin)?.phase;
  const tokenPending = !!(models?.claudeToken?.attempt || models?.claudeToken?.phase);
  const browserPending = !!models?.chatgpt.attempt;
  const devicePending = device === "starting" || device === "waiting" || device === "cancelling";
  const claudePending =
    capture === "preparing" || capture === "approving" || capture === "code" || capture === "cancelling";
  const menuKey = (c: ModelConnection) =>
    cloud ? `${c.id}:${c.credentialInstance ?? ""}:${c.keyRevision ?? ""}` : c.id;
  const [openMenuKey, setOpenMenuKey] = useState<string | null>(null);
  useLayoutEffect(() => {
    if (reveal && !family) return revealRow(section.current);
  }, [reveal, family, open]);
  if (available && handled !== request && !locked) {
    setHandled(request);
    setCheckedNamedVisit(null);
    setFormError(false);
    setHiddenChatGPTError(null);
    setOpenMenuKey(cloudOff ? menuKey(cloudOff) : null);
    setPickerOpen((focus === add && !family) || !!requestedDisabled);
    const resume = !family && (!focus || (cloud && focus === CLOUD_MODELS_FOCUS));
    const id =
      !cloudOff && requested && !requestedDisabled && canAddProvider(requested, cloud)
        ? requested.id
        : resume && devicePending && (!cloud || deviceProvider === "chatgpt")
          ? devicePreset
          : resume && claudePending && claudeLogin
            ? "claude"
            : resume && browserPending
              ? "chatgpt"
              : resume && tokenPending
                ? "claude"
                : undefined;
    const resumingDevice = id === devicePreset && devicePending;
    const resumingBrowser = id === "chatgpt" && browserPending && !resumingDevice;
    setSelection(
      id
        ? {
            id,
            target: resumingDevice
              ? (models?.deviceTarget ?? undefined)
              : resumingBrowser
                ? (models?.chatgpt.target ?? undefined)
                : family && family !== "claude"
                  ? targetFor(id)
                  : undefined,
            machine,
          }
        : null,
    );
    setSetupVisit(open && family ? { request, ids: new Set(ready.map(({ id }) => id)), connected: false } : null);
  }
  const currentVisit = setupVisit?.request === request ? setupVisit : null;
  if (
    currentVisit &&
    !currentVisit.connected &&
    available &&
    family &&
    ((family === "claude" && claudeConnected && !recoverySession) ||
      ready.some((c) => servesFamily(c, family) && !currentVisit.ids.has(c.id)))
  ) {
    setSetupVisit({ ...currentVisit, connected: true });
  }
  const ids = routeRows.map(({ id }) => id);
  const order = (next: string[]) => {
    if (locked) return;
    let unchanged = true;
    for (let i = 0; i < next.length; i += 1) {
      if (next[i] !== ids[i]) {
        unchanged = false;
        break;
      }
    }
    if (unchanged) return;
    let nextIdx = 0;
    const visible = new Set(ids);
    // Every connection, hidden ones too (a Particle one while its gate is closed), so a hidden row keeps its place.
    const ordered: string[] = [];
    const source = allConnections ?? [];
    for (let i = 0; i < source.length; i += 1) {
      const c = source[i]!;
      if (c.kind === "native-login") continue;
      if (visible.has(c.id)) {
        ordered.push(nextIdx < next.length ? next[nextIdx++]! : c.id);
      } else {
        ordered.push(c.id);
      }
    }
    void rowRun({ action: "order", ids: ordered });
  };
  const setup = selection && "id" in selection ? selection : undefined;
  const rowAction = selection && "kind" in selection ? selection : undefined;
  const visitMachine = setup?.machine ?? machine;
  const visitRecovery = setup && setup.machine === machine && !setup.target ? recoverySession : undefined;
  const visitLogin =
    (claudeLogin?.recoverySession ?? undefined) === visitRecovery &&
    (!visitMachine || claudeLogin?.machine === visitMachine)
      ? claudeLogin
      : undefined;
  const claudeScope = {
    ...(visitMachine ? { machine: visitMachine } : {}),
    ...(visitRecovery ? { recoverySession: visitRecovery } : {}),
  };
  const existingClaude =
    setup?.id === requestedId && family === "claude" && claudeConnected && !recoverySession && !setup?.target;
  const active = setup && !existingClaude ? providerById(setup.id) : undefined;
  const allowClaudeToken = active?.id === "claude" && !setup?.target && !visitMachine && !environment && !machineName;
  const allowChatGPTBrowser = active?.id === "chatgpt";
  const awaitingSignIn =
    active?.id === "chatgpt"
      ? browserPending || (deviceProvider === "chatgpt" && devicePending) || locked
      : active?.id === devicePreset
        ? devicePending || locked
        : (active?.id === "claude" || active?.id === "claude-login") && (claudePending || locked);
  const activeRow = setup?.target
    ? displayed.find((c) => c.id === setup.target)
    : displayed.find((c) => c.id === setup?.id);
  const pick = (next: SetupSelection | RowAction, trigger?: HTMLElement | null) => {
    if ("id" in next && !next.edit) {
      const provider = providerById(next.id);
      if (provider && providerDisabledReason(provider)) return;
    }
    if (formError) clearError();
    setFormError(false);
    if ("id" in next && next.id === "chatgpt" && models?.chatgpt.error) {
      setHiddenChatGPTError({ code: models.chatgpt.error, target: next.target });
    }
    setPickerOpen(false);
    const rowMachine = "id" in next && next.target === "claude-cloud-login" ? claudeLogin?.machine : undefined;
    setSelection({
      ...next,
      ...(rowMachine ? { machine: rowMachine } : {}),
      returnTo: trigger ?? selection?.returnTo,
    });
  };
  const close = () => {
    if (!selection) return;
    const trigger = selection.returnTo;
    const removingId =
      rowAction?.kind === "replaceClaudeToken"
        ? rowAction.connection.id
        : rowAction?.kind === "disconnect"
          ? (rowAction.connection?.id ?? rowAction.harnessAccount?.id)
          : undefined;
    const removingTrigger =
      (rowAction?.kind === "disconnect" || rowAction?.kind === "replaceClaudeToken") &&
      !!removingId &&
      (trigger?.dataset.menu === `connection-${removingId}` || trigger?.dataset.menu === `account-${removingId}`) &&
      !store.getSnapshot().models?.personal.connections.some((c) => c.id === removingId) &&
      !store.getSnapshot().harnesses?.accounts?.some((a) => a.id === removingId);
    returnFocus.current = trigger?.isConnected && !removingTrigger ? trigger : addButton.current;
    setSelection((current) => (current === selection ? null : current));
    if (formError) clearError();
  };
  const dismiss = () => {
    close();
    if (startingAlternative.current) {
      startingAlternative.current.dismissed = true;
    } else if (
      startingDevice.current ||
      (setup?.id === devicePreset && (device === "waiting" || device === "starting"))
    ) {
      void rowRun({ action: "cancelChatGPTDevice" });
    } else if (allowChatGPTBrowser && browserPending && (models?.chatgpt.target ?? undefined) === setup?.target) {
      void rowRun({ action: "cancelChatGPT" });
    } else if (allowClaudeToken && tokenPending) {
      void rowRun({ action: "cancelClaudeToken" });
    } else if ((setup?.id === "claude" || setup?.id === "claude-login") && visitLogin && (busy || claudePending)) {
      void rowRun({ action: "cancelClaudeLogin", cloud, ...claudeScope });
    } else if (cloud && (setup?.id === "antigravity" || setup?.id === "gemini")) {
      const login = setup.id === "antigravity" ? models?.cloudAntigravityLogin : models?.cloudGeminiLogin;
      if (login && ["preparing", "approving", "code"].includes(login.phase)) {
        void rowRun({ action: "cancelGoogleLogin", agent: setup.id });
      }
    }
  };
  const runAndSyncHarnesses: Run = (gesture, onVerificationFailure) => {
    const syncsHarnesses =
      !cloud &&
      (gesture.action === "addKey" ||
        gesture.action === "addClaudeToken" ||
        gesture.action === "remove" ||
        gesture.action === "rename" ||
        gesture.action === "enable" ||
        gesture.action === "signOutClaude" ||
        gesture.action === "finishClaudeLogin");
    return run(gesture, onVerificationFailure).then((ok) => {
      if (ok && syncsHarnesses) void store.runHarnesses({ action: "refresh" });
      return ok;
    });
  };
  const rowRun: Run = (gesture) => {
    setFormError(false);
    if (gesture.action === "signOutClaude" && cloud && claudeLogin?.machine) {
      return run({ ...gesture, machine: claudeLogin.machine });
    }
    if (gesture.action === "signOutGoogleLogin" && cloud) {
      const login = gesture.agent === "antigravity" ? models?.cloudAntigravityLogin : models?.cloudGeminiLogin;
      if (login?.machine) return run({ ...gesture, machine: login.machine });
    }
    return runAndSyncHarnesses(gesture);
  };
  const panelRun: Run = (gesture, onVerificationFailure) => {
    setFormError(true);
    if (gesture.action === "finishClaudeLogin") return runAndSyncHarnesses({ ...gesture, ...claudeScope });
    if (gesture.action === "connectClaude") {
      return run({
        ...gesture,
        ...claudeScope,
        ...(environment ? { environment } : {}),
        ...(machineName ? { machineName } : {}),
      });
    }
    if (gesture.action === "connectChatGPT" || gesture.action === "connectClaudeToken") {
      const enablePlan =
        gesture.action === "connectChatGPT" &&
        cloud &&
        gesture.id === activeRow?.id &&
        activeRow?.enabled === false &&
        !activeRow.signedIn;
      const attempt = {
        cancel: gesture.action === "connectChatGPT" ? ("cancelChatGPT" as const) : ("cancelClaudeToken" as const),
        dismissed: false,
      };
      startingAlternative.current = attempt;
      return run(enablePlan ? { ...gesture, servesCloud: true } : gesture).then((ok) => {
        startingAlternative.current = null;
        if (ok && attempt.dismissed) void rowRun({ action: attempt.cancel });
        return ok;
      });
    }
    if (gesture.action !== "connectChatGPTDevice") return runAndSyncHarnesses(gesture, onVerificationFailure);
    const enablePlan =
      cloud &&
      (gesture.provider ?? "chatgpt") === "chatgpt" &&
      gesture.id === activeRow?.id &&
      activeRow?.enabled === false &&
      !activeRow.signedIn;
    startingDevice.current = true;
    return run(enablePlan ? { ...gesture, servesCloud: true } : gesture).finally(() => {
      startingDevice.current = false;
    });
  };

  const localConnectionFocus = focus?.startsWith("models.connection.")
    ? focus.slice("models.connection.".length)
    : focus;
  const picker = useModelHarnesses(!cloud);
  const stacks = !cloud ? buildProviderStacks(displayed, harnesses?.accounts, harnesses?.nativeUsage) : [];
  // A provider with an account here adds more from its stack's +, so Connect providers leaves it out.
  const connectedProviders = new Set<string>();
  for (let i = 0; i < stacks.length; i += 1) {
    const stack = stacks[i]!;
    if (stack.catalogId && stack.items.some(signedIn)) connectedProviders.add(stack.catalogId);
  }
  const agents = pickerAgents(picker.data, stacks);
  const setUpAgent = useAgentSetup(harnesses);
  const [agentFailed, setAgentFailed] = useState(false);
  const [addingStack, setAddingStack] = useState<{ id: string; method?: StackLoginMethodId } | null>(null);
  const addingStackId = addingStack?.id ?? null;
  const hasAddingStack = addingStack ? stacks.some((stack) => stack.id === addingStack.id) : false;
  useEffect(() => {
    if (addingStack && !hasAddingStack) setAddingStack(null);
  }, [addingStack, hasAddingStack]);

  const unsupported =
    cloud &&
    (!requested || !canAddProvider(requested, true)) &&
    (!family || !cloudRows.some((connection) => servesFamily(connection, family)))
      ? (family ?? requested?.id)
      : undefined;
  const unsupportedBrand = unsupported && !requested ? agentBrandSpec(unsupported) : undefined;
  const dialogModels = models && cloud ? { ...models, cloudClaudeLogin: visitLogin } : (models ?? undefined);
  const hideChatGPTError =
    !!dialogModels?.chatgpt.error &&
    hiddenChatGPTError?.code === dialogModels.chatgpt.error &&
    hiddenChatGPTError.target === setup?.target;
  const visibleDialogModels = hideChatGPTError
    ? { ...dialogModels, chatgpt: { ...dialogModels.chatgpt, error: null } }
    : dialogModels;
  return (
    <div className="models" data-card={cloud ? "cloudModels" : "models"} aria-busy={locked || loading}>
      <section className="group" data-models-section="personal" tabIndex={reveal ? -1 : undefined} ref={section}>
        <GroupHeader
          title={t(cloud ? "settingsWindow.cloud.models.title" : "settingsWindow.models.personal.title")}
          help={t(cloud ? "settingsWindow.cloud.models.help" : "settingsWindow.models.personal.help")}
        />
        <div className="rows models-rows models-connections">
          {loading && <ConnectionsSkeleton />}
          {!loading && !available && (
            <SettingsErrorRow
              message={t("settingsWindow.models.personal.unavailable")}
              retry={() => void store.refreshModels()}
            />
          )}
          {error && !formError && <SettingsErrorRow message={error} />}
          {available && unsupported && (
            <div className="row" data-cloud-coming-soon="">
              <ModelRow
                mark={requested?.mark ?? { agent: unsupported }}
                label={requested ? providerName(requested) : (unsupportedBrand?.name ?? unsupported)}
                detail={t("settingsWindow.cloud.status.comingSoon")}
              />
            </div>
          )}
          {available && cloud && !unsupported && displayed.length === 0 && (
            <div className="row row-callout">
              <EmptyCallout
                icon="models"
                body={t("settingsWindow.cloud.models.empty")}
                hint="Connect a provider below to run Cloud chats."
              />
            </div>
          )}
          {available &&
            !cloud &&
            stacks.map((stack) => (
              <ModelProviderStack
                key={stack.id}
                stack={stack}
                adding={addingStackId === stack.id}
                initialMethod={addingStackId === stack.id ? addingStack?.method : undefined}
                models={models}
                ids={ids}
                tools={models.connectionTools === true}
                busy={locked}
                now={now}
                error={formError ? error : null}
                localConnectionFocus={localConnectionFocus}
                request={request}
                openMenuKey={openMenuKey}
                onMenuOpenChange={(key, isOpen) => {
                  setOpenMenuKey((current) => (isOpen ? key : current === key ? null : current));
                }}
                connectingId={activeRow && (awaitingSignIn || (!!setup?.edit && locked)) ? activeRow.id : undefined}
                onStartAdd={() => {
                  if (formError) clearError();
                  setFormError(false);
                  setAddingStack((current) => (current?.id === stack.id ? null : { id: stack.id }));
                }}
                onCloseAdd={() => {
                  if (formError) clearError();
                  setFormError(false);
                  setAddingStack((current) => (current?.id === stack.id ? null : current));
                }}
                rowRun={rowRun}
                panelRun={panelRun}
                onMove={(connectionId, to) => order(moveId(ids, connectionId, to))}
                onSetup={pick}
                onAction={pick}
              />
            ))}
          {agentFailed && (
            <SettingsErrorRow
              message={t("settingsWindow.harnesses.problem.unreachable")}
              retry={() => setAgentFailed(false)}
            />
          )}
          {available &&
            cloud &&
            displayed.map((connection, index) => {
              const key = menuKey(connection);
              const { credentialInstance: instance, keyRevision } = connection;
              return (
                <ModelConnectionRow
                  key={key}
                  connection={connection}
                  index={ids.indexOf(connection.id) >= 0 ? ids.indexOf(connection.id) : index}
                  count={ids.length}
                  tools={models.connectionTools === true}
                  cloud={cloud}
                  busy={locked}
                  now={now}
                  cloudRunnerStatus={cloud ? cloudRunnerStatus(connection) : undefined}
                  focusRequest={
                    (!cloud && localConnectionFocus === connection.id) ||
                    (openMenuKey === key && cloudOff?.id === connection.id)
                      ? request
                      : undefined
                  }
                  menuOpen={openMenuKey === key}
                  onMenuOpenChange={(open) => {
                    setOpenMenuKey((current) => (open ? key : current === key ? null : current));
                  }}
                  run={rowRun}
                  connecting={activeRow === connection && (awaitingSignIn || (!!setup?.edit && locked))}
                  onMove={(to) => order(moveId(ids, connection.id, to))}
                  onSetup={pick}
                  onAction={pick}
                  onCloudChange={
                    cloud && instance && keyRevision && canToggleCloud(connection)
                      ? () =>
                          void rowRun({
                            action: "setCloud",
                            id: connection.id,
                            instance,
                            keyRevision,
                            on: !connection.servesCloud,
                          })
                      : undefined
                  }
                />
              );
            })}
          {available && (
            <ModelProviderPicker
              cloud={cloud}
              open={pickerOpen}
              setOpen={setPickerOpen}
              trigger={addButton}
              disabled={locked}
              handingOff={!!active}
              connected={cloud ? undefined : connectedProviders}
              agents={cloud ? undefined : agents}
              onPickAgent={(agent) => {
                setPickerOpen(false);
                setAgentFailed(false);
                void setUpAgent(agent).then((ok) => setAgentFailed(!ok));
              }}
              onPick={(id) => {
                if (!cloud) {
                  const route = stackRouteForCatalogId(id);
                  if (route && stacks.some((stack) => stack.id === route.stackId)) {
                    if (formError) clearError();
                    setFormError(false);
                    setPickerOpen(false);
                    setAddingStack({ id: route.stackId, method: route.methodId });
                    return;
                  }
                }
                pick({ id }, addButton.current);
              }}
            />
          )}
        </div>
        {currentVisit?.connected && (
          <output className="row-help" data-cloud-connected="">
            {fromSend ? t("settingsWindow.models.setup.starting") : t("settingsWindow.models.setup.connected")}
          </output>
        )}
      </section>
      <ModelConnectionDialog
        visit={request}
        cloud={cloud}
        recoverClaude={!!visitRecovery}
        allowClaudeToken={allowClaudeToken}
        allowChatGPTBrowser={allowChatGPTBrowser}
        tokenPending={tokenPending}
        claudePending={claudePending}
        devicePending={devicePending}
        claudeAttemptBlocked={(cloud && models?.cloudClaudeApprovalBusy === true) || (claudePending && !visitLogin)}
        useSettingsClaudeLogin={setup?.useSettingsClaudeLogin}
        provider={available ? active : undefined}
        models={visibleDialogModels}
        busy={locked}
        setSaving={setSaving}
        error={formError ? error : null}
        target={setup?.target}
        edit={setup?.edit}
        onKeyReplaced={setup?.onKeyReplaced}
        rowAction={rowAction}
        run={panelRun}
        returnFocus={returnFocus}
        onClose={close}
        onDismiss={dismiss}
        onPickProvider={(id) => pick({ id }, selection?.returnTo)}
      />
      {/* Included models sit directly under Your connections on Models, not under Cloud. */}
      {!cloud && particleOn && <IncludedModelsSection />}
    </div>
  );
}

/** A stack row that is a working account: signed in, not a sign-in still running or a failed one. */
function signedIn(item: StackItem): boolean {
  if (item.mergedSignedIn !== undefined) return item.mergedSignedIn;
  return item.kind === "connection" ? item.connection.signedIn : item.account.signedIn;
}

function ConnectionsSkeleton() {
  return (
    <div data-models-connections-loading="">
      <output className="visually-hidden">{t("settingsWindow.models.loading")}</output>
      {skeletonRows.map((row) => (
        <div className="row accounts-row" key={row} aria-hidden="true">
          <div className="row-main">
            <Skeleton className="models-skeleton-mark" />
            <div className="row-label">
              <Skeleton className="cloud-skeleton-title" shape="line" />
              <Skeleton className="cloud-skeleton-detail" shape="line" />
            </div>
            <Skeleton className="cloud-skeleton-control" />
          </div>
        </div>
      ))}
    </div>
  );
}
