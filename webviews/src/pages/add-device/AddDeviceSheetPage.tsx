// Unified draggable Add a Device & Pair Another Machine React sheet (`cmux-page://cmux.add-device/`).
// Uses real cmux UI primitives (Button, Input, Switch, Icon) inside AddDeviceSheetPanel's 20px
// continuous glass shell, mirroring CloudPricingSheetPage.tsx.
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { useCallback, useEffect, useLayoutEffect, useRef, useState, type KeyboardEvent } from "react";
import { SubsetIcon } from "../../agent-session/acpmux/icons/SubsetIcon";
import { ADD_DEVICE_ICONS } from "./addDeviceIcons";
import { Button } from "../../ui/Button";
import { Input } from "../../ui/Input";
import { Switch } from "../../ui/Switch";
import { focusRoute } from "../../ui/focusRoute";
import { isPageHidden, onPageVisibilityChange, startVisibleInterval } from "../../ui/visibleInterval";
import type { PageClient } from "../shared/pageClient";
import { AddDeviceOps, type AddDevicePlatformId, type AddDeviceSnapshot, type PairInvitePhase } from "./types";

const PLATFORM_OPTIONS: readonly { id: AddDevicePlatformId; label: string }[] = [
  { id: "macOrLinux", label: "Mac or Linux" },
  { id: "windows", label: "Windows" },
  { id: "phone", label: "iPhone" },
];

const CROCKFORD = new Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ");

function formatPairingCodeDraft(raw: string): string {
  let clean = "";
  for (const ch of raw.toUpperCase()) {
    const mapped = ch === "O" ? "0" : ch === "I" || ch === "L" ? "1" : ch;
    if (CROCKFORD.has(mapped)) clean += mapped;
    if (clean.length === 8) break;
  }
  if (clean.length <= 4) return clean;
  return `${clean.slice(0, 4)}-${clean.slice(4)}`;
}

function isPairingCodeReady(code: string): boolean {
  const clean = code.replace(/[^A-Z0-9]/gi, "");
  return clean.length === 8;
}

function callCopy(client: PageClient, target: string): Promise<boolean> {
  try {
    return Promise.resolve(client.call<{ ok?: boolean } | null>(AddDeviceOps.copy, { target })).then(
      (res) => res?.ok !== false,
      () => false,
    );
  } catch {
    return Promise.resolve(false);
  }
}

function formatRemaining(ms: number): string {
  const totalSec = Math.max(0, Math.ceil(ms / 1000));
  const min = Math.floor(totalSec / 60);
  const sec = totalSec % 60;
  return `${min}:${String(sec).padStart(2, "0")}`;
}

