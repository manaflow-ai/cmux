// The Share dialog's host. The chat's ••• menu opens it with Share… (Leo, 2026-11-07: "Actually
// wait, would that defeat the minimalism? I think it kind of would, wouldn't it? I think you'd want
// to put it in the dot dot dot area."), so the header gains no button. Copy link puts the link on
// the clipboard and says so in a toast with Manage links (Settings > Shared links).
//
// Every step is the daemon's (`share.op` through the host, shareState.ts): the dialog re-reads the
// chat's shares after each one, so what it shows is what the daemon holds. No timer and no
// observer: the dialog reads on open and after a step; the toast queue arms its one timeout only
// while a toast shows (NoticeStack.tsx).
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Dialog } from "../../../ui/Dialog";
import { NoticeStack } from "../../../ui/NoticeStack";
import { useAutoRetry } from "../autoRetry";
import { useT, translate } from "../i18n";
import { copyTextResult } from "../conversation/clipboard";
import { ShareDialogBody } from "./ShareDialog";
import {
  shareClient,
  shareView,
  type GeneralAccess,
  type ShareCall,
  type ShareRole,
  type ShareView,
  inviteStep,
} from "./shareState";
import { shareFailureText, shareRefusalText, shareToasts } from "./shareNotices";
import "./share.css";

const EMPTY: ShareView = shareView([]);

async function runShareStep(work: () => Promise<unknown>): Promise<string | null> {
  try {
    await work();
    return null;
  } catch (error) {
    return shareFailureText(error);
  }
}

async function readShareState(
  state: () => Promise<ShareView>,
): Promise<{ ok: true; view: ShareView } | { ok: false; error: unknown }> {
  try {
    return { ok: true, view: await state() };
  } catch (error) {
    return { ok: false, error };
  }
}

