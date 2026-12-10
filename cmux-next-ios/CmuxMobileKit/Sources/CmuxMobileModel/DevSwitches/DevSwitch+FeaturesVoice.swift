import Foundation

/// Voice mode's switch (``UnfinishedFeature/voice``): hidden as v1 ships, shown with it on. Release
/// builds ignore it.
extension DevSwitch {
    public static let featuresVoice = DevSwitch("features.voice", title: "Voice Mode", default: "off", [
        "off": "Hidden (as v1 ships)", "on": "Shown",
    ])
}
