import AppKit
import CmuxNextCompat
import CmuxNextHomeModel
import MessagesLabHome
import Observation

/// The message box's mic (`HomeVoiceDictation`), on while Debug Settings > Home > Mic button in the
/// message box is (the default). Off: the field shows Messages' drawn waveform, as before.
extension HomeNativeTranscriptView {
    func connectVoice() {
        voice.view = self
        followVoiceTunable()
    }

    /// The notice's action link (Open Settings when the mic is denied).
    @objc func noticeButtonClicked() {
        noticeAction?.run()
    }

    private func followVoiceTunable() {
        follows["voice"] = CancellableTracking.track {
            let on = HomeTunables.voiceInput.value
            if !on { voice.cancelVoice() }
            transcript.voiceInput = on ? voice : nil
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followVoiceTunable() }
        }.registration.held
    }
}
