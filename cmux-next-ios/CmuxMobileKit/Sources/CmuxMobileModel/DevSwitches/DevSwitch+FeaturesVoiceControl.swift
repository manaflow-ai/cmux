import Foundation

/// Voice control's switch (``UnfinishedFeature/voiceControl``): hidden as v1 ships, shown with it on. Release
/// builds ignore it.
extension DevSwitch {
    public static let featuresVoiceControl = DevSwitch("features.voiceControl", title: "Voice Control", default: "off", [
        "off": "Hidden (as v1 ships)", "on": "Shown",
    ])
}
