import { useInsertionEffect, useState } from "react";

function createStableCallbackHolder<T extends (...args: never[]) => unknown>(initial: T | undefined) {
  let latest: T | undefined = initial;
  const invoke = ((...args: Parameters<T>) => latest?.(...args)) as T;
  return {
    publish(next: T | undefined) {
      latest = next;
    },
    invoke,
  };
}

/// Keep event props stable while retaining the latest callback. The pane owns transcript scroll
/// state, so a fresh inline callback would defeat the SessionInfoPresence memo.
export function useStableCallback<T extends (...args: never[]) => unknown>(callback: T | undefined): T | undefined {
  const [holder] = useState(() => createStableCallbackHolder(callback));
  useInsertionEffect(() => {
    holder.publish(callback);
  }, [holder, callback]);
  return callback !== undefined ? holder.invoke : undefined;
}
