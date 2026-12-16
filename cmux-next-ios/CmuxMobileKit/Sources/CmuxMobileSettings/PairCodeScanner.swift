#if os(iOS)
@preconcurrency import AVFoundation
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// Settings → Devices → "Scan QR on your Mac": the camera reads a Mac's invite for a new machine
/// (Pair Another Machine…, `https://cmux.com/pair?i=…`) and opens ``MachineInviteSheet`` here, with
/// its code filled in. This iPhone itself needs no code: signed in to the Mac's account, it pairs
/// on its own and the Mac allows it.
struct PairCodeScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)
    /// A code was read that is no machine invite.
    @State private var rejected = false
    /// A scanned invite for a new machine: the sheet shows it in place of the camera.
    @State private var invite: MachineInvite?

    var body: some View {
        NavigationStack {
            Group {
                if let invite {
                    MachineInviteSheet(invite: invite)
                } else {
                    scanner
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(invite == nil ? String(localized: "Cancel", bundle: .module) : String(localized: "Done", bundle: .module)) { dismiss() } }
            }
        }
        .task {
            guard access == .notDetermined else { return }
            _ = await AVCaptureDevice.requestAccess(for: .video)
            access = AVCaptureDevice.authorizationStatus(for: .video)
        }
    }

    private var scanner: some View {
        Group {
            switch access {
            case .authorized:
                PairCodeCameraView { code in
                    if let scanned = MachineInvite(text: code) {
                        invite = scanned
                    } else {
                        rejected = true
                    }
                }
                .ignoresSafeArea()
                .overlay(alignment: .bottom) { hint }
            case .notDetermined:
                CmuxSpinner(role: .page)
            default:
                ContentUnavailableView {
                    Label(String(localized: "Camera access is off", bundle: .module), systemImage: "camera")
                } description: {
                    Text("Allow cmux to use the camera in Settings to scan the code on your Mac.", bundle: .module)
                } actions: {
                    Button(String(localized: "Open Settings", bundle: .module)) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }
        }
        .navigationTitle(String(localized: "Scan QR on your Mac", bundle: .module))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var hint: some View {
        Text(rejected
             ? "That isn't a cmux invite. On your Mac, choose Pair Another Machine… to show one."
             : "Point the camera at the invite code cmux shows on your Mac.")
            .font(theme.type.meta)
            .multilineTextAlignment(.center)
            .padding()
            .background(.regularMaterial, in: .rect(cornerRadius: 12))
            .padding()
            .accessibilityIdentifier("settings.pairScanner.hint")
    }
}

/// The camera preview that reads QR codes (`AVCaptureMetadataOutput`).
struct PairCodeCameraView: UIViewRepresentable {
    let found: @MainActor (String) -> Void

    func makeCoordinator() -> PairCodeCamera { PairCodeCamera() }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.preview.videoGravity = .resizeAspectFill
        context.coordinator.found = found
        context.coordinator.start(preview: view.preview)
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        context.coordinator.found = found
    }

    static func dismantleUIView(_ view: PreviewView, coordinator: PairCodeCamera) {
        coordinator.stop()
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        // The layer is one by `layerClass`.
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

/// The capture session behind the scanner. `found` and `last` are touched on
/// the main queue only (the metadata delegate runs there); the session starts
/// and stops on `queue`. It stops when the sheet's view goes away.
final class PairCodeCamera: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    // carve-out: `startRunning` blocks; Apple runs the session on its own serial queue.
    private let queue = DispatchQueue(label: "dev.cmux.mobile.pair-scanner")
    var found: (@MainActor (String) -> Void)?
    /// The last code read: the same code in the next frames is not handed on again.
    private var last: String?

    @MainActor func start(preview: AVCaptureVideoPreviewLayer) {
        // No camera (the Simulator): the preview stays dark.
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        preview.session = session
        queue.async { self.session.startRunning() }
    }

    func stop() {
        queue.async { self.session.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        let codes = metadataObjects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
        MainActor.assumeIsolated {
            for code in codes where code != last {
                last = code
                found?(code)
            }
        }
    }
}
#endif
