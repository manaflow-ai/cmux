// First-time "Welcome to cmux NEXT Cloud" modal state, decision logic, and Settings navigation.
// Appears strictly once per install the first time a user selects Cloud while GitHub is not yet
// set up, using `tips.state` (`CLOUD_WELCOME_ID`) for persistence without consuming or obeying
// the 14-day global feature-tip cooldown (`claim`).
import { useCallback, useEffect, useRef, useState } from "react";
import type { TipHost } from "../../ui/featureTips/store";
import { readGitHubStatus, type GitHubStatus } from "./githubRepos";
import { openAppLink, settingsLink } from "./links";
import { postNative } from "./native";
import { pageIsKey } from "./pageKey";

export const CLOUD_WELCOME_ID = "cloud-welcome";

export type CloudWelcomeRecord = "unknown" | "open" | "done";
export type CloudWelcomeSettingsSection = "cloud" | "projects";

type HostCall = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/** Reads whether `"cloud-welcome"` has already been recorded. An older host with no records returns `"done"`. */
export function cloudWelcomeRecord(records: Readonly<Record<string, string>> | undefined): CloudWelcomeRecord {
  if (!records) return "done";
  return records[CLOUD_WELCOME_ID] === undefined ? "open" : "done";
}

/** Whether GitHub is already configured (cmux GitHub App connected, local login proxy enabled, or explicit auth mode). */
export function isGitHubAlreadySetUp(status: GitHubStatus | undefined): boolean {
  if (!status) return false;
  if (status.state === "ready") return true;
  if (status.useMyGitHubLogin === true) return true;
  return status.githubAuthMode === "app" || status.githubAuthMode === "local" || status.githubAuthMode === "none";
}

export type CloudWelcomeFacts = {
  record: CloudWelcomeRecord;
  pageKey: boolean;
  cloudSelected: boolean;
  githubStatus: GitHubStatus | undefined;
};

/**
 * Shows the first-time Cloud welcome modal only when:
 * - `"cloud-welcome"` has not been recorded yet (`record === "open"`),
 * - this page is the key page (`pageKey === true`, never on background or pooled spare tabs),
 * - the user selected Cloud (`cloudSelected === true`), and
 * - GitHub is not yet set up (`state === "not_connected"`, `!appConnected`, `!useMyGitHubLogin`,
 *   and `githubAuthMode` is `"unset"` or `undefined`).
 */
export function shouldShowCloudWelcome(facts: CloudWelcomeFacts): boolean {
  if (facts.record !== "open" || !facts.pageKey || !facts.cloudSelected) return false;
  const status = facts.githubStatus;
  if (!status || status.state !== "not_connected") return false;
  return !isGitHubAlreadySetUp(status);
}

/** Opens Settings at the requested section via native `action.run`, falling back to `<scheme>://settings/<section>`. */
export function openCloudWelcomeSettings(
  section: CloudWelcomeSettingsSection,
  call: HostCall = postNative,
  openLink: (href: string) => void = openAppLink,
): Promise<void> {
  return call("action.run", { id: "openSettings", section }).then(
    () => undefined,
    () => {
      openLink(settingsLink(section));
    },
  );
}

export type CloudWelcomeController = {
  open: boolean;
  /** Called when the user selects Cloud (e.g. `applyRunMode("cloud")`). */
  onCloudSelected(): void;
  /** Dismisses the modal ("Not now", Escape, or backdrop click) and persists `"closed"`. */
  dismiss(): void;
  /** Closes the modal, persists `"used"`, and navigates to the requested Settings section. */
  openSettings(section: CloudWelcomeSettingsSection): void;
};

export type CloudWelcomeDeps = {
  host: TipHost;
  readStatus?: () => Promise<GitHubStatus>;
  isKey?: () => boolean;
  call?: HostCall;
  openLink?: (href: string) => void;
  /** Incremented when a pooled spare page is adopted by a new tab. */
  adoption?: number;
};

type EvaluationResult = { kind: "show" } | { kind: "mark-used" } | { kind: "settled" } | { kind: "skip" };

async function evaluateCloudWelcome(
  host: TipHost,
  readStatus: () => Promise<GitHubStatus>,
  isKey: () => boolean,
): Promise<EvaluationResult> {
  let record: CloudWelcomeRecord;
  try {
    const tipState = await host.read();
    record = cloudWelcomeRecord(tipState.records);
  } catch {
    // Older host with no `tips.state` records: never show.
    return { kind: "settled" };
  }
  if (record !== "open") return { kind: "settled" };
  if (!isKey()) return { kind: "skip" };
  let status: GitHubStatus;
  try {
    status = await readStatus();
  } catch {
    return { kind: "skip" };
  }
  if (isGitHubAlreadySetUp(status)) return { kind: "mark-used" };
  return shouldShowCloudWelcome({ record, pageKey: isKey(), cloudSelected: true, githubStatus: status })
    ? { kind: "show" }
    : { kind: "skip" };
}

export function useCloudWelcome({
  host,
  readStatus = readGitHubStatus,
  isKey = pageIsKey,
  call = postNative,
  openLink = openAppLink,
  adoption = 0,
}: CloudWelcomeDeps): CloudWelcomeController {
  const [open, setOpen] = useState(false);
  const settled = useRef(false);
  const checking = useRef(false);
  const written = useRef<"closed" | "used" | undefined>(undefined);
  const mounted = useRef(true);
  const adoptionRef = useRef(adoption);

  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);

  useEffect(() => {
    if (adoptionRef.current === adoption) return;
    adoptionRef.current = adoption;
    setOpen(false);
  }, [adoption]);

  const persist = useCallback(
    (state: "closed" | "used") => {
      settled.current = true;
      if (written.current === state || written.current === "used") return;
      written.current = state;
      void host.write(CLOUD_WELCOME_ID, state).catch(() => undefined);
    },
    [host],
  );

  const onCloudSelected = useCallback(() => {
    if (settled.current || checking.current || open) return;
    if (!isKey()) return;
    const startedAdoption = adoptionRef.current;
    checking.current = true;
    void evaluateCloudWelcome(host, readStatus, isKey).then(
      (result) => {
        checking.current = false;
        if (!mounted.current || adoptionRef.current !== startedAdoption) return;
        if (result.kind === "settled") settled.current = true;
        else if (result.kind === "mark-used") persist("used");
        else if (result.kind === "show") setOpen(true);
      },
      () => {
        checking.current = false;
      },
    );
  }, [host, isKey, open, persist, readStatus]);

  const dismiss = useCallback(() => {
    setOpen(false);
    persist("closed");
  }, [persist]);

  const openSettings = useCallback(
    (section: CloudWelcomeSettingsSection) => {
      setOpen(false);
      persist("used");
      void openCloudWelcomeSettings(section, call, openLink);
    },
    [call, openLink, persist],
  );

  return { open, onCloudSelected, dismiss, openSettings };
}
