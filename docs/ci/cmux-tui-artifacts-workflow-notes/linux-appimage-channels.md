The AppImage of the Linux nightly channel (linux/appimage/nightly/, its own update file): built from the
signed release file of the commit linux-nightly.json names (set by the follow step above), so a nightly
AppImage updates within nightly. Skips when that channel's AppImage is at the commit already.

The AppImage of the Linux stable channel (linux/appimage/stable/, its own update file): built from the
signed release file of the commit linux-stable.json names (set by the follow step above), so a stable
AppImage updates within stable. Skips when that channel's AppImage is at the commit already.
