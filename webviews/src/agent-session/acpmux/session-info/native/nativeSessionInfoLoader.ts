type Module = typeof import("./NativeSessionInfo");

let loaded: Module | undefined;
let loading: Promise<Module> | undefined;
const listeners = new Set<() => void>();
const SWALLOW = () => undefined;

/** Starts loading the App-drawn panel's code once; a failed fetch is tried again on the next call. */
export function loadNativeSessionInfo(): Promise<Module> {
  if (!loading) {
    loading = import("./NativeSessionInfo").then(
      (module) => {
        loaded = module;
        if (listeners.size === 1) {
          listeners.values().next().value!();
        } else if (listeners.size > 1) {
          for (const listener of listeners) listener();
        }
        return module;
      },
      (error: unknown) => {
        loading = undefined;
        throw error;
      },
    );
  }
  return loading;
}

export function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  if (!loaded) void loadNativeSessionInfo().catch(SWALLOW);
  return () => listeners.delete(listener);
}

export const current = () => loaded;
