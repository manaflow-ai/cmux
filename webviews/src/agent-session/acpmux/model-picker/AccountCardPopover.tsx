// Corner avatar button + floating account/route switcher popover for the 3-column model picker.
// Isolated from the model list and settings column so account card state never couples into row rendering.
import { useState } from "react";
import { Button } from "../../../ui/Button";
import { DrivenRow } from "../../../ui/DrivenList";
import { Popover } from "../../../ui/Popover";
import { agentDisplayName } from "../agents";
import { agentKey } from "../../shared/agentKey";
import { signInName, useChatAccounts, type ChatAccountList } from "../chatAccounts";
import { useT } from "../i18n";
import { otherTabRoutes, type QuickFamily, type QuickMenu } from "../quickModelMenuModel";
import { isModelRouterKind } from "../routerKinds";
import { authLoginText, authText, canSessionLogin } from "../sessionAuth";
import { Avatar, CheckIcon, PlusIcon } from "./Avatar";
import { faceOf, type Face } from "./avatarUtils";
import type { RailTabEntry } from "./HarnessRail";

export interface AddAccountRequest {
  family: string;
  apiKey: boolean;
  harness: string;
  name: string;
}

export interface AccountListHandle {
  list: ChatAccountList | undefined;
  picked: boolean;
  failed: boolean;
  switchFailed: boolean;
  pick(routeId: string | null): void;
}

