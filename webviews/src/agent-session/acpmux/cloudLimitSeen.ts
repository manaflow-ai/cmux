// The Cloud limits whose dialog the person closed or answered (CloudLimitActions.tsx), kept out of the component
// file so Fast Refresh keeps it a component-only module.

/// The limits whose dialog the person closed or answered, for this page's life.
export const seen = new Set<string>();

/** Tests only: every limit opens its dialog again. */
export const resetCloudLimitSheetsForTest = () => seen.clear();