export function AddDeviceSheetPage({ client }: { client: PageClient | null }) {
  const [snapshot, setSnapshot] = useState<AddDeviceSnapshot | null>(null);
  const [installMode, setInstallMode] = useState(false);
  const [showQr, setShowQr] = useState(false);
  const [copiedKey, setCopiedKey] = useState<string | null>(null);
  const [codeDraft, setCodeDraft] = useState("");
  const [codeError, setCodeError] = useState<string | undefined>(undefined);
  const [nameDraft, setNameDraft] = useState("");
  const [runChiefDraft, setRunChiefDraft] = useState(false);
  const [nowMs, setNowMs] = useState(() => Date.now());
  const [confirmError, setConfirmError] = useState<string | undefined>(undefined);

  const rootRef = useRef<HTMLDivElement>(null);
  const codeInputRef = useRef<HTMLInputElement>(null);
  const mountedRef = useRef(true);
  const refreshSeqRef = useRef(0);
  const screenGenRef = useRef(0);
  const copyGenRef = useRef(0);
  const copyTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const submittingCodeRef = useRef(false);
  const confirmingPairRef = useRef(false);
  const lastReviewMachineRef = useRef<string | null>(null);

  const refresh = useCallback(async () => {
    if (!client) return;
    const seq = ++refreshSeqRef.current;
    const next = await client.call<AddDeviceSnapshot>(AddDeviceOps.state, {}).catch(() => null);
    if (!mountedRef.current || refreshSeqRef.current !== seq || !next) return;
    setSnapshot(next);
    if (next.pairingCodeError) setCodeError(next.pairingCodeError);
    if (
      next.invite &&
      (next.invite.kind === "review" || next.invite.kind === "approving" || next.invite.kind === "approveFailed")
    ) {
      const key = `${next.invite.machineName}:${next.invite.words.join(",")}`;
      if (lastReviewMachineRef.current !== key) {
        lastReviewMachineRef.current = key;
        setNameDraft(next.invite.machineName);
        setRunChiefDraft(next.invite.runChief);
        setConfirmError(undefined);
      }
    } else {
      lastReviewMachineRef.current = null;
    }
  }, [client]);

  useEffect(() => {
    if (!client) return;
    let active = true;
    let unsub: (() => void) | undefined;
    void refresh();
    void client
      .subscribe(AddDeviceOps.changes, () => {
        if (active) void refresh();
      })
      .then((fn) => {
        if (active) unsub = fn;
        else fn();
      })
      .catch(() => undefined);
    return () => {
      active = false;
      unsub?.();
    };
  }, [client, refresh]);

  // Report tight rendered height to AddDeviceSheetPanel synchronously before paint and on layout changes.
  const lastReportedHeightRef = useRef<{ client: PageClient; height: number } | null>(null);
  useLayoutEffect(() => {
    const el = rootRef.current;
    if (!el || !client) return;
    const doc = el.ownerDocument;
    let active = true;
    let pending = false;
    const readHeight = (): number | undefined => {
      const height = Math.ceil(el.getBoundingClientRect().height);
      if (height <= 0) return undefined;
      if (lastReportedHeightRef.current?.client === client && lastReportedHeightRef.current.height === height) {
        return undefined;
      }
      return height;
    };
    const sendHeight = (height: number | undefined) => {
      if (!active || height === undefined) return;
      if (lastReportedHeightRef.current?.client === client && lastReportedHeightRef.current.height === height) {
        return;
      }
      const report = { client, height };
      lastReportedHeightRef.current = report;
      void client.call(AddDeviceOps.ready, { height }).catch(() => {
        if (lastReportedHeightRef.current === report) lastReportedHeightRef.current = null;
      });
    };
    if (isPageHidden(doc)) {
      pending = true;
    } else {
      sendHeight(readHeight());
    }
    const stopResize = observeElementResize(el, () => {
      if (!active) return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const height = readHeight();
      if (height === undefined) return;
      return () => sendHeight(height);
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!active || hidden || !pending) return;
      pending = false;
      sendHeight(readHeight());
    }, doc);
    return () => {
      active = false;
      stopVisibility();
      stopResize();
    };
  }, [client, snapshot?.screen, snapshot?.invite?.kind, showQr, installMode]);

  // Live countdown ticker while showing a pairing invite (pauses when hidden).
  const showingExpiry =
    snapshot?.screen === "pair" && snapshot.invite?.kind === "showing" ? snapshot.invite.expiresAtMs : null;

  useEffect(() => {
    if (showingExpiry === null) return;
    setNowMs(Date.now());
    return startVisibleInterval(() => {
      const now = Date.now();
      setNowMs(now);
      if (now >= showingExpiry) void refresh();
    }, 1000);
  }, [showingExpiry, refresh]);

  // Focus pairing code input when navigating to Enter a pairing code.
  useLayoutEffect(() => {
    if (snapshot?.screen !== "enterCode") return;
    const input = codeInputRef.current;
    if (!input) return;
    const doc = input.ownerDocument;
    const focusCode = () => {
      if (isPageHidden(doc)) return false;
      focusRoute(input, "person", "Add a Device opened pairing code input");
      return true;
    };
    if (focusCode()) return;
    let active = true;
    let stop = () => {};
    stop = onPageVisibilityChange((hidden) => {
      if (!active || hidden) return;
      stop();
      stop = () => {};
      focusCode();
    }, doc);
    return () => {
      active = false;
      stop();
    };
  }, [snapshot?.screen]);

  const navigate = useCallback(
    async (screen: AddDeviceSnapshot["screen"]) => {
      screenGenRef.current += 1;
      copyGenRef.current += 1;
      if (copyTimerRef.current !== null) clearTimeout(copyTimerRef.current);
      copyTimerRef.current = null;
      setCopiedKey(null);
      setCodeError(undefined);
      setConfirmError(undefined);
      if (screen === "home") {
        setShowQr(false);
        setInstallMode(false);
      }
      await client?.call(AddDeviceOps.navigate, { screen }).catch(() => undefined);
      if (!mountedRef.current) return;
      await refresh();
    },
    [client, refresh],
  );

  // Global keyboard shortcuts: Escape closes, Cmd+[ goes back.
  useEffect(() => {
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
      if (event.key === "Escape") {
        if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
        event.preventDefault();
        void client?.call(AddDeviceOps.close, {}).catch(() => undefined);
        return;
      }
      if (event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey && event.key === "[") {
        if (snapshot && snapshot.screen !== "home") {
          if (snapshot.screen !== "pair" || snapshot.canGoBackFromPair) {
            event.preventDefault();
            void navigate("home");
          }
        }
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [client, navigate, snapshot]);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      refreshSeqRef.current += 1;
      screenGenRef.current += 1;
      copyGenRef.current += 1;
      submittingCodeRef.current = false;
      confirmingPairRef.current = false;
      if (copyTimerRef.current !== null) clearTimeout(copyTimerRef.current);
      copyTimerRef.current = null;
    };
  }, []);

  const close = () => {
    void client?.call(AddDeviceOps.close, {}).catch(() => undefined);
  };

  const triggerCopy = async (key: string, target: string) => {
    if (!client) return;
    const gen = ++copyGenRef.current;
    const ok = await callCopy(client, target);
    if (!mountedRef.current || copyGenRef.current !== gen) return;
    if (copyTimerRef.current !== null) clearTimeout(copyTimerRef.current);
    copyTimerRef.current = null;
    if (!ok) {
      setCopiedKey(null);
      return;
    }
    setCopiedKey(key);
    const handle = setTimeout(() => {
      if (copyTimerRef.current !== handle) return;
      copyTimerRef.current = null;
      if (mountedRef.current) setCopiedKey(null);
    }, 1500);
    copyTimerRef.current = handle;
  };

  const submitCode = async () => {
    if (submittingCodeRef.current) return;
    if (!isPairingCodeReady(codeDraft)) {
      setCodeError("Enter the full pairing code shown on the other machine.");
      return;
    }
    if (!client) return;
    submittingCodeRef.current = true;
    const gen = screenGenRef.current;
    setCodeError(undefined);
    try {
      const res = await client
        .call<{ ok?: boolean; error?: string }>(AddDeviceOps.submitCode, { code: codeDraft })
        .catch(() => ({ ok: false, error: "Could not submit pairing code." }));
      if (!mountedRef.current || screenGenRef.current !== gen) return;
      if (res && res.error) setCodeError(res.error);
    } finally {
      submittingCodeRef.current = false;
    }
  };

  const onCodeKeyDown = (event: KeyboardEvent<HTMLInputElement>) => {
    if (
      event.nativeEvent.isComposing ||
      event.keyCode === 229 ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      event.shiftKey
    )
      return;
    if (event.key === "Enter") {
      event.preventDefault();
      void submitCode();
    }
  };

  const confirmPair = async () => {
    if (!client || confirmingPairRef.current) return;
    confirmingPairRef.current = true;
    const gen = screenGenRef.current;
    setConfirmError(undefined);
    try {
      await client.call(AddDeviceOps.inviteConfirm, {
        name: nameDraft.trim(),
        runChief: runChiefDraft,
      });
    } catch (err) {
      if (!mountedRef.current || screenGenRef.current !== gen) return;
      setConfirmError(err instanceof Error ? err.message : "Click Confirm to approve this machine.");
    } finally {
      confirmingPairRef.current = false;
    }
  };

  if (!snapshot) {
    return (
      <div className="cmux-add-device" ref={rootRef}>
        <header className="ad-head">
          <div className="ad-head__left">
            <h2 className="ad-title">Add a Device</h2>
          </div>
          <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
            <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
          </Button>
        </header>
        <div className="ad-body">
          <div className="ad-empty">Loading…</div>
        </div>
      </div>
    );
  }

  function renderHome(snap: AddDeviceSnapshot) {
    const primaryCopied = copiedKey === "primary";
    return (
      <>
        <header className="ad-head">
          <div className="ad-head__left">
            <h2 className="ad-title">Add a Device</h2>
          </div>
          <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
            <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
          </Button>
        </header>

        <div className="ad-body">
          <div className="ad-card">
            <div>
              <h3 className="ad-card__heading">Pair a Mac or Linux machine</h3>
              <p className="ad-card__sub">
                {snap.offersInvite
                  ? "Generate a one-time pairing code to link another machine to your account."
                  : "Run this line on the other machine to install cmux and connect it."}
              </p>
            </div>
            {snap.offersInvite ? (
              <Button variant="solid" size="lg" className="ad-full-cta" onClick={() => void navigate("pair")}>
                Pair Another Machine…
              </Button>
            ) : (
              <>
                <div className="ad-cmd-well ad-cmd-well--solo">
                  <code className="ad-cmd-well__code" title={snap.signedOutCommand}>
                    {snap.signedOutCommand}
                  </code>
                </div>
                <Button
                  variant="solid"
                  size="lg"
                  className="ad-full-cta"
                  onClick={() => void triggerCopy("primary", "primary")}
                >
                  <SubsetIcon
                    catalog={ADD_DEVICE_ICONS}
                    name={primaryCopied ? "status.check" : "action.copy"}
                    size={14}
                  />
                  <span>{primaryCopied ? "Copied" : "Copy Command"}</span>
                </Button>
              </>
            )}
          </div>

          <div>
            <p className="ad-kicker">Other ways</p>
            <div className="ad-list">
              <button type="button" className="ad-row" onClick={() => void navigate("enterCode")}>
                <span>Enter a pairing code</span>
                <span className="ad-row__meta">
                  <SubsetIcon catalog={ADD_DEVICE_ICONS} name="nav.forward" size={12} />
                </span>
              </button>
              <button type="button" className="ad-row" onClick={() => void navigate("installNewDevice")}>
                <span>Install on a new device</span>
                <span className="ad-row__meta">
                  <SubsetIcon catalog={ADD_DEVICE_ICONS} name="nav.forward" size={12} />
                </span>
              </button>
              <button type="button" className="ad-row" onClick={() => void navigate("network")}>
                <span>Connect over SSH</span>
                <span className="ad-row__meta">
                  <SubsetIcon catalog={ADD_DEVICE_ICONS} name="nav.forward" size={12} />
                </span>
              </button>
            </div>
          </div>
        </div>
      </>
    );
  }

  function renderPair(snap: AddDeviceSnapshot, invite: PairInvitePhase) {
    if (invite.kind === "minting") {
      return (
        <>
          <header className="ad-head">
            <div className="ad-head__left">
              {snap.canGoBackFromPair && (
                <Button variant="ghost" icon aria-label="Back" onClick={() => void navigate("home")}>
                  <SubsetIcon catalog={ADD_DEVICE_ICONS} name="nav.back" size={14} />
                </Button>
              )}
              <h2 className="ad-title">Pair Another Machine</h2>
            </div>
            <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
              <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
            </Button>
          </header>
          <div className="ad-body">
            <div className="ad-card">
              <div className="ad-empty" style={{ padding: "12px 0" }}>
                Making a pairing code…
              </div>
            </div>
          </div>
          <footer className="ad-foot ad-foot--end">
            <Button variant="ghost" size="md" onClick={close}>
              Cancel
            </Button>
          </footer>
        </>
      );
    }

    if (invite.kind === "showing") {
      const activeCmd = installMode ? invite.installLine : invite.line;
      const copyTarget = installMode ? "inviteInstall" : "inviteLine";
      const cmdCopied = copiedKey === copyTarget;
      const codeCopied = copiedKey === "inviteCode";
      const remaining = formatRemaining(invite.expiresAtMs - nowMs);

      return (
        <>
          <header className="ad-head">
            <div className="ad-head__left">
              {snap.canGoBackFromPair && (
                <Button variant="ghost" icon aria-label="Back" onClick={() => void navigate("home")}>
                  <SubsetIcon catalog={ADD_DEVICE_ICONS} name="nav.back" size={14} />
                </Button>
              )}
              <h2 className="ad-title">Pair Another Machine</h2>
            </div>
            <div className="ad-head__right">
              <span className="ad-timer">{remaining}</span>
              <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
                <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
              </Button>
            </div>
          </header>

          <div className="ad-body">
            <div className="ad-card">
              <div className="ad-card__head">
                <span className="ad-card__label">Run in terminal on the other machine</span>
                {/* oxlint-disable-next-line jsx-a11y/prefer-tag-over-role */}
                <div className="ad-seg" role="group" aria-label="Command mode">
                  <button
                    type="button"
                    className="ad-seg__btn"
                    aria-pressed={!installMode}
                    onClick={() => {
                      setInstallMode(false);
                      setCopiedKey(null);
                    }}
                  >
                    Has cmux
                  </button>
                  <button
                    type="button"
                    className="ad-seg__btn"
                    aria-pressed={installMode}
                    onClick={() => {
                      setInstallMode(true);
                      setCopiedKey(null);
                    }}
                  >
                    Install
                  </button>
                </div>
              </div>

              <div className="ad-cmd-well">
                <code className="ad-cmd-well__code" title={activeCmd}>
                  {activeCmd}
                </code>
                <Button variant="solid" size="md" onClick={() => void triggerCopy(copyTarget, copyTarget)}>
                  <SubsetIcon catalog={ADD_DEVICE_ICONS} name={cmdCopied ? "status.check" : "action.copy"} size={12} />
                  <span>{cmdCopied ? "Copied" : "Copy"}</span>
                </Button>
              </div>
            </div>

            <div className="ad-list">
              <button
                type="button"
                className="ad-row"
                aria-expanded={showQr}
                onClick={() => setShowQr((prev) => !prev)}
              >
                <span className="ad-row__lead">
                  <SubsetIcon catalog={ADD_DEVICE_ICONS} name="device.pairing" size={14} className="ad-icon-muted" />
                  <span>Code &amp; QR</span>
                </span>
                <span className="ad-row__meta">
                  <span className="ad-mono">{invite.code}</span>
                  <SubsetIcon catalog={ADD_DEVICE_ICONS} name={showQr ? "nav.down" : "nav.forward"} size={12} />
                </span>
              </button>
            </div>

            {showQr && (
              <div className="ad-qr-drawer">
                {invite.qrDataUrl && (
                  <div className="ad-qr-frame">
                    <img src={invite.qrDataUrl} alt="Pairing QR code" />
                  </div>
                )}
                <div className="ad-qr-meta">
                  <div>
                    <div className="ad-card__label">One-time code</div>
                    <div className="ad-code-large">{invite.code}</div>
                  </div>
                  <div>
                    <Button variant="subtle" size="md" onClick={() => void triggerCopy("inviteCode", "inviteCode")}>
                      <SubsetIcon
                        catalog={ADD_DEVICE_ICONS}
                        name={codeCopied ? "status.check" : "action.copy"}
                        size={12}
                      />
                      <span>{codeCopied ? "Copied code" : "Copy code"}</span>
                    </Button>
                  </div>
                </div>
              </div>
            )}
          </div>

          <footer className="ad-foot">
            <span className="ad-waiting">Waiting for machine…</span>
            <Button variant="ghost" size="md" onClick={close}>
              Cancel
            </Button>
          </footer>
        </>
      );
    }

    if (invite.kind === "lookingUp") {
      return (
        <>
          <header className="ad-head">
            <div className="ad-head__left">
              <h2 className="ad-title">Machine connected</h2>
            </div>
            <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
              <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
            </Button>
          </header>
          <div className="ad-body">
            <div className="ad-card">
              <div className="ad-empty" style={{ padding: "12px 0" }}>
                Reading machine details…
              </div>
            </div>
          </div>
          <footer className="ad-foot ad-foot--end">
            <Button variant="ghost" size="md" onClick={close}>
              Cancel
            </Button>
          </footer>
        </>
      );
    }

    if (invite.kind === "review" || invite.kind === "approving" || invite.kind === "approveFailed") {
      const busy = invite.kind === "approving";
      const errorText = confirmError ?? (invite.kind === "approveFailed" ? invite.error : undefined);
      // retry-prompt-ok: approving a device is a security decision the person makes again; never automatic
      const confirmLabel = busy ? "Confirming…" : invite.kind === "approveFailed" ? "Try Again" : "Confirm";

      return (
        <>
          <header className="ad-head">
            <div className="ad-head__left">
              <h2 className="ad-title">Confirm machine</h2>
            </div>
            <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
              <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
            </Button>
          </header>

          <div className="ad-body">
            <div className="ad-machine-card">
              <div className="ad-machine-card__icon">
                <SubsetIcon catalog={ADD_DEVICE_ICONS} name="machine.mac" size={16} />
              </div>
              <div className="ad-machine-card__body">
                <div className="ad-machine-card__name">{invite.machineName}</div>
                {invite.facts && <div className="ad-machine-card__meta">{invite.facts}</div>}
              </div>
            </div>

            <div>
              <span className="ad-field-label">Verification words</span>
              <div className="ad-words">
                {invite.words.map((word, index) => (
                  <div className="ad-word" key={`${index}-${word}`}>
                    <span className="ad-word__idx">{index + 1}</span>
                    <span>{word}</span>
                  </div>
                ))}
              </div>
            </div>

            <div>
              <label className="ad-field-label" htmlFor="ad-machine-name">
                Name
              </label>
              <Input
                id="ad-machine-name"
                className="ad-input"
                size="lg"
                value={nameDraft}
                placeholder={invite.machineName}
                onChange={(event) => setNameDraft(event.target.value)}
              />
            </div>

            {/* oxlint-disable-next-line jsx-a11y/label-has-associated-control */}
            <label className="ad-switch-row">
              <span className="ad-switch-row__label">Run Chief on this machine</span>
              <Switch size="md" checked={runChiefDraft} onCheckedChange={(checked) => setRunChiefDraft(checked)} />
            </label>

            {errorText && (
              <p className="ad-error" role="alert">
                {errorText}
              </p>
            )}
          </div>

          <footer className="ad-foot">
            <Button variant="ghost" size="md" onClick={close}>
              Cancel
            </Button>
            <Button variant="solid" size="md" disabled={busy || !invite.canApprove} onClick={() => void confirmPair()}>
              {confirmLabel}
            </Button>
          </footer>
        </>
      );
    }

    if (invite.kind === "paired") {
      return (
        <>
          <header className="ad-head ad-head--borderless">
            <div className="ad-head__left">
              <span className="ad-icon-ok">
                <SubsetIcon catalog={ADD_DEVICE_ICONS} name="status.check" size={16} />
              </span>
              <h2 className="ad-title">Machine paired</h2>
            </div>
            <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
              <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
            </Button>
          </header>

          <div className="ad-body ad-body--compact-top">
            <div className="ad-machine-card">
              <div className="ad-machine-card__icon">
                <SubsetIcon catalog={ADD_DEVICE_ICONS} name="machine.mac" size={16} />
              </div>
              <div className="ad-machine-card__body">
                <div className="ad-machine-card__name">{invite.machineName}</div>
                <div className="ad-machine-card__meta">Connected to your account</div>
              </div>
            </div>
          </div>

          <footer className="ad-foot ad-foot--clean ad-foot--end">
            <Button variant="solid" size="md" onClick={close}>
              Done
            </Button>
          </footer>
        </>
      );
    }

    const title =
      invite.kind === "expired"
        ? "Code expired"
        : invite.kind === "signedOut"
          ? "Sign in to pair"
          : invite.kind === "voided"
            ? "Code voided"
            : "Connection interrupted";

    return (
      <>
        <header className="ad-head ad-head--borderless">
          <div className="ad-head__left">
            <span className="ad-icon-muted">
              <SubsetIcon
                catalog={ADD_DEVICE_ICONS}
                name={invite.kind === "expired" ? "time.waiting" : "status.info"}
                size={16}
              />
            </span>
            <h2 className="ad-title">{title}</h2>
          </div>
          <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
            <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
          </Button>
        </header>

        <div className="ad-body ad-body--compact-top">
          <p className="ad-card__sub" style={{ margin: 0 }}>
            {"message" in invite ? invite.message : ""}
          </p>
        </div>

        <footer className="ad-foot ad-foot--clean">
          <Button variant="ghost" size="md" onClick={close}>
            Cancel
          </Button>
          {invite.kind === "signedOut" ? (
            <Button
              variant="solid"
              size="md"
              onClick={() => void client?.call(AddDeviceOps.signIn, {}).catch(() => undefined)}
            >
              Sign In
            </Button>
          ) : (
            <Button
              variant="solid"
              size="md"
              onClick={() => void client?.call(AddDeviceOps.inviteNewCode, {}).catch(() => undefined)}
            >
              New Code
            </Button>
          )}
        </footer>
      </>
    );
  }

  function renderEnterCode() {
    const ready = isPairingCodeReady(codeDraft);
    return (
      <>
        <header className="ad-head">
          <div className="ad-head__left">
            <Button variant="ghost" icon aria-label="Back" onClick={() => void navigate("home")}>
              <SubsetIcon catalog={ADD_DEVICE_ICONS} name="nav.back" size={14} />
            </Button>
            <h2 className="ad-title">Enter a pairing code</h2>
          </div>
          <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
            <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
          </Button>
        </header>

        <div className="ad-body">
          <div>
            <label className="ad-field-label" htmlFor="ad-pair-code">
              Pairing code
            </label>
            <Input
              ref={codeInputRef}
              id="ad-pair-code"
              className="ad-input ad-input--code"
              size="lg"
              placeholder="XXXX-XXXX"
              value={codeDraft}
              onChange={(event) => {
                setCodeDraft(formatPairingCodeDraft(event.target.value));
                if (codeError) setCodeError(undefined);
              }}
              onKeyDown={onCodeKeyDown}
            />
          </div>
          {codeError && (
            <p className="ad-error" role="alert">
              {codeError}
            </p>
          )}
        </div>

        <footer className="ad-foot">
          <Button variant="ghost" size="md" onClick={() => void navigate("home")}>
            Back
          </Button>
          <Button variant="solid" size="md" disabled={!ready} onClick={() => void submitCode()}>
            Continue
          </Button>
        </footer>
      </>
    );
  }

  function renderInstall(snap: AddDeviceSnapshot) {
    const cmdCopied = copiedKey === "setup";
    const hasCommand = Boolean(snap.platformCommand);
    return (
      <>
        <header className="ad-head">
          <div className="ad-head__left">
            <Button variant="ghost" icon aria-label="Back" onClick={() => void navigate("home")}>
              <SubsetIcon catalog={ADD_DEVICE_ICONS} name="nav.back" size={14} />
            </Button>
            <h2 className="ad-title">Install on a new device</h2>
          </div>
          <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
            <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
          </Button>
        </header>

        <div className="ad-body">
          {/* oxlint-disable-next-line jsx-a11y/prefer-tag-over-role */}
          <div className="ad-seg ad-seg--full" role="group" aria-label="Platform">
            {PLATFORM_OPTIONS.map((option) => (
              <button
                key={option.id}
                type="button"
                className="ad-seg__btn"
                aria-pressed={snap.platform === option.id}
                onClick={() => {
                  setCopiedKey(null);
                  void client?.call(AddDeviceOps.setPlatform, { platform: option.id }).catch(() => undefined);
                }}
              >
                {option.label}
              </button>
            ))}
          </div>

          {hasCommand ? (
            <div className="ad-card">
              <span className="ad-card__label">Run in a terminal on the new machine</span>
              <div className="ad-cmd-well ad-cmd-well--solo">
                <code className="ad-cmd-well__code" title={snap.platformCommand}>
                  {snap.platformCommand}
                </code>
              </div>
            </div>
          ) : (
            <div className="ad-card">
              <h3 className="ad-card__heading">Install cmux on iPhone</h3>
              <p className="ad-card__sub">
                Download cmux from the App Store and sign in with the same account to connect.
              </p>
            </div>
          )}
        </div>

        <footer className="ad-foot">
          <Button variant="ghost" size="md" onClick={() => void navigate("home")}>
            Back
          </Button>
          {hasCommand ? (
            <Button variant="solid" size="md" onClick={() => void triggerCopy("setup", "setup")}>
              <SubsetIcon catalog={ADD_DEVICE_ICONS} name={cmdCopied ? "status.check" : "action.copy"} size={12} />
              <span>{cmdCopied ? "Copied" : "Copy Command"}</span>
            </Button>
          ) : (
            <Button variant="solid" size="md" onClick={close}>
              Done
            </Button>
          )}
        </footer>
      </>
    );
  }

  function renderNetwork(snap: AddDeviceSnapshot) {
    return (
      <>
        <header className="ad-head">
          <div className="ad-head__left">
            <Button variant="ghost" icon aria-label="Back" onClick={() => void navigate("home")}>
              <SubsetIcon catalog={ADD_DEVICE_ICONS} name="nav.back" size={14} />
            </Button>
            <h2 className="ad-title">Connect over SSH</h2>
          </div>
          <Button variant="ghost" icon aria-label="Close dialog" onClick={close}>
            <SubsetIcon catalog={ADD_DEVICE_ICONS} name="action.close" size={14} />
          </Button>
        </header>

        <div className="ad-body">
          {snap.networkProblem && (
            <p className="ad-card__sub" style={{ margin: 0 }}>
              {snap.networkProblem}
            </p>
          )}

          <div className="ad-list ad-list--scroll">
            {snap.candidatesLoading ? (
              <div className="ad-empty">Scanning for machines…</div>
            ) : snap.hosts.length === 0 ? (
              <div className="ad-empty">
                {snap.candidatesUnavailable
                  ? "No discovered machines found. Enter a host address manually."
                  : "No new SSH machines found on your network."}
              </div>
            ) : (
              snap.hosts.map((host) => (
                <button
                  key={host.id}
                  type="button"
                  className="ad-row"
                  onClick={() =>
                    void client
                      ?.call(AddDeviceOps.addComputer, { address: host.address, name: host.name })
                      .catch(() => undefined)
                  }
                >
                  <span className="ad-row__lead">
                    <SubsetIcon catalog={ADD_DEVICE_ICONS} name="machine.remote" size={14} className="ad-icon-muted" />
                    <span className="ad-row__text">
                      <span>{host.name}</span>
                      {host.detail && <span className="ad-row__sub">{host.detail}</span>}
                    </span>
                  </span>
                  <span className="ad-row__meta">
                    <SubsetIcon catalog={ADD_DEVICE_ICONS} name="nav.forward" size={12} />
                  </span>
                </button>
              ))
            )}
          </div>

          {snap.canInstallTailscale && (
            <div>
              <Button
                variant="ghost"
                size="sm"
                onClick={() => void client?.call(AddDeviceOps.installTailscale, {}).catch(() => undefined)}
              >
                Install Tailscale…
              </Button>
            </div>
          )}
        </div>

        <footer className="ad-foot">
          <Button variant="ghost" size="md" onClick={() => void navigate("home")}>
            Back
          </Button>
          <Button
            variant="solid"
            size="md"
            onClick={() => void client?.call(AddDeviceOps.addByName, {}).catch(() => undefined)}
          >
            Enter host…
          </Button>
        </footer>
      </>
    );
  }

  return (
    <div className="cmux-add-device" ref={rootRef} data-screen={snapshot.screen}>
      {snapshot.screen === "home" && renderHome(snapshot)}
      {snapshot.screen === "pair" && renderPair(snapshot, snapshot.invite ?? { kind: "minting" })}
      {snapshot.screen === "enterCode" && renderEnterCode()}
      {snapshot.screen === "installNewDevice" && renderInstall(snapshot)}
      {snapshot.screen === "network" && renderNetwork(snapshot)}
    </div>
  );
}