export function ShareDialogHost({
  sessionId,
  chat,
  open,
  onOpenChange,
  call,
  initial,
}: {
  sessionId: string;
  chat: string;
  /** Share… in the chat menu sets it; Done, Escape and a press outside clear it. */
  open: boolean;
  onOpenChange(open: boolean): void;
  /** The host's `share.op`; the gallery passes a fixture. */
  call?: ShareCall;
  /** The view drawn before the first read (the gallery). */
  initial?: ShareView;
}) {
  const t = useT();
  const client = useMemo(() => shareClient(sessionId, call), [sessionId, call]);
  const [view, setView] = useState<ShareView>(initial ?? EMPTY);
  const [status, setStatus] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  /// The chat's shares have been read since this host mounted: until then every step waits, so a
  /// step never acts on another chat's view (App keys this host by the chat's session).
  const [loaded, setLoaded] = useState(initial !== undefined);
  /// The open's read failed: it is read again on the shared backoff (autoRetry.ts) while the dialog
  /// is open, with no "Try again" (Leo, 2026-11-22: "vacuous decisions like that should be just
  /// done"); a refusal with its own words says them at once, any other only once it has lasted.
  const [readFailed, setReadFailed] = useState<{ error: unknown }>();
  const [reads, setReads] = useState(0);
  const mounted = useRef(true);
  const openRef = useRef(open);
  const clientGeneration = useRef(0);
  const readGeneration = useRef(0);
  const stepGeneration = useRef(0);
  const busyRef = useRef(false);
  const [prevClientState, setPrevClientState] = useState(client);
  const [prevOpenState, setPrevOpenState] = useState(open);
  if (prevClientState !== client) {
    setPrevClientState(client);
    setPrevOpenState(open);
    setBusy(false);
    setView(initial ?? EMPTY);
    setLoaded(initial !== undefined);
    setReadFailed(undefined);
    setStatus(null);
    setNotice(null);
  } else if (prevOpenState !== open) {
    setPrevOpenState(open);
    setBusy(false);
  }
  const prevClient = useRef(client);
  useLayoutEffect(() => {
    openRef.current = open;
  }, [open]);
  const { stillTrying } = useAutoRetry(open ? readFailed : undefined, () => setReads((count) => count + 1));

  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      clientGeneration.current += 1;
      readGeneration.current += 1;
      stepGeneration.current += 1;
      busyRef.current = false;
    };
  }, []);

  useLayoutEffect(() => {
    stepGeneration.current += 1;
    readGeneration.current += 1;
    busyRef.current = false;
  }, [client, open]);

  useLayoutEffect(() => {
    if (prevClient.current === client) return;
    prevClient.current = client;
    clientGeneration.current += 1;
  }, [client]);

  // The read after a step: one that fails is read again on its own, as the open's is (readFailed).
  const reload = async (isCurrent: () => boolean) => {
    const readId = ++readGeneration.current;
    const result = await readShareState(() => client.state());
    if (!isCurrent() || readGeneration.current !== readId) return;
    if (result.ok) {
      setView(result.view);
      setLoaded(true);
      setReadFailed(undefined);
    } else {
      console.warn("agent pane: reading the chat's shares failed", result.error);
      setReadFailed({ error: result.error });
    }
  };
  /// `done` is the status line a step that worked leaves (a role change says so); else it clears.
  const step = async (work: () => Promise<unknown>, done: string | null = null) => {
    if (busyRef.current) return;
    busyRef.current = true;
    const id = ++stepGeneration.current;
    const clientGen = clientGeneration.current;
    const isCurrent = () => mounted.current && stepGeneration.current === id;
    const isSameClientOpen = () => mounted.current && clientGeneration.current === clientGen && openRef.current;
    setBusy(true);
    const failed = await runShareStep(work);
    if (isCurrent()) {
      setStatus(failed);
      setNotice(failed ? null : done);
      await reload(isCurrent);
    } else if (isSameClientOpen()) {
      // Closed and reopened on the same chat while this change was pending: refresh permissions now
      // that the mutation settled so the reopened dialog never stays on pre-change state.
      await reload(isSameClientOpen);
    }
    if (stepGeneration.current === id) busyRef.current = false;
    if (isCurrent()) setBusy(false);
  };
  // Each open reads the chat's shares afresh: what the dialog shows is what the daemon holds now.
  useEffect(() => {
    if (!open) return;
    let current = true;
    const readId = ++readGeneration.current;
    setStatus(null);
    setNotice(null);
    client.state().then(
      (next) => {
        if (!current || readGeneration.current !== readId) return;
        setView(next);
        setLoaded(true);
        setReadFailed(undefined);
      },
      (error: unknown) => {
        if (!current || readGeneration.current !== readId) return;
        console.warn("agent pane: reading the chat's shares failed", error);
        setReadFailed({ error });
      },
    );
    return () => {
      current = false;
    };
  }, [open, client, reads]);
  const readLine = readFailed
    ? (shareRefusalText(readFailed.error) ?? (stillTrying ? t("share.stillReading") : null))
    : null;
  const copy = () =>
    void step(async () => {
      // Restricted copies the invite link (only invited people get in); Anyone copies the viewer link.
      const url = view.general === "anyone" ? await client.viewerLink(view) : view.inviteUrl;
      if (!url || !(await copyTextResult(url))) throw new Error(translate("share.error.copy"));
      shareToasts.show({
        id: "share.copied",
        title: translate(view.general === "anyone" ? "share.toast.public" : "share.toast.invite"),
        message: translate(view.general === "anyone" ? "share.toast.publicDetail" : "share.toast.inviteDetail"),
        actions: [{ id: "manage", label: translate("share.manageLinks"), onSelect: () => void client.manage() }],
      });
    });
  // Inviting someone who already has access sets their role (the daemon refuses a second invite
  // with another role, `share.invited`) and says so, since it changes what they may do; the same
  // role again just says they have access.
  const invite = (account: string, role: ShareRole) => {
    const next = inviteStep(view, account, role);
    setStatus(null);
    if (next.kind === "already") return setNotice(translate("share.error.alreadyIn", { account: next.account }));
    if (next.kind === "invite") return void step(() => client.invite(account, role));
    const label = translate(role === "talk" ? "share.role.talk" : "share.role.view");
    void step(
      () => client.setRole(next.account, role),
      translate("share.roleChanged", { account: next.account, role: label }),
    );
  };
  const general = (access: GeneralAccess) =>
    void step(async () => {
      if (access === view.general) return;
      if (access === "anyone") await client.viewerLink(view);
      else await client.restrict(view);
    });
  return (
    <>
      <Dialog
        open={open}
        onOpenChange={onOpenChange}
        label={t("share.title", { chat })}
        className="ui-glass ui-glass-floats share-dialog-popup"
      >
        <ShareDialogBody
          chat={chat}
          view={view}
          status={status ?? readLine}
          notice={notice}
          busy={busy || !loaded}
          onInvite={invite}
          onRole={(account: string, role: ShareRole) => void step(() => client.setRole(account, role))}
          onRemove={(account: string) => void step(() => client.remove(account))}
          onApprove={(account: string, role: ShareRole) =>
            void step(() => client.approve(account, role), translate("share.approved", { account }))
          }
          // Silent (RFD 0077 D2): the row goes, nothing is said here or to them.
          onDecline={(account: string) => void step(() => client.decline(account))}
          onGeneral={general}
          onCopy={copy}
          onDone={() => onOpenChange(false)}
        />
      </Dialog>
      {/* Over the page, not the header: the header is a positioned row, so the stack's bottom
          would resolve against it and clip. */}
      {createPortal(
        <NoticeStack queue={shareToasts} dismissLabel={t("share.dismiss")} label={t("toast.region")} />,
        document.body,
      )}
    </>
  );
}
