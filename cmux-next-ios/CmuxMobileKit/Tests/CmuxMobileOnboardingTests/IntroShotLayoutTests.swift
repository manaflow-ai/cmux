#if os(iOS)
import CoreGraphics
import Testing
import UIKit
@testable import CmuxMobileOnboarding

/// The intro's previews are of the display they are read on: its exact shape, and cmux as it lays
/// itself out there. A normal iPhone's picture on iPhone Duo or an iPad was the bug.
@MainActor @Suite struct IntroShotLayoutTests {
    struct Device: Sendable, CustomTestStringConvertible {
        let name: String
        let width: CGFloat, height: CGFloat
        let isPad: Bool
        let family: IntroShotLayout.Family
        var testDescription: String { name }
        init(_ name: String, _ width: CGFloat, _ height: CGFloat, _ family: IntroShotLayout.Family) {
            (self.name, self.width, self.height, self.family, isPad) = (name, width, height, family, family == .pad)
        }
        func display(turned: Bool) -> IntroDisplay {
            IntroDisplay(size: turned ? CGSize(width: height, height: width) : CGSize(width: width, height: height), isPad: isPad)
        }
    }

    nonisolated static let devices: [Device] = [
        Device("iPhone 17 Pro", 402, 874, .phone), Device("iPhone 17 Pro Max", 440, 956, .phone),
        Device("iPhone Air", 420, 912, .phone), Device("iPhone 16", 393, 852, .phone),
        Device("iPhone 17e", 390, 844, .phone), Device("iPhone 13 mini", 375, 812, .phone),
        Device("iPhone 11", 414, 896, .phone), Device("iPhone 16 Plus", 430, 932, .phone),
        Device("iPhone SE", 375, 667, .phone),
        Device("iPhone Duo, cover", 466, 678, .cover), Device("iPhone Duo, inner", 669, 951, .inner),
        Device("iPad mini", 744, 1133, .pad), Device("iPad Air 11-inch", 820, 1180, .pad),
        Device("iPad Pro 11-inch (M5)", 834, 1210, .pad), Device("iPad Pro 11-inch (4th generation)", 834, 1194, .pad),
        Device("iPad (9th generation)", 810, 1080, .pad), Device("iPad Air (3rd generation)", 834, 1112, .pad),
        Device("iPad Pro 12.9-inch", 1024, 1366, .pad), Device("iPad Pro 13-inch", 1032, 1376, .pad),
    ]

    /// In every orientation the frame is the display's shape, whatever room the strip has, and the
    /// pictures are the family's own, so close in shape that filling the frame cuts under 3% off.
    @Test(arguments: devices, [false, true])
    func thePreviewIsOfThisDisplay(device: Device, turned: Bool) {
        let display = device.display(turned: turned)
        let turns = device.family == .pad || device.family == .inner
        let expected = turned && turns ? device.height / device.width : device.width / device.height
        for room in [CGSize(width: 290, height: 500), CGSize(width: 1264, height: 640), CGSize(width: 230, height: 900)] {
            let shot = IntroStep.shotSize(ratio: display.ratio, in: room)
            #expect(abs(shot.width / shot.height - expected) < 0.001)
            #expect(shot.width <= room.width + 0.01 && shot.height <= room.height + 0.01)
        }
        let layout = IntroShotLayout.best(for: display)
        #expect(layout.family == device.family)
        #expect(abs(log(layout.ratio / expected)) < 0.03, "\(device.name) shows \(layout.suffix)")
    }

    /// Folding or unfolding changes the pictures, not only their frame.
    @Test func foldingChangesThePictures() {
        let suffixes = [CGSize(width: 466, height: 678), CGSize(width: 669, height: 951), CGSize(width: 951, height: 669)]
            .map { IntroShotLayout.best(for: IntroDisplay(size: $0, isPad: false)).suffix }
        #expect(suffixes == ["-cover-466x678", "-inner-669x951", "-inner-951x669"])
    }

    /// This simulator's own display has every page's picture in the catalog, in both looks, in the
    /// shape it is named for.
    @Test func thisDevicesPicturesAreInTheCatalog() throws {
        let scene = UIScreen.main.bounds.size
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let layout = IntroShotLayout.best(for: IntroDisplay(size: scene, isPad: isPad))
        for page in IntroTourPage.all {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let name = page.image(on: layout)
                let image = try #require(UIImage(named: name, in: IntroTourPage.bundle,
                                                 compatibleWith: UITraitCollection(userInterfaceStyle: style)), "missing \(name)")
                #expect(abs(log(image.size.width / image.size.height / layout.ratio)) < 0.01, "\(name) has another shape")
            }
        }
    }

    /// An iPhone with a Home button has a square screen; round corners would cut its status bar.
    @Test func aSquareScreensPreviewIsNearlySquare() {
        func radius(_ width: CGFloat, _ height: CGFloat) -> CGFloat {
            IntroShotLayout.best(for: IntroDisplay(size: CGSize(width: width, height: height), isPad: false))
                .cornerRadius(width: 200, height: 200 * height / width)
        }
        #expect(radius(375, 667) == 6)
        #expect(radius(402, 874) == 26)
    }

    @Test func theWordsNameTheDevice() {
        #expect(String(localized: IntroTourPage.pages(isPad: true)[0].detail) == "Ghostty terminals on your iPad, with smooth scrolling.")
        #expect(String(localized: IntroTourPage.pages(isPad: false)[0].detail) == "Ghostty terminals on your phone, with smooth scrolling.")
    }
}
#endif
