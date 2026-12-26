import { translate } from "./i18n";
import { postNative } from "./native";
import { NativeError } from "./nativeError";
import { pageClientLink, whenPageClientBack } from "./sendWhenReady";

/// The page's own actions a send makes, which wait for the page's next client while it is away
/// (sendWhenReady.ts `pageClientLink`) instead of going to the app, which has none of them.
const WAITS_FOR_CLIENT = new Set(["chat.send"]);

/// Page-only actions that must fail as `native.not_connected` while the page client is away during
/// reconnect instead of falling through to the native host (which has no handler and replies
/// `native.invalid_request`, dropping a reconnect-held Stop in stopThroughReconnect.ts).
const PAGE_ONLY_WHEN_AWAY = new Set(["chat.cancel"]);

export function callNative<T>(method: string, params: Record<string, unknown> = {}): Promise<T> {
  const direct = window.cmuxAcpmuxActions?.[method];
  if (direct) return direct(params) as Promise<T>;
  if (pageClientLink.away()) {
    if (WAITS_FOR_CLIENT.has(method)) return whenPageClientBack(() => callNative<T>(method, params));
    if (PAGE_ONLY_WHEN_AWAY.has(method))
      return Promise.reject(
        new NativeError({ code: "native.not_connected", origin: "native" }, translate("error.notOpen")),
      );
  }
  return postNative<T>(method, params);
}
