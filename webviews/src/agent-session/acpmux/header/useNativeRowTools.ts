import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type { NativeMenuBinding } from "./nativeMenuBindings";
import type { HeaderQuickTool } from "./headerQuickTools";
import {
  dispatchNativeRowTool,
  createNativeMenuKeys,
  fitNativeRowMenus,
  nativeRowToolBindings,
  onNativeRowToolInvocation,
  type NativeRowExtras,
  type NativeRowPanel,
  type RowToolBinding,
} from "./nativeRowTools";
import type { Translate } from "../i18n";
import { receiveNativeRowPopup } from "./nativeRowPopup";

export interface NativeRowToolsHost {
  enabled: boolean;
  /// Host accepts `pane.tabRowTools.set` (Flat mode top strip); used to clear stale tools when `enabled` is false (e.g. Inspector/New Tab).
  hostCapable?: boolean;
  onFallback?: (fallenBack: boolean) => void;
  callNative(method: string, params: Record<string, unknown>): Promise<unknown>;
  panel?: NativeRowPanel;
}

/// Publish only changed values. Callback identities can change with a render without sending tools
/// again; invocation always uses the current handlers. Hidden headers/unmount clear the native list.
export interface NativeRowMenus {
  customize?: ReadonlyMap<string, NativeMenuBinding>;
  extra?: readonly RowToolBinding[];
  /// The worktree, pull request and Needs You tools the header hands to the native row.
  extras?: NativeRowExtras;
  /// Draw native controls on the host's chrome glass while the glass toolbar arm is on.
  glass?: boolean;
  t?: Translate;
}

const EMPTY_BINDINGS: RowToolBinding[] = [];
const EMPTY_TOOLS_PAYLOAD: Record<string, unknown> = { tools: [] };

export function useNativeRowTools(
  host: NativeRowToolsHost | undefined,
  quick: readonly HeaderQuickTool[],
  menus?: NativeRowMenus,
): boolean {
  const enabled = host?.enabled === true;
  const hostCapable = host?.hostCapable === true;
  const onFallback = host?.onFallback;
  const callNative = host?.callNative;
  const [menuKeys] = useState(createNativeMenuKeys);
  let bindings: RowToolBinding[] = EMPTY_BINDINGS;
  let payload = "";
  let payloadParams: Record<string, unknown> = EMPTY_TOOLS_PAYLOAD;
  if (enabled) {
    const rawBase = nativeRowToolBindings(quick, host?.panel, menus?.extras, menus?.t, menuKeys, menus?.glass);
    const customize = menus?.customize;
    const baseBindings =
      customize && customize.size > 0
        ? rawBase.map((binding) => {
            const context = customize.get(binding.tool.id);
            return context
              ? { ...binding, tool: { ...binding.tool, contextMenu: context.items }, runMenu: context.invoke }
              : binding;
          })
        : rawBase;
    const extra = menus?.extra;
    const extraBindings = extra && extra.length > 0 ? (extra.length > 16 ? extra.slice(0, 16) : extra) : EMPTY_BINDINGS;
    // Reserve room for host-owned controls such as the chat menu so the 16-tool protocol cap
    // cannot silently discard the extra that supplies the native overflow button.
    const room = Math.max(0, 16 - extraBindings.length);
    const combined =
      extraBindings.length === 0
        ? baseBindings.length > 16
          ? baseBindings.slice(0, 16)
          : baseBindings
        : [...(baseBindings.length > room ? baseBindings.slice(0, room) : baseBindings), ...extraBindings];
    bindings = fitNativeRowMenus(combined);
    // A click menu is this page's React menu or popover at the button (Leo 2026-12-09: "the popover/react?").
    payloadParams = {
      tools: bindings.map(({ tool }) => (tool.menu?.length ? { ...tool, popup: true } : tool)),
    };
    payload = JSON.stringify(payloadParams);
  }
  const current = useRef(bindings);
  const currentParams = useRef(payloadParams);
  useLayoutEffect(() => {
    current.current = bindings;
    currentParams.current = payloadParams;
  });
  const sent = useRef<string | undefined>(undefined);
  const [failed, setFailed] = useState<string>();
  const [trackedNative, setTrackedNative] = useState(() => ({ enabled, callNative }));
  if (trackedNative.enabled !== enabled || trackedNative.callNative !== callNative) {
    setTrackedNative({ enabled, callNative });
    if (enabled && callNative && failed !== undefined) setFailed(undefined);
  }
  useEffect(() => {
    if (!enabled || !callNative) return;
    return () => {
      sent.current = undefined;
      void callNative("pane.tabRowTools.set", EMPTY_TOOLS_PAYLOAD).catch(() => undefined);
    };
  }, [enabled, callNative]);
  useEffect(() => {
    if (enabled || !hostCapable || !callNative) return;
    sent.current = undefined;
    void callNative("pane.tabRowTools.set", EMPTY_TOOLS_PAYLOAD).catch(() => undefined);
  }, [enabled, hostCapable, callNative]);
  useEffect(() => {
    if (!enabled || !callNative || sent.current === payload) return;
    sent.current = payload;
    let live = true;
    void callNative("pane.tabRowTools.set", currentParams.current)
      .then(() => {
        if (live) setFailed(undefined);
      })
      .catch(() => {
        if (!live) return;
        // An unsupported or unavailable host must not strand the person without buttons.
        setFailed(payload);
        void callNative("pane.tabRowTools.set", EMPTY_TOOLS_PAYLOAD).catch(() => undefined);
      });
    return () => {
      live = false;
    };
  }, [enabled, callNative, payload]);
  const active = enabled && failed !== payload;
  const fallenBack = enabled && failed === payload;
  useEffect(() => {
    onFallback?.(fallenBack);
  }, [onFallback, fallenBack]);
  useEffect(() => {
    if (!active) return;
    return onNativeRowToolInvocation((value) => {
      if (receiveNativeRowPopup(value, () => current.current, callNative)) return;
      dispatchNativeRowTool(value, current.current);
    });
  }, [active, callNative]);
  return active;
}
