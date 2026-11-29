// "Fork into my cloud" (RFD 0115 step 4, cmux-platform docs/chat-share-fork.md): a talk or drive guest
// asks the room for a copy of the chat, and the owner's cmux answers with a bundle or a refusal.
// `fork_pending` carries the claim the guest's own cmux reads the bundle with, so "Open in cmux" is
// offered from then on: the app's daemon (`_acpmux/share_fork_land`) waits out the upload itself.
import { useT } from "../acpmux/i18n";
import { appScheme, DEFAULT_APP_SCHEME, forkAppUrl } from "./appLink";
import type { GuestFork } from "./shareSocket";

/** The room's HTTP origin from its socket URL (`wss://host/...` is `https://host`). */
export function roomOrigin(socketUrl: string, base: string): string {
  const url = new URL(socketUrl, base);
  const protocol = url.protocol === "wss:" ? "https:" : url.protocol === "ws:" ? "http:" : url.protocol;
  return `${protocol}//${url.host}`;
}

export function GuestForkControl({
  fork,
  shareId,
  socketUrl,
  canAsk,
  onFork,
}: {
  fork?: GuestFork;
  shareId?: string;
  socketUrl: string;
  /** The socket is live: a press reaches the room. */
  canAsk: boolean;
  onFork: () => void;
}) {
  const t = useT();
  const claimed = fork && fork.state !== "refused" ? fork : undefined;
  const claim = claimed?.state === "pending" ? claimed.claim : undefined;
  const href =
    shareId && claimed && claim
      ? forkAppUrl(
          (typeof window !== "undefined" && appScheme(window.location)) || DEFAULT_APP_SCHEME,
          roomOrigin(socketUrl, typeof document !== "undefined" ? document.baseURI : "https://invalid/"),
          { shareId, forkId: claimed.fork_id, claim },
        )
      : undefined;
  if (claimed) {
    return (
      <div className="guest-fork" data-fork-state={claimed.state}>
        <output className="guest-fork__state">
          {t(claimed.state === "ready" ? "guest.fork.ready" : "guest.fork.pending")}
        </output>
        {href && (
          <a className="guest-app__open guest-fork__open" href={href}>
            {t("guest.fork.open")}
          </a>
        )}
      </div>
    );
  }
  return (
    <div className="guest-fork" data-fork-state={fork?.state ?? "idle"}>
      {fork?.state === "refused" && (
        <output className="guest-fork__state" title={fork.reason}>
          {t("guest.fork.refused")}
        </output>
      )}
      <button type="button" className="guest-app__browser guest-fork__button" disabled={!canAsk} onClick={onFork}>
        {t("guest.fork.button")}
      </button>
    </div>
  );
}
