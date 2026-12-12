import { useRef, useState } from "react";
import { endpointBackend, type AddTarget, type EndpointDraft } from "../../shared/byoEndpoint";
import { userMessage } from "../../shared/userMessage";
import { useStore } from "../context";
import { SETTINGS_SENTENCES, type ModelConnection, type ModelsRun } from "../ops";
import { providerById, type CatalogProvider } from "../providerCatalog";
import { t } from "../strings";

export type SetupSelection = {
  id: string;
  target?: string;
  machine?: string;
  edit?: ModelConnection;
  useSettingsClaudeLogin?: boolean;
  onKeyReplaced?(): void;
};

export function isCloudSubscription({ kind }: ModelConnection) {
  return kind === "claude-token" || kind === "chatgpt-plan";
}

export function isLocalOnlyPlan({ kind }: ModelConnection) {
  return kind === "grok-plan" || kind === "copilot-plan" || kind === "kimi-plan";
}

export function providerFamily(provider: CatalogProvider | undefined) {
  return provider?.families[0];
}

export function tokenTimeRemaining(connection: ModelConnection, now: number): number {
  return connection.expiresAt ? connection.expiresAt * 1000 - now : Infinity;
}

export function modelEndpointBackend(
  draft: EndpointDraft,
  target: AddTarget,
  { revision, preset }: { revision?: string; preset?: string },
) {
  return {
    ...endpointBackend(draft, target),
    ...(preset ? { preset } : {}),
    ...(revision ? { edit: revision } : {}),
  };
}

/** The brand mark a connection shows (agentBrands.generated.ts names). */
/** The mark of a sign-in that serves one agent family: that agent's own, the same id the model
 * picker's tab draws (an Antigravity sign-in drew OpenAI's mark by its route's provider before). */
const FAMILY_MARKS: Record<string, string> = {
  antigravity: "antigravity",
  gemini: "gemini",
  grok: "grok",
  cursor: "cursor",
  claude: "claude",
  codex: "openai",
};

export function markOf(
  connection: Pick<ModelConnection, "kind" | "provider"> & Partial<Pick<ModelConnection, "id" | "label" | "families">>,
): string {
  if (connection.kind === "claude-login" || connection.kind === "claude-token") return "claude";
  if (connection.kind === "codex-login" || connection.kind === "chatgpt-plan") return "openai";
  const families = connection.families ?? [];
  const family = families.length === 1 ? FAMILY_MARKS[families[0] ?? ""] : undefined;
  if (family && (connection.kind === "subscription" || connection.kind === "native-login")) return family;
  // Older daemons fell back to provider="openai" for unrecognized native-login rows (e.g. Antigravity).
  if (connection.kind === "native-login") {
    const family = connection.families?.[0]?.toLowerCase();
    const hint = `${connection.id ?? ""} ${connection.label ?? ""}`.toLowerCase();
    if (family === "antigravity" || hint.includes("antigravity")) return "antigravity";
    if (family === "gemini" || hint.includes("gemini")) return "gemini";
    if (family === "grok" || hint.includes("grok")) return "grok";
    if (family === "cursor" || hint.includes("cursor")) return "cursor";
  }
  const mark = providerById(connection.provider)?.mark;
  return mark && "agent" in mark ? mark.agent : connection.provider;
}

/** A ChatGPT sign-in's failure code in plain words. */
export function chatgptErrorText(code: string, wrongAccount?: { actual?: string; expected?: string }): string {
  const normalized = code.startsWith("chatgpt.") ? code.slice("chatgpt.".length) : code;
  if (normalized === "access_denied") return t("settingsWindow.models.chatgpt.errorDenied");
  if (normalized === "expired_token" || normalized === "timed_out" || normalized === "timeout")
    return t("settingsWindow.models.chatgpt.deviceExpired");
  if (normalized === "network" || normalized === "unreachable") return t("settingsWindow.models.chatgpt.deviceNetwork");
  if (normalized === "already_signed_in") return t("settingsWindow.models.chatgpt.deviceAlreadySignedIn");
  if (normalized === "no_chatgpt_account" || normalized === "no_plan_scope")
    return t("settingsWindow.models.chatgpt.errorNoPlan");
  if (normalized === "port_busy") return t("settingsWindow.models.device.portBusy");
  if (normalized === "keychain_locked") return t("settingsWindow.models.keychainLocked", "ChatGPT");
  if (normalized === "keychain_other_build") return t("settingsWindow.models.keychainOtherBuild");
  if (normalized === "different_account") {
    if (wrongAccount?.actual && wrongAccount?.expected)
      return t("settingsWindow.models.device.wrongAccount", wrongAccount.actual, wrongAccount.expected);
    return t("settingsWindow.models.device.differentAccount");
  }
  return t("settingsWindow.models.chatgpt.errorOther");
}

/** `ids` with `id` moved to `to` (an index into the list). */
export function moveId(ids: string[], id: string, to: number): string[] {
  const rest = ids.filter((other) => other !== id);
  rest.splice(Math.max(0, Math.min(to, rest.length)), 0, id);
  return rest;
}

export type Run = (gesture: ModelsRun, onVerificationFailure?: () => void) => Promise<boolean>;

/** A card's gestures to the host: `run` sends one and resolves whether the host took it; `busy` while
 * one is out, `error` the last refusal's text (shown under the card). */
export function useModelsRun(): {
  busy: boolean;
  error: string | null;
  run: Run;
  clearError(): void;
} {
  const store = useStore();
  const inFlight = useRef(0);
  const latest = useRef(0);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const run: Run = (gesture, onVerificationFailure) => {
    const cancel =
      gesture.action === "cancelChatGPTDevice" ||
      gesture.action === "cancelClaudeLogin" ||
      gesture.action === "cancelChatGPT" ||
      gesture.action === "cancelClaudeToken";
    // A cancellation has to reach the host on its own click, including while Connect is settling.
    if (inFlight.current && !cancel) return Promise.resolve(false);
    inFlight.current += 1;
    const attempt = ++latest.current;
    setBusy(true);
    setError(null);
    return store
      .runModels(gesture)
      .then(
        ({ failure, verificationFailed }) => {
          if (attempt === latest.current) {
            setError(failure);
            if (verificationFailed) onVerificationFailure?.();
          }
          return failure === null;
        },
        (failure: unknown) => {
          if (attempt === latest.current) setError(userMessage(failure, SETTINGS_SENTENCES));
          return false;
        },
      )
      .finally(() => {
        inFlight.current -= 1;
        if (!inFlight.current) setBusy(false);
      });
  };
  return { busy, error, run, clearError: () => setError(null) };
}
