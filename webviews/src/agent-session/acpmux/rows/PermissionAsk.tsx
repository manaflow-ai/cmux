import { useEffect, useState } from "react";
import { lazyChunk } from "../../../lazyChunk";
import { type AcpmuxPermission } from "../model";
import { PermissionCard } from "../PermissionCard";
import type { QuestionReply } from "../question/model";
import { useT } from "../i18n";
import { callNative } from "../callNative";
import type { PlanBuildElsewhere } from "../permissions/planBuild";

type PermissionQuestionModule = typeof import("../question/PermissionQuestion");
let permissionQuestionModule: PermissionQuestionModule | undefined;
let permissionQuestionLoad: Promise<PermissionQuestionModule> | undefined;

/** Fetches the agent question prompt chunk once. */
const loadPermissionQuestion = lazyChunk((): Promise<PermissionQuestionModule> => {
  if (!permissionQuestionLoad) {
    permissionQuestionLoad = import("../question/PermissionQuestion").then(
      (module) => (permissionQuestionModule = module),
      (error: unknown) => {
        permissionQuestionLoad = undefined;
        throw error;
      },
    );
  }
  return permissionQuestionLoad;
});

/// Answers `permission` with the option a button or key picked; rejects when acpmux refused it, which
/// the card shows.
const answerPermission = (permission: AcpmuxPermission) => (optionId: string) =>
  callNative("chat.permission", { permissionId: permission.permissionId, optionId });

/// Builds a plan approval's plan elsewhere (`_acpmux/plan/build`): a new worktree, or two harnesses
/// to compare. acpmux answers the ask itself once the new chats started; a refusal rejects, which
/// the card shows.
const buildPlan = (permission: AcpmuxPermission) => (target: PlanBuildElsewhere, plan?: string) => {
  const params: Record<string, unknown> = { permissionId: permission.permissionId, target };
  if (plan) params.plan = plan;
  return callNative("chat.plan.build", params);
};

/// Approves a plan the person edited on the card (`_acpmux/plan/build` here, with `plan`): the
/// agent builds the edited plan.
const approveEditedPlan = (permission: AcpmuxPermission) => (plan: string) =>
  callNative("chat.plan.build", { permissionId: permission.permissionId, target: "here", plan });

/// Sends a question card's reply: the harness's option (absent cancels) and its answers. The card
/// shows a refusal (the promise rejects) and takes input again for a retry.
const replyToQuestion = (permission: AcpmuxPermission, sent: QuestionReply) => {
  const params: Record<string, unknown> = { permissionId: permission.permissionId };
  if (sent.optionId !== undefined) params.optionId = sent.optionId;
  if (sent.answers !== undefined) params.answers = sent.answers;
  if (sent.annotations !== undefined) params.annotations = sent.annotations;
  return callNative("chat.permission", params);
};

/// A permission ask: a question card when the request asks a question, else its option buttons.
export function PermissionAsk({
  permission,
  harness,
  fullAccessMode,
  focusComposer,
  shownChat,
  shortcuts,
  waiting = 0,
  alwaysAtSource,
  onDraft,
  buildsPlan = true,
}: {
  permission: AcpmuxPermission;
  harness?: string;
  /// The chat's highest mode while it runs it: the card says the mode does not answer this ask.
  fullAccessMode?: string;
  focusComposer?: () => void;
  /// The chat shown now, read when a deny's instructions are about to go: with it, the card can deny
  /// with what the agent should do instead (`denyWithFeedback`).
  shownChat?: { readonly current: string | undefined };
  /// False while a permission group's panel takes the shortcuts (permissionKeys.ts `cardTakesShortcuts`).
  shortcuts?: boolean;
  /// More asks waiting behind this one (snapshot `permissionsWaiting`).
  waiting?: number;
  /// A peer's chat, which takes no lasting grant from this Mac (PermissionCard).
  alwaysAtSource?: boolean;
  /// The card's deny instructions opened or closed (PermissionCard `onDraft`).
  onDraft?: (open: boolean) => void;
  /// Whether a plan approval offers its builds elsewhere: only the shown chat's own ask, since
  /// `_acpmux/plan/build` answers the shown chat's pending approval.
  buildsPlan?: boolean;
}) {
  const t = useT();
  const [questionModule, setQuestionModule] = useState(permissionQuestionModule);
  useEffect(() => {
    if (questionModule || !permission.question) return;
    let live = true;
    void loadPermissionQuestion().then(
      (loaded) => live && setQuestionModule(() => loaded),
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [permission.question, questionModule]);
  if (!permission.question)
    return (
      <PermissionCard
        permission={permission}
        alwaysAtSource={alwaysAtSource}
        harness={harness}
        fullAccessMode={fullAccessMode}
        focusComposer={focusComposer}
        shortcuts={shortcuts}
        onAnswer={answerPermission(permission)}
        onDenyWithFeedback={shownChat && denyWithFeedback(permission, shownChat)}
        onBuildPlan={buildsPlan && permission.plan ? buildPlan(permission) : undefined}
        onApproveEditedPlan={
          buildsPlan && permission.plan && permission.planEditable ? approveEditedPlan(permission) : undefined
        }
        onDraft={onDraft}
        waiting={waiting}
      />
    );
  return (
    <>
      {waiting > 0 && <p className="acpmux-permission-waiting">{t("permission.moreWaiting", { n: waiting })}</p>}
      {questionModule && (
        <questionModule.PermissionQuestion
          permission={permission}
          question={permission.question}
          send={replyToQuestion}
        />
      )}
    </>
  );
}

/// Denies `permission`, then gives the agent what to do instead: into the running turn now (a
/// steer; an agent that cannot steer stops the turn and takes it as the next prompt). Sent only once
/// acpmux took the deny, so the agent never reads it before its tool is refused, and only to the chat
/// that asked: another chat shown meanwhile would take it as its own. False when the deny failed.
const denyWithFeedback =
  (permission: AcpmuxPermission, shownChat: { readonly current: string | undefined }) =>
  async (optionId: string, text: string): Promise<boolean> => {
    const chat = shownChat.current;
    try {
      await callNative("chat.permission", { permissionId: permission.permissionId, optionId });
    } catch {
      return false;
    }
    if (text && shownChat.current === chat)
      await callNative("chat.send", { text, attachments: [], steer: true }).catch(() => undefined);
    return true;
  };
