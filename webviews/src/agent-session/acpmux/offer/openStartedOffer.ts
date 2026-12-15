import { hasNativeHost, postNative } from "../native";
import { NativeError } from "../nativeError";

type OfferOpenHost = {
  hasNativeHost?: () => boolean;
  postNative?: (method: string, params?: Record<string, unknown>) => Promise<unknown>;
};

/// Opens a chat that `chat.offer.start` just created in a new split or tab beside the offering
/// chat (`chat.offer.open` -> `AgentPaneOfferOpen` -> `header.openSide` / `RightColumnPlacement`),
/// falling back to `chat.sideChat` on older hosts without `chat.offer.open`. Never replaces the
/// offering chat in-place and never fails a succeeded start when no host is connected.
export async function openStartedOffer(sessionId: string, host: OfferOpenHost = {}): Promise<boolean> {
  const hasHost = host.hasNativeHost ?? hasNativeHost;
  const post = host.postNative ?? postNative;
  if (!hasHost()) return false;
  try {
    await post("chat.offer.open", { sessionId });
    return true;
  } catch (error) {
    if (
      error instanceof NativeError &&
      (error.code === "chat.offer.refused" || error.code === "native.not_connected")
    ) {
      return false;
    }
    try {
      await post("chat.sideChat", { sessionId });
      return true;
    } catch {
      return false;
    }
  }
}
