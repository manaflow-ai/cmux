// One-time inline Cloud GitHub setup strip state, decision logic, and Settings navigation.
// Appears right above the composer when Cloud is selected and GitHub is not yet set up,
// recommending the cmux GitHub App install and linking straight to Settings -> Cloud.
// Persists dismissal via `tips.state` (`CLOUD_GITHUB_HINT_ID`) without consuming or obeying
// the 14-day global feature-tip cooldown (`claim`).
import { useCallback, useEffect, useRef, useState } from "react";
import type { TipHost } from "../../ui/featureTips/store";
import { readGitHubStatus, type GitHubStatus } from "./githubRepos";
import { openAppLink, settingsLink } from "./links";
import { postNative } from "./native";
import { pageIsKey } from "./pageKey";

export const CLOUD_GITHUB_HINT_ID = "cloud-github-hint";

export type CloudGitHubHintRecord = "unknown" | "open" | "done";

type HostCall = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/** Reads whether `"cloud-github-hint"` has already been recorded. An older host with no records returns `"done"`. */
export function cloudGitHubHintRecord(records: Readonly<Record<string, string>> | undefined): CloudGitHubHintRecord {
  if (!records) return "done";
  return records[CLOUD_GITHUB_HINT_ID] === undefined ? "open" : "done";
}

/** Whether GitHub is already configured (cmux GitHub App connected, local login proxy enabled, or explicit auth mode). */
export function isGitHubAlreadySetUp(status: GitHubStatus | undefined): boolean {
  if (!status) return false;
  if (status.state === "ready") return true;
  if (status.useMyGitHubLogin === true) return true;
  return status.githubAuthMode === "app" || status.githubAuthMode === "local" || status.githubAuthMode === "none";
}

export type CloudGitHubHintFacts = {
  record: CloudGitHubHintRecord;
  pageKey: boolean;
  cloudSelected: boolean;
  githubStatus: GitHubStatus | undefined;
};

/**
 * Shows the inline Cloud GitHub setup strip above the composer only when:
 * - `"cloud-github-hint"` has not been recorded yet (`record === "open"`),
 * - this page is the key page (`pageKey === true`, never on background or pooled spare tabs),
 * - Cloud is selected (`cloudSelected === true`), and
 * - GitHub is not yet set up (`state === "not_connected"`, `!appConnected`, `!useMyGitHubLogin`,
 *   and `githubAuthMode` is `"unset"` or `undefined`).
 */
export function shouldShowCloudGitHubHint(facts: CloudGitHubHintFacts): boolean {
  if (facts.record !== "open" || !facts.pageKey || !facts.cloudSelected) return false;
  const status = facts.githubStatus;
  if (!status || status.state !== "not_connected") return false;
  return !isGitHubAlreadySetUp(status);
}

/** Opens Settings -> Cloud via native `action.run`, falling back to `<scheme>://settings/cloud`. */
export function openCloudGitHubSettings(
  call: HostCall = postNative,
  openLink: (href: string) => void = openAppLink,
): Promise<void> {
  return call("action.run", { id: "openSettings", section: "cloud" }).then(
    () => undefined,
    () => {
      openLink(settingsLink("cloud"));
    },
  );
}

export type CloudGitHubHintController = {
  /** Whether the inline strip is eligible to show when Cloud is active. */
  shown: boolean;
  /** Called when the user selects Cloud (or when a Cloud new-chat tab is shown). */
  onCloudSelected(): void;
  /** Dismisses the strip (`X`) and persists `"closed"`. */
  dismiss(): void;
  /** Hides the strip, persists `"used"`, and opens Settings -> Cloud. */
  openSettings(): void;
};

export type CloudGitHubHintDeps = {
  host: TipHost;
  readStatus?: () => Promise<GitHubStatus>;
  isKey?: () => boolean;
  call?: HostCall;
  openLink?: (href: string) => void;
  /** Incremented when a pooled spare page is adopted by a new tab. */
  adoption?: number;
};

type EvaluationResult = { kind: "show" } | { kind: "mark-used" } | { kind: "settled" } | { kind: "skip" };

async function evaluateCloudGitHubHint(
  host: TipHost,
  readStatus: () => Promise<GitHubStatus>,
  isKey: () => boolean,
): Promise<EvaluationResult> {
  let record: CloudGitHubHintRecord;
  try {
    const tipState = await host.read();
    record = cloudGitHubHintRecord(tipState.records);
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
  return shouldShowCloudGitHubHint({ record, pageKey: isKey(), cloudSelected: true, githubStatus: status })
    ? { kind: "show" }
    : { kind: "skip" };
}

export function useCloudGitHubHint({
  host,
  readStatus = readGitHubStatus,
  isKey = pageIsKey,
  call = postNative,
  openLink = openAppLink,
  adoption = 0,
}: CloudGitHubHintDeps): CloudGitHubHintController {
  const [shown, setShown] = useState(false);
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
    setShown(false);
  }, [adoption]);

  const persist = useCallback(
    (state: "closed" | "used") => {
      settled.current = true;
      if (written.current === state || written.current === "used") return;
      written.current = state;
      void host.write(CLOUD_GITHUB_HINT_ID, state).catch(() => undefined);
    },
    [host],
  );

  const onCloudSelected = useCallback(() => {
    if (settled.current || checking.current || shown) return;
    if (!isKey()) return;
    const startedAdoption = adoptionRef.current;
    checking.current = true;
    void evaluateCloudGitHubHint(host, readStatus, isKey).then(
      (result) => {
        checking.current = false;
        if (!mounted.current || adoptionRef.current !== startedAdoption) return;
        if (result.kind === "settled") settled.current = true;
        else if (result.kind === "mark-used") persist("used");
        else if (result.kind === "show") setShown(true);
      },
      () => {
        checking.current = false;
      },
    );
  }, [host, isKey, persist, readStatus, shown]);

  const dismiss = useCallback(() => {
    setShown(false);
    persist("closed");
  }, [persist]);

  const openSettings = useCallback(() => {
    setShown(false);
    persist("used");
    void openCloudGitHubSettings(call, openLink);
  }, [call, openLink, persist]);

  return { shown, onCloudSelected, dismiss, openSettings };
}