export function AccountCardCorner({
  profileOpen,
  owner,
  ownerTab,
  currentFamily,
  account,
  accounts,
  signIn,
  auth,
  onToggleProfile,
  onCloseProfile,
  onPickAccount,
  onShowRoute,
  onOpenAdd,
  onCloseMenu,
}: {
  profileOpen: boolean;
  owner: QuickFamily | undefined;
  ownerTab: RailTabEntry | undefined;
  currentFamily: string | undefined;
  account: QuickMenu["account"];
  accounts: AccountListHandle;
  signIn: QuickMenu["signIn"];
  auth: QuickMenu["auth"];
  onToggleProfile(): void;
  onCloseProfile(): void;
  onPickAccount(routeId: string | null): void;
  onShowRoute(route: QuickFamily): void;
  onOpenAdd(request: AddAccountRequest): void;
  onCloseMenu(): void;
}) {
  const t = useT();
  const [profileButtonNode, setProfileButtonNode] = useState<HTMLElement | null>(null);
  const appAccounts = useChatAccounts();

  const otherRoutes = otherTabRoutes(ownerTab, owner?.id);
  const hasOtherRoutes = otherRoutes.length > 0;
  const onChatTab = owner?.id === currentFamily;
  const activeAccount = onChatTab
    ? accounts.list?.accounts.find((choice) => choice.id === accounts.list?.active)
    : undefined;
  const onDefault = !account || (!!accounts.list && !accounts.list.active && !accounts.picked);
  const signInLabel = onChatTab && !activeAccount && onDefault ? signInName(signIn) : undefined;
  const authNote = auth ? authText(auth.verdict, t) : undefined;
  const authAppliesToOwner =
    onChatTab &&
    !!auth &&
    (!auth.verdict.harness ||
      auth.verdict.harness === owner?.id ||
      auth.verdict.harness === owner?.name ||
      (!!owner && agentDisplayName(owner.id) === auth.verdict.harness && owner.id === agentKey(owner.id)));
  const ownerAuthNote = authAppliesToOwner ? authNote : undefined;
  const signedOut = (!!owner?.note && !!owner.logIn) || (authAppliesToOwner && !!auth && canSessionLogin(auth.verdict));
  const avatarShown = !!owner && !owner.setUp;
  const routeFace: Face | undefined = hasOtherRoutes && owner ? { id: owner.id, name: owner.name } : undefined;
  const planAccount = owner?.accountName;
  const face: Face | undefined = planAccount
    ? faceOf(undefined, planAccount)
    : signedOut
      ? undefined
      : onChatTab && activeAccount
        ? faceOf(activeAccount, t("picker.harnessLogin"))
        : signInLabel
          ? faceOf(undefined, signInLabel)
          : (routeFace ?? faceOf(undefined, t("picker.harnessLogin")));
  const ownerName = ownerTab?.name ?? owner?.name ?? "";
  const badge = ownerTab?.mark ?? owner?.mark ?? owner?.id;
  const login = t("picker.harnessLogin");
  const kindLabel = (kind: string | undefined) =>
    kind === "direct-api-key" ? t("turn.signIn.keyLabel") : isModelRouterKind(kind) ? t("picker.provider") : undefined;
  const faceName = planAccount
    ? planAccount
    : signedOut
      ? ((owner?.logInLabel ? owner.note : undefined) ?? t("picker.notSignedIn"))
      : onChatTab && activeAccount
        ? activeAccount.name
        : (signInLabel ?? (hasOtherRoutes && owner ? owner.name : login));
  const accountHarness = owner && faceName !== owner.name ? owner.name : ownerName;
  const faceDetail = signedOut
    ? owner?.logInLabel
      ? ownerName
      : t("picker.signInToUse", { harness: ownerName })
    : [onChatTab && activeAccount ? kindLabel(activeAccount.kind) : undefined, accountHarness]
        .filter((part) => !!part && part !== faceName)
        .join(" · ");

  const chatChoices = (accounts.list?.accounts ?? []).filter(
    (choice) =>
      choice.kind === "direct-subscription" ||
      choice.kind === "direct-api-key" ||
      isModelRouterKind(choice.kind) ||
      choice.id === accounts.list?.active,
  );
  const addAccount = account?.accounts.add ?? appAccounts?.add;
  const addFamily = (onChatTab ? accounts.list?.family : undefined) ?? owner?.accountFamily;
  const canAdd = !!addAccount && !!addFamily;
  const accountLogIn = account?.accounts.logIn ?? appAccounts?.logIn;

  type CardRow = {
    key: string;
    face: Face;
    name: string;
    detail?: string;
    disabled?: boolean;
    current?: boolean;
    pick(): void;
  };
  const harnessName = owner?.name ?? ownerName;
  const harnessRows: CardRow[] =
    hasOtherRoutes && owner && ownerTab
      ? ownerTab.routes
          .filter((route) => route.id === owner.id || otherRoutes.includes(route))
          .map((route) => ({
            key: `route:${route.id}`,
            face: { id: route.id, name: route.name },
            name: route.name,
            ...(route.note && route.id !== owner.id ? { detail: route.note } : {}),
            current: route.id === owner.id,
            pick: () => onShowRoute(route),
          }))
      : [];
  const others: CardRow[] = [
    ...(onChatTab && accounts.list
      ? [
          ...(accounts.list.active
            ? [
                {
                  key: "login",
                  face: faceOf(undefined, login),
                  name: login,
                  disabled: accounts.list.scope !== "chat",
                  pick: () => onPickAccount(null),
                },
              ]
            : []),
          ...chatChoices
            .filter((choice) => choice.id !== accounts.list?.active)
            .map((choice) => {
              const detail = kindLabel(choice.kind);
              return {
                key: `account:${choice.id}`,
                face: faceOf(choice, choice.name),
                name: choice.name,
                ...(detail ? { detail } : {}),
                pick: () => onPickAccount(choice.id),
              };
            }),
        ]
      : []),
  ];
  const accountsLoading = onChatTab && !!account && !accounts.list;
  const canSignIn = signedOut && (!!owner?.logIn || (authAppliesToOwner && !!auth?.onLogin));
  const hasAuthLogin = !!ownerAuthNote && canSessionLogin(auth!.verdict) && !!auth!.onLogin;

  const openAdd = () => {
    if (!addFamily) return;
    onOpenAdd({
      family: addFamily,
      apiKey: signedOut && !accountLogIn,
      harness: owner?.id ?? addFamily,
      name: owner?.name ?? ownerName,
    });
  };

  return (
    <span className="acpmux-cols-corner">
      {avatarShown && (
        <Button
          bare
          ref={setProfileButtonNode}
          type="button"
          className="acpmux-cols-profile"
          aria-haspopup="dialog"
          aria-expanded={profileOpen}
          aria-label={`${ownerName} · ${t("picker.account")}: ${faceName}`}
          title={`${ownerName} · ${faceName}`}
          onPointerDown={(event) => event.preventDefault()}
          onClick={onToggleProfile}
        >
          <Avatar face={face} size={24} {...(badge ? { badge } : {})} />
        </Button>
      )}
      {!owner && (
        <span className="acpmux-cols-profile" data-placeholder="">
          <Avatar size={24} />
        </span>
      )}
      <Popover
        open={profileOpen && avatarShown}
        onOpenChange={(next, details) => {
          if (!next && details?.escape) onCloseProfile();
        }}
        anchor={profileOpen ? profileButtonNode : null}
        label={`${ownerName} · ${t("picker.account")}`}
        className="acpmux-cols-card"
        side="bottom"
        align="start"
        initialFocus={false}
        finalFocus={false}
      >
        <div className="acpmux-cols-card-body">
          <div className="acpmux-cols-card-head">
            <Avatar face={face} size={32} {...(badge ? { badge } : {})} />
            <span className="acpmux-cols-card-who">
              <span className="acpmux-cols-card-name">{faceName}</span>
              {faceDetail && <span className="acpmux-cols-detail">{faceDetail}</span>}
            </span>
          </div>
          {ownerAuthNote && (
            <div className="acpmux-cols-auth">
              <span>{ownerAuthNote}</span>
              {(hasAuthLogin || auth!.onRefresh) && (
                <div className="acpmux-cols-auth-actions">
                  {hasAuthLogin && (
                    <Button
                      bare
                      type="button"
                      className="acpmux-cols-update-action"
                      onPointerDown={(event) => event.preventDefault()}
                      onClick={() => {
                        onCloseMenu();
                        auth!.onLogin?.();
                      }}
                    >
                      {authLoginText(auth!.verdict, t)}
                    </Button>
                  )}
                  {auth!.onRefresh && (
                    <Button
                      bare
                      type="button"
                      className="acpmux-cols-update-action"
                      onPointerDown={(event) => event.preventDefault()}
                      onClick={() => auth!.onRefresh?.()}
                    >
                      {t("harnesses.checkAgain")}
                    </Button>
                  )}
                </div>
              )}
            </div>
          )}
          {canSignIn && !hasAuthLogin && (
            <div className="acpmux-cols-card-cta">
              <Button
                bare
                type="button"
                className="acpmux-cols-signin"
                onPointerDown={(event) => event.preventDefault()}
                onClick={() => {
                  onCloseMenu();
                  if (owner?.logIn) owner.logIn();
                  else auth?.onLogin?.();
                }}
              >
                {owner?.logInLabel ?? t("picker.signInTo", { harness: ownerName })}
              </Button>
            </div>
          )}
          {harnessRows.length > 0 && (
            <>
              <hr className="acpmux-cols-sep" />
              <div className="acpmux-cols-card-list" role="group" aria-label={t("picker.harnessSection")}>
                <div className="acpmux-cols-caption">{t("picker.harnessSection")}</div>
                {harnessRows.map((row) => (
                  <DrivenRow
                    tabbable
                    key={row.key}
                    kind="button"
                    aria-current={row.current ? true : undefined}
                    className="acpmux-cols-row"
                    title={row.detail ? `${row.name} · ${row.detail}` : row.name}
                    onPick={() => {
                      if (!row.current) row.pick();
                    }}
                  >
                    <Avatar face={row.face} size={20} />
                    <span className="acpmux-cols-name">{row.name}</span>
                    {row.detail && <span className="acpmux-cols-detail">{row.detail}</span>}
                    <span className="acpmux-cols-check">{row.current && <CheckIcon />}</span>
                  </DrivenRow>
                ))}
              </div>
            </>
          )}
          {(others.length > 0 ||
            accountsLoading ||
            accounts.switchFailed ||
            canAdd ||
            (signedOut && authAppliesToOwner && !ownerAuthNote && auth?.onRefresh)) && (
            <>
              <hr className="acpmux-cols-sep" />
              <div className="acpmux-cols-card-list">
                {(others.length > 0 ||
                  accountsLoading ||
                  accounts.switchFailed ||
                  (canAdd && harnessRows.length > 0)) && (
                  <div className="acpmux-cols-caption">
                    {harnessRows.length > 0
                      ? t("picker.accountsOn", { harness: harnessName })
                      : t("picker.otherAccounts", { harness: ownerName })}
                  </div>
                )}
                {onChatTab && accounts.switchFailed && (
                  <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
                    {t("picker.accountSwitchFailed")}
                  </div>
                )}
                {accountsLoading && (
                  <div className="acpmux-cols-row acpmux-cols-note" aria-disabled="true">
                    {accounts.failed ? t("picker.accountFailed") : "…"}
                  </div>
                )}
                {others.map((other) => (
                  <DrivenRow
                    tabbable
                    key={other.key}
                    kind="button"
                    aria-disabled={other.disabled ? true : undefined}
                    className="acpmux-cols-row"
                    title={other.detail ? `${other.name} · ${other.detail}` : other.name}
                    onPick={() => {
                      if (!other.disabled) other.pick();
                    }}
                  >
                    <Avatar face={other.face} size={20} />
                    <span className="acpmux-cols-name">{other.name}</span>
                    {other.detail && <span className="acpmux-cols-detail">{other.detail}</span>}
                  </DrivenRow>
                ))}
                {canAdd && (
                  <DrivenRow tabbable kind="button" className="acpmux-cols-row acpmux-cols-add" onPick={openAdd}>
                    <span className="acpmux-cols-addicon">
                      <PlusIcon />
                    </span>
                    <span className="acpmux-cols-name">
                      {signedOut && !accountLogIn
                        ? t("picker.useApiKey")
                        : harnessRows.length > 0
                          ? t("picker.addAccountTo", { harness: harnessName })
                          : t("picker.addAccountMore")}
                    </span>
                  </DrivenRow>
                )}
                {signedOut && authAppliesToOwner && !ownerAuthNote && auth?.onRefresh && (
                  <DrivenRow tabbable kind="button" className="acpmux-cols-row" onPick={() => auth.onRefresh?.()}>
                    <span className="acpmux-cols-name">{t("harnesses.checkAgain")}</span>
                  </DrivenRow>
                )}
              </div>
            </>
          )}
        </div>
      </Popover>
    </span>
  );
}
