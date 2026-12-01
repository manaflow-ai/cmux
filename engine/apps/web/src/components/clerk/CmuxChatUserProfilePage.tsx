import { CMUX_CHAT_PLAN_TUNNEL_LIMITS, type RelayCmuxChatLink } from "@cmux-engine/contracts/relay";
import { MessageSquareIcon } from "lucide-react";
import { T, useGT, Var } from "gt-react";
import type { ReactNode } from "react";

import { useManagedTunnelUsage } from "../../cloud/managedRelayState";
import { CMUX_CHAT_SUBSCRIPTION_URL, TunnelUsageMeter } from "../cloud/TunnelUsage";
import { Button } from "../ui/button";
import {
  ClerkUserProfilePage,
  ClerkUserProfileRefreshButton,
  ClerkUserProfileRow,
} from "./ClerkUserProfilePage";
import { useCmuxChatLink } from "./useCmuxChatLink";

function planLabel(link: RelayCmuxChatLink): ReactNode {
  switch (link.plan) {
    case "premier":
      return (
        <T>
          Premier · up to <Var>{CMUX_CHAT_PLAN_TUNNEL_LIMITS.premier}</Var> tunnels
        </T>
      );
    case "pro":
      return (
        <T>
          Pro · up to <Var>{CMUX_CHAT_PLAN_TUNNEL_LIMITS.pro}</Var> tunnels.{" "}
          <a
            className="underline"
            href={CMUX_CHAT_SUBSCRIPTION_URL}
            target="_blank"
            rel="noopener noreferrer"
          >
            Upgrade on cmux chat
          </a>{" "}
          to Premier for <Var>{CMUX_CHAT_PLAN_TUNNEL_LIMITS.premier}</Var>.
        </T>
      );
    case "free":
      return (
        <T>
          <a
            className="underline"
            href={CMUX_CHAT_SUBSCRIPTION_URL}
            target="_blank"
            rel="noopener noreferrer"
          >
            Upgrade on cmux chat
          </a>{" "}
          for more tunnels
        </T>
      );
  }
}

/** Links a cmux chat account so paid subscribers get more tunnels. */
export function CmuxChatUserProfilePage() {
  const { linkState, pending, linkUrl, link: handleLink, unlink: handleUnlink } = useCmuxChatLink();
  const usage = useManagedTunnelUsage();
  const gt = useGT();

  const data = linkState.data;
  const link = data?.link ?? null;

  return (
    <ClerkUserProfilePage
      title="cmux chat"
      description={gt(
        "Link a paid cmux chat account for more cmux relay tunnels: up to {pro} with Pro, {premier} with Premier.",
        { pro: CMUX_CHAT_PLAN_TUNNEL_LIMITS.pro, premier: CMUX_CHAT_PLAN_TUNNEL_LIMITS.premier },
      )}
      action={
        <ClerkUserProfileRefreshButton
          disabled={pending !== null}
          isPending={linkState.isPending}
          onClick={usage.refresh}
        />
      }
    >
      {linkState.error ? (
        <div className="border-t py-3 text-xs" role="alert">
          <p className="font-medium text-destructive-foreground">
            <T>Could not load cmux chat link</T>
          </p>
          <p className="mt-0.5 text-muted-foreground">{linkState.error}</p>
        </div>
      ) : data === null ? null : !data.available ? (
        <p className="border-t py-4 text-xs text-muted-foreground">
          <T>This cmux relay server does not support cmux chat linking.</T>
        </p>
      ) : (
        <ul className="border-t">
          <ClerkUserProfileRow icon={<MessageSquareIcon className="size-4" />}>
            <div className="flex items-start gap-4">
              <div className="min-w-0 flex-1">
                <h3 className="truncate text-sm leading-4.5 font-medium text-foreground">
                  {link ? link.email : gt("Not linked")}
                </h3>
                <p className="mt-1 text-xs leading-4.5 text-muted-foreground">
                  {link ? (
                    planLabel(link)
                  ) : linkUrl ? (
                    <T>
                      Confirm on{" "}
                      <a
                        className="underline"
                        href={linkUrl}
                        target="_blank"
                        rel="noopener noreferrer"
                      >
                        cmux.com
                      </a>
                      , then select Refresh.
                    </T>
                  ) : (
                    gt("You confirm the link on cmux.com.")
                  )}
                </p>
              </div>
              {link ? (
                <Button
                  size="sm"
                  variant="destructive-outline"
                  disabled={pending !== null}
                  onClick={() => void handleUnlink()}
                >
                  {pending === "unlink" ? gt("Unlinking…") : gt("Unlink")}
                </Button>
              ) : (
                <Button size="sm" disabled={pending !== null} onClick={() => void handleLink()}>
                  {pending === "link" ? gt("Opening…") : gt("Link cmux chat")}
                </Button>
              )}
            </div>
          </ClerkUserProfileRow>
          {usage.used !== null && usage.limit !== null ? (
            <li className="border-t py-4">
              <TunnelUsageMeter used={usage.used} limit={usage.limit} />
            </li>
          ) : null}
        </ul>
      )}
    </ClerkUserProfilePage>
  );
}
