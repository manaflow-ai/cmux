import CmuxNextCompat
public import Foundation

/// The daemon's browser-devices-v1 JSON, read in the engine module so the
/// App only passes bytes through (extra.emulation, browser.devices.list).
extension BrowserEmulation {
    private nonisolated struct WireFit: Decodable {
        let aspectWidth: Int?
        let aspectHeight: Int?
        let minWidth: Int?
        let maxWidth: Int?
        let value: String?

        enum CodingKeys: String, CodingKey {
            case aspectWidth = "aspect_width"
            case aspectHeight = "aspect_height"
            case minWidth = "min_width"
            case maxWidth = "max_width"
            case value
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            aspectWidth = Self.intValue(c, .aspectWidth)
            aspectHeight = Self.intValue(c, .aspectHeight)
            minWidth = Self.intValue(c, .minWidth)
            maxWidth = Self.intValue(c, .maxWidth)
            value = try? c.decodeIfPresent(String.self, forKey: .value)
        }

        static func intValue<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Int? {
            if let i = try? c.decodeIfPresent(Int.self, forKey: key) { return i }
            if let d = try? c.decodeIfPresent(Double.self, forKey: key), d.isFinite {
                return Int(exactly: d.rounded(.towardZero))
            }
            return nil
        }
    }

    private nonisolated struct WireRecord: Decodable {
        let mode: String?
        let fit: WireFit?
        let width: Int?
        let height: Int?
        let deviceScaleFactor: Double?
        let userAgent: String?

        enum CodingKeys: String, CodingKey {
            case mode, fit, width, height
            case deviceScaleFactor = "device_scale_factor"
            case userAgent = "user_agent"
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mode = try? c.decodeIfPresent(String.self, forKey: .mode)
            fit = try? c.decodeIfPresent(WireFit.self, forKey: .fit)
            width = WireFit.intValue(c, .width)
            height = WireFit.intValue(c, .height)
            deviceScaleFactor = try? c.decodeIfPresent(Double.self, forKey: .deviceScaleFactor)
            userAgent = try? c.decodeIfPresent(String.self, forKey: .userAgent)
        }
    }

    /// `extra.emulation` of a tab record; nil when absent or unreadable. `tabID` is the daemon tab
    /// it belongs to (the fit bar's commands name it).
    public init?(record json: Data?, tabID: String? = nil) {
        guard let json, let fields = try? JSONCoders.decode(WireRecord.self, from: json) else { return nil }
        let callsJSON = JSONCoders.rawJSONContainerField("chromium_calls", in: json) ?? "[]"
        if fields.mode == "fit" {
            guard let fit = fields.fit,
                  let aspectWidth = fit.aspectWidth, let aspectHeight = fit.aspectHeight,
                  let minWidth = fit.minWidth, let maxWidth = fit.maxWidth
            else { return nil }
            self.init(width: 0, height: 0, deviceScaleFactor: 0, userAgent: "", chromiumCallsJSON: callsJSON,
                      fit: Fit(aspectWidth: aspectWidth, aspectHeight: aspectHeight, minWidth: minWidth, maxWidth: maxWidth,
                               value: fit.value ?? "\(aspectWidth):\(aspectHeight)"))
            self.tabID = tabID
            return
        }
        guard let width = fields.width, let height = fields.height, let ratio = fields.deviceScaleFactor else { return nil }
        self.init(width: width, height: height, deviceScaleFactor: ratio, userAgent: fields.userAgent ?? "",
                  chromiumCallsJSON: callsJSON)
        self.tabID = tabID
    }
}

extension BrowserDeviceMenu {
    private nonisolated struct WireScreen: Decodable {
        struct Vertical: Decodable {
            let width: Int?
            let height: Int?
            enum CodingKeys: String, CodingKey { case width, height }
            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                width = (try? c.decodeIfPresent(Int.self, forKey: .width))
                    ?? (try? c.decodeIfPresent(Double.self, forKey: .width)).flatMap { $0.isFinite ? Int(exactly: $0.rounded(.towardZero)) : nil }
                height = (try? c.decodeIfPresent(Int.self, forKey: .height))
                    ?? (try? c.decodeIfPresent(Double.self, forKey: .height)).flatMap { $0.isFinite ? Int(exactly: $0.rounded(.towardZero)) : nil }
            }
        }
        let vertical: Vertical?
        let devicePixelRatio: Double?
        enum CodingKeys: String, CodingKey {
            case vertical
            case devicePixelRatio = "device-pixel-ratio"
        }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            vertical = try? c.decodeIfPresent(Vertical.self, forKey: .vertical)
            devicePixelRatio = try? c.decodeIfPresent(Double.self, forKey: .devicePixelRatio)
        }
    }

    private nonisolated struct WireDevice: Decodable {
        let title: String?
        let category: String?
        let group: String?
        let brand: String?
        let released: String?
        let rumored: Bool?
        let showByDefault: Bool?
        let origin: String?
        let screen: WireScreen?
        enum CodingKeys: String, CodingKey {
            case title, category, group, brand, released, rumored, origin, screen
            case showByDefault = "show-by-default"
        }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = try? c.decodeIfPresent(String.self, forKey: .title)
            category = try? c.decodeIfPresent(String.self, forKey: .category)
            group = try? c.decodeIfPresent(String.self, forKey: .group)
            brand = try? c.decodeIfPresent(String.self, forKey: .brand)
            released = try? c.decodeIfPresent(String.self, forKey: .released)
            rumored = try? c.decodeIfPresent(Bool.self, forKey: .rumored)
            showByDefault = try? c.decodeIfPresent(Bool.self, forKey: .showByDefault)
            origin = try? c.decodeIfPresent(String.self, forKey: .origin)
            screen = try? c.decodeIfPresent(WireScreen.self, forKey: .screen)
        }
    }

    private nonisolated struct WireDeviceList: Decodable {
        let devices: [WireDevice]?
    }

    private nonisolated struct WireCurrent: Decodable {
        let device: String?
        let orientation: String?
        let orientations: [String]?
        enum CodingKeys: String, CodingKey { case device, orientation, orientations }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            device = try? c.decodeIfPresent(String.self, forKey: .device)
            orientation = try? c.decodeIfPresent(String.self, forKey: .orientation)
            orientations = try? c.decodeIfPresent([String].self, forKey: .orientations)
        }
    }

    /// The rows of `browser.devices.list` (JSON).
    public static func devices(list json: Data) -> [Device] {
        guard let items = (try? JSONCoders.decode(WireDeviceList.self, from: json))?.devices else { return [] }
        return items.compactMap { device in
            guard let title = device.title else { return nil }
            var size: (width: Int, height: Int, ratio: Double)?
            if let screen = device.screen, let vertical = screen.vertical,
               let width = vertical.width, let height = vertical.height, let ratio = screen.devicePixelRatio {
                size = (width, height, ratio)
            }
            return Device(title: title, category: device.category ?? "mobile", group: device.group,
                          brand: device.brand ?? "Other", released: device.released ?? "",
                          rumored: device.rumored == true, shownByDefault: device.showByDefault != false,
                          isCustom: device.origin == "custom", size: size)
        }
    }

    /// A tab record's `extra.emulation` (JSON), as the menu shows it.
    public static func current(record json: Data?) -> Current? {
        guard let json, let fields = try? JSONCoders.decode(WireCurrent.self, from: json),
              let title = fields.device else { return nil }
        return Current(title: title, orientation: fields.orientation ?? "", orientations: fields.orientations ?? [])
    }
}
