#if os(iOS) && DEBUG
import Photos
import UIKit

/// DEBUG: a photo taken "now" in the simulator's library (`-cmux-mobile-demo chief-recent-photo`). The demo
/// asks for access, which the "Send photo?" chip itself never does; the UI test answers Full or Limited.
/// A photo the app saves is one it may see under either.
enum DemoPhotoSeed {
    static func seed() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { return }
        // The system's alert (and its list of what to share) leaves first.
        try? await Task.sleep(for: .seconds(4))
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 1200)).image { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 1200))
            UIColor.systemOrange.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 200, y: 350, width: 500, height: 500))
        }
        guard let data = picture.jpegData(compressionQuality: 0.9) else { return }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, data: data, options: nil)
                request.creationDate = Date()
            }
        } catch {
            NSLog("DemoPhotoSeed: not saved: %@", String(describing: error))
        }
    }
}
#endif
