import SwiftUI

/// The host app the driver's UI-test bundle needs. People never open it; it only explains itself if they do.
@main
struct CmuxPhoneDriverHost: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Image(systemName: "iphone.radiowaves.left.and.right").font(.largeTitle)
                Text("cmux iPhone Use").font(.headline)
                Text("Lets cmux on your Mac see and use this iPhone while it is connected by cable. You can delete this app any time; cmux installs it again when you ask it to drive this iPhone.")
                    .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
            .padding(32)
        }
    }
}
