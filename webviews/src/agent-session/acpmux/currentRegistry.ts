import { defaultRegistry } from "../../chat/transcript/rows/registry";
import type { NativeRegistry } from "../../chat/transcript/rows/rowProps";

export const currentRegistry = (): NativeRegistry => ({
  ...defaultRegistry,
  ...(window.cmuxAcpmuxRegistry as unknown as NativeRegistry | undefined),
});
