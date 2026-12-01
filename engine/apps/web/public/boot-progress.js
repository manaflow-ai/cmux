// Database migration progress on the splash screen (desktop bridge only). Loaded after the
// splash markup with <script src>, so the page runs under CSP `script-src 'self'`.
const migrationLabel = document.getElementById("boot-shell-progress");
const readMigrationProgress = window.desktopBridge?.getDatabaseMigrationProgress;
if (readMigrationProgress && migrationLabel) {
  const updateMigrationProgress = async () => {
    if (!migrationLabel.isConnected) return;
    try {
      const progress = await readMigrationProgress();
      migrationLabel.textContent = progress
        ? `Upgrading database (${progress.current} of ${progress.total})`
        : "";
    } catch {
      migrationLabel.textContent = "";
    }
    if (migrationLabel.isConnected) setTimeout(updateMigrationProgress, 1000);
  };
  void updateMigrationProgress();
}
