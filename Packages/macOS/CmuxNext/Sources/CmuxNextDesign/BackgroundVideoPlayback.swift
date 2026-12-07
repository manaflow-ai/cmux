/// When a video background plays (`appearance.backgroundVideoPlayback`, ``BackdropVideoPlayers/playback``).
/// Every choice still rests a video no one can see, and in Low Power Mode, when the Mac runs hot and
/// under Reduce Motion (``BackdropVideoView``); a resting video keeps its frame.
public nonisolated enum BackgroundVideoPlayback: String, Sendable, Hashable, CaseIterable {
    /// Plays whenever someone can see it (the default).
    case visible
    /// Plays only while its window is focused (``WindowKeyFamily/isFocused``): another app or another
    /// window in front rests it.
    case focused
    /// Never plays: the video's still frame shows.
    case paused
}
