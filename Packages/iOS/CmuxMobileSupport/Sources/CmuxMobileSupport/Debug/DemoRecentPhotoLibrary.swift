#if os(iOS) && DEBUG
import Foundation
import UIKit

/// `-cmux-mobile-recent-photo screenshot|photo|old|expiring|arriving` (UI tests and captures): a drawn
/// picture as the newest photo, since a simulator takes no screenshot of its own and has no camera. `old`
/// was taken before the window; `expiring` leaves it a few seconds after launch; `arriving` is a
/// screenshot taken a few seconds after launch.
struct DemoRecentPhotoLibrary: RecentPhotoLibrary {
    /// How long after launch the `arriving` screenshot is taken.
    static let arrival: TimeInterval = 7
    let photo: RecentPhoto

    static func fromArguments() -> DemoRecentPhotoLibrary? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-cmux-mobile-recent-photo"),
              arguments.indices.contains(index + 1) else { return nil }
        let kind = arguments[index + 1]
        let age: TimeInterval = switch kind {
        case "old": RecentPhotoPolicy.window + 60
        case "expiring": RecentPhotoPolicy.window - 15
        case "arriving": -arrival
        default: 0
        }
        return DemoRecentPhotoLibrary(photo: RecentPhoto(id: "demo-\(kind)", createdAt: Date(timeIntervalSinceNow: -age),
                                                        isScreenshot: kind != "photo"))
    }

    func newest(since date: Date) async -> RecentPhoto? {
        photo.createdAt > date && photo.createdAt <= Date() ? photo : nil
    }

    func thumbnail(for id: String) async -> RecentPhotoThumbnail? {
        picture(side: 108).cgImage.map(RecentPhotoThumbnail.init(image:))
    }

    func imageData(for id: String) async -> Data? { picture(side: 900).pngData() }

    func changes() -> AsyncStream<Void> {
        let wait = photo.createdAt.timeIntervalSinceNow
        return AsyncStream { continuation in
            guard wait > 0 else { return }
            let arrival = Task {
                try? await Task.sleep(for: .seconds(wait))
                continuation.yield()
            }
            continuation.onTermination = { _ in arrival.cancel() }
        }
    }

    private func picture(side: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            func fill(_ color: UIColor, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
                color.setFill()
                context.fill(CGRect(x: x * side, y: y * side, width: width * side, height: height * side))
            }
            if photo.isScreenshot {
                fill(.white, 0, 0, 1, 1)
                fill(.systemBlue, 0, 0, 1, 0.2)
                for row in 0..<4 { fill(.systemGray3, 0.1, 0.3 + 0.16 * CGFloat(row), row % 2 == 0 ? 0.8 : 0.55, 0.08) }
            } else {
                fill(.systemCyan, 0, 0, 1, 0.6)
                fill(.systemGreen, 0, 0.6, 1, 0.4)
                UIColor.systemYellow.setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 0.6 * side, y: 0.12 * side, width: 0.25 * side, height: 0.25 * side))
            }
        }
    }
}
#endif
